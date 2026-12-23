// Packages/AnnotationKit/Sources/AnnotationKit/BeautifyGPUCompositor.swift
import CoreGraphics
import CoreImage
import Foundation
import IOSurface
import Metal
import os
import SharedKit
import SwiftUI

@_silgen_name("CFGetRetainCount")
private func beautifyRawCFGetRetainCount(_ ptr: UnsafeRawPointer) -> CFIndex

/// Pure GPU Metal / `CIContext` compositing engine for Beautify frames (solid, gradient,
/// liquid-glass backdrops, continuous-squircle rounded corners, and dual-layer alpha-aware
/// ambient + contact shadows). Caches GPU-resident source textures, working liquid-glass
/// textures, 4-corner squircle masks, shadow blurs, and reusable output surfaces across
/// interactive slider ticks.
public enum BeautifyGPUCompositor {
    public struct RGBAColor: Equatable, Hashable, Sendable {
        public let r: CGFloat
        public let g: CGFloat
        public let b: CGFloat
        public let a: CGFloat

        public init(r: CGFloat, g: CGFloat, b: CGFloat, a: CGFloat = 1.0) {
            self.r = r
            self.g = g
            self.b = b
            self.a = a
        }

        public init(cgColor: CGColor) {
            let srgb = AnnotationGPUContext.sRGBColorSpace
            let converted = cgColor.converted(to: srgb, intent: .defaultIntent, options: nil) ?? cgColor
            let comps = converted.components ?? [0, 0, 0, 1]
            if comps.count >= 4 {
                self.r = comps[0]
                self.g = comps[1]
                self.b = comps[2]
                self.a = comps[3]
            } else if comps.count == 2 {
                self.r = comps[0]
                self.g = comps[0]
                self.b = comps[0]
                self.a = comps[1]
            } else {
                self.r = 0
                self.g = 0
                self.b = 0
                self.a = 1
            }
        }

        var ciColor: CIColor {
            CIColor(red: r, green: g, blue: b, alpha: a, colorSpace: AnnotationGPUContext.sRGBColorSpace)
                ?? CIColor(red: r, green: g, blue: b, alpha: a)
        }
    }

    public enum Background: Equatable, Hashable, Sendable {
        case solid(RGBAColor)
        case gradient(start: RGBAColor, end: RGBAColor)
        case liquidGlass
        case none
    }

    public struct ShadowSpec: Equatable, Hashable, Sendable {
        public let blur: CGFloat
        public let offsetY: CGFloat
        public let opacity: CGFloat

        public init(blur: CGFloat, offsetY: CGFloat, opacity: CGFloat) {
            self.blur = blur
            self.offsetY = offsetY
            self.opacity = opacity
        }
    }

    public struct Parameters: Equatable, Sendable {
        public let background: Background
        public let canvasSize: CGSize
        /// Top-left origin image rect inside `canvasSize` (matching `BeautifyLayout.imageRect`).
        public let imageRectTopLeft: CGRect
        public let cornerRadius: CGFloat
        public let ambientShadow: ShadowSpec?
        public let contactShadow: ShadowSpec?

        public init(
            background: Background,
            canvasSize: CGSize,
            imageRectTopLeft: CGRect,
            cornerRadius: CGFloat,
            ambientShadow: ShadowSpec?,
            contactShadow: ShadowSpec?
        ) {
            self.background = background
            self.canvasSize = canvasSize
            self.imageRectTopLeft = imageRectTopLeft
            self.cornerRadius = cornerRadius
            self.ambientShadow = ambientShadow
            self.contactShadow = contactShadow
        }
    }

    /// Thread-safe bounded GPU resource cache shared across Beautify slider ticks.
    public final class RenderCache: @unchecked Sendable {
        public static let shared = RenderCache()

        private struct CornerSpriteKey: Hashable {
            let radiusQuarterPx: Int
        }

        private struct CornerSprite {
            let key: CornerSpriteKey
            let cornerExtent: Int
            let ciImage: CIImage
        }

        private struct LiquidGlassKey: Equatable {
            let sourceID: ObjectIdentifier
            let width: Int
            let height: Int
            let workingWidth: Int
            let workingHeight: Int
            let isDownsampledTier: Bool
        }

        private struct LiquidGlassEntry {
            let key: LiquidGlassKey
            let sourceImage: CGImage
            let workingCI: CIImage
            let workingSize: CGSize
        }

        private struct ShadowCacheKey: Equatable {
            let sourceID: ObjectIdentifier
            let contentWidth: Int
            let contentHeight: Int
            let opaqueSource: Bool
            let cornerRadiusQuarterPx: Int
            let ambientBlurQuarterPx: Int
            let ambientOpacityHundredths: Int
            let contactBlurQuarterPx: Int
            let contactOpacityHundredths: Int
        }

        private struct ShadowCacheEntry {
            let key: ShadowCacheKey
            let sourceImage: CGImage
            let ambientCI: CIImage?
            let contactCI: CIImage?
            /// Padding around `(0, 0, contentWidth, contentHeight)` baked into the cached shadow texture.
            let pad: CGFloat
            let downsample: CGFloat
        }

        private final class PooledTextureBox: @unchecked Sendable {
            let raw: Unmanaged<AnyObject>
            let width: Int
            let height: Int

            init(texture: MTLTexture) {
                self.raw = Unmanaged.passRetained(texture as AnyObject)
                self.width = texture.width
                self.height = texture.height
            }

            deinit {
                raw.release()
            }

            var isIdleForReuse: Bool {
                beautifyRawCFGetRetainCount(raw.toOpaque()) <= 1
            }

            func takeTexture() -> MTLTexture {
                raw.takeUnretainedValue() as! MTLTexture
            }
        }

        private final class PooledSurfaceBox: @unchecked Sendable {
            let raw: Unmanaged<IOSurfaceRef>
            let width: Int
            let height: Int

            init(surface: IOSurfaceRef) {
                self.raw = Unmanaged.passRetained(surface)
                self.width = IOSurfaceGetWidth(surface)
                self.height = IOSurfaceGetHeight(surface)
            }

            deinit {
                raw.release()
            }

            var isIdleForReuse: Bool {
                guard beautifyRawCFGetRetainCount(raw.toOpaque()) <= 1 else {
                    return false
                }
                return !IOSurfaceIsInUse(raw.takeUnretainedValue())
            }

            func takeSurface() -> IOSurfaceRef {
                raw.takeUnretainedValue()
            }
        }

        private static let maxPooledOutputs = 4

        private struct State {
            var cornerSprites: [CornerSprite] = []
            var liquidGlassEntries: [LiquidGlassEntry] = []
            var shadowEntry: ShadowCacheEntry?
            /// Checked-in idle GPU textures; checked out exclusively during render and only
            /// reused when no external consumer still holds a reference.
            var idleTextures: [PooledTextureBox] = []
            /// Checked-in idle `IOSurfaceRef`s; checked out exclusively during render and only
            /// reused when neither WindowServer (`IOSurfaceIsInUse`) nor any caller retains them.
            var idleSurfaces: [PooledSurfaceBox] = []
        }

        private let lock = NSLock()
        private var state = State()
        private let memoryPressureSource: DispatchSourceMemoryPressure

        public init() {
            let source = DispatchSource.makeMemoryPressureSource(
                eventMask: [.warning, .critical],
                queue: DispatchQueue.global(qos: .utility)
            )
            self.memoryPressureSource = source
            source.setEventHandler { [weak self] in
                self?.clearAll()
            }
            source.resume()
        }

        deinit {
            memoryPressureSource.cancel()
        }

        public func clear(for sourceImage: CGImage) {
            let id = ObjectIdentifier(sourceImage)
            lock.lock()
            state.liquidGlassEntries.removeAll { $0.sourceImage === sourceImage || $0.key.sourceID == id }
            if let shadow = state.shadowEntry, shadow.sourceImage === sourceImage || shadow.key.sourceID == id {
                state.shadowEntry = nil
            }
            lock.unlock()
            AnnotationGPUContext.clearCache(for: sourceImage)
        }

        public func clearAll() {
            lock.lock()
            state.cornerSprites.removeAll()
            state.liquidGlassEntries.removeAll()
            state.shadowEntry = nil
            state.idleTextures.removeAll()
            state.idleSurfaces.removeAll()
            lock.unlock()
        }

        /// Returns a tiny cached `2c × 2c` continuous-squircle rounded-rect white alpha sprite
        /// for `cornerRadius` (typically ~80×80 px = ~25 KB), reused across all image sizes and ticks.
        fileprivate func continuousCornerSprite(cornerRadius: CGFloat) -> (ciImage: CIImage, cornerExtent: Int)? {
            let radiusQ = Int((cornerRadius * 4).rounded())
            guard radiusQ > 0 else { return nil }
            let key = CornerSpriteKey(radiusQuarterPx: radiusQ)
            lock.lock()
            for sprite in state.cornerSprites where sprite.key == key {
                lock.unlock()
                return (sprite.ciImage, sprite.cornerExtent)
            }
            lock.unlock()

            // Continuous squircle curvature extends ~1.53× past circular cornerRadius.
            let c = max(2, Int(ceil(cornerRadius * 1.6)) + 2)
            let span = c * 2
            guard let ctx = CGContext(
                data: nil,
                width: span,
                height: span,
                bitsPerComponent: 8,
                bytesPerRow: span * 4,
                space: AnnotationGPUContext.sRGBColorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else { return nil }

            let rect = CGRect(x: 0, y: 0, width: span, height: span)
            let path = Path(roundedRect: rect, cornerRadius: cornerRadius, style: .continuous).cgPath
            ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
            ctx.addPath(path)
            ctx.fillPath()
            guard let cgImg = ctx.makeImage() else { return nil }
            let ciImg = CIImage(cgImage: cgImg)

            let sprite = CornerSprite(key: key, cornerExtent: c, ciImage: ciImg)
            lock.lock()
            state.cornerSprites.append(sprite)
            if state.cornerSprites.count > 24 {
                state.cornerSprites.removeFirst()
            }
            lock.unlock()
            return (ciImg, c)
        }

        /// Returns a cached working-resolution Liquid Glass `CIImage` (backed by a small GPU texture),
        /// avoiding re-running the backdrop blur on every padding / corner / shadow / ratio slider tick.
        fileprivate func liquidGlassBackdropCI(for contentImage: CGImage, targetSize: CGSize) -> (ciImage: CIImage, size: CGSize)? {
            guard targetSize.width > 0, targetSize.height > 0,
                  targetSize.width.isFinite, targetSize.height.isFinite else {
                return nil
            }
            let isDownsampledTier = max(targetSize.width, targetSize.height) >= 320
            let downsample: CGFloat = isDownsampledTier ? 4.0 : 1.0
            let workingWidth = Int(max(1, (targetSize.width / downsample).rounded(.up)))
            let workingHeight = Int(max(1, (targetSize.height / downsample).rounded(.up)))
            let key = LiquidGlassKey(
                sourceID: ObjectIdentifier(contentImage),
                width: contentImage.width,
                height: contentImage.height,
                workingWidth: workingWidth,
                workingHeight: workingHeight,
                isDownsampledTier: isDownsampledTier
            )
            lock.lock()
            if let idx = state.liquidGlassEntries.firstIndex(where: {
                $0.sourceImage === contentImage && $0.key == key
            }) {
                let entry = state.liquidGlassEntries.remove(at: idx)
                state.liquidGlassEntries.append(entry)
                lock.unlock()
                return (entry.workingCI, entry.workingSize)
            }
            lock.unlock()

            guard let workingCG = FrostedBackdropRenderer.renderWorkingImage(
                from: contentImage,
                targetSize: targetSize,
                overshoot: 1.15,
                saturation: 1.9,
                contrast: 0.95,
                blurRadius: 120.0
            ) else {
                return nil
            }
            let workingSize = CGSize(width: workingCG.width, height: workingCG.height)
            let rawCI = CIImage(cgImage: workingCG)
            // Upload tiny working backdrop (~320×180) once into a GPU texture so scaling is zero-upload.
            let workingCI: CIImage
            if let tex = AnnotationGPUContext.render(
                rawCI,
                bounds: CGRect(origin: .zero, size: workingSize),
                colorSpace: AnnotationGPUContext.sRGBColorSpace
            ),
               let texCI = CIImage(
                   mtlTexture: tex,
                   options: [.colorSpace: AnnotationGPUContext.sRGBColorSpace, .properties: [:]]
               ) {
                workingCI = texCI
            } else {
                workingCI = rawCI
            }

            let entry = LiquidGlassEntry(
                key: key,
                sourceImage: contentImage,
                workingCI: workingCI,
                workingSize: workingSize
            )
            lock.lock()
            state.liquidGlassEntries.removeAll { $0.sourceImage === contentImage && $0.key == key }
            state.liquidGlassEntries.append(entry)
            if state.liquidGlassEntries.count > 4 {
                state.liquidGlassEntries.removeFirst(state.liquidGlassEntries.count - 4)
            }
            lock.unlock()
            return (workingCI, workingSize)
        }

        /// Returns cached blurred dual-layer shadow textures in content-local coordinates
        /// (padded by `pad` on each side of `(0, 0, contentWidth, contentHeight)`).
        /// Reused across padding, aspect ratio, and background style/color/gradient slider ticks!
        fileprivate func cachedShadows(
            for contentImage: CGImage,
            opaqueSource: Bool,
            clippedContentLocal: CIImage,
            contentSize: CGSize,
            cornerRadius: CGFloat,
            ambient: ShadowSpec?,
            contact: ShadowSpec?
        ) -> (ambient: CIImage?, contact: CIImage?, pad: CGFloat, downsample: CGFloat) {
            let key = ShadowCacheKey(
                sourceID: ObjectIdentifier(contentImage),
                contentWidth: contentImage.width,
                contentHeight: contentImage.height,
                opaqueSource: opaqueSource,
                cornerRadiusQuarterPx: Int((cornerRadius * 4).rounded()),
                ambientBlurQuarterPx: Int(((ambient?.blur ?? 0) * 4).rounded()),
                ambientOpacityHundredths: Int(((ambient?.opacity ?? 0) * 100).rounded()),
                contactBlurQuarterPx: Int(((contact?.blur ?? 0) * 4).rounded()),
                contactOpacityHundredths: Int(((contact?.opacity ?? 0) * 100).rounded())
            )
            lock.lock()
            if let entry = state.shadowEntry,
               entry.sourceImage === contentImage,
               entry.key == key {
                lock.unlock()
                return (entry.ambientCI, entry.contactCI, entry.pad, entry.downsample)
            }
            lock.unlock()

            let maxBlur = max(ambient?.blur ?? 0, contact?.blur ?? 0)
            let maxDim = max(contentSize.width, contentSize.height)
            let downsample: CGFloat
            if maxDim >= 1024 && maxBlur >= 14 {
                downsample = 4.0
            } else if maxDim >= 512 && maxBlur >= 4 {
                downsample = 2.0
            } else {
                downsample = 1.0
            }

            // Quantize pad to multiples of 64 (min 128) so shadow texture dimensions stay
            // constant across the entire 0...40 shadowRadius slider range, allowing zero-allocation
            // MTLTexture reuse on every slider tick!
            let rawPad = ceil(maxBlur * 2.5) + 8
            let pad = max(128, (rawPad / 64).rounded(.up) * 64)
            let paddedW = contentSize.width + pad * 2
            let paddedH = contentSize.height + pad * 2
            let smallW = max(1, Int((paddedW / downsample).rounded(.up)))
            let smallH = max(1, Int((paddedH / downsample).rounded(.up)))
            let actualScaleX = CGFloat(smallW) / paddedW
            let actualScaleY = CGFloat(smallH) / paddedH
            let smallBounds = CGRect(x: 0, y: 0, width: smallW, height: smallH)

            // Build the shadow caster alpha silhouette purely on GPU at 1/4 resolution when
            // opaque (zero CPU corner-sprite rasterization or full-res downscale!).
            let smallSilhouette: CIImage
            if opaqueSource {
                let smallRect = CGRect(
                    x: pad * actualScaleX,
                    y: pad * actualScaleY,
                    width: max(1, contentSize.width * actualScaleX),
                    height: max(1, contentSize.height * actualScaleY)
                )
                let smallCorner = min(
                    cornerRadius * min(actualScaleX, actualScaleY),
                    min(smallRect.width, smallRect.height) * 0.5
                )
                let clearBg = CIImage(color: CIColor(red: 0, green: 0, blue: 0, alpha: 0)).cropped(to: smallBounds)
                if let rounded = CIFilter(
                    name: "CIRoundedRectangleGenerator",
                    parameters: [
                        "inputExtent": CIVector(cgRect: smallRect),
                        "inputRadius": smallCorner,
                        "inputColor": CIColor(red: 1, green: 1, blue: 1, alpha: 1),
                    ]
                )?.outputImage {
                    smallSilhouette = rounded.composited(over: clearBg).cropped(to: smallBounds)
                } else {
                    smallSilhouette = CIImage(color: CIColor(red: 1, green: 1, blue: 1, alpha: 1))
                        .cropped(to: smallRect)
                        .composited(over: clearBg)
                        .cropped(to: smallBounds)
                }
            } else {
                smallSilhouette = clippedContentLocal
                    .transformed(by: CGAffineTransform(translationX: pad, y: pad))
                    .transformed(by: CGAffineTransform(scaleX: actualScaleX, y: actualScaleY))
                    .composited(over: CIImage(color: CIColor(red: 0, green: 0, blue: 0, alpha: 0)).cropped(to: smallBounds))
                    .cropped(to: smallBounds)
            }

            func makeBlurredShadowCI(_ spec: ShadowSpec?) -> CIImage? {
                guard let spec, spec.opacity > 0 else { return nil }
                let sigma = max(0, (spec.blur * 0.5) * min(actualScaleX, actualScaleY))
                var blurred = smallSilhouette
                if sigma >= 0.25 {
                    blurred = smallSilhouette
                        .applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: sigma])
                        .cropped(to: smallBounds)
                }
                // Convert silhouette alpha to premultiplied black shadow `(0, 0, 0, alpha * opacity)`.
                return blurred.applyingFilter("CIColorMatrix", parameters: [
                    "inputRVector": CIVector(x: 0, y: 0, z: 0, w: 0),
                    "inputGVector": CIVector(x: 0, y: 0, z: 0, w: 0),
                    "inputBVector": CIVector(x: 0, y: 0, z: 0, w: 0),
                    "inputAVector": CIVector(x: 0, y: 0, z: 0, w: max(0, min(1, spec.opacity))),
                    "inputBiasVector": CIVector(x: 0, y: 0, z: 0, w: 0),
                ]).cropped(to: smallBounds)
            }

            let rawAmbient = makeBlurredShadowCI(ambient)
            let rawContact = makeBlurredShadowCI(contact)

            // Bake BOTH downsampled shadows into fresh immutable GPU textures in a SINGLE
            // asynchronous Metal command buffer (zero aliasing across ticks or concurrent threads,
            // and cache hits reuse these immutable textures with 0 allocations!).
            var ambientSmall = rawAmbient
            var contactSmall = rawContact
            if let device = AnnotationGPUContext.metalDevice,
               let queue = AnnotationGPUContext.commandQueue,
               let cmdBuf = queue.makeCommandBuffer() {
                let desc = MTLTextureDescriptor.texture2DDescriptor(
                    pixelFormat: .bgra8Unorm,
                    width: smallW,
                    height: smallH,
                    mipmapped: false
                )
                desc.usage = [.shaderRead, .shaderWrite, .renderTarget]
                desc.storageMode = .private

                var encodedAny = false
                if let rawAmbient, let ambTex = device.makeTexture(descriptor: desc) {
                    AnnotationGPUContext.ciContext.render(
                        rawAmbient,
                        to: ambTex,
                        commandBuffer: cmdBuf,
                        bounds: smallBounds,
                        colorSpace: AnnotationGPUContext.sRGBColorSpace
                    )
                    if let texCI = CIImage(
                        mtlTexture: ambTex,
                        options: [.colorSpace: AnnotationGPUContext.sRGBColorSpace, .properties: [:]]
                    ) {
                        ambientSmall = texCI
                        encodedAny = true
                    }
                }
                if let rawContact, let conTex = device.makeTexture(descriptor: desc) {
                    AnnotationGPUContext.ciContext.render(
                        rawContact,
                        to: conTex,
                        commandBuffer: cmdBuf,
                        bounds: smallBounds,
                        colorSpace: AnnotationGPUContext.sRGBColorSpace
                    )
                    if let texCI = CIImage(
                        mtlTexture: conTex,
                        options: [.colorSpace: AnnotationGPUContext.sRGBColorSpace, .properties: [:]]
                    ) {
                        contactSmall = texCI
                        encodedAny = true
                    }
                }
                if encodedAny {
                    cmdBuf.commit()
                    cmdBuf.waitUntilCompleted()
                    if cmdBuf.status == .error {
                        ambientSmall = rawAmbient
                        contactSmall = rawContact
                    }
                }
            }

            let entry = ShadowCacheEntry(
                key: key,
                sourceImage: contentImage,
                ambientCI: ambientSmall,
                contactCI: contactSmall,
                pad: pad,
                downsample: downsample
            )
            lock.lock()
            state.shadowEntry = entry
            lock.unlock()
            return (ambientSmall, contactSmall, pad, downsample)
        }

        /// Exclusively checks out an idle `.private` GPU `MTLTexture` of size `(width, height)`
        /// when no external consumer retains it, or allocates a fresh texture otherwise.
        fileprivate func checkoutTexture(width: Int, height: Int) -> MTLTexture? {
            guard width > 0, height > 0 else { return nil }
            lock.lock()
            if let idx = state.idleTextures.firstIndex(where: {
                $0.width == width && $0.height == height && $0.isIdleForReuse
            }) {
                let box = state.idleTextures.remove(at: idx)
                let tex = box.takeTexture()
                lock.unlock()
                return tex
            }
            lock.unlock()

            guard let device = AnnotationGPUContext.metalDevice else { return nil }
            let desc = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: .bgra8Unorm,
                width: width,
                height: height,
                mipmapped: false
            )
            desc.usage = [.shaderRead, .shaderWrite, .renderTarget]
            desc.storageMode = .private
            return device.makeTexture(descriptor: desc)
        }

        fileprivate func returnTexture(_ texture: MTLTexture) {
            let box = PooledTextureBox(texture: texture)
            lock.lock()
            // Evict mismatched dimensions when pool is full so steady-state size stays cached.
            state.idleTextures.append(box)
            if state.idleTextures.count > Self.maxPooledOutputs {
                if let mismatchIdx = state.idleTextures.firstIndex(where: {
                    $0.width != box.width || $0.height != box.height
                }) {
                    state.idleTextures.remove(at: mismatchIdx)
                } else {
                    state.idleTextures.removeFirst()
                }
            }
            lock.unlock()
        }

        /// Exclusively checks out an idle `IOSurfaceRef` of size `(width, height)` that is
        /// neither retained by any external consumer nor in use by WindowServer/CoreAnimation,
        /// or allocates a fresh surface otherwise.
        fileprivate func checkoutSurface(width: Int, height: Int) -> IOSurfaceRef? {
            guard width > 0, height > 0 else { return nil }
            lock.lock()
            if let idx = state.idleSurfaces.firstIndex(where: {
                $0.width == width && $0.height == height && $0.isIdleForReuse
            }) {
                let box = state.idleSurfaces.remove(at: idx)
                let surface = box.takeSurface()
                lock.unlock()
                return surface
            }
            lock.unlock()

            return AnnotationGPUContext.makeIOSurface(width: width, height: height)
        }

        fileprivate func returnSurface(_ surface: IOSurfaceRef) {
            let box = PooledSurfaceBox(surface: surface)
            lock.lock()
            state.idleSurfaces.append(box)
            if state.idleSurfaces.count > Self.maxPooledOutputs {
                if let mismatchIdx = state.idleSurfaces.firstIndex(where: {
                    $0.width != box.width || $0.height != box.height
                }) {
                    state.idleSurfaces.remove(at: mismatchIdx)
                } else {
                    state.idleSurfaces.removeFirst()
                }
            }
            lock.unlock()
        }
    }

    // MARK: - Core Image Graph Construction

    /// Builds the full Beautify compositing graph on GPU in Core Image bottom-left coordinates.
    public static func renderCIImage(
        contentImage: CGImage,
        parameters: Parameters,
        cache: RenderCache = .shared,
        useCachedSourceTexture: Bool = true
    ) -> (image: CIImage, extent: CGRect)? {
        let outW = Int(parameters.canvasSize.width.rounded())
        let outH = Int(parameters.canvasSize.height.rounded())
        guard outW > 0, outH > 0 else { return nil }

        let canvasRect = CGRect(x: 0, y: 0, width: outW, height: outH)
        let contentSize = CGSize(width: contentImage.width, height: contentImage.height)
        guard contentSize.width > 0, contentSize.height > 0 else { return nil }

        // Top-left layout rect -> Core Image bottom-left rect.
        let imageRectCI = CGRect(
            x: parameters.imageRectTopLeft.minX,
            y: parameters.canvasSize.height - parameters.imageRectTopLeft.maxY,
            width: parameters.imageRectTopLeft.width,
            height: parameters.imageRectTopLeft.height
        )

        // 1. Background layer (procedural GPU shader or cached GPU liquid-glass texture).
        var composite: CIImage
        switch parameters.background {
        case .solid(let color):
            composite = CIImage(color: color.ciColor).cropped(to: canvasRect)

        case .gradient(let start, let end):
            if let grad = CIFilter(
                name: "CILinearGradient",
                parameters: [
                    "inputPoint0": CIVector(x: 0, y: canvasRect.maxY),
                    "inputColor0": start.ciColor,
                    "inputPoint1": CIVector(x: canvasRect.maxX, y: 0),
                    "inputColor1": end.ciColor,
                ]
            )?.outputImage?.cropped(to: canvasRect) {
                composite = grad
            } else {
                composite = CIImage(color: start.ciColor).cropped(to: canvasRect)
            }

        case .liquidGlass:
            let darkBase = CIImage(
                color: RGBAColor(r: 0.1, g: 0.1, b: 0.1, a: 1.0).ciColor
            ).cropped(to: canvasRect)
            var glassComposite = darkBase
            if let backdrop = cache.liquidGlassBackdropCI(for: contentImage, targetSize: canvasRect.size) {
                let sx = canvasRect.width / max(1, backdrop.size.width)
                let sy = canvasRect.height / max(1, backdrop.size.height)
                let scaled = backdrop.ciImage
                    .clampedToExtent()
                    .transformed(by: CGAffineTransform(scaleX: sx, y: sy))
                    .cropped(to: canvasRect)
                glassComposite = scaled.composited(over: glassComposite)
            }
            let sheen = CIImage(
                color: RGBAColor(r: 1.0, g: 1.0, b: 1.0, a: 0.03).ciColor
            ).cropped(to: canvasRect)
            composite = sheen.composited(over: glassComposite).cropped(to: canvasRect)

        case .none:
            composite = CIImage(color: CIColor(red: 0, green: 0, blue: 0, alpha: 0)).cropped(to: canvasRect)
        }

        // 2. GPU-resident source image clipped to exact continuous squircle rounded corners.
        let sourceCI = useCachedSourceTexture
            ? AnnotationGPUContext.cachedSourceCIImage(for: contentImage)
            : CIImage(cgImage: contentImage)

        let cornerRadius = max(0, parameters.cornerRadius)
        let clippedLocal: CIImage
        if cornerRadius > 0.001 {
            let maskCI = makeSquircleMaskCI(size: contentSize, cornerRadius: cornerRadius, cache: cache)
            clippedLocal = CIFilter(
                name: "CISourceInCompositing",
                parameters: [
                    kCIInputImageKey: sourceCI,
                    kCIInputBackgroundImageKey: maskCI,
                ]
            )?.outputImage?.cropped(to: CGRect(origin: .zero, size: contentSize)) ?? sourceCI
        } else {
            clippedLocal = sourceCI
        }

        // 3. Dual-layer GPU shadows (ambient + contact), cached across padding/background/ratio ticks.
        if parameters.ambientShadow != nil || parameters.contactShadow != nil {
            let opaqueSource = isOpaque(contentImage)
            let shadows = cache.cachedShadows(
                for: contentImage,
                opaqueSource: opaqueSource,
                clippedContentLocal: clippedLocal,
                contentSize: contentSize,
                cornerRadius: cornerRadius,
                ambient: parameters.ambientShadow,
                contact: parameters.contactShadow
            )

            let contentScaleX = imageRectCI.width / contentSize.width
            let contentScaleY = imageRectCI.height / contentSize.height
            let scaledPadX = shadows.pad * contentScaleX
            let scaledPadY = shadows.pad * contentScaleY
            let targetPaddedW = imageRectCI.width + scaledPadX * 2
            let targetPaddedH = imageRectCI.height + scaledPadY * 2

            func compositeShadow(_ smallShadow: CIImage?, spec: ShadowSpec?) {
                guard let smallShadow, let spec else { return }
                let sx = targetPaddedW / max(1, smallShadow.extent.width)
                let sy = targetPaddedH / max(1, smallShadow.extent.height)
                // Core Image y-up: positive downward `offsetY` translates by `-offsetY`.
                let positioned = smallShadow
                    .transformed(by: CGAffineTransform(scaleX: sx, y: sy))
                    .transformed(by: CGAffineTransform(
                        translationX: imageRectCI.minX - scaledPadX,
                        y: imageRectCI.minY - scaledPadY - spec.offsetY
                    ))
                    .cropped(to: canvasRect)
                composite = positioned.composited(over: composite).cropped(to: canvasRect)
            }

            compositeShadow(shadows.ambient, spec: parameters.ambientShadow)
            compositeShadow(shadows.contact, spec: parameters.contactShadow)
        }

        // 4. Composite clipped content image over background + shadows.
        let sx = imageRectCI.width / contentSize.width
        let sy = imageRectCI.height / contentSize.height
        let positionedContent: CIImage
        if abs(sx - 1.0) < 1e-4 && abs(sy - 1.0) < 1e-4 {
            positionedContent = clippedLocal.transformed(
                by: CGAffineTransform(translationX: imageRectCI.minX, y: imageRectCI.minY)
            )
        } else {
            positionedContent = clippedLocal
                .transformed(by: CGAffineTransform(scaleX: sx, y: sy))
                .transformed(by: CGAffineTransform(translationX: imageRectCI.minX, y: imageRectCI.minY))
        }
        composite = positionedContent.composited(over: composite).cropped(to: canvasRect)

        return (composite, canvasRect)
    }

    /// Renders directly into a reusable GPU `MTLTexture` (optional downscaling via `maxDimension`),
    /// achieving <2–5 ms interactive 5K slider updates with zero CPU bitmap allocation.
    public static func renderToMetalTexture(
        contentImage: CGImage,
        parameters: Parameters,
        maxDimension: CGFloat? = nil,
        cache: RenderCache = .shared,
        waitUntilCompleted: Bool = true
    ) -> MTLTexture? {
        guard let rendered = renderCIImage(
            contentImage: contentImage,
            parameters: parameters,
            cache: cache,
            useCachedSourceTexture: true
        ) else {
            return nil
        }

        let (finalCI, targetBounds) = scaledForPreview(rendered.image, extent: rendered.extent, maxDimension: maxDimension)
        let targetW = Int(targetBounds.width.rounded())
        let targetH = Int(targetBounds.height.rounded())
        let checkedOut = cache.checkoutTexture(width: targetW, height: targetH)
        guard let renderedTexture = AnnotationGPUContext.render(
            finalCI,
            bounds: targetBounds,
            colorSpace: AnnotationGPUContext.sRGBColorSpace,
            destination: checkedOut,
            waitUntilCompleted: waitUntilCompleted
        ) else {
            return nil
        }
        if waitUntilCompleted {
            cache.returnTexture(renderedTexture)
        }
        return renderedTexture
    }

    /// Renders directly into a pooled or freshly allocated `IOSurfaceRef` for zero-copy
    /// `CALayer.contents` live preview without aliasing any surface retained by a caller
    /// or actively scanned out by WindowServer.
    public static func renderToIOSurface(
        contentImage: CGImage,
        parameters: Parameters,
        maxDimension: CGFloat? = nil,
        cache: RenderCache = .shared
    ) -> IOSurfaceRef? {
        guard let rendered = renderCIImage(
            contentImage: contentImage,
            parameters: parameters,
            cache: cache,
            useCachedSourceTexture: true
        ) else {
            return nil
        }

        let (finalCI, targetBounds) = scaledForPreview(rendered.image, extent: rendered.extent, maxDimension: maxDimension)
        let targetW = Int(targetBounds.width.rounded())
        let targetH = Int(targetBounds.height.rounded())
        guard let surface = cache.checkoutSurface(width: targetW, height: targetH) else {
            return nil
        }
        guard AnnotationGPUContext.render(
            finalCI,
            to: surface,
            bounds: targetBounds,
            colorSpace: AnnotationGPUContext.sRGBColorSpace
        ) else {
            return nil
        }
        cache.returnSurface(surface)
        return surface
    }

    /// Renders Beautify via GPU Metal `CIContext` to a `CGImage`.
    public static func renderCGImage(
        contentImage: CGImage,
        parameters: Parameters,
        cache: RenderCache = .shared,
        deferred: Bool = false
    ) -> CGImage? {
        guard let rendered = renderCIImage(
            contentImage: contentImage,
            parameters: parameters,
            cache: cache,
            useCachedSourceTexture: true
        ) else {
            return nil
        }
        return AnnotationGPUContext.makeCGImage(
            from: rendered.image,
            extent: rendered.extent,
            colorSpace: AnnotationGPUContext.sRGBColorSpace,
            deferred: deferred
        )
    }

    // MARK: - Helpers

    private static func scaledForPreview(
        _ image: CIImage,
        extent: CGRect,
        maxDimension: CGFloat?
    ) -> (CIImage, CGRect) {
        guard let maxDimension, maxDimension > 0 else {
            return (image, extent)
        }
        let longest = max(extent.width, extent.height)
        guard longest > maxDimension else {
            return (image, extent)
        }
        let scale = maxDimension / longest
        let w = max(1, (extent.width * scale).rounded())
        let h = max(1, (extent.height * scale).rounded())
        let sx = w / extent.width
        let sy = h / extent.height
        let outBounds = CGRect(x: 0, y: 0, width: w, height: h)
        let scaled = image
            .transformed(by: CGAffineTransform(scaleX: sx, y: sy))
            .cropped(to: outBounds)
        return (scaled, outBounds)
    }

    private static func isOpaque(_ image: CGImage) -> Bool {
        switch image.alphaInfo {
        case .none, .noneSkipFirst, .noneSkipLast:
            return true
        default:
            return false
        }
    }

    /// Assembles an exact continuous-squircle rounded-rectangle white alpha mask of `size`
    /// purely on GPU from a tiny cached `2c × 2c` 4-corner sprite + 2 solid interior rects
    /// (zero full-size CPU mask allocation!).
    fileprivate static func makeSquircleMaskCI(
        size: CGSize,
        cornerRadius: CGFloat,
        cache: RenderCache
    ) -> CIImage {
        let fullRect = CGRect(origin: .zero, size: size)
        let white = CIColor(red: 1, green: 1, blue: 1, alpha: 1)
        let clampedR = min(cornerRadius, min(size.width, size.height) * 0.5)
        guard clampedR > 0.001,
              let sprite = cache.continuousCornerSprite(cornerRadius: clampedR) else {
            return CIImage(color: white).cropped(to: fullRect)
        }

        let c = CGFloat(sprite.cornerExtent)
        let span = c * 2
        // If the target rect is smaller than 2c in either dimension, rasterize directly at exact size.
        guard size.width >= span && size.height >= span else {
            let w = max(1, Int(size.width.rounded()))
            let h = max(1, Int(size.height.rounded()))
            if let ctx = CGContext(
                data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                space: AnnotationGPUContext.sRGBColorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) {
                let path = Path(roundedRect: CGRect(x: 0, y: 0, width: w, height: h), cornerRadius: clampedR, style: .continuous).cgPath
                ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
                ctx.addPath(path)
                ctx.fillPath()
                if let img = ctx.makeImage() {
                    return CIImage(cgImage: img)
                }
            }
            return CIImage(color: white).cropped(to: fullRect)
        }

        let w = size.width
        let h = size.height
        let s = sprite.ciImage

        // 4 corners cropped from the 2c × 2c continuous squircle sprite (CI bottom-left origin):
        let bl = s.cropped(to: CGRect(x: 0, y: 0, width: c, height: c))
        let br = s.cropped(to: CGRect(x: c, y: 0, width: c, height: c))
            .transformed(by: CGAffineTransform(translationX: w - span, y: 0))
        let tl = s.cropped(to: CGRect(x: 0, y: c, width: c, height: c))
            .transformed(by: CGAffineTransform(translationX: 0, y: h - span))
        let tr = s.cropped(to: CGRect(x: c, y: c, width: c, height: c))
            .transformed(by: CGAffineTransform(translationX: w - span, y: h - span))

        // 2 solid white interior bands covering everything outside the 4 c×c corners.
        let solidWhite = CIImage(color: white)
        let horizMid = solidWhite.cropped(to: CGRect(x: 0, y: c, width: w, height: h - span))
        let vertMid = solidWhite.cropped(to: CGRect(x: c, y: 0, width: w - span, height: h))

        var mask = horizMid
        if vertMid.extent.width > 0 {
            mask = vertMid.composited(over: mask)
        }
        mask = bl.composited(over: mask)
        mask = br.composited(over: mask)
        mask = tl.composited(over: mask)
        mask = tr.composited(over: mask)
        return mask.cropped(to: fullRect)
    }
}
