// Packages/EditorKit/Sources/EditorKit/FrameCompositor.swift

import CoreImage
import CoreGraphics
import Foundation

/// Composites a single video frame with optional zoom transform, cursor overlay,
/// and decorative background canvas.
///
/// `FrameCompositor` is a pure value-oriented pipeline — it holds no mutable state
/// and can safely be called from any actor or thread (hence `Sendable`).
public final class FrameCompositor: Sendable {

    // MARK: - Stored Properties

    private static let cursorHotspotXRatio: CGFloat = 0.12
    private static let cursorHotspotYRatio: CGFloat = 0.88

    private let sourceSize: CGSize
    private let renderSize: CGSize
    private let frameScaleX: CGFloat
    private let frameScaleY: CGFloat
    private let effectiveScale: CGFloat
    private let needsDownscale: Bool
    private let backgroundStyle: BackgroundStyle
    private let scale: CGFloat
    private let frameRect: CGRect
    private let cachedRoundedRectMask: CIImage?
    private let cachedShadow: CIImage?
    private let cachedStaticCanvas: CIImage?

    /// Exposes the pre-rasterized shadow image for unit tests.
    var debugCachedShadow: CIImage? { cachedShadow }
    /// Exposes the scaled video frame rect inside `outputSize` for unit tests.
    var debugFrameRect: CGRect { frameRect }

    // MARK: - Static Raster Caches

    private struct MaskCacheKey: Hashable, Sendable {
        let width: Int
        let height: Int
        let radiusTenths: Int
    }

    private struct ShadowCacheKey: Hashable, Sendable {
        let width: Int
        let height: Int
        let cornerRadiusTenths: Int
        let blurRadiusTenths: Int
        let opacityThousandths: Int
    }

    private struct CachedShadowEntry: Sendable {
        let cgImage: CGImage
        let expansion: CGFloat
    }

    private final class RasterCache<Key: Hashable & Sendable, Value: Sendable>: @unchecked Sendable {
        private let lock = NSLock()
        private let maxEntries: Int
        private var entries: [Key: Value] = [:]
        private var insertionOrder: [Key] = []
        private var hits = 0
        private var misses = 0

        init(maxEntries: Int) {
            self.maxEntries = maxEntries
        }

        func value(for key: Key, create: () -> Value?) -> Value? {
            lock.lock()
            if let existing = entries[key] {
                hits += 1
                lock.unlock()
                return existing
            }
            lock.unlock()

            guard let created = create() else { return nil }

            lock.lock()
            if let existing = entries[key] {
                hits += 1
                lock.unlock()
                return existing
            }
            misses += 1
            entries[key] = created
            insertionOrder.append(key)
            if insertionOrder.count > maxEntries {
                let evicted = insertionOrder.removeFirst()
                entries.removeValue(forKey: evicted)
            }
            lock.unlock()
            return created
        }

        func stats() -> (hits: Int, misses: Int, count: Int) {
            lock.lock()
            defer { lock.unlock() }
            return (hits, misses, entries.count)
        }

        func clear() {
            lock.lock()
            entries.removeAll()
            insertionOrder.removeAll()
            hits = 0
            misses = 0
            lock.unlock()
        }
    }

    private static let maskCache = RasterCache<MaskCacheKey, CGImage>(maxEntries: 8)
    private static let shadowCache = RasterCache<ShadowCacheKey, CachedShadowEntry>(maxEntries: 16)
    private static let shadowRasterContext = CIContext(
        options: [.cacheIntermediates: false]
    )
    private static let deviceRGBColorSpace = CGColorSpaceCreateDeviceRGB()

    static func shadowCacheStats() -> (hits: Int, misses: Int, count: Int) {
        shadowCache.stats()
    }

    static func clearShadowCache() {
        shadowCache.clear()
    }

    // MARK: - Computed Properties

    /// The pixel dimensions of the composited output image.
    ///
    /// When `backgroundStyle.enabled` is `true` the canvas adds `2 × padding` to
    /// both axes (scaled by `outputScale`).  Dimensions are always rounded up to the
    /// nearest even integer so the result can be fed directly into a video encoder.
    public let outputSize: CGSize

    // MARK: - Init

    /// - Parameters:
    ///   - sourceSize: The pixel dimensions of the raw video frames.
    ///   - backgroundStyle: Background canvas configuration.
    ///   - outputScale: Output scale factor (`<= 1.0` downscales both the video frame
    ///     and all effects/decorations for lower-resolution preview compositing; `1.0`
    ///     preserves full source resolution for export).
    public init(sourceSize: CGSize, backgroundStyle: BackgroundStyle, outputScale: CGFloat) {
        let sanitizedScale: CGFloat = (outputScale.isFinite && outputScale > 0) ? outputScale : 1.0
        let renderScale = min(sanitizedScale, 1.0)
        let resolvedRenderSize: CGSize
        if renderScale < 1.0, sourceSize.width > 0, sourceSize.height > 0 {
            resolvedRenderSize = CGSize(
                width: max(1, (sourceSize.width * renderScale).rounded()),
                height: max(1, (sourceSize.height * renderScale).rounded())
            )
        } else {
            resolvedRenderSize = sourceSize
        }

        let scaleX = sourceSize.width > 0 ? resolvedRenderSize.width / sourceSize.width : renderScale
        let scaleY = sourceSize.height > 0 ? resolvedRenderSize.height / sourceSize.height : renderScale
        let resolvedEffectiveScale = renderScale < 1.0 ? min(scaleX, scaleY) : sanitizedScale

        self.sourceSize = sourceSize
        self.renderSize = resolvedRenderSize
        self.frameScaleX = scaleX
        self.frameScaleY = scaleY
        self.effectiveScale = resolvedEffectiveScale
        self.needsDownscale = resolvedRenderSize != sourceSize
        self.backgroundStyle = backgroundStyle
        self.scale = sanitizedScale

        let computedOutputSize = Self.computeOutputSize(
            renderSize: resolvedRenderSize,
            backgroundStyle: backgroundStyle,
            outputScale: sanitizedScale,
            roundPadding: renderScale < 1.0
        )
        self.outputSize = computedOutputSize

        if backgroundStyle.enabled {
            let rawPadding = CGFloat(backgroundStyle.padding) * sanitizedScale
            let padding = renderScale < 1.0 ? rawPadding.rounded() : rawPadding
            let frameRect = CGRect(origin: CGPoint(x: padding, y: padding), size: resolvedRenderSize)
            let canvasRect = CGRect(origin: .zero, size: computedOutputSize)
            self.frameRect = frameRect

            let clampedRadius = backgroundStyle.clampedCornerRadius(for: sourceSize)
            let radius = CGFloat(clampedRadius) * resolvedEffectiveScale
            self.cachedRoundedRectMask = radius > 0
                ? Self.makeRoundedRectMask(rect: frameRect, radius: radius)
                : nil

            if backgroundStyle.shadowEnabled && backgroundStyle.shadowOpacity > 0 {
                self.cachedShadow = Self.buildShadow(
                    frameRect: frameRect,
                    cornerRadius: radius,
                    shadowRadius: CGFloat(backgroundStyle.shadowRadius) * resolvedEffectiveScale,
                    shadowOpacity: CGFloat(backgroundStyle.shadowOpacity)
                )
            } else {
                self.cachedShadow = nil
            }

            switch backgroundStyle.colorType {
            case .solid:
                let c = backgroundStyle.solidColor
                let color = CIColor(red: c.red, green: c.green, blue: c.blue, alpha: c.alpha)
                self.cachedStaticCanvas = CIImage(color: color).cropped(to: canvasRect)
            case .gradient:
                self.cachedStaticCanvas = Self.buildGradientCanvas(in: canvasRect, backgroundStyle: backgroundStyle)
            case .liquidGlass:
                self.cachedStaticCanvas = nil
            }
        } else {
            self.frameRect = CGRect(origin: .zero, size: resolvedRenderSize)
            self.cachedRoundedRectMask = nil
            self.cachedShadow = nil
            self.cachedStaticCanvas = nil
        }
    }

    // MARK: - Public API

    /// Composites one video frame and returns the resulting `CIImage`.
    ///
    /// The pipeline is:
    /// 1. Apply zoom transform (scale + translate) and crop back to source viewport.
    /// 2. Composite the cursor image at the given normalized position (if provided).
    /// 3. Optionally apply rounded corners.
    /// 4. Optionally add a drop shadow.
    /// 5. Composite the frame onto the background canvas.
    ///
    /// - Parameters:
    ///   - frame: Raw video frame.  Its `extent` should match `sourceSize`.
    ///   - zoomTransform: Scale + translation to apply before compositing.
    ///   - cursorPosition: Normalized (0–1, 0–1) position of the cursor in the source
    ///     frame.  Y=0 is the *top* of the frame (screen coordinate space); the
    ///     compositor flips to Core Image's bottom-left origin internally.
    ///   - cursorImage: The cursor image to overlay.  Its origin is placed at the
    ///     converted position.  Pass `nil` to skip cursor compositing.
    /// - Returns: The fully composited `CIImage` with extent starting at `(0, 0)` and
    ///   having dimensions equal to `outputSize`.
    public func compose(
        frame: CIImage,
        zoomTransform: FrameTransform,
        cursorPosition: CGPoint?,
        cursorImage: CIImage?,
        clickRipple: CIImage? = nil,
        blurEffects: [RecordingEffectSegment] = [],
        time: TimeInterval = 0
    ) -> CIImage {
        // 1. Zoom
        var result = applyZoom(to: frame, transform: zoomTransform)

        // 2. Blur effects
        result = applyBlurEffects(blurEffects, at: time, to: result)

        // 3. Cursor overlay — also passed the zoom transform so the cursor
        // lands on the zoomed content, not the original unzoomed position.
        if let position = cursorPosition, let ripple = clickRipple {
            result = applyRipple(ripple, at: position, zoomTransform: zoomTransform, over: result)
        }
        if let position = cursorPosition, let cursor = cursorImage {
            result = applyCursor(cursor, at: position, zoomTransform: zoomTransform, over: result)
        }

        // 4. Background
        if backgroundStyle.enabled {
            result = applyBackground(to: result)
        }

        return result
    }

    // MARK: - Private: Zoom

    private func applyZoom(to image: CIImage, transform: FrameTransform) -> CIImage {
        if transform == .identity {
            guard needsDownscale else { return image }
            let viewport = CGRect(origin: .zero, size: renderSize)
            return image
                .transformed(by: CGAffineTransform(scaleX: frameScaleX, y: frameScaleY))
                .cropped(to: viewport)
        }

        let w = sourceSize.width
        let h = sourceSize.height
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
        let affine = CGAffineTransform.identity
            .translatedBy(x: centerX, y: centerY)
            .scaledBy(x: s * frameScaleX, y: s * frameScaleY)
            .translatedBy(x: -focusX, y: -focusY)

        let zoomed = image.transformed(by: affine)

        // Crop back to the render viewport so the output size stays fixed.
        let viewport = CGRect(origin: .zero, size: renderSize)
        return zoomed.cropped(to: viewport)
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
        var result = image

        for effect in effects where effect.contains(time) {
            guard case .blur(let payload) = effect.payload else { continue }
            let rawRect = payload.rect.cgRect(in: renderSize)
            let blurRect = rawRect.intersection(image.extent)
            guard blurRect.width > 0, blurRect.height > 0 else { continue }

            let radius = max(0, payload.radius * Double(effectiveScale))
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
                .cropped(to: image.extent)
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

        // Snap the expanded ROI outward to exact multiples of `step` so the
        // downsampled grid has exact integer origin and dimensions (zero sub-pixel drift).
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

        // Clamp the source frame BEFORE cropping to the expanded ROI so blur rects
        // touching the frame boundary extend edge pixels rather than sampling black/alpha.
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

        // Multi-tap Lanczos downsampling preserves thin high-frequency details (such as
        // 1px text/borders) inside the ROI before Gaussian convolution.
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

        // Linear upscaling on a strictly low-pass Gaussian-blurred signal avoids Lanczos
        // ringing while clamping protects the outer ROI border from transparent bleed.
        return blurredSmall
            .clampedToExtent()
            .samplingLinear()
            .transformed(by: CGAffineTransform(scaleX: step, y: step))
            .transformed(by: CGAffineTransform(translationX: snappedROI.minX, y: snappedROI.minY))
            .cropped(to: blurRect)
    }

    // MARK: - Private: Cursor

    /// Where a normalized cursor position lands in the (possibly zoomed & scaled) frame,
    /// and the combined cursor scale relative to source-pixel cursor assets.
    private func placement(of position: CGPoint, zoomTransform: FrameTransform) -> (point: CGPoint, scale: CGFloat) {
        let w = renderSize.width
        let h = renderSize.height
        // `.identity` (no zoom) carries a (0, 0) focus; without zoom the view is centred.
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
        at position: CGPoint,
        zoomTransform: FrameTransform,
        over background: CIImage
    ) -> CIImage {
        // Zoom transforms the scene with: p_out = (p_in - focus) * s + center.
        // The cursor follows the same transform so it stays on the content it
        // points at, and is scaled by `s` to match the zoomed scene.
        let (point, s) = placement(of: position, zoomTransform: zoomTransform)
        let x = point.x
        let y = point.y

        // Align the cursor hotspot (tip), not the image centre, to the tracked
        // position — hotspot offsets scale along with the image.
        let scaledCursor = cursor.transformed(by: CGAffineTransform(scaleX: s, y: s))
        let hotspotX = scaledCursor.extent.width * Self.cursorHotspotXRatio
        let hotspotY = scaledCursor.extent.height * Self.cursorHotspotYRatio
        let placed = scaledCursor.transformed(
            by: CGAffineTransform(translationX: x - hotspotX, y: y - hotspotY)
        )

        // Composite cursor over frame, clamped to source bounds.
        return placed.composited(over: background).cropped(to: background.extent)
    }

    // MARK: - Private: Background

    private func applyBackground(to frame: CIImage) -> CIImage {
        let canvasRect = CGRect(origin: .zero, size: outputSize)

        // 1. Optionally apply rounded corners to the frame image using cached mask.
        let roundedFrame = applyRoundedCorners(to: frame, frameRect: frameRect)

        // 2. Reuse cached static canvas (.solid/.gradient) or render dynamic .liquidGlass.
        let canvas = cachedStaticCanvas ?? buildLiquidGlassCanvas(in: canvasRect, sourceFrame: frame)

        // 3. Composite frame (+ optional cached drop shadow) onto canvas.
        let composite: CIImage
        if let shadow = cachedShadow {
            composite = roundedFrame
                .composited(over: shadow)
                .composited(over: canvas)
        } else {
            composite = roundedFrame.composited(over: canvas)
        }

        return composite.cropped(to: canvasRect)
    }

    /// Applies rounded corners to the frame using the precomputed continuous-corner mask.
    private func applyRoundedCorners(to frame: CIImage, frameRect: CGRect) -> CIImage {
        let positioned = frame.transformed(by: CGAffineTransform(translationX: frameRect.origin.x, y: frameRect.origin.y))
        guard let mask = cachedRoundedRectMask else {
            return positioned
        }

        // CIBlendWithMask: composites `inputImage` over `inputBackgroundImage` using `inputMaskImage`.
        // We want: `positioned` where mask is white, transparent elsewhere.
        let transparent = CIImage.empty()
        guard let blendFilter = CIFilter(name: "CIBlendWithMask") else {
            return positioned
        }
        blendFilter.setValue(positioned, forKey: kCIInputImageKey)
        blendFilter.setValue(transparent, forKey: kCIInputBackgroundImageKey)
        blendFilter.setValue(mask, forKey: kCIInputMaskImageKey)
        return blendFilter.outputImage ?? positioned
    }

    /// Creates a white "squircle" (continuous-corner) `CIImage` alpha mask.
    ///
    /// The editor preview uses SwiftUI's `RoundedRectangle(style: .continuous)`
    /// which renders iOS-style squircle corners. `CIRoundedRectangleGenerator`
    /// and the stock `CGPath(roundedRect:cornerWidth:cornerHeight:)` path both
    /// produce classic 90° circular arcs, so preview and export used to
    /// disagree at the same radius value. Draw the mask with a custom
    /// Bezier path instead so both paths converge.
    private static func makeRoundedRectMask(rect: CGRect, radius: CGFloat) -> CIImage {
        let w = Int(rect.width.rounded())
        let h = Int(rect.height.rounded())
        guard w > 0, h > 0 else { return CIImage.empty() }

        let key = MaskCacheKey(
            width: w,
            height: h,
            radiusTenths: Int((radius * 10).rounded())
        )
        guard let cgImage = maskCache.value(for: key, create: {
            let colorSpace = CGColorSpaceCreateDeviceGray()
            guard let ctx = CGContext(
                data: nil,
                width: w,
                height: h,
                bitsPerComponent: 8,
                bytesPerRow: 0,
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.none.rawValue
            ) else { return nil }

            ctx.setFillColor(gray: 1.0, alpha: 1.0)
            let localRect = CGRect(x: 0, y: 0, width: CGFloat(w), height: CGFloat(h))
            let path = Self.continuousRoundedRectPath(rect: localRect, cornerRadius: radius)
            ctx.addPath(path)
            ctx.fillPath()
            return ctx.makeImage()
        }) else {
            return CIImage.empty()
        }

        let ci = CIImage(cgImage: cgImage)
        return ci.transformed(by: CGAffineTransform(translationX: rect.origin.x, y: rect.origin.y))
    }

    /// Approximates iOS's `.continuous` corner style (a squircle) using
    /// cubic Beziers. Each corner eases out ~1.528r before the vertex and
    /// eases back in ~1.528r after — a widely-cited reconstruction of
    /// Apple's continuous-corner curve. Falls back to a classic rounded
    /// rect when the radius is zero or the rect is too small to hold the
    /// full transition.
    static func continuousRoundedRectPath(rect: CGRect, cornerRadius: CGFloat) -> CGPath {
        let path = CGMutablePath()
        let maxR = min(rect.width, rect.height) / 2.0
        let r = min(max(0, cornerRadius), maxR)

        guard r > 0 else {
            path.addRect(rect)
            return path
        }

        // Transition length along each edge. Clamped so corners from two
        // adjacent edges can't overlap on very small rects.
        let t = min(r * 1.528, min(rect.width, rect.height) / 2.0)
        // Bezier handle length — places control points near the vertex so
        // the curve tucks in more tightly than a quarter-circle would.
        let k = r * 0.67

        let minX = rect.minX, maxX = rect.maxX
        let minY = rect.minY, maxY = rect.maxY

        // Top edge, moving right. Start after the top-left transition.
        path.move(to: CGPoint(x: minX + t, y: minY))
        path.addLine(to: CGPoint(x: maxX - t, y: minY))
        // Top-right corner.
        path.addCurve(
            to: CGPoint(x: maxX, y: minY + t),
            control1: CGPoint(x: maxX - k, y: minY),
            control2: CGPoint(x: maxX, y: minY + k)
        )
        // Right edge.
        path.addLine(to: CGPoint(x: maxX, y: maxY - t))
        // Bottom-right corner.
        path.addCurve(
            to: CGPoint(x: maxX - t, y: maxY),
            control1: CGPoint(x: maxX, y: maxY - k),
            control2: CGPoint(x: maxX - k, y: maxY)
        )
        // Bottom edge.
        path.addLine(to: CGPoint(x: minX + t, y: maxY))
        // Bottom-left corner.
        path.addCurve(
            to: CGPoint(x: minX, y: maxY - t),
            control1: CGPoint(x: minX + k, y: maxY),
            control2: CGPoint(x: minX, y: maxY - k)
        )
        // Left edge.
        path.addLine(to: CGPoint(x: minX, y: minY + t))
        // Top-left corner.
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
    ///
    /// Blurs a finite black shape surrounded by transparent pixels (never
    /// `.clampedToExtent()`, which turns a solid rectangle into an infinite
    /// constant field with zero feathering) and rasterizes the result into a
    /// cached `CGImage` so compositing frames does not re-run `CIGaussianBlur`.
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

        guard let entry = shadowCache.value(for: key, create: {
            Self.rasterizeShadow(
                size: CGSize(width: CGFloat(w), height: CGFloat(h)),
                cornerRadius: clampedCorner,
                blurRadius: clampedBlur,
                opacity: clampedOpacity
            )
        }) else {
            return CIImage.empty()
        }

        let expansion = entry.expansion
        let targetWidth = frameRect.width + 2 * expansion
        let targetHeight = frameRect.height + 2 * expansion
        let ci = CIImage(cgImage: entry.cgImage)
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

    private static func rasterizeShadow(
        size: CGSize,
        cornerRadius: CGFloat,
        blurRadius: CGFloat,
        opacity: CGFloat
    ) -> CachedShadowEntry? {
        let expansion = blurRadius > 0 ? ceil(blurRadius * 3.0) : 0
        let fullWidth = size.width + 2 * expansion
        let fullHeight = size.height + 2 * expansion

        // Large Gaussian blurs are strictly low-frequency; rasterizing on a
        // reduced grid (down to 0.25x) preserves smooth feathering while cutting
        // blur time and memory up to 16x.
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
            // Do NOT call clampedToExtent(): pixels outside `shapeImage.extent`
            // are transparent, which produces a true feathered drop shadow.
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

    /// Blurred, saturation-boosted copy of the source frame scaled to fill the canvas.
    /// Downsamples 4x before the radius-120 Gaussian blur (radius / 4 = 30) and scales
    /// back up — visually identical to full-res blur at ~16x lower GPU cost.
    private func buildLiquidGlassCanvas(in rect: CGRect, sourceFrame: CIImage) -> CIImage {
        let srcExtent = sourceFrame.extent
        guard srcExtent.width > 0, srcExtent.height > 0 else {
            return CIImage(color: CIColor(red: 0.1, green: 0.1, blue: 0.1)).cropped(to: rect)
        }

        let downsampleFactor: CGFloat = 0.25
        let coverScale = max(rect.width / srcExtent.width, rect.height / srcExtent.height) * 1.15
        let preBlurScale = coverScale * downsampleFactor

        var ci = sourceFrame.transformed(by: CGAffineTransform(scaleX: preBlurScale, y: preBlurScale))

        // Boost saturation for richer glass-like colour bloom
        if let f = CIFilter(name: "CIColorControls", parameters: [
            kCIInputImageKey: ci,
            kCIInputSaturationKey: 1.9,
            kCIInputBrightnessKey: 0.0,
            kCIInputContrastKey: 0.95,
        ]), let out = f.outputImage {
            ci = out
        }

        // Clamp before blur to prevent edge fade; radius scales with effective output scale & downsample factor.
        let smallExtent = ci.extent
        let clamped = ci.clampedToExtent()
        if let f = CIFilter(name: "CIGaussianBlur", parameters: [
            kCIInputImageKey: clamped,
            kCIInputRadiusKey: 120.0 * effectiveScale * downsampleFactor,
        ]), let out = f.outputImage {
            ci = out.cropped(to: smallExtent)
        }

        // Upscale back to cover size and centre on canvas
        let upscale = 1.0 / downsampleFactor
        ci = ci.transformed(by: CGAffineTransform(scaleX: upscale, y: upscale))
        let tx = rect.midX - ci.extent.midX
        let ty = rect.midY - ci.extent.midY
        ci = ci.transformed(by: CGAffineTransform(translationX: tx, y: ty))

        return ci.cropped(to: rect)
    }

    private static func buildGradientCanvas(in rect: CGRect, backgroundStyle: BackgroundStyle) -> CIImage {
        // Unit points are y-down like the SwiftUI preview; Core Image is y-up.
        let (start, end) = backgroundStyle.gradientUnitPoints
        let point0 = CIVector(x: rect.minX + start.x * rect.width, y: rect.maxY - start.y * rect.height)
        let point1 = CIVector(x: rect.minX + end.x * rect.width, y: rect.maxY - end.y * rect.height)

        let from = backgroundStyle.gradientFrom
        let to   = backgroundStyle.gradientTo
        let color0 = CIColor(red: from.red, green: from.green, blue: from.blue, alpha: from.alpha)
        let color1 = CIColor(red: to.red,   green: to.green,   blue: to.blue,   alpha: to.alpha)

        guard let gradFilter = CIFilter(name: "CILinearGradient") else {
            // Fallback: solid color using gradientFrom.
            return CIImage(color: color0).cropped(to: rect)
        }
        gradFilter.setValue(point0, forKey: "inputPoint0")
        gradFilter.setValue(point1, forKey: "inputPoint1")
        gradFilter.setValue(color0, forKey: "inputColor0")
        gradFilter.setValue(color1, forKey: "inputColor1")

        let gradient = gradFilter.outputImage ?? CIImage(color: color0)
        return gradient.cropped(to: rect)
    }

    // MARK: - Private: Output size computation

    private static func computeOutputSize(
        renderSize: CGSize,
        backgroundStyle: BackgroundStyle,
        outputScale: CGFloat,
        roundPadding: Bool
    ) -> CGSize {
        guard backgroundStyle.enabled else { return renderSize }

        let rawPadding = CGFloat(backgroundStyle.padding) * outputScale
        let padding = roundPadding ? rawPadding.rounded() : rawPadding
        let rawWidth  = renderSize.width  + 2 * padding
        let rawHeight = renderSize.height + 2 * padding

        // Round up to even numbers (required by most video codecs).
        let w = CGFloat(Self.roundUpToEven(rawWidth))
        let h = CGFloat(Self.roundUpToEven(rawHeight))
        return CGSize(width: w, height: h)
    }

    /// Rounds a floating-point value up to the nearest even integer.
    private static func roundUpToEven(_ value: CGFloat) -> Int {
        let i = Int(ceil(value))
        return i % 2 == 0 ? i : i + 1
    }
}
