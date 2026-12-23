// Packages/EditorKit/Sources/EditorKit/FrameCompositor.swift

import Accelerate
import CoreGraphics
import CoreImage
import CoreText
import Foundation
import ImageIO

/// Four-corner perspective projection quad in Core Image (bottom-left origin) coordinates.
public struct PerspectiveQuad: Equatable, Sendable {
    public let topLeft: CGPoint
    public let topRight: CGPoint
    public let bottomRight: CGPoint
    public let bottomLeft: CGPoint

    public init(topLeft: CGPoint, topRight: CGPoint, bottomRight: CGPoint, bottomLeft: CGPoint) {
        self.topLeft = topLeft
        self.topRight = topRight
        self.bottomRight = bottomRight
        self.bottomLeft = bottomLeft
    }

    /// Axis-aligned bounding box enclosing all four corners.
    public var boundingBox: CGRect {
        let minX = min(min(topLeft.x, topRight.x), min(bottomRight.x, bottomLeft.x))
        let maxX = max(max(topLeft.x, topRight.x), max(bottomRight.x, bottomLeft.x))
        let minY = min(min(topLeft.y, topRight.y), min(bottomRight.y, bottomLeft.y))
        let maxY = max(max(topLeft.y, topRight.y), max(bottomRight.y, bottomLeft.y))
        return CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
    }
}

/// Composites a single video frame through the unified Capso visual pipeline:
///
/// `Raw Frame → Crop (cropRect) → Zoom → Motion 3D (CIPerspectiveTransform) →
/// Blur & Spotlight → Cursor Overlay → Device Frame + Rounded Corner + Shadow +
/// Background (fitting CanvasAspectRatio with even pixel dimensions) →
/// Stickers → Subtitles → HTML Overlays`
///
/// `FrameCompositor` is a pure value-oriented pipeline — it holds no mutable instance
/// state and can safely be called from any actor or thread (`Sendable`).
public final class FrameCompositor: Sendable {

    // MARK: - Pure Geometry Layout (Zero Rasterization)

    /// Immutable, pure-geometry layout computed from video/canvas configuration
    /// without allocating or rasterizing masks, shadows, or device-frame bitmaps.
    ///
    /// Shared by `FrameCompositor` and lightweight UI layout callers (such as
    /// `EditorPreviewView`) so preview aspect ratios and overlay bounds match
    /// composited output pixel-for-pixel without main-thread rasterization.
    public struct Layout: Equatable, Sendable {
        public let sourceSize: CGSize
        public let normalizedCrop: NormalizedRect
        public let croppedSourceRect: CGRect
        public let hasCrop: Bool
        public let renderSize: CGSize
        public let frameScaleX: CGFloat
        public let frameScaleY: CGFloat
        public let effectiveScale: CGFloat
        public let needsDownscale: Bool
        public let scale: CGFloat
        public let deviceFrame: DeviceFrameStyle
        public let deviceLayout: DeviceFrameLayout
        public let outputSize: CGSize
        public let logicalOutputSize: CGSize
        public let frameRect: CGRect
        public let scaledCornerRadius: CGFloat
        public let effectiveCornerRadius: CGFloat
        public let normalizedVideoContentRect: NormalizedRect

        public init(
            sourceSize: CGSize,
            backgroundStyle: BackgroundStyle,
            outputScale: CGFloat = 1.0,
            cropRect: NormalizedRect? = nil,
            aspectRatio: CanvasAspectRatio = .auto,
            deviceFrame: DeviceFrameStyle = .none
        ) {
            let sanitizedScale: CGFloat = (outputScale.isFinite && outputScale > 0) ? outputScale : 1.0
            let renderScale = min(sanitizedScale, 1.0)

            let resolvedCrop = FrameCompositor.resolveCrop(cropRect, in: sourceSize)
            let croppedSourceSize = resolvedCrop.pixelRect.size

            let resolvedRenderSize: CGSize
            if renderScale < 1.0, croppedSourceSize.width > 0, croppedSourceSize.height > 0 {
                resolvedRenderSize = CGSize(
                    width: max(1, (croppedSourceSize.width * renderScale).rounded()),
                    height: max(1, (croppedSourceSize.height * renderScale).rounded())
                )
            } else {
                resolvedRenderSize = croppedSourceSize
            }

            let scaleX = croppedSourceSize.width > 0 ? resolvedRenderSize.width / croppedSourceSize.width : renderScale
            let scaleY = croppedSourceSize.height > 0 ? resolvedRenderSize.height / croppedSourceSize.height : renderScale
            let resolvedEffectiveScale = renderScale < 1.0 ? min(scaleX, scaleY) : sanitizedScale

            let clampedSourceCorner = CGFloat(backgroundStyle.clampedCornerRadius(for: croppedSourceSize))
            let computedScaledCornerRadius = clampedSourceCorner * resolvedEffectiveScale
            let resolvedDeviceLayout = DeviceFrameRenderer.shared.layout(
                for: resolvedRenderSize,
                style: deviceFrame,
                scale: resolvedEffectiveScale,
                preferredCornerRadius: computedScaledCornerRadius
            )

            let computedOutputSize = FrameCompositor.computeOutputSize(
                framedSize: resolvedDeviceLayout.outerSize,
                backgroundStyle: backgroundStyle,
                outputScale: sanitizedScale,
                roundPadding: renderScale < 1.0,
                aspectRatio: aspectRatio,
                forceEven: resolvedCrop.isCropped || deviceFrame.kind != .none
            )

            let computedLogicalOutputSize: CGSize
            if abs(sanitizedScale - 1.0) <= 1e-6 {
                computedLogicalOutputSize = computedOutputSize
            } else {
                let logicalDeviceLayout = DeviceFrameRenderer.shared.layout(
                    for: croppedSourceSize,
                    style: deviceFrame,
                    scale: 1.0,
                    preferredCornerRadius: clampedSourceCorner
                )
                computedLogicalOutputSize = FrameCompositor.computeOutputSize(
                    framedSize: logicalDeviceLayout.outerSize,
                    backgroundStyle: backgroundStyle,
                    outputScale: 1.0,
                    roundPadding: false,
                    aspectRatio: aspectRatio,
                    forceEven: resolvedCrop.isCropped || deviceFrame.kind != .none
                )
            }

            let rawPadding = backgroundStyle.enabled ? CGFloat(backgroundStyle.padding) * sanitizedScale : 0
            let padding = (backgroundStyle.enabled && renderScale < 1.0) ? rawPadding.rounded() : rawPadding
            let framedSize = resolvedDeviceLayout.outerSize
            let computedFrameRect: CGRect

            if aspectRatio.aspectValue == nil && deviceFrame.kind == .none {
                computedFrameRect = CGRect(
                    x: ((computedOutputSize.width - resolvedRenderSize.width) / 2.0).rounded(),
                    y: ((computedOutputSize.height - resolvedRenderSize.height) / 2.0).rounded(),
                    width: resolvedRenderSize.width,
                    height: resolvedRenderSize.height
                )
            } else {
                let innerW = max(2, computedOutputSize.width - 2 * padding)
                let innerH = max(2, computedOutputSize.height - 2 * padding)
                let fitScale: CGFloat
                if framedSize.width > 0, framedSize.height > 0 {
                    fitScale = min(1.0, min(innerW / framedSize.width, innerH / framedSize.height))
                } else {
                    fitScale = 1.0
                }
                let placedW = max(1, (framedSize.width * fitScale).rounded())
                let placedH = max(1, (framedSize.height * fitScale).rounded())
                computedFrameRect = CGRect(
                    x: ((computedOutputSize.width - placedW) / 2.0).rounded(),
                    y: ((computedOutputSize.height - placedH) / 2.0).rounded(),
                    width: placedW,
                    height: placedH
                )
            }

            let placedScale = framedSize.width > 0 ? (computedFrameRect.width / framedSize.width) : 1.0
            let computedEffectiveCornerRadius = deviceFrame.kind != .none
                ? resolvedDeviceLayout.outerCornerRadius * placedScale
                : computedScaledCornerRadius * placedScale

            let computedNormalizedContentRect: NormalizedRect
            if computedOutputSize.width > 0, computedOutputSize.height > 0 {
                let contentInOutputCI: CGRect
                let outerSize = resolvedDeviceLayout.outerSize
                if deviceFrame.kind != .none, outerSize.width > 0, outerSize.height > 0 {
                    let sx = computedFrameRect.width / outerSize.width
                    let sy = computedFrameRect.height / outerSize.height
                    contentInOutputCI = CGRect(
                        x: computedFrameRect.origin.x + resolvedDeviceLayout.contentRect.origin.x * sx,
                        y: computedFrameRect.origin.y + resolvedDeviceLayout.contentRect.origin.y * sy,
                        width: resolvedDeviceLayout.contentRect.width * sx,
                        height: resolvedDeviceLayout.contentRect.height * sy
                    )
                } else {
                    contentInOutputCI = computedFrameRect
                }

                let normX = max(0.0, min(1.0, Double(contentInOutputCI.origin.x / computedOutputSize.width)))
                let normW = max(0.0, min(1.0 - normX, Double(contentInOutputCI.width / computedOutputSize.width)))
                let normH = max(0.0, min(1.0, Double(contentInOutputCI.height / computedOutputSize.height)))
                let topOffset = computedOutputSize.height - contentInOutputCI.maxY
                let normY = max(0.0, min(1.0 - normH, Double(topOffset / computedOutputSize.height)))
                computedNormalizedContentRect = NormalizedRect(x: normX, y: normY, width: normW, height: normH)
            } else {
                computedNormalizedContentRect = .fullFrame
            }

            self.sourceSize = sourceSize
            self.normalizedCrop = resolvedCrop.normalized
            self.croppedSourceRect = resolvedCrop.pixelRect
            self.hasCrop = resolvedCrop.isCropped
            self.renderSize = resolvedRenderSize
            self.frameScaleX = scaleX
            self.frameScaleY = scaleY
            self.effectiveScale = resolvedEffectiveScale
            self.needsDownscale = resolvedRenderSize != croppedSourceSize
            self.scale = sanitizedScale
            self.deviceFrame = deviceFrame
            self.deviceLayout = resolvedDeviceLayout
            self.outputSize = computedOutputSize
            self.logicalOutputSize = computedLogicalOutputSize
            self.frameRect = computedFrameRect
            self.scaledCornerRadius = computedScaledCornerRadius
            self.effectiveCornerRadius = computedEffectiveCornerRadius
            self.normalizedVideoContentRect = computedNormalizedContentRect
        }

        public init(project: RecordingProject, outputScale: CGFloat = 1.0) {
            self.init(
                sourceSize: project.videoSize,
                backgroundStyle: project.backgroundStyle,
                outputScale: outputScale,
                cropRect: project.cropRect,
                aspectRatio: project.aspectRatio,
                deviceFrame: project.deviceFrame
            )
        }
    }

    // MARK: - Stored Properties

    private static let defaultCursorHotspot = CGPoint(x: 0.12, y: 0.88)

    public let layout: Layout
    private let backgroundStyle: BackgroundStyle
    private let aspectRatio: CanvasAspectRatio
    private let cachedRoundedRectMask: CIImage?
    private let cachedShadow: CIImage?
    private let cachedStaticCanvas: CIImage?
    private let cachedStaticBackdrop: CIImage?

    private var sourceSize: CGSize { layout.sourceSize }
    private var normalizedCrop: NormalizedRect { layout.normalizedCrop }
    private var croppedSourceRect: CGRect { layout.croppedSourceRect }
    private var hasCrop: Bool { layout.hasCrop }
    private var renderSize: CGSize { layout.renderSize }
    private var frameScaleX: CGFloat { layout.frameScaleX }
    private var frameScaleY: CGFloat { layout.frameScaleY }
    private var effectiveScale: CGFloat { layout.effectiveScale }
    private var needsDownscale: Bool { layout.needsDownscale }
    private var deviceFrame: DeviceFrameStyle { layout.deviceFrame }
    private var deviceLayout: DeviceFrameLayout { layout.deviceLayout }
    private var scale: CGFloat { layout.scale }
    private var frameRect: CGRect { layout.frameRect }

    /// Exposes the pre-rasterized shadow image for unit tests.
    var debugCachedShadow: CIImage? { cachedShadow }
    /// Exposes the pre-composited static background + shadow GPU backdrop for unit tests.
    var debugCachedStaticBackdrop: CIImage? { cachedStaticBackdrop }
    /// Exposes whether blur will execute directly at `renderSize` for a given zoom transform.
    func debugUsesTargetResolutionBlur(zoomTransform: FrameTransform) -> Bool {
        canBlurAtRenderResolution(zoomTransform: zoomTransform)
    }
    /// Exposes the scaled video/framed rect inside `outputSize` for unit tests.
    var debugFrameRect: CGRect { frameRect }
    /// Exposes the resolved cropped source rect in Core Image coordinates for unit tests.
    var debugCroppedSourceRect: CGRect { croppedSourceRect }

    // MARK: - Static Raster Caches

    private struct MaskCacheKey: Hashable, Sendable {
        let width: Int
        let height: Int
        let radiusTenths: Int
        let isCircle: Bool
    }

    private struct SpotlightMaskCacheKey: Hashable, Sendable {
        let canvasWidth: Int
        let canvasHeight: Int
        let maskWidth: Int
        let maskHeight: Int
        let rectX: Int
        let rectY: Int
        let rectW: Int
        let rectH: Int
        let cornerRadiusTenths: Int
        let featherTenths: Int
    }

    private struct CachedSpotlightMask: @unchecked Sendable {
        let cgImage: CGImage
        let ciImage: CIImage
    }

    private struct ShadowCacheKey: Hashable, Sendable {
        let width: Int
        let height: Int
        let cornerRadiusTenths: Int
        let blurRadiusTenths: Int
        let opacityThousandths: Int
    }

    private struct CachedShadowEntry: @unchecked Sendable {
        let cgImage: CGImage
        let ciImage: CIImage
        let expansion: CGFloat

        init(cgImage: CGImage, expansion: CGFloat) {
            self.cgImage = cgImage
            self.ciImage = CIImage(cgImage: cgImage)
            self.expansion = expansion
        }
    }

    static let maskCacheMaxCostBytes: Int = 32 * 1024 * 1024
    static let spotlightMaskCacheMaxCostBytes: Int = 32 * 1024 * 1024
    static let stickerCacheMaxCostBytes: Int = 32 * 1024 * 1024
    static let shadowCacheMaxCostBytes: Int = 64 * 1024 * 1024

    private struct CachedMask: @unchecked Sendable {
        let cgImage: CGImage
        let ciImage: CIImage

        init(cgImage: CGImage) {
            self.cgImage = cgImage
            self.ciImage = CIImage(cgImage: cgImage)
        }
    }

    private static let maskCache = BoundedCache<MaskCacheKey, CachedMask>(
        maxEntries: 8,
        maxCost: maskCacheMaxCostBytes
    )
    private static let spotlightMaskCache = BoundedCache<SpotlightMaskCacheKey, CachedSpotlightMask>(
        maxEntries: 16,
        maxCost: spotlightMaskCacheMaxCostBytes
    )
    private static let stickerCache = BoundedCache<String, CGImage>(
        maxEntries: 32,
        maxCost: stickerCacheMaxCostBytes
    )
    private static let shadowCache = BoundedCache<ShadowCacheKey, CachedShadowEntry>(
        maxEntries: 16,
        maxCost: shadowCacheMaxCostBytes
    )
    private static let shadowRasterContext = CIContext(
        options: [.cacheIntermediates: false]
    )
    private static let deviceRGBColorSpace = CGColorSpaceCreateDeviceRGB()
    private static let deviceGrayColorSpace = CGColorSpaceCreateDeviceGray()

    static func shadowCacheStats() -> (hits: Int, misses: Int, count: Int) {
        shadowCache.stats()
    }

    static func clearShadowCache() {
        shadowCache.clear()
    }

    static func spotlightMaskCacheStats() -> (hits: Int, misses: Int, count: Int) {
        spotlightMaskCache.stats()
    }

    static func clearSpotlightMaskCache() {
        spotlightMaskCache.clear()
    }

    public static func shrinkRenderCaches(toFraction fraction: Double = 0) {
        let clamped = min(max(fraction, 0), 1)
        maskCache.trim(toCost: Int(Double(maskCacheMaxCostBytes) * clamped))
        spotlightMaskCache.trim(toCost: Int(Double(spotlightMaskCacheMaxCostBytes) * clamped))
        stickerCache.trim(toCost: Int(Double(stickerCacheMaxCostBytes) * clamped))
        shadowCache.trim(toCost: Int(Double(shadowCacheMaxCostBytes) * clamped))
    }

    // MARK: - Computed Properties

    /// The pixel dimensions of the composited output image.
    ///
    /// Honors `backgroundStyle`, `cropRect`, `deviceFrame`, and `aspectRatio`.
    /// Whenever any canvas/aspect/crop/device framing is active, dimensions are
    /// guaranteed to be even integers so the result can be fed directly into a
    /// video encoder.
    public var outputSize: CGSize { layout.outputSize }

    /// The full `1.0x` logical canvas pixel dimensions, invariant across `outputScale`
    /// preview or export-quality downscales.
    ///
    /// Layout-sensitive overlays (such as HTML motion templates) render against this
    /// consistent logical canvas size before being scaled into `outputSize`, keeping CSS
    /// typography clamps and layout identical across preview resizes and export qualities.
    public var logicalOutputSize: CGSize { layout.logicalOutputSize }

    /// Normalized `[0, 1]` rectangle of the inner video content area inside `outputSize`,
    /// using top-left origin coordinates matching `NormalizedRect` and `RegionEffectOverlay`.
    ///
    /// Accounts for background padding, aspect-ratio letterbox/pillarbox placement (`frameRect`),
    /// and device/window chrome (`deviceLayout.contentRect`).
    public var normalizedVideoContentRect: NormalizedRect {
        layout.normalizedVideoContentRect
    }

    // MARK: - Init

    /// Creates a `FrameCompositor` from a precomputed pure-geometry `Layout` and visual styling.
    ///
    /// - Parameter prefersGPULiveShadow: When `true` (used by live preview), builds the drop
    ///   shadow as a pure GPU `CIImage` graph without synchronous `CIContext.createCGImage`
    ///   GPU→CPU readback on `@MainActor`. Export keeps pre-rasterized cached bitmaps (`false`).
    public init(
        layout: Layout,
        backgroundStyle: BackgroundStyle,
        aspectRatio: CanvasAspectRatio = .auto,
        prefersGPULiveShadow: Bool = false
    ) {
        self.layout = layout
        self.backgroundStyle = backgroundStyle
        self.aspectRatio = aspectRatio

        let canvasRect = CGRect(origin: .zero, size: layout.outputSize)
        if backgroundStyle.enabled {
            let effectiveCornerRadius = layout.effectiveCornerRadius

            if layout.deviceFrame.kind == .none && effectiveCornerRadius > 0 {
                self.cachedRoundedRectMask = Self.makeRoundedRectMask(
                    rect: layout.frameRect,
                    radius: effectiveCornerRadius
                )
            } else {
                self.cachedRoundedRectMask = nil
            }

            if backgroundStyle.shadowEnabled && backgroundStyle.shadowOpacity > 0 {
                let scaledShadowRadius = CGFloat(backgroundStyle.shadowRadius) * layout.effectiveScale
                let shadowOpacity = CGFloat(backgroundStyle.shadowOpacity)
                if prefersGPULiveShadow {
                    self.cachedShadow = Self.buildGPULiveShadow(
                        frameRect: layout.frameRect,
                        cornerRadius: effectiveCornerRadius,
                        shadowRadius: scaledShadowRadius,
                        shadowOpacity: shadowOpacity
                    ).insertingIntermediate(cache: true)
                } else {
                    self.cachedShadow = Self.buildShadow(
                        frameRect: layout.frameRect,
                        cornerRadius: effectiveCornerRadius,
                        shadowRadius: scaledShadowRadius,
                        shadowOpacity: shadowOpacity
                    )
                }
            } else {
                self.cachedShadow = nil
            }

            let staticCanvas: CIImage?
            switch backgroundStyle.colorType {
            case .solid:
                let c = backgroundStyle.solidColor
                let color = CIColor(red: c.red, green: c.green, blue: c.blue, alpha: c.alpha)
                staticCanvas = CIImage(color: color).cropped(to: canvasRect)
            case .gradient:
                staticCanvas = Self.buildGradientCanvas(in: canvasRect, backgroundStyle: backgroundStyle)
            case .liquidGlass:
                staticCanvas = nil
            }
            self.cachedStaticCanvas = staticCanvas

            if let staticCanvas {
                if let shadow = self.cachedShadow {
                    let yOffset = -CGFloat(backgroundStyle.shadowRadius) * layout.effectiveScale * 0.3
                    let shiftedShadow = yOffset != 0
                        ? shadow.transformed(by: CGAffineTransform(translationX: 0, y: yOffset))
                        : shadow
                    // Cache the pre-composited background + drop shadow as a single GPU-resident
                    // intermediate so every export/preview frame samples one cached texture instead
                    // of re-shading the gradient and shadow per frame.
                    self.cachedStaticBackdrop = shiftedShadow
                        .composited(over: staticCanvas)
                        .cropped(to: canvasRect)
                        .insertingIntermediate(cache: true)
                } else if backgroundStyle.colorType == .gradient {
                    self.cachedStaticBackdrop = staticCanvas.insertingIntermediate(cache: true)
                } else {
                    self.cachedStaticBackdrop = staticCanvas
                }
            } else {
                self.cachedStaticBackdrop = nil
            }
        } else {
            self.cachedRoundedRectMask = nil
            self.cachedShadow = nil
            self.cachedStaticCanvas = nil
            self.cachedStaticBackdrop = nil
        }
    }

    /// - Parameters:
    ///   - sourceSize: The pixel dimensions of the raw video frames.
    ///   - backgroundStyle: Background canvas configuration.
    ///   - outputScale: Output scale factor (`<= 1.0` downscales both the video frame
    ///     and all effects/decorations for lower-resolution preview compositing; `1.0`
    ///     preserves full source resolution for export).
    ///   - cropRect: Optional normalized crop rectangle applied before zoom.
    ///   - aspectRatio: Target output canvas aspect ratio (`.auto` preserves source ratio).
    ///   - deviceFrame: Decorative vector device/window frame style.
    ///   - prefersGPULiveShadow: When `true`, avoids synchronous GPU→CPU shadow readback during live preview.
    public convenience init(
        sourceSize: CGSize,
        backgroundStyle: BackgroundStyle,
        outputScale: CGFloat,
        cropRect: NormalizedRect? = nil,
        aspectRatio: CanvasAspectRatio = .auto,
        deviceFrame: DeviceFrameStyle = .none,
        prefersGPULiveShadow: Bool = false
    ) {
        let computedLayout = Layout(
            sourceSize: sourceSize,
            backgroundStyle: backgroundStyle,
            outputScale: outputScale,
            cropRect: cropRect,
            aspectRatio: aspectRatio,
            deviceFrame: deviceFrame
        )
        self.init(
            layout: computedLayout,
            backgroundStyle: backgroundStyle,
            aspectRatio: aspectRatio,
            prefersGPULiveShadow: prefersGPULiveShadow
        )
    }

    /// Pre-partitioned effect segments by kind so per-frame compositing skips redundant
    /// linear scans over unrelated effect kinds.
    public struct PartitionedEffects: Sendable, Equatable {
        public let motion3D: [RecordingEffectSegment]
        public let blur: [RecordingEffectSegment]
        public let spotlight: [RecordingEffectSegment]
        public let sticker: [RecordingEffectSegment]

        public var isEmpty: Bool {
            motion3D.isEmpty && blur.isEmpty && spotlight.isEmpty && sticker.isEmpty
        }

        public init(
            motion3D: [RecordingEffectSegment] = [],
            blur: [RecordingEffectSegment] = [],
            spotlight: [RecordingEffectSegment] = [],
            sticker: [RecordingEffectSegment] = []
        ) {
            self.motion3D = motion3D
            self.blur = blur
            self.spotlight = spotlight
            self.sticker = sticker
        }

        public init(effects: [RecordingEffectSegment]) {
            var motion3D: [RecordingEffectSegment] = []
            var blur: [RecordingEffectSegment] = []
            var spotlight: [RecordingEffectSegment] = []
            var sticker: [RecordingEffectSegment] = []
            for effect in effects {
                switch effect.kind {
                case .motion3d: motion3D.append(effect)
                case .blur: blur.append(effect)
                case .spotlight: spotlight.append(effect)
                case .sticker: sticker.append(effect)
                case .zoom, .htmlOverlay, .speed: break
                }
            }
            self.motion3D = motion3D
            self.blur = blur
            self.spotlight = spotlight
            self.sticker = sticker
        }
    }

    // MARK: - Public API

    /// Composites one video frame through the full visual pipeline and returns the resulting `CIImage`.
    ///
    /// Pipeline order:
    /// 1. Crop (`cropRect`)
    /// 2. Blur effects (in source coordinates, before zoom so redactions track content)
    /// 3. Zoom (`zoomTransform`)
    /// 4. Motion 3D (`CIPerspectiveTransform`)
    /// 5. Spotlight
    /// 6. Cursor Overlay (click ripple + pointer with optional hotspot)
    /// 7. Motion Blur (inside viewport, before background)
    /// 8. Device Frame + Rounded Corner + Shadow + Background (fitting aspect ratio)
    /// 9. Camera Overlay (unaffected by zoom, motion blur, or rounded corners)
    /// 10. Stickers
    /// 11. Subtitles (`SubtitleRenderer`)
    /// 12. Captions & Keystroke Overlay
    /// 13. HTML Overlays
    public func compose(
        frame: CIImage,
        zoomTransform: FrameTransform,
        cursorPosition: CGPoint?,
        cursorImage: CIImage?,
        cursorHotspot: CGPoint? = nil,
        clickRipple: CIImage? = nil,
        blurEffects: [RecordingEffectSegment] = [],
        time: TimeInterval = 0,
        effects: [RecordingEffectSegment] = [],
        partitionedEffects: PartitionedEffects? = nil,
        motionBlur: MotionBlurParameters = .none,
        cameraFrame: CIImage? = nil,
        cameraOverlay: CameraOverlayStyle = .default,
        keystrokeDisplay: ActiveKeystrokeDisplay? = nil,
        keystrokeStyle: KeystrokeOverlayStyle = .default,
        keystrokeRenderer: KeystrokeOverlayRenderer = .shared,
        captionText: String? = nil,
        captionStyle: CaptionStyle = .default,
        captionRenderer: CaptionOverlayRenderer = .shared,
        subtitleCue: SubtitleCue? = nil,
        subtitleStyle: SubtitleStyle = .default,
        htmlOverlays: [(image: CIImage, rect: NormalizedRect)] = []
    ) -> CIImage {
        let motion3DEffects: [RecordingEffectSegment]
        let resolvedBlurEffects: [RecordingEffectSegment]
        let spotlightEffects: [RecordingEffectSegment]
        let stickerEffects: [RecordingEffectSegment]

        if let partitioned = partitionedEffects, blurEffects.isEmpty, effects.isEmpty {
            motion3DEffects = partitioned.motion3D
            resolvedBlurEffects = partitioned.blur
            spotlightEffects = partitioned.spotlight
            stickerEffects = partitioned.sticker
        } else {
            let allEffects: [RecordingEffectSegment]
            if effects.isEmpty {
                allEffects = blurEffects
            } else if blurEffects.isEmpty {
                allEffects = effects
            } else {
                allEffects = blurEffects + effects
            }
            motion3DEffects = allEffects
            resolvedBlurEffects = allEffects
            spotlightEffects = allEffects
            stickerEffects = allEffects
        }

        // 1. Crop
        var result = applyCrop(to: frame)

        // 2 & 3. Blur effects + Zoom
        // When downscaling (`needsDownscale`) and combined zoom*outputScale <= 1.0, downscale/zoom
        // first so blur ROIs execute at `renderSize` (9x–50x fewer shader pixels on 720p/1080p/GIF)
        // with proportionally scaled blur radii for identical visual output.
        let hasActiveBlur = !resolvedBlurEffects.isEmpty && resolvedBlurEffects.contains { effect in
            if case .blur = effect.payload { return effect.contains(time) }
            return false
        }
        if hasActiveBlur {
            if canBlurAtRenderResolution(zoomTransform: zoomTransform) {
                let zoomedUnclipped = applyZoomUnclipped(to: result, transform: zoomTransform)
                let needsDownstreamResample = deviceFrame.kind != .none
                    || abs(frameRect.width - renderSize.width) > 0.5
                    || abs(frameRect.height - renderSize.height) > 0.5
                    || motion3DEffects.contains { effect in
                        if case .motion3d = effect.payload { return effect.contains(time) }
                        return false
                    }
                result = applyBlurEffectsAtRenderResolution(
                    resolvedBlurEffects,
                    at: time,
                    to: zoomedUnclipped,
                    zoomTransform: zoomTransform,
                    materializeIntermediate: needsDownstreamResample
                )
            } else {
                result = applyBlurEffects(resolvedBlurEffects, at: time, to: result)
                result = applyZoom(to: result, transform: zoomTransform)
            }
        } else {
            result = applyZoom(to: result, transform: zoomTransform)
        }

        // 4. Motion 3D (CIPerspectiveTransform)
        if !motion3DEffects.isEmpty {
            result = applyMotion3DEffects(motion3DEffects, at: time, to: result)
        }

        // 5. Spotlight
        if !spotlightEffects.isEmpty {
            result = applySpotlightEffects(spotlightEffects, at: time, to: result)
        }

        // 6. Cursor overlay — mapped into cropped frame space and zoom transform.
        if let rawPos = cursorPosition {
            let mappedPos = mapCursorToCroppedSpace(rawPos)
            if let ripple = clickRipple {
                result = applyRipple(ripple, at: mappedPos, zoomTransform: zoomTransform, over: result)
            }
            if let cursor = cursorImage {
                result = applyCursor(
                    cursor,
                    hotspot: cursorHotspot ?? Self.defaultCursorHotspot,
                    at: mappedPos,
                    zoomTransform: zoomTransform,
                    over: result
                )
            }
        }

        // 7. Motion blur — before the background, so its edges and shadow stay sharp.
        result = applyMotionBlur(motionBlur, to: result)

        // 8. Device Frame + Rounded Corner + Shadow + Background (fitting aspect ratio)
        result = applyDeviceFrameAndBackground(to: result)

        // 9. Camera overlay — unaffected by zoom, motion blur, and rounded corners.
        if cameraOverlay.enabled, let cameraFrame {
            result = applyCameraOverlay(
                cameraFrame,
                style: cameraOverlay,
                zoomScale: CGFloat(zoomTransform.scale),
                over: result
            )
        }

        // 10. Stickers
        if !stickerEffects.isEmpty {
            result = applyStickerEffects(stickerEffects, at: time, to: result)
        }

        // 11. Subtitles
        if let cue = subtitleCue, subtitleStyle.enabled {
            result = applySubtitle(cue: cue, style: subtitleStyle, over: result)
        }

        // 12. Caption & Keystrokes (keystrokes avoid the caption when both are shown)
        var captionPlacement: CaptionPlacement?
        if captionStyle.enabled, let captionText,
           let caption = captionRenderer.draw(captionText, style: captionStyle, over: result, canvasSize: outputSize) {
            result = caption.image
            captionPlacement = caption.placement
        }
        if keystrokeStyle.enabled, let keystrokeDisplay {
            result = keystrokeRenderer.draw(
                keystrokeDisplay,
                style: keystrokeStyle,
                over: result,
                canvasSize: outputSize,
                avoiding: captionPlacement
            )
        }

        // 13. HTML Overlays
        if !htmlOverlays.isEmpty {
            result = applyHTMLOverlays(htmlOverlays, over: result)
        }

        let canvasRect = CGRect(origin: .zero, size: outputSize)
        return result.cropped(to: canvasRect)
    }

    // MARK: - Public Math Helpers (Motion 3D & Stickers)

    /// Computes the smooth ease-in / ease-out envelope weight in `[0, 1]` for a Motion 3D segment.
    public static func motion3DProgress(
        at time: TimeInterval,
        in segment: RecordingEffectSegment,
        payload: Motion3DEffectPayload
    ) -> Double {
        guard segment.contains(time) else { return 0 }
        let duration = segment.duration
        guard duration > 0 else { return 1 }

        let rawIn = max(0, payload.easeIn)
        let rawOut = max(0, payload.easeOut)
        let totalEase = rawIn + rawOut
        let scale = (totalEase > duration && totalEase > 0) ? (duration / totalEase) : 1.0
        let easeIn = rawIn * scale
        let easeOut = rawOut * scale

        let elapsed = time - segment.startTime
        let remaining = segment.endTime - time

        let inWeight = easeIn > 0 ? smoothstep(min(1, max(0, elapsed / easeIn))) : 1.0
        let outWeight = easeOut > 0 ? smoothstep(min(1, max(0, remaining / easeOut))) : 1.0
        return min(inWeight, outWeight)
    }

    /// Projects the four corners of a `size` rectangle under a 3D tilt and push-scale transform
    /// into Core Image bottom-left pixel coordinates.
    public static func perspectiveQuad(
        for size: CGSize,
        payload: Motion3DEffectPayload,
        progress: Double
    ) -> PerspectiveQuad {
        let w = size.width
        let h = size.height
        let p = min(max(progress, 0), 1)
        let clampedTiltX = min(max(payload.tiltX, -45), 45) * p
        let clampedTiltY = min(max(payload.tiltY, -45), 45) * p
        let clampedPush = min(max(payload.pushScale, 0.5), 2.0)
        let effectiveScale = CGFloat(1.0 + (clampedPush - 1.0) * p)

        let rx = CGFloat(clampedTiltX * .pi / 180.0)
        let ry = CGFloat(clampedTiltY * .pi / 180.0)
        let cosX = cos(rx), sinX = sin(rx)
        let cosY = cos(ry), sinY = sin(ry)

        let halfW = w / 2.0
        let halfH = h / 2.0
        let focalDistance = max(1.0, max(w, h) * 2.2)

        func project(x: CGFloat, y: CGFloat) -> CGPoint {
            let sx = x * effectiveScale
            let sy = y * effectiveScale

            // Yaw around Y axis (positive tiltY pushes right side away / recedes into screen).
            let x1 = sx * cosY
            let z1 = -sx * sinY

            // Pitch around X axis (positive tiltX pushes top edge away).
            let y2 = sy * cosX - z1 * sinX
            let z2 = sy * sinX + z1 * cosX

            let denominator = max(focalDistance * 0.25, focalDistance - z2)
            let factor = focalDistance / denominator
            return CGPoint(
                x: halfW + x1 * factor,
                y: halfH + y2 * factor
            )
        }

        return PerspectiveQuad(
            topLeft: project(x: -halfW, y: halfH),
            topRight: project(x: halfW, y: halfH),
            bottomRight: project(x: halfW, y: -halfH),
            bottomLeft: project(x: -halfW, y: -halfH)
        )
    }

    /// Computes linear fade-in/out multiplier in `[0, 1]` for a sticker segment.
    public static func stickerFadeFactor(
        at time: TimeInterval,
        in segment: RecordingEffectSegment,
        fadeDuration: TimeInterval
    ) -> Double {
        guard segment.contains(time) else { return 0 }
        let duration = segment.duration
        guard duration > 0 else { return 1 }

        let fade = max(0, min(fadeDuration, duration * 0.5))
        guard fade > 0 else { return 1 }

        let elapsed = time - segment.startTime
        let remaining = segment.endTime - time
        return min(min(1, max(0, elapsed / fade)), min(1, max(0, remaining / fade)))
    }

    private static func smoothstep(_ t: Double) -> Double {
        t * t * (3.0 - 2.0 * t)
    }

    // MARK: - Private: Crop

    private static func resolveCrop(
        _ cropRect: NormalizedRect?,
        in sourceSize: CGSize
    ) -> (normalized: NormalizedRect, pixelRect: CGRect, isCropped: Bool) {
        let full = CGRect(origin: .zero, size: sourceSize)
        guard let rawCrop = cropRect, sourceSize.width > 0, sourceSize.height > 0 else {
            return (.fullFrame, full, false)
        }

        let clamped = rawCrop.clamped(minSize: 0.04)
        let isFull = abs(clamped.x) < 1e-6 &&
            abs(clamped.y) < 1e-6 &&
            abs(clamped.width - 1.0) < 1e-6 &&
            abs(clamped.height - 1.0) < 1e-6
        if isFull {
            return (.fullFrame, full, false)
        }

        let rawPixels = clamped.cgRect(in: sourceSize)
        let maxW = max(1, sourceSize.width)
        let maxH = max(1, sourceSize.height)
        let minDimW = min(2, maxW)
        let minDimH = min(2, maxH)

        let x = max(0, min(maxW - minDimW, rawPixels.origin.x.rounded()))
        let y = max(0, min(maxH - minDimH, rawPixels.origin.y.rounded()))
        let w = max(minDimW, min(maxW - x, rawPixels.width.rounded()))
        let h = max(minDimH, min(maxH - y, rawPixels.height.rounded()))
        return (clamped, CGRect(x: x, y: y, width: w, height: h), true)
    }

    private func applyCrop(to image: CIImage) -> CIImage {
        guard hasCrop else { return image }
        return image
            .cropped(to: croppedSourceRect)
            .transformed(
                by: CGAffineTransform(
                    translationX: -croppedSourceRect.origin.x,
                    y: -croppedSourceRect.origin.y
                )
            )
    }

    private func mapCursorToCroppedSpace(_ position: CGPoint) -> CGPoint {
        guard hasCrop, normalizedCrop.width > 0, normalizedCrop.height > 0 else {
            return position
        }
        return CGPoint(
            x: (position.x - CGFloat(normalizedCrop.x)) / CGFloat(normalizedCrop.width),
            y: (position.y - CGFloat(normalizedCrop.y)) / CGFloat(normalizedCrop.height)
        )
    }

    // MARK: - Private: Zoom

    private func canBlurAtRenderResolution(zoomTransform: FrameTransform) -> Bool {
        guard needsDownscale else { return false }
        let zoomScale = zoomTransform == .identity ? 1.0 : CGFloat(zoomTransform.scale)
        return zoomScale * max(frameScaleX, frameScaleY) <= 1.0 + 1e-4
    }

    private func zoomAffineTransform(for transform: FrameTransform) -> CGAffineTransform {
        if transform == .identity {
            return CGAffineTransform(scaleX: frameScaleX, y: frameScaleY)
        }
        let w = croppedSourceRect.width
        let h = croppedSourceRect.height
        let s = CGFloat(transform.scale)

        // translateX/Y carry the normalized focus point (0-1) in screen coordinates
        // (top-left origin: x=0 left, y=0 top).
        // CIImage uses bottom-left origin, so flip Y.
        let focusX = CGFloat(transform.translateX) * w
        let focusY = (1.0 - CGFloat(transform.translateY)) * h
        let centerX = renderSize.width / 2.0
        let centerY = renderSize.height / 2.0

        // Combine zoom and output-scale downsampling in one affine transform so
        // zoomed high-res previews sample directly from full-resolution source pixels.
        return CGAffineTransform.identity
            .translatedBy(x: centerX, y: centerY)
            .scaledBy(x: s * frameScaleX, y: s * frameScaleY)
            .translatedBy(x: -focusX, y: -focusY)
    }

    private func applyZoomUnclipped(to image: CIImage, transform: FrameTransform) -> CIImage {
        if transform == .identity, !needsDownscale {
            return image
        }
        return image.transformed(by: zoomAffineTransform(for: transform))
    }

    private func applyZoom(to image: CIImage, transform: FrameTransform) -> CIImage {
        let viewport = CGRect(origin: .zero, size: renderSize)
        if transform == .identity, !needsDownscale {
            return image
        }
        return image.transformed(by: zoomAffineTransform(for: transform)).cropped(to: viewport)
    }

    // MARK: - Private: Motion 3D

    private func applyMotion3DEffects(
        _ effects: [RecordingEffectSegment],
        at time: TimeInterval,
        to image: CIImage
    ) -> CIImage {
        var result = image
        let viewport = CGRect(origin: .zero, size: renderSize)
        let needsOpaqueBackdrop = !backgroundStyle.enabled || deviceFrame.kind != .none

        for effect in effects where effect.contains(time) {
            guard case .motion3d(let payload) = effect.payload else { continue }
            let progress = Self.motion3DProgress(at: time, in: effect, payload: payload)
            guard progress > 1e-5 else { continue }

            let effTiltX = payload.tiltX * progress
            let effTiltY = payload.tiltY * progress
            let effScale = 1.0 + (payload.pushScale - 1.0) * progress
            if abs(effTiltX) < 1e-4 && abs(effTiltY) < 1e-4 && abs(effScale - 1.0) < 1e-4 {
                continue
            }

            let quad = Self.perspectiveQuad(for: renderSize, payload: payload, progress: progress)
            let bounded = result.cropped(to: viewport)
            guard let filter = CIFilter(name: "CIPerspectiveTransform") else { continue }
            filter.setValue(bounded, forKey: kCIInputImageKey)
            filter.setValue(CIVector(cgPoint: quad.topLeft), forKey: "inputTopLeft")
            filter.setValue(CIVector(cgPoint: quad.topRight), forKey: "inputTopRight")
            filter.setValue(CIVector(cgPoint: quad.bottomRight), forKey: "inputBottomRight")
            filter.setValue(CIVector(cgPoint: quad.bottomLeft), forKey: "inputBottomLeft")

            if let transformed = filter.outputImage {
                if needsOpaqueBackdrop {
                    let backdrop = CIImage(color: .black).cropped(to: viewport)
                    result = transformed.composited(over: backdrop).cropped(to: viewport)
                } else {
                    result = transformed.cropped(to: viewport)
                }
            }
        }

        return result
    }

    // MARK: - Private: Blur

    /// Selects a 2x–4x ROI downsample scale for large-radius Gaussian blur regions,
    /// reducing GPU convolution cost up to 16x while keeping tiny regions and small
    /// radii crisp.
    static func blurDownsampleScale(forRadius radius: Double, rectSize: CGSize) -> CGFloat {
        let minDimension = min(rectSize.width, rectSize.height)
        guard radius > 4, minDimension >= 8 else { return 1.0 }
        if radius >= 16, minDimension >= 16 {
            return 0.25
        }
        return 0.5
    }

    private func applyBlurEffects(
        _ effects: [RecordingEffectSegment],
        at time: TimeInterval,
        to image: CIImage
    ) -> CIImage {
        let contentSize = croppedSourceRect.size
        let viewport = CGRect(origin: .zero, size: contentSize)
        var result = image
        var appliedAny = false
        let radiusScale = scale > 1.0 ? scale : 1.0

        for effect in effects where effect.contains(time) {
            guard case .blur(let payload) = effect.payload else { continue }
            // Whole pixels, as a partly covered edge would let the content show through.
            let rawRect = payload.rect.cgRect(in: contentSize).integral
            let blurRect = rawRect.intersection(viewport)
            guard blurRect.width > 0, blurRect.height > 0 else { continue }

            let radius = max(0, payload.radius * Double(radiusScale))
            guard radius > 0 else { continue }

            let downsampleScale = Self.blurDownsampleScale(forRadius: radius, rectSize: blurRect.size)
            let blurred: CIImage
            if downsampleScale < 1.0 {
                blurred = downsampledROIBlur(
                    in: result,
                    blurRect: blurRect,
                    radius: radius,
                    downsampleScale: downsampleScale
                )
            } else {
                blurred = result
                    .clampedToExtent()
                    .applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: radius])
                    .cropped(to: blurRect)
            }

            result = blurred
                .composited(over: result)
                .cropped(to: viewport)
            appliedAny = true
        }

        // Materialize at 1:1 source pixels before downstream zoom or preview scaling;
        // otherwise resampling across the crop edge produces fractional alpha and lets
        // sharp pixels underneath bleed through along a ~2 px fringe.
        return appliedAny ? result.insertingIntermediate(cache: false) : result
    }

    /// Executes blur ROIs directly at `renderSize` (downscaled first), scaling blur radii
    /// proportionally by `effectiveScale * zoomScale` so visual blur matches full-res
    /// blur-then-downscale while eliminating full 4K/5K intermediate textures and shader work.
    private func applyBlurEffectsAtRenderResolution(
        _ effects: [RecordingEffectSegment],
        at time: TimeInterval,
        to zoomedUnclipped: CIImage,
        zoomTransform: FrameTransform,
        materializeIntermediate: Bool
    ) -> CIImage {
        let viewport = CGRect(origin: .zero, size: renderSize)
        var result = zoomedUnclipped.cropped(to: viewport)
        var appliedAny = false
        let zoomScale = zoomTransform == .identity ? 1.0 : zoomTransform.scale
        let radiusScale = Double(effectiveScale) * zoomScale

        for effect in effects where effect.contains(time) {
            guard case .blur(let payload) = effect.payload else { continue }

            let rawRect: CGRect
            if zoomTransform == .identity {
                rawRect = payload.rect.cgRect(in: renderSize).integral
            } else {
                let clampedSourceRect = NormalizedRect(
                    x: max(0, min(1, payload.rect.x)),
                    y: max(0, min(1, payload.rect.y)),
                    width: max(0, min(1, payload.rect.width)),
                    height: max(0, min(1, payload.rect.height))
                )
                let mapped = clampedSourceRect.transformed(by: zoomTransform)
                let rectX = CGFloat(mapped.x) * renderSize.width
                let rectW = CGFloat(max(0, mapped.width)) * renderSize.width
                let rectH = CGFloat(max(0, mapped.height)) * renderSize.height
                let rectY = renderSize.height - CGFloat(mapped.y) * renderSize.height - rectH
                rawRect = CGRect(x: rectX, y: rectY, width: rectW, height: rectH).integral
            }

            let blurRect = rawRect.intersection(viewport)
            guard !blurRect.isNull, blurRect.width > 0, blurRect.height > 0 else { continue }

            let radius = max(0, payload.radius * radiusScale)
            guard radius > 0 else { continue }

            // For the first blur pass, sample from `zoomedUnclipped` so pixels just outside the
            // zoomed viewport still contribute naturally to edge-adjacent 3-sigma halos.
            let blurSource = appliedAny ? result : zoomedUnclipped
            let downsampleScale = Self.blurDownsampleScale(forRadius: radius, rectSize: blurRect.size)
            let blurred: CIImage
            if downsampleScale < 1.0 {
                blurred = downsampledROIBlur(
                    in: blurSource,
                    blurRect: blurRect,
                    radius: radius,
                    downsampleScale: downsampleScale
                )
            } else {
                blurred = blurSource
                    .clampedToExtent()
                    .applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: radius])
                    .cropped(to: blurRect)
            }

            result = blurred
                .composited(over: result)
                .cropped(to: viewport)
            appliedAny = true
        }

        // Only materialize a `renderSize` intermediate when a downstream perspective/scale
        // transform will resample `result`; otherwise keep the graph fused in Apple Silicon
        // tile memory with zero extra DRAM intermediate writes.
        return (appliedAny && materializeIntermediate) ? result.insertingIntermediate(cache: false) : result
    }

    // MARK: - Private: Motion Blur

    private func applyMotionBlur(_ motionBlur: MotionBlurParameters, to image: CIImage) -> CIImage {
        guard !motionBlur.isZero else { return image }
        let viewport = CGRect(origin: .zero, size: renderSize)
        let centerScaleX = croppedSourceRect.width > 0 ? renderSize.width / croppedSourceRect.width : 1
        let centerScaleY = croppedSourceRect.height > 0 ? renderSize.height / croppedSourceRect.height : 1
        let scaledCenter = CGPoint(
            x: motionBlur.zoomCenter.x * centerScaleX,
            y: motionBlur.zoomCenter.y * centerScaleY
        )
        var result = image
        if motionBlur.zoomAmount > 0 {
            result = result
                .clampedToExtent()
                .applyingFilter("CIZoomBlur", parameters: [
                    kCIInputCenterKey: CIVector(cgPoint: scaledCenter),
                    kCIInputAmountKey: motionBlur.zoomAmount * Double(effectiveScale),
                ])
                .cropped(to: viewport)
        }
        if motionBlur.panRadius > 0 {
            result = result
                .clampedToExtent()
                .applyingFilter("CIMotionBlur", parameters: [
                    kCIInputRadiusKey: motionBlur.panRadius * Double(effectiveScale),
                    kCIInputAngleKey: motionBlur.panAngle,
                ])
                .cropped(to: viewport)
        }
        return result
    }

    /// Blurs `blurRect` by extracting a clamped 3-sigma ROI, downsampling by
    /// `downsampleScale` (2x or 4x), applying `CIGaussianBlur` with proportionally
    /// scaled radius, and smoothly upscaling back to exact `blurRect` coordinates.
    private func downsampledROIBlur(
        in source: CIImage,
        blurRect: CGRect,
        radius: Double,
        downsampleScale: CGFloat
    ) -> CIImage {
        let step = 1.0 / downsampleScale
        let margin = ceil(CGFloat(radius) * 3.0)
        let expanded = blurRect.insetBy(dx: -margin, dy: -margin)

        let snappedMinX = floor(expanded.minX / step) * step
        let snappedMinY = floor(expanded.minY / step) * step
        let snappedMaxX = ceil(expanded.maxX / step) * step
        let snappedMaxY = ceil(expanded.maxY / step) * step
        let snappedROI = CGRect(
            x: snappedMinX,
            y: snappedMinY,
            width: snappedMaxX - snappedMinX,
            height: snappedMaxY - snappedMinY
        )

        let localROI = source
            .clampedToExtent()
            .cropped(to: snappedROI)
            .transformed(by: CGAffineTransform(translationX: -snappedROI.minX, y: -snappedROI.minY))

        let smallExtent = CGRect(
            x: 0,
            y: 0,
            width: snappedROI.width * downsampleScale,
            height: snappedROI.height * downsampleScale
        )

        let downsampled: CIImage
        if let lanczos = CIFilter(name: "CILanczosScaleTransform", parameters: [
            kCIInputImageKey: localROI,
            kCIInputScaleKey: downsampleScale,
            kCIInputAspectRatioKey: 1.0,
        ]), let output = lanczos.outputImage {
            downsampled = output.cropped(to: smallExtent)
        } else {
            downsampled = localROI
                .transformed(by: CGAffineTransform(scaleX: downsampleScale, y: downsampleScale))
                .cropped(to: smallExtent)
        }

        let scaledRadius = radius * Double(downsampleScale)
        let blurredSmall = downsampled
            .clampedToExtent()
            .applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: scaledRadius])
            .cropped(to: smallExtent)

        return blurredSmall
            .clampedToExtent()
            .samplingLinear()
            .transformed(by: CGAffineTransform(scaleX: step, y: step))
            .transformed(by: CGAffineTransform(translationX: snappedROI.minX, y: snappedROI.minY))
            .cropped(to: blurRect)
    }

    // MARK: - Private: Spotlight

    private func applySpotlightEffects(
        _ effects: [RecordingEffectSegment],
        at time: TimeInterval,
        to image: CIImage
    ) -> CIImage {
        let viewport = CGRect(origin: .zero, size: renderSize)
        var combinedMask: CIImage?
        var maxDimOpacity: Double = 0

        for effect in effects where effect.contains(time) {
            guard case .spotlight(let payload) = effect.payload, payload.dimOpacity > 0 else { continue }
            let cutoutRect = payload.rect.cgRect(in: renderSize).intersection(viewport)
            guard cutoutRect.width > 0, cutoutRect.height > 0 else { continue }

            let scaledCorner = max(0, CGFloat(payload.cornerRadius) * effectiveScale)
            let scaledFeather = max(0, CGFloat(payload.feather) * effectiveScale)
            guard let mask = Self.makeSpotlightOuterMask(
                canvasSize: renderSize,
                cutoutRect: cutoutRect,
                cornerRadius: scaledCorner,
                feather: scaledFeather
            ) else {
                continue
            }

            maxDimOpacity = max(maxDimOpacity, min(max(payload.dimOpacity, 0), 1))
            if let existing = combinedMask {
                combinedMask = mask
                    .applyingFilter("CIMultiplyCompositing", parameters: [kCIInputBackgroundImageKey: existing])
                    .cropped(to: viewport)
            } else {
                combinedMask = mask
            }
        }

        guard let outerMask = combinedMask, maxDimOpacity > 0 else {
            return image
        }

        let dimOverlay = CIImage(color: CIColor(red: 0, green: 0, blue: 0, alpha: maxDimOpacity))
            .cropped(to: viewport)

        // Use source-atop compositing so transparent areas outside a 3D-tilted frame stay transparent
        // while opaque video pixels dim accurately by `maxDimOpacity`.
        let dimmed: CIImage
        if let atop = CIFilter(name: "CISourceAtopCompositing", parameters: [
            kCIInputImageKey: dimOverlay,
            kCIInputBackgroundImageKey: image,
        ]), let out = atop.outputImage {
            dimmed = out.cropped(to: viewport)
        } else {
            dimmed = dimOverlay.composited(over: image).cropped(to: viewport)
        }

        guard let blend = CIFilter(name: "CIBlendWithMask") else {
            return image
        }
        blend.setValue(dimmed, forKey: kCIInputImageKey)
        blend.setValue(image, forKey: kCIInputBackgroundImageKey)
        blend.setValue(outerMask, forKey: kCIInputMaskImageKey)
        return (blend.outputImage ?? image).cropped(to: viewport)
    }

    /// Builds a grayscale outer-dimming mask (white = outside cutout / dimmed, black = inside cutout / bright)
    /// with continuous rounded corners and optional Gaussian feathering.
    ///
    /// For large feather radii, generates and blurs the mask at the downsampled resolution chosen by
    /// `blurDownsampleScale(forRadius:rectSize:)` before smoothly upscaling back to `canvasSize`.
    private static func makeSpotlightOuterMask(
        canvasSize: CGSize,
        cutoutRect: CGRect,
        cornerRadius: CGFloat,
        feather: CGFloat
    ) -> CIImage? {
        let w = Int(canvasSize.width.rounded())
        let h = Int(canvasSize.height.rounded())
        guard w > 0, h > 0 else { return nil }

        let downsampleScale: CGFloat = feather > 0.1
            ? blurDownsampleScale(forRadius: Double(feather), rectSize: CGSize(width: CGFloat(w), height: CGFloat(h)))
            : 1.0
        let maskW = downsampleScale < 1.0 ? max(1, Int((CGFloat(w) * downsampleScale).rounded())) : w
        let maskH = downsampleScale < 1.0 ? max(1, Int((CGFloat(h) * downsampleScale).rounded())) : h
        let scaleX = CGFloat(maskW) / CGFloat(w)
        let scaleY = CGFloat(maskH) / CGFloat(h)
        let effectiveDownscale = min(scaleX, scaleY)

        let scaledCutout = (maskW == w && maskH == h)
            ? cutoutRect
            : CGRect(
                x: cutoutRect.origin.x * scaleX,
                y: cutoutRect.origin.y * scaleY,
                width: cutoutRect.width * scaleX,
                height: cutoutRect.height * scaleY
            )
        let scaledCornerRadius = cornerRadius * effectiveDownscale
        let scaledFeather = feather > 0.1 ? (feather * effectiveDownscale) : 0
        let viewport = CGRect(x: 0, y: 0, width: CGFloat(w), height: CGFloat(h))

        let key = SpotlightMaskCacheKey(
            canvasWidth: w,
            canvasHeight: h,
            maskWidth: maskW,
            maskHeight: maskH,
            rectX: Int(scaledCutout.origin.x.rounded()),
            rectY: Int(scaledCutout.origin.y.rounded()),
            rectW: Int(scaledCutout.width.rounded()),
            rectH: Int(scaledCutout.height.rounded()),
            cornerRadiusTenths: Int((scaledCornerRadius * 10).rounded()),
            featherTenths: Int((scaledFeather * 10).rounded())
        )

        guard let cached = spotlightMaskCache.value(
            for: key,
            cost: { BoundedCache<SpotlightMaskCacheKey, CachedSpotlightMask>.imageByteCost($0.cgImage) },
            create: {
                guard let ctx = CGContext(
                    data: nil,
                    width: maskW,
                    height: maskH,
                    bitsPerComponent: 8,
                    bytesPerRow: 0,
                    space: deviceGrayColorSpace,
                    bitmapInfo: CGImageAlphaInfo.none.rawValue
                ) else { return nil }

                let fullRect = CGRect(x: 0, y: 0, width: CGFloat(maskW), height: CGFloat(maskH))
                ctx.setFillColor(gray: 1.0, alpha: 1.0)
                ctx.fill(fullRect)

                ctx.setFillColor(gray: 0.0, alpha: 1.0)
                let path = continuousRoundedRectPath(rect: scaledCutout, cornerRadius: scaledCornerRadius)
                ctx.addPath(path)
                ctx.fillPath()

                if scaledFeather > 0.1, let data = ctx.data {
                    Self.boxBlurPlanar8InPlace(
                        data: data,
                        width: maskW,
                        height: maskH,
                        bytesPerRow: ctx.bytesPerRow,
                        sigma: scaledFeather
                    )
                }

                guard let cg = ctx.makeImage() else { return nil }
                var ci = CIImage(cgImage: cg)
                if maskW != w || maskH != h {
                    ci = ci
                        .clampedToExtent()
                        .samplingLinear()
                        .transformed(
                            by: CGAffineTransform(
                                scaleX: CGFloat(w) / CGFloat(maskW),
                                y: CGFloat(h) / CGFloat(maskH)
                            )
                        )
                        .cropped(to: viewport)
                }
                return CachedSpotlightMask(cgImage: cg, ciImage: ci)
            }
        ) else {
            return nil
        }

        return cached.ciImage
    }

    /// Applies a 3-pass separable `vImageBoxConvolve_Planar8` Gaussian approximation directly
    /// on an 8-bit grayscale mask buffer, avoiding per-frame GPU `CIGaussianBlur` execution
    /// and avoiding any `CIContext` GPU→CPU readback.
    private static func boxBlurPlanar8InPlace(
        data: UnsafeMutableRawPointer,
        width: Int,
        height: Int,
        bytesPerRow: Int,
        sigma: CGFloat
    ) {
        guard width > 0, height > 0, bytesPerRow >= width, sigma > 0.1 else { return }
        var kernel = Int((sqrt(4.0 * sigma * sigma + 1.0)).rounded())
        if kernel % 2 == 0 { kernel += 1 }
        kernel = max(3, min(255, kernel))
        let kernelSize = UInt32(kernel)

        let totalBytes = height * bytesPerRow
        var bufA = vImage_Buffer(
            data: data,
            height: vImagePixelCount(height),
            width: vImagePixelCount(width),
            rowBytes: bytesPerRow
        )
        let flags = vImage_Flags(kvImageEdgeExtend)
        let tempSize = vImageBoxConvolve_Planar8(
            &bufA, &bufA, nil, 0, 0, kernelSize, kernelSize, 255,
            flags | vImage_Flags(kvImageGetTempBufferSize)
        )
        let safeTempBytes = tempSize > 0 ? tempSize : 0
        let scratchPtr = UnsafeMutableRawPointer.allocate(byteCount: totalBytes + safeTempBytes, alignment: 16)
        defer { scratchPtr.deallocate() }

        let tempPtr: UnsafeMutableRawPointer? = safeTempBytes > 0 ? scratchPtr.advanced(by: totalBytes) : nil
        var bufB = vImage_Buffer(
            data: scratchPtr,
            height: vImagePixelCount(height),
            width: vImagePixelCount(width),
            rowBytes: bytesPerRow
        )
        // Pass 1: A -> B, Pass 2: B -> A, Pass 3: A -> B, then copy B -> A.
        vImageBoxConvolve_Planar8(&bufA, &bufB, tempPtr, 0, 0, kernelSize, kernelSize, 255, flags)
        vImageBoxConvolve_Planar8(&bufB, &bufA, tempPtr, 0, 0, kernelSize, kernelSize, 255, flags)
        vImageBoxConvolve_Planar8(&bufA, &bufB, tempPtr, 0, 0, kernelSize, kernelSize, 255, flags)
        memcpy(data, scratchPtr, totalBytes)
    }

    // MARK: - Private: Cursor

    /// Where a normalized cursor position lands in the (possibly zoomed & scaled) frame,
    /// and the combined cursor scale relative to source-pixel cursor assets.
    private func placement(of position: CGPoint, zoomTransform: FrameTransform) -> (point: CGPoint, scale: CGFloat) {
        let w = renderSize.width
        let h = renderSize.height
        let focus = zoomTransform == .identity
            ? CGPoint(x: 0.5, y: 0.5)
            : CGPoint(x: zoomTransform.translateX, y: zoomTransform.translateY)
        let s = CGFloat(zoomTransform.scale)
        let x = (position.x * w - focus.x * w) * s + w / 2
        let y = ((1 - position.y) * h - (1 - focus.y) * h) * s + h / 2
        return (CGPoint(x: x, y: y), s * effectiveScale)
    }

    private func applyRipple(_ ripple: CIImage, at position: CGPoint, zoomTransform: FrameTransform, over background: CIImage) -> CIImage {
        let (point, s) = placement(of: position, zoomTransform: zoomTransform)
        let placed = ripple
            .transformed(by: CGAffineTransform(scaleX: s, y: s))
            .transformed(by: CGAffineTransform(translationX: point.x, y: point.y))
        return placed.composited(over: background).cropped(to: background.extent)
    }

    private func applyCursor(
        _ cursor: CIImage,
        hotspot: CGPoint,
        at position: CGPoint,
        zoomTransform: FrameTransform,
        over background: CIImage
    ) -> CIImage {
        let (point, s) = placement(of: position, zoomTransform: zoomTransform)
        let x = point.x
        let y = point.y

        let scaledCursor = cursor.transformed(by: CGAffineTransform(scaleX: s, y: s))
        let hotspotX = scaledCursor.extent.width * hotspot.x
        let hotspotY = scaledCursor.extent.height * hotspot.y
        let placed = scaledCursor.transformed(
            by: CGAffineTransform(translationX: x - hotspotX, y: y - hotspotY)
        )

        return placed.composited(over: background).cropped(to: background.extent)
    }

    // MARK: - Private: Camera

    private func applyCameraOverlay(
        _ camera: CIImage,
        style: CameraOverlayStyle,
        zoomScale: CGFloat,
        over background: CIImage
    ) -> CIImage {
        let source = camera.extent
        guard source.width > 0, source.height > 0, !source.isInfinite else { return background }
        let (rect, cornerRadius) = CameraOverlayLayout.compute(
            canvasSize: outputSize,
            cameraAspect: source.width / source.height,
            style: style,
            zoomScale: zoomScale
        )
        guard rect.width > 0, rect.height > 0 else { return background }

        // Crop around the centre to the overlay's proportions.
        let scale = max(rect.width / source.width, rect.height / source.height)
        let crop = CGSize(width: rect.width / scale, height: rect.height / scale)
        var overlay = camera
            .cropped(to: CGRect(
                x: source.midX - crop.width / 2, y: source.midY - crop.height / 2,
                width: crop.width, height: crop.height
            ))
            .transformed(by: CGAffineTransform(translationX: -source.midX, y: -source.midY))
            .transformed(
                by: CGAffineTransform(scaleX: style.mirrored ? -scale : scale, y: scale),
                highQualityDownsample: true
            )
            .transformed(by: CGAffineTransform(translationX: rect.midX, y: rect.midY))
            .cropped(to: rect)

        let mask: CIImage?
        if cornerRadius > 0 {
            if style.shape == .circle {
                mask = Self.makeCircleMask(rect: rect)
            } else {
                mask = Self.makeRoundedRectMask(rect: rect, radius: cornerRadius)
            }
        } else {
            mask = nil
        }
        if let mask { overlay = overlay.masked(by: mask) }

        var result = background
        if style.shadowEnabled {
            let blur = min(rect.width, rect.height) * 0.06
            var silhouette = CIImage(color: CIColor(red: 0, green: 0, blue: 0, alpha: 0.35)).cropped(to: rect)
            if let mask { silhouette = silhouette.masked(by: mask) }
            let shadow = silhouette
                .applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: blur])
                .transformed(by: CGAffineTransform(translationX: 0, y: -blur * 0.4))
            result = shadow.composited(over: result)
        }
        return overlay
            .composited(over: result)
            .cropped(to: CGRect(origin: .zero, size: outputSize))
    }

    // MARK: - Private: Device Frame + Background

    private func applyDeviceFrameAndBackground(to frame: CIImage) -> CIImage {
        let canvasRect = CGRect(origin: .zero, size: outputSize)

        // 1. Wrap frame in vector device/window chrome when configured.
        var framed: CIImage
        if deviceFrame.kind != .none {
            let scaledCorner = CGFloat(backgroundStyle.clampedCornerRadius(for: croppedSourceRect.size)) * effectiveScale
            framed = DeviceFrameRenderer.shared.composite(
                content: frame,
                style: deviceFrame,
                scale: effectiveScale,
                preferredCornerRadius: scaledCorner
            )
        } else {
            framed = frame
        }

        // 2. Fit framed image into `frameRect.size` (e.g. when aspect ratio constrains size).
        if framed.extent.width > 0, framed.extent.height > 0,
           abs(framed.extent.width - frameRect.width) > 0.5 || abs(framed.extent.height - frameRect.height) > 0.5 {
            let sx = frameRect.width / framed.extent.width
            let sy = frameRect.height / framed.extent.height
            if framed.extent.origin != .zero {
                framed = framed.transformed(
                    by: CGAffineTransform(translationX: -framed.extent.origin.x, y: -framed.extent.origin.y)
                )
            }
            framed = framed.transformed(by: CGAffineTransform(scaleX: sx, y: sy))
        }

        // 3. Apply background canvas or letterbox/pillarbox framing.
        if backgroundStyle.enabled {
            let positioned: CIImage
            if deviceFrame.kind == .none {
                positioned = applyRoundedCorners(to: framed, frameRect: frameRect)
            } else {
                positioned = framed.transformed(
                    by: CGAffineTransform(translationX: frameRect.origin.x, y: frameRect.origin.y)
                )
            }

            if let backdrop = cachedStaticBackdrop {
                return positioned.composited(over: backdrop).cropped(to: canvasRect)
            }

            let canvas = cachedStaticCanvas ?? buildLiquidGlassCanvas(in: canvasRect, sourceFrame: frame)
            let composite: CIImage
            if let shadow = cachedShadow {
                let yOffset = -CGFloat(backgroundStyle.shadowRadius) * effectiveScale * 0.3
                let shiftedShadow = yOffset != 0
                    ? shadow.transformed(by: CGAffineTransform(translationX: 0, y: yOffset))
                    : shadow
                composite = positioned
                    .composited(over: shiftedShadow)
                    .composited(over: canvas)
            } else {
                composite = positioned.composited(over: canvas)
            }
            return composite.cropped(to: canvasRect)
        } else {
            if deviceFrame.kind == .none && aspectRatio.aspectValue == nil && frameRect == canvasRect {
                return framed.cropped(to: canvasRect)
            }
            let positioned = framed.transformed(
                by: CGAffineTransform(translationX: frameRect.origin.x, y: frameRect.origin.y)
            )
            let blackBackdrop = CIImage(color: .black).cropped(to: canvasRect)
            return positioned.composited(over: blackBackdrop).cropped(to: canvasRect)
        }
    }

    /// Applies rounded corners to the frame using the precomputed continuous-corner mask.
    private func applyRoundedCorners(to frame: CIImage, frameRect: CGRect) -> CIImage {
        let positioned = frame.transformed(by: CGAffineTransform(translationX: frameRect.origin.x, y: frameRect.origin.y))
        guard let mask = cachedRoundedRectMask else {
            return positioned
        }

        let transparent = CIImage.empty()
        guard let blendFilter = CIFilter(name: "CIBlendWithMask") else {
            return positioned
        }
        blendFilter.setValue(positioned, forKey: kCIInputImageKey)
        blendFilter.setValue(transparent, forKey: kCIInputBackgroundImageKey)
        blendFilter.setValue(mask, forKey: kCIInputMaskImageKey)
        return blendFilter.outputImage ?? positioned
    }

    // MARK: - Private: Stickers

    private func applyStickerEffects(
        _ effects: [RecordingEffectSegment],
        at time: TimeInterval,
        to image: CIImage
    ) -> CIImage {
        var result = image
        let canvasRect = CGRect(origin: .zero, size: outputSize)

        for effect in effects where effect.contains(time) {
            guard case .sticker(let payload) = effect.payload else { continue }

            let fade = Self.stickerFadeFactor(at: time, in: effect, fadeDuration: payload.fadeDuration)
            let effectiveOpacity = min(max(payload.opacity, 0), 1) * fade
            guard effectiveOpacity > 1e-4 else { continue }

            let targetRect = payload.rect.cgRect(in: outputSize)
            guard targetRect.width > 0, targetRect.height > 0 else { continue }

            guard let stickerCG = Self.loadStickerImage(payload: payload) else { continue }
            var sticker = CIImage(cgImage: stickerCG)
            let srcSize = sticker.extent.size
            guard srcSize.width > 0, srcSize.height > 0 else { continue }

            // Aspect-fit sticker inside targetRect, centered.
            let fitScale = min(targetRect.width / srcSize.width, targetRect.height / srcSize.height)
            let fittedW = srcSize.width * fitScale
            let fittedH = srcSize.height * fitScale
            let drawX = targetRect.origin.x + (targetRect.width - fittedW) / 2.0
            let drawY = targetRect.origin.y + (targetRect.height - fittedH) / 2.0

            sticker = sticker
                .transformed(by: CGAffineTransform(scaleX: fitScale, y: fitScale))
                .transformed(by: CGAffineTransform(translationX: drawX, y: drawY))

            if effectiveOpacity < 0.999,
               let alphaFilter = CIFilter(name: "CIColorMatrix", parameters: [
                   kCIInputImageKey: sticker,
                   "inputAVector": CIVector(x: 0, y: 0, z: 0, w: CGFloat(effectiveOpacity)),
               ]),
               let faded = alphaFilter.outputImage {
                sticker = faded
            }

            result = sticker.composited(over: result).cropped(to: canvasRect)
        }

        return result
    }

    private static func loadStickerImage(payload: StickerEffectPayload) -> CGImage? {
        if let customPath = payload.customImagePath?.trimmingCharacters(in: .whitespacesAndNewlines),
           !customPath.isEmpty {
            let key = "file:\(customPath)"
            return stickerCache.value(
                for: key,
                cost: { BoundedCache<String, CGImage>.imageByteCost($0) }
            ) {
                let url = URL(fileURLWithPath: customPath)
                guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
                return CGImageSourceCreateImageAtIndex(source, 0, nil)
            }
        }

        let identifier = payload.assetIdentifier.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !identifier.isEmpty else { return nil }

        let key = "badge:\(identifier.lowercased())"
        return stickerCache.value(
            for: key,
            cost: { BoundedCache<String, CGImage>.imageByteCost($0) }
        ) {
            Self.renderBuiltInBadge(identifier: identifier)
        }
    }

    private static func renderBuiltInBadge(identifier: String) -> CGImage? {
        let size = 256
        guard let ctx = CGContext(
            data: nil,
            width: size,
            height: size,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: deviceRGBColorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return nil
        }

        let rect = CGRect(x: 0, y: 0, width: CGFloat(size), height: CGFloat(size))
        ctx.clear(rect)
        ctx.setShouldAntialias(true)

        let normalized = identifier.lowercased()
            .replacingOccurrences(of: "badge.", with: "")

        switch normalized {
        case "check", "checkmark", "checkmark.seal.fill", "checkmark.circle.fill":
            let circleRect = rect.insetBy(dx: 16, dy: 16)
            ctx.setFillColor(red: 0.16, green: 0.72, blue: 0.36, alpha: 1.0)
            ctx.fillEllipse(in: circleRect)
            ctx.setStrokeColor(red: 1, green: 1, blue: 1, alpha: 1)
            ctx.setLineWidth(24)
            ctx.setLineCap(.round)
            ctx.setLineJoin(.round)
            ctx.move(to: CGPoint(x: 78, y: 128))
            ctx.addLine(to: CGPoint(x: 112, y: 92))
            ctx.addLine(to: CGPoint(x: 180, y: 166))
            ctx.strokePath()

        case "arrow", "arrow.up.right.circle.fill", "arrow.right.circle.fill":
            let circleRect = rect.insetBy(dx: 16, dy: 16)
            ctx.setFillColor(red: 0.24, green: 0.44, blue: 0.92, alpha: 1.0)
            ctx.fillEllipse(in: circleRect)
            ctx.setStrokeColor(red: 1, green: 1, blue: 1, alpha: 1)
            ctx.setLineWidth(22)
            ctx.setLineCap(.round)
            ctx.setLineJoin(.round)
            ctx.move(to: CGPoint(x: 74, y: 128))
            ctx.addLine(to: CGPoint(x: 176, y: 128))
            ctx.move(to: CGPoint(x: 136, y: 170))
            ctx.addLine(to: CGPoint(x: 178, y: 128))
            ctx.addLine(to: CGPoint(x: 136, y: 86))
            ctx.strokePath()

        case "star", "star.fill":
            let path = CGMutablePath()
            let cx: CGFloat = 128, cy: CGFloat = 128
            let outerR: CGFloat = 108, innerR: CGFloat = 46
            for i in 0..<10 {
                let angle = CGFloat(i) * .pi / 5.0 + .pi / 2.0
                let r = (i % 2 == 0) ? outerR : innerR
                let pt = CGPoint(x: cx + cos(angle) * r, y: cy + sin(angle) * r)
                if i == 0 { path.move(to: pt) } else { path.addLine(to: pt) }
            }
            path.closeSubpath()
            ctx.setFillColor(red: 0.98, green: 0.74, blue: 0.16, alpha: 1.0)
            ctx.addPath(path)
            ctx.fillPath()

        case "sparkle", "sparkles", "flame.fill":
            let path = CGMutablePath()
            let cx: CGFloat = 128, cy: CGFloat = 128
            let outer: CGFloat = 108, inner: CGFloat = 28
            path.move(to: CGPoint(x: cx, y: cy + outer))
            path.addQuadCurve(to: CGPoint(x: cx + outer, y: cy), control: CGPoint(x: cx + inner, y: cy + inner))
            path.addQuadCurve(to: CGPoint(x: cx, y: cy - outer), control: CGPoint(x: cx + inner, y: cy - inner))
            path.addQuadCurve(to: CGPoint(x: cx - outer, y: cy), control: CGPoint(x: cx - inner, y: cy - inner))
            path.addQuadCurve(to: CGPoint(x: cx, y: cy + outer), control: CGPoint(x: cx - inner, y: cy + inner))
            path.closeSubpath()
            ctx.setFillColor(red: 0.99, green: 0.82, blue: 0.25, alpha: 1.0)
            ctx.addPath(path)
            ctx.fillPath()

        case "warning", "exclamationmark.triangle.fill":
            let path = CGMutablePath()
            path.move(to: CGPoint(x: 128, y: 226))
            path.addLine(to: CGPoint(x: 228, y: 42))
            path.addLine(to: CGPoint(x: 28, y: 42))
            path.closeSubpath()
            ctx.setFillColor(red: 0.95, green: 0.62, blue: 0.12, alpha: 1.0)
            ctx.addPath(path)
            ctx.fillPath()
            ctx.setFillColor(red: 0.12, green: 0.10, blue: 0.08, alpha: 1.0)
            ctx.fill(CGRect(x: 118, y: 98, width: 20, height: 74))
            ctx.fillEllipse(in: CGRect(x: 116, y: 62, width: 24, height: 24))

        case "new", "tip":
            let pillRect = CGRect(x: 16, y: 66, width: 224, height: 124)
            let pillPath = continuousRoundedRectPath(rect: pillRect, cornerRadius: 48)
            if normalized == "new" {
                ctx.setFillColor(red: 0.90, green: 0.30, blue: 0.24, alpha: 1.0)
            } else {
                ctx.setFillColor(red: 0.14, green: 0.58, blue: 0.56, alpha: 1.0)
            }
            ctx.addPath(pillPath)
            ctx.fillPath()
            drawBadgeText(normalized.uppercased(), in: ctx, bounds: pillRect, fontSize: 64)

        default:
            let circleRect = rect.insetBy(dx: 16, dy: 16)
            ctx.setFillColor(red: 0.18, green: 0.20, blue: 0.25, alpha: 0.95)
            ctx.fillEllipse(in: circleRect)
            ctx.setStrokeColor(red: 1, green: 1, blue: 1, alpha: 0.25)
            ctx.setLineWidth(8)
            ctx.strokeEllipse(in: circleRect)
            let label = String(
                normalized
                    .replacingOccurrences(of: "number.", with: "")
                    .replacingOccurrences(of: "step.", with: "")
                    .uppercased()
                    .prefix(4)
            )
            drawBadgeText(label, in: ctx, bounds: circleRect, fontSize: label.count <= 2 ? 104 : 56)
        }

        return ctx.makeImage()
    }

    private static func drawBadgeText(_ text: String, in ctx: CGContext, bounds: CGRect, fontSize: CGFloat) {
        let baseFont = CTFontCreateUIFontForLanguage(.system, fontSize, nil)
            ?? CTFontCreateWithName("Helvetica-Bold" as CFString, fontSize, nil)
        let font = CTFontCreateCopyWithSymbolicTraits(baseFont, fontSize, nil, .boldTrait, .boldTrait) ?? baseFont
        let attrs: [NSAttributedString.Key: Any] = [
            NSAttributedString.Key(kCTFontAttributeName as String): font,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(red: 1, green: 1, blue: 1, alpha: 1),
        ]
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: attrs))
        var ascent: CGFloat = 0
        var descent: CGFloat = 0
        var leading: CGFloat = 0
        let width = CGFloat(CTLineGetTypographicBounds(line, &ascent, &descent, &leading))
        ctx.textMatrix = .identity
        ctx.textPosition = CGPoint(
            x: bounds.midX - width / 2.0,
            y: bounds.midY - (ascent - descent) / 2.0
        )
        CTLineDraw(line, ctx)
    }

    // MARK: - Private: Subtitles & HTML Overlays

    private func applySubtitle(
        cue: SubtitleCue,
        style: SubtitleStyle,
        over background: CIImage
    ) -> CIImage {
        guard let subtitleImage = SubtitleRenderer.shared.render(
            cue: cue,
            style: style,
            canvasSize: outputSize,
            scale: effectiveScale
        ) else {
            return background
        }
        let canvasRect = CGRect(origin: .zero, size: outputSize)
        return subtitleImage.composited(over: background).cropped(to: canvasRect)
    }

    private func applyHTMLOverlays(
        _ overlays: [(image: CIImage, rect: NormalizedRect)],
        over background: CIImage
    ) -> CIImage {
        var result = background
        let canvasRect = CGRect(origin: .zero, size: outputSize)

        for overlay in overlays {
            let srcExtent = overlay.image.extent
            guard srcExtent.width > 0, srcExtent.height > 0, !srcExtent.isInfinite else { continue }
            let targetRect = overlay.rect.cgRect(in: outputSize)
            guard targetRect.width > 0, targetRect.height > 0 else { continue }

            var placed = overlay.image
            if srcExtent.origin != .zero {
                placed = placed.transformed(
                    by: CGAffineTransform(translationX: -srcExtent.origin.x, y: -srcExtent.origin.y)
                )
            }
            let sx = targetRect.width / srcExtent.width
            let sy = targetRect.height / srcExtent.height
            if abs(sx - 1.0) > 1e-4 || abs(sy - 1.0) > 1e-4 {
                placed = placed.transformed(by: CGAffineTransform(scaleX: sx, y: sy))
            }
            placed = placed.transformed(
                by: CGAffineTransform(translationX: targetRect.origin.x, y: targetRect.origin.y)
            )
            result = placed.composited(over: result).cropped(to: canvasRect)
        }

        return result
    }

    // MARK: - Private: Rounded Rect Mask & Continuous Path

    /// Creates a white "squircle" (continuous-corner) `CIImage` alpha mask.
    private static func makeRoundedRectMask(rect: CGRect, radius: CGFloat) -> CIImage {
        let w = Int(rect.width.rounded())
        let h = Int(rect.height.rounded())
        guard w > 0, h > 0 else { return CIImage.empty() }

        let key = MaskCacheKey(
            width: w,
            height: h,
            radiusTenths: Int((radius * 10).rounded()),
            isCircle: false
        )
        guard let cached = maskCache.value(
            for: key,
            cost: { BoundedCache<MaskCacheKey, CachedMask>.imageByteCost($0.cgImage) },
            create: {
                guard let ctx = CGContext(
                    data: nil,
                    width: w,
                    height: h,
                    bitsPerComponent: 8,
                    bytesPerRow: 0,
                    space: deviceGrayColorSpace,
                    bitmapInfo: CGImageAlphaInfo.none.rawValue
                ) else { return nil }

                ctx.setFillColor(gray: 1.0, alpha: 1.0)
                let localRect = CGRect(x: 0, y: 0, width: CGFloat(w), height: CGFloat(h))
                let path = Self.continuousRoundedRectPath(rect: localRect, cornerRadius: radius)
                ctx.addPath(path)
                ctx.fillPath()
                guard let cg = ctx.makeImage() else { return nil }
                return CachedMask(cgImage: cg)
            }
        ) else {
            return CIImage.empty()
        }

        return cached.ciImage.transformed(by: CGAffineTransform(translationX: rect.origin.x, y: rect.origin.y))
    }

    /// Creates a cached white elliptical `CIImage` alpha mask for circular camera overlays.
    private static func makeCircleMask(rect: CGRect) -> CIImage {
        let w = Int(rect.width.rounded())
        let h = Int(rect.height.rounded())
        guard w > 0, h > 0 else { return CIImage.empty() }

        let key = MaskCacheKey(width: w, height: h, radiusTenths: 0, isCircle: true)
        guard let cached = maskCache.value(
            for: key,
            cost: { BoundedCache<MaskCacheKey, CachedMask>.imageByteCost($0.cgImage) },
            create: {
                guard let ctx = CGContext(
                    data: nil,
                    width: w,
                    height: h,
                    bitsPerComponent: 8,
                    bytesPerRow: 0,
                    space: deviceGrayColorSpace,
                    bitmapInfo: CGImageAlphaInfo.none.rawValue
                ) else { return nil }

                ctx.setFillColor(gray: 1.0, alpha: 1.0)
                let localRect = CGRect(x: 0, y: 0, width: CGFloat(w), height: CGFloat(h))
                ctx.fillEllipse(in: localRect)
                guard let cg = ctx.makeImage() else { return nil }
                return CachedMask(cgImage: cg)
            }
        ) else {
            return CIImage.empty()
        }

        return cached.ciImage
            .transformed(by: CGAffineTransform(translationX: rect.origin.x, y: rect.origin.y))
    }

    /// Fills `path`, given relative to `rect`'s origin, in white on black.
    private static func makeMask(rect: CGRect, path: CGPath) -> CIImage {
        let w = Int(rect.width.rounded())
        let h = Int(rect.height.rounded())
        guard w > 0, h > 0 else { return CIImage.empty() }

        guard let ctx = CGContext(
            data: nil,
            width: w,
            height: h,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: deviceGrayColorSpace,
            bitmapInfo: CGImageAlphaInfo.none.rawValue
        ) else {
            return CIImage.empty()
        }

        ctx.setFillColor(gray: 1.0, alpha: 1.0)
        ctx.addPath(path)
        ctx.fillPath()
        guard let cgImage = ctx.makeImage() else { return CIImage.empty() }
        return CIImage(cgImage: cgImage)
            .transformed(by: CGAffineTransform(translationX: rect.origin.x, y: rect.origin.y))
    }

    /// Approximates iOS's `.continuous` corner style (a squircle) using cubic Beziers.
    static func continuousRoundedRectPath(rect: CGRect, cornerRadius: CGFloat) -> CGPath {
        let path = CGMutablePath()
        let maxR = min(rect.width, rect.height) / 2.0
        let r = min(max(0, cornerRadius), maxR)

        guard r > 0 else {
            path.addRect(rect)
            return path
        }

        let t = min(r * 1.528, min(rect.width, rect.height) / 2.0)
        let k = r * 0.67

        let minX = rect.minX, maxX = rect.maxX
        let minY = rect.minY, maxY = rect.maxY

        path.move(to: CGPoint(x: minX + t, y: minY))
        path.addLine(to: CGPoint(x: maxX - t, y: minY))
        path.addCurve(
            to: CGPoint(x: maxX, y: minY + t),
            control1: CGPoint(x: maxX - k, y: minY),
            control2: CGPoint(x: maxX, y: minY + k)
        )
        path.addLine(to: CGPoint(x: maxX, y: maxY - t))
        path.addCurve(
            to: CGPoint(x: maxX - t, y: maxY),
            control1: CGPoint(x: maxX, y: maxY - k),
            control2: CGPoint(x: maxX - k, y: maxY)
        )
        path.addLine(to: CGPoint(x: minX + t, y: maxY))
        path.addCurve(
            to: CGPoint(x: minX, y: maxY - t),
            control1: CGPoint(x: minX + k, y: maxY),
            control2: CGPoint(x: minX, y: maxY - k)
        )
        path.addLine(to: CGPoint(x: minX, y: minY + t))
        path.addCurve(
            to: CGPoint(x: minX + t, y: minY),
            control1: CGPoint(x: minX, y: minY + k),
            control2: CGPoint(x: minX + k, y: minY)
        )
        path.closeSubpath()
        return path
    }

    // MARK: - Private: Shadow

    /// Builds a feathered, pre-rasterized drop shadow for `frameRect`.
    static func buildShadow(
        frameRect: CGRect,
        cornerRadius: CGFloat = 0,
        shadowRadius blurRadius: CGFloat,
        shadowOpacity opacity: CGFloat
    ) -> CIImage {
        let clampedOpacity = min(max(opacity, 0), 1)
        let clampedBlur = max(blurRadius, 0)
        let clampedCorner = max(cornerRadius, 0)
        let w = Int(frameRect.width.rounded())
        let h = Int(frameRect.height.rounded())
        guard w > 0, h > 0, clampedOpacity > 0 else { return CIImage.empty() }

        if clampedBlur == 0 && clampedCorner == 0 {
            let shadowColor = CIColor(red: 0, green: 0, blue: 0, alpha: clampedOpacity)
            return CIImage(color: shadowColor).cropped(to: frameRect)
        }

        let key = ShadowCacheKey(
            width: w,
            height: h,
            cornerRadiusTenths: Int((clampedCorner * 10).rounded()),
            blurRadiusTenths: Int((clampedBlur * 10).rounded()),
            opacityThousandths: Int((clampedOpacity * 1000).rounded())
        )

        guard let entry = shadowCache.value(
            for: key,
            cost: { BoundedCache<ShadowCacheKey, CachedShadowEntry>.imageByteCost($0.cgImage) },
            create: {
                Self.rasterizeShadow(
                    size: CGSize(width: CGFloat(w), height: CGFloat(h)),
                    cornerRadius: clampedCorner,
                    blurRadius: clampedBlur,
                    opacity: clampedOpacity
                )
            }
        ) else {
            return CIImage.empty()
        }

        let expansion = entry.expansion
        let targetWidth = frameRect.width + 2 * expansion
        let targetHeight = frameRect.height + 2 * expansion
        let ci = entry.ciImage
        let scaleX = targetWidth / CGFloat(entry.cgImage.width)
        let scaleY = targetHeight / CGFloat(entry.cgImage.height)
        let scaled = (abs(scaleX - 1.0) > 1e-4 || abs(scaleY - 1.0) > 1e-4)
            ? ci.transformed(by: CGAffineTransform(scaleX: scaleX, y: scaleY))
            : ci
        return scaled.transformed(
            by: CGAffineTransform(
                translationX: frameRect.origin.x - expansion,
                y: frameRect.origin.y - expansion
            )
        )
    }

    /// Builds a pure GPU `CIImage` drop shadow graph without synchronous `CIContext.createCGImage`
    /// GPU→CPU readback on `@MainActor`, keeping live preview slider drags stutter-free.
    static func buildGPULiveShadow(
        frameRect: CGRect,
        cornerRadius: CGFloat = 0,
        shadowRadius blurRadius: CGFloat,
        shadowOpacity opacity: CGFloat
    ) -> CIImage {
        let clampedOpacity = min(max(opacity, 0), 1)
        let clampedBlur = max(blurRadius, 0)
        let clampedCorner = max(cornerRadius, 0)
        let w = Int(frameRect.width.rounded())
        let h = Int(frameRect.height.rounded())
        guard w > 0, h > 0, clampedOpacity > 0 else { return CIImage.empty() }

        let shadowColor = CIColor(red: 0, green: 0, blue: 0, alpha: clampedOpacity)
        if clampedBlur == 0 && clampedCorner == 0 {
            return CIImage(color: shadowColor).cropped(to: frameRect)
        }

        let expansion = clampedBlur > 0 ? ceil(clampedBlur * 3.0) : 0
        let fullWidth = frameRect.width + 2 * expansion
        let fullHeight = frameRect.height + 2 * expansion

        let maxDimension = max(fullWidth, fullHeight)
        let downsample: CGFloat = (clampedBlur >= 4 && maxDimension > 512)
            ? min(1.0, max(0.25, 4.0 / clampedBlur))
            : 1.0

        let scaledW = max(1, Int((frameRect.width * downsample).rounded()))
        let scaledH = max(1, Int((frameRect.height * downsample).rounded()))
        let effectiveScale = min(CGFloat(scaledW) / frameRect.width, CGFloat(scaledH) / frameRect.height)
        let scaledExpansion = clampedBlur > 0 ? ceil(expansion * effectiveScale) : 0
        let scaledShapeRect = CGRect(x: 0, y: 0, width: CGFloat(scaledW), height: CGFloat(scaledH))
        let scaledCropRect = CGRect(
            x: -scaledExpansion,
            y: -scaledExpansion,
            width: CGFloat(scaledW) + 2 * scaledExpansion,
            height: CGFloat(scaledH) + 2 * scaledExpansion
        )

        let shapeImage: CIImage
        if clampedCorner > 0,
           let generator = CIFilter(name: "CIRoundedRectangleGenerator", parameters: [
               "inputExtent": CIVector(cgRect: scaledShapeRect),
               "inputRadius": min(clampedCorner * effectiveScale, min(scaledShapeRect.width, scaledShapeRect.height) / 2.0),
               "inputColor": shadowColor,
           ]),
           let generated = generator.outputImage {
            shapeImage = generated.cropped(to: scaledShapeRect)
        } else {
            shapeImage = CIImage(color: shadowColor).cropped(to: scaledShapeRect)
        }

        let blurred: CIImage
        if clampedBlur > 0, let blurFilter = CIFilter(name: "CIGaussianBlur") {
            blurFilter.setValue(shapeImage, forKey: kCIInputImageKey)
            blurFilter.setValue(clampedBlur * effectiveScale, forKey: kCIInputRadiusKey)
            blurred = (blurFilter.outputImage ?? shapeImage).cropped(to: scaledCropRect)
        } else {
            blurred = shapeImage.cropped(to: scaledCropRect)
        }

        let normalized = blurred.transformed(
            by: CGAffineTransform(translationX: -scaledCropRect.origin.x, y: -scaledCropRect.origin.y)
        )
        let scaleX = fullWidth / scaledCropRect.width
        let scaleY = fullHeight / scaledCropRect.height
        let scaled = (abs(scaleX - 1.0) > 1e-4 || abs(scaleY - 1.0) > 1e-4)
            ? normalized.samplingLinear().transformed(by: CGAffineTransform(scaleX: scaleX, y: scaleY))
            : normalized
        let finalRect = frameRect.insetBy(dx: -expansion, dy: -expansion)
        return scaled
            .transformed(
                by: CGAffineTransform(
                    translationX: frameRect.origin.x - expansion,
                    y: frameRect.origin.y - expansion
                )
            )
            .cropped(to: finalRect)
    }

    private static func rasterizeShadow(
        size: CGSize,
        cornerRadius: CGFloat,
        blurRadius: CGFloat,
        opacity: CGFloat
    ) -> CachedShadowEntry? {
        let expansion = blurRadius > 0 ? ceil(blurRadius * 3.0) : 0
        let fullWidth = size.width + 2 * expansion
        let fullHeight = size.height + 2 * expansion

        let maxDimension = max(fullWidth, fullHeight)
        let downsample: CGFloat = (blurRadius >= 4 && maxDimension > 512)
            ? min(1.0, max(0.25, 4.0 / blurRadius))
            : 1.0

        let scaledW = max(1, Int((size.width * downsample).rounded()))
        let scaledH = max(1, Int((size.height * downsample).rounded()))
        let effectiveScale = min(CGFloat(scaledW) / size.width, CGFloat(scaledH) / size.height)
        let scaledExpansion = blurRadius > 0 ? ceil(expansion * effectiveScale) : 0
        let scaledShapeRect = CGRect(x: 0, y: 0, width: CGFloat(scaledW), height: CGFloat(scaledH))
        let scaledCropRect = CGRect(
            x: -scaledExpansion,
            y: -scaledExpansion,
            width: CGFloat(scaledW) + 2 * scaledExpansion,
            height: CGFloat(scaledH) + 2 * scaledExpansion
        )

        let shapeImage: CIImage
        if cornerRadius > 0 {
            guard let ctx = CGContext(
                data: nil,
                width: scaledW,
                height: scaledH,
                bitsPerComponent: 8,
                bytesPerRow: 0,
                space: deviceRGBColorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else { return nil }
            ctx.clear(scaledShapeRect)
            ctx.setFillColor(red: 0, green: 0, blue: 0, alpha: opacity)
            let path = continuousRoundedRectPath(
                rect: scaledShapeRect,
                cornerRadius: cornerRadius * effectiveScale
            )
            ctx.addPath(path)
            ctx.fillPath()
            guard let shapeCG = ctx.makeImage() else { return nil }
            shapeImage = CIImage(cgImage: shapeCG)
        } else {
            let shadowColor = CIColor(red: 0, green: 0, blue: 0, alpha: opacity)
            shapeImage = CIImage(color: shadowColor).cropped(to: scaledShapeRect)
        }

        let outputCI: CIImage
        if blurRadius > 0, let blurFilter = CIFilter(name: "CIGaussianBlur") {
            blurFilter.setValue(shapeImage, forKey: kCIInputImageKey)
            blurFilter.setValue(blurRadius * effectiveScale, forKey: kCIInputRadiusKey)
            outputCI = (blurFilter.outputImage ?? shapeImage).cropped(to: scaledCropRect)
        } else {
            outputCI = shapeImage.cropped(to: scaledCropRect)
        }

        guard let rasterized = shadowRasterContext.createCGImage(
            outputCI,
            from: scaledCropRect,
            format: .RGBA8,
            colorSpace: deviceRGBColorSpace
        ) else {
            return nil
        }

        return CachedShadowEntry(cgImage: rasterized, expansion: expansion)
    }

    // MARK: - Private: Canvas

    private func buildLiquidGlassCanvas(in rect: CGRect, sourceFrame: CIImage) -> CIImage {
        let srcExtent = sourceFrame.extent
        guard srcExtent.width > 0, srcExtent.height > 0 else {
            return CIImage(color: CIColor(red: 0.1, green: 0.1, blue: 0.1)).cropped(to: rect)
        }

        let downsampleFactor: CGFloat = 0.25
        let coverScale = max(rect.width / srcExtent.width, rect.height / srcExtent.height) * 1.15
        let preBlurScale = coverScale * downsampleFactor

        var ci = sourceFrame.transformed(by: CGAffineTransform(scaleX: preBlurScale, y: preBlurScale))

        if let f = CIFilter(name: "CIColorControls", parameters: [
            kCIInputImageKey: ci,
            kCIInputSaturationKey: 1.9,
            kCIInputBrightnessKey: 0.0,
            kCIInputContrastKey: 0.95,
        ]), let out = f.outputImage {
            ci = out
        }

        let smallExtent = ci.extent
        let clamped = ci.clampedToExtent()
        if let f = CIFilter(name: "CIGaussianBlur", parameters: [
            kCIInputImageKey: clamped,
            kCIInputRadiusKey: 120.0 * effectiveScale * downsampleFactor,
        ]), let out = f.outputImage {
            ci = out.cropped(to: smallExtent)
        }

        let upscale = 1.0 / downsampleFactor
        ci = ci.transformed(by: CGAffineTransform(scaleX: upscale, y: upscale))
        let tx = rect.midX - ci.extent.midX
        let ty = rect.midY - ci.extent.midY
        ci = ci.transformed(by: CGAffineTransform(translationX: tx, y: ty))

        return ci.cropped(to: rect)
    }

    private static func buildGradientCanvas(in rect: CGRect, backgroundStyle: BackgroundStyle) -> CIImage {
        let (start, end) = backgroundStyle.gradientUnitPoints
        let point0 = CIVector(x: rect.minX + start.x * rect.width, y: rect.maxY - start.y * rect.height)
        let point1 = CIVector(x: rect.minX + end.x * rect.width, y: rect.maxY - end.y * rect.height)

        let from = backgroundStyle.gradientFrom
        let to = backgroundStyle.gradientTo
        let color0 = CIColor(red: from.red, green: from.green, blue: from.blue, alpha: from.alpha)
        let color1 = CIColor(red: to.red, green: to.green, blue: to.blue, alpha: to.alpha)

        guard let gradFilter = CIFilter(name: "CILinearGradient") else {
            return CIImage(color: color0).cropped(to: rect)
        }
        gradFilter.setValue(point0, forKey: "inputPoint0")
        gradFilter.setValue(point1, forKey: "inputPoint1")
        gradFilter.setValue(color0, forKey: "inputColor0")
        gradFilter.setValue(color1, forKey: "inputColor1")

        let gradient = gradFilter.outputImage ?? CIImage(color: color0)
        return gradient.cropped(to: rect)
    }

    // MARK: - Canvas Layout & Output Size Computation

    /// The canvas size and where the video frame sits on it, with a bottom-left origin.
    ///
    /// An enabled background adds `padding` on every side, then extends the shorter
    /// axis to reach `aspectRatio`, so the frame is never cropped. Canvas dimensions
    /// are even, as video encoders require.
    public static func canvasLayout(
        sourceSize: CGSize,
        backgroundStyle: BackgroundStyle,
        outputScale: CGFloat
    ) -> (canvasSize: CGSize, frameRect: CGRect) {
        guard backgroundStyle.enabled else { return (sourceSize, CGRect(origin: .zero, size: sourceSize)) }

        let padding = CGFloat(backgroundStyle.padding) * outputScale
        var canvas = CGSize(
            width: roundUpToEven(sourceSize.width + 2 * padding),
            height: roundUpToEven(sourceSize.height + 2 * padding)
        )
        if let ratio = backgroundStyle.aspectRatio.ratio, canvas.height > 0 {
            if canvas.width / canvas.height < ratio {
                canvas.width = roundUpToEven(canvas.height * ratio)
            } else {
                canvas.height = roundUpToEven(canvas.width / ratio)
            }
        }
        let origin = CGPoint(
            x: ((canvas.width - sourceSize.width) / 2).rounded(),
            y: ((canvas.height - sourceSize.height) / 2).rounded()
        )
        return (canvas, CGRect(origin: origin, size: sourceSize))
    }

    private static func computeOutputSize(
        framedSize: CGSize,
        backgroundStyle: BackgroundStyle,
        outputScale: CGFloat,
        roundPadding: Bool,
        aspectRatio: CanvasAspectRatio,
        forceEven: Bool
    ) -> CGSize {
        let rawPadding = backgroundStyle.enabled ? CGFloat(backgroundStyle.padding) * outputScale : 0
        let padding = (backgroundStyle.enabled && roundPadding) ? rawPadding.rounded() : rawPadding
        let minCanvasW = framedSize.width + 2 * padding
        let minCanvasH = framedSize.height + 2 * padding

        if let targetRatio = aspectRatio.aspectValue {
            let longEdge = max(minCanvasW, minCanvasH)
            let rawW = targetRatio >= 1.0 ? longEdge : longEdge * CGFloat(targetRatio)
            let rawH = targetRatio >= 1.0 ? longEdge / CGFloat(targetRatio) : longEdge
            let w = CGFloat(max(2, roundToNearestEven(rawW)))
            let h = CGFloat(max(2, roundToNearestEven(rawH)))
            return CGSize(width: w, height: h)
        }

        if backgroundStyle.enabled, let bgRatio = backgroundStyle.aspectRatio.ratio {
            var canvas = CGSize(
                width: max(2, roundUpToEven(minCanvasW)),
                height: max(2, roundUpToEven(minCanvasH))
            )
            if canvas.height > 0 {
                if canvas.width / canvas.height < bgRatio {
                    canvas.width = roundUpToEven(canvas.height * bgRatio)
                } else {
                    canvas.height = roundUpToEven(canvas.width / bgRatio)
                }
            }
            return canvas
        }

        guard backgroundStyle.enabled || forceEven else {
            return framedSize
        }

        let w = CGFloat(max(2, roundUpToEven(minCanvasW)))
        let h = CGFloat(max(2, roundUpToEven(minCanvasH)))
        return CGSize(width: w, height: h)
    }

    private static func roundUpToEven(_ value: CGFloat) -> CGFloat {
        ceilIgnoringRoundoff(value / 2) * 2
    }

    /// Rounds a floating-point value to the nearest even integer.
    private static func roundToNearestEven(_ value: CGFloat) -> Int {
        let even = Int((value / 2.0).rounded()) * 2
        return max(2, even)
    }

    /// Keeps e.g. 1600.0000000000002 from becoming 1601.
    private static func ceilIgnoringRoundoff(_ value: CGFloat) -> CGFloat {
        ceil(value - 1e-6)
    }
}

private extension CIImage {
    /// Keeps the image where `mask` is white and makes it transparent elsewhere.
    func masked(by mask: CIImage) -> CIImage {
        applyingFilter("CIBlendWithMask", parameters: [
            kCIInputBackgroundImageKey: CIImage.empty(),
            kCIInputMaskImageKey: mask,
        ])
    }
}
