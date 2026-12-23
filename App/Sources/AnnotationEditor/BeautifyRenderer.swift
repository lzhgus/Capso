import Accelerate
import AnnotationKit
import AppKit
import CoreGraphics
import CoreImage
import IOSurface
import Metal
import SharedKit
import SwiftUI

enum BeautifyRenderer {
    private static let sRGBColorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
    private static let deviceGrayColorSpace = CGColorSpaceCreateDeviceGray()
    private static let deviceRGBColorSpace = CGColorSpaceCreateDeviceRGB()

    // MARK: - GPU Metal / CIContext Pipeline (Interactive Preview & GPU Compositing)

    static func clearGPUCache(for image: CGImage) {
        BeautifyGPUCompositor.RenderCache.shared.clear(for: image)
    }

    static func clearAllGPUCaches() {
        BeautifyGPUCompositor.RenderCache.shared.clearAll()
    }

    /// Builds a GPU `CIImage` Beautify compositing graph backed by `AnnotationKit`'s
    /// shared Metal `CIContext` and bounded texture/mask/shadow cache.
    static func renderCIImage(
        image: CGImage,
        settings: BeautifySettings,
        precomputedBalanceRect: CGRect? = nil,
        cache: BeautifyGPUCompositor.RenderCache = .shared
    ) -> (image: CIImage, extent: CGRect)? {
        guard settings.isEnabled else {
            let ci = AnnotationGPUContext.cachedSourceCIImage(for: image)
            return (ci, CGRect(x: 0, y: 0, width: image.width, height: image.height))
        }
        let (contentImage, parameters) = resolveContentAndGPUParameters(
            image: image,
            settings: settings,
            precomputedBalanceRect: precomputedBalanceRect
        )
        return BeautifyGPUCompositor.renderCIImage(
            contentImage: contentImage,
            parameters: parameters,
            cache: cache,
            useCachedSourceTexture: true
        )
    }

    /// Renders Beautify directly into a reusable GPU `IOSurface` (optional downscaling via
    /// `maxDimension`), suitable for zero-copy `CALayer.contents` live preview across slider ticks.
    static func renderPreviewToSurface(
        image: CGImage,
        settings: BeautifySettings,
        maxDimension: CGFloat? = nil,
        precomputedBalanceRect: CGRect? = nil,
        cache: BeautifyGPUCompositor.RenderCache = .shared
    ) -> IOSurfaceRef? {
        let (contentImage, parameters) = resolveContentAndGPUParameters(
            image: image,
            settings: settings,
            precomputedBalanceRect: precomputedBalanceRect
        )
        return BeautifyGPUCompositor.renderToIOSurface(
            contentImage: contentImage,
            parameters: parameters,
            maxDimension: maxDimension,
            cache: cache
        )
    }

    /// Renders Beautify directly into a reusable GPU `MTLTexture` (optional downscaling via
    /// `maxDimension`) without allocating CPU RGBA bitmaps across slider ticks.
    static func renderPreviewToMetalTexture(
        image: CGImage,
        settings: BeautifySettings,
        maxDimension: CGFloat? = nil,
        precomputedBalanceRect: CGRect? = nil,
        cache: BeautifyGPUCompositor.RenderCache = .shared,
        waitUntilCompleted: Bool = true
    ) -> MTLTexture? {
        let (contentImage, parameters) = resolveContentAndGPUParameters(
            image: image,
            settings: settings,
            precomputedBalanceRect: precomputedBalanceRect
        )
        return BeautifyGPUCompositor.renderToMetalTexture(
            contentImage: contentImage,
            parameters: parameters,
            maxDimension: maxDimension,
            cache: cache,
            waitUntilCompleted: waitUntilCompleted
        )
    }

    /// GPU Metal `CIContext` render returning a `CGImage` (`deferred: true` stays GPU-lazy
    /// for zero-copy CALayer/CI consumption; `deferred: false` materializes eagerly).
    static func renderGPU(
        image: CGImage,
        settings: BeautifySettings,
        precomputedBalanceRect: CGRect? = nil,
        cache: BeautifyGPUCompositor.RenderCache = .shared,
        deferred: Bool = false
    ) -> CGImage? {
        guard settings.isEnabled else { return image }
        let (contentImage, parameters) = resolveContentAndGPUParameters(
            image: image,
            settings: settings,
            precomputedBalanceRect: precomputedBalanceRect
        )
        return BeautifyGPUCompositor.renderCGImage(
            contentImage: contentImage,
            parameters: parameters,
            cache: cache,
            deferred: deferred
        )
    }

    private static func resolveContentAndGPUParameters(
        image: CGImage,
        settings: BeautifySettings,
        precomputedBalanceRect: CGRect?
    ) -> (contentImage: CGImage, parameters: BeautifyGPUCompositor.Parameters) {
        var contentImage = image
        if settings.autoBalance,
           let rect = precomputedBalanceRect ?? ImageAutoBalancer.balancedCropRect(in: image),
           let cropped = image.cropping(to: rect) {
            contentImage = cropped
        }

        let contentSize = CGSize(width: contentImage.width, height: contentImage.height)
        let layout = settings.isEnabled
            ? BeautifyLayout.compute(contentSize: contentSize, settings: settings)
            : BeautifyLayout(canvasSize: contentSize, imageRect: CGRect(origin: .zero, size: contentSize))

        let background: BeautifyGPUCompositor.Background
        if !settings.isEnabled {
            background = .none
        } else {
            switch settings.backgroundStyle {
            case .solid:
                background = .solid(BeautifyGPUCompositor.RGBAColor(cgColor: NSColor(settings.backgroundColor).cgColor))
            case .gradient:
                let colors = settings.gradientPreset.cgColors
                let start = colors.first.map(BeautifyGPUCompositor.RGBAColor.init(cgColor:))
                    ?? BeautifyGPUCompositor.RGBAColor(r: 0, g: 0, b: 0, a: 1)
                let end = colors.last.map(BeautifyGPUCompositor.RGBAColor.init(cgColor:)) ?? start
                background = .gradient(start: start, end: end)
            case .liquidGlass:
                background = .liquidGlass
            case .none:
                background = .none
            }
        }

        let shadowRadius = settings.isEnabled ? settings.clampedShadowRadius : 0
        let ambient: BeautifyGPUCompositor.ShadowSpec?
        let contact: BeautifyGPUCompositor.ShadowSpec?
        if shadowRadius > 0 {
            let a = BeautifyShadowLayer.ambient(radius: shadowRadius)
            let c = BeautifyShadowLayer.contact(radius: shadowRadius)
            ambient = BeautifyGPUCompositor.ShadowSpec(blur: a.blur, offsetY: a.offsetY, opacity: a.opacity)
            contact = BeautifyGPUCompositor.ShadowSpec(blur: c.blur, offsetY: c.offsetY, opacity: c.opacity)
        } else {
            ambient = nil
            contact = nil
        }

        let params = BeautifyGPUCompositor.Parameters(
            background: background,
            canvasSize: layout.canvasSize,
            imageRectTopLeft: layout.imageRect,
            cornerRadius: settings.isEnabled ? settings.clampedCornerRadius : 0,
            ambientShadow: ambient,
            contactShadow: contact
        )
        return (contentImage, params)
    }

    // MARK: - Bit-Accurate Export Pipeline

    /// `precomputedBalanceRect` is the Auto Balance crop in `image` pixels (top-left origin);
    /// without one, the image is scanned here.
    static func render(
        image: CGImage,
        settings: BeautifySettings,
        precomputedBalanceRect: CGRect? = nil
    ) -> CGImage? {
        guard settings.isEnabled else { return image }

        var contentImage = image
        if settings.autoBalance,
           let rect = precomputedBalanceRect ?? ImageAutoBalancer.balancedCropRect(in: image),
           let cropped = image.cropping(to: rect) {
            contentImage = cropped
        }

        let layout = BeautifyLayout.compute(
            contentSize: CGSize(width: contentImage.width, height: contentImage.height),
            settings: settings
        )
        let outputWidth = Int(layout.canvasSize.width)
        let outputHeight = Int(layout.canvasSize.height)

        guard let ctx = CGContext(
            data: nil,
            width: outputWidth,
            height: outputHeight,
            bitsPerComponent: 8,
            bytesPerRow: outputWidth * 4,
            space: deviceRGBColorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        ) else { return nil }

        let canvasRect = CGRect(x: 0, y: 0, width: outputWidth, height: outputHeight)

        switch settings.backgroundStyle {
        case .solid:
            let bgColor = NSColor(settings.backgroundColor).cgColor
            ctx.setFillColor(bgColor)
            ctx.fill(canvasRect)

        case .gradient:
            if let gradient = CGGradient(
                colorsSpace: sRGBColorSpace,
                colors: settings.gradientPreset.cgColors as CFArray,
                locations: nil
            ) {
                ctx.drawLinearGradient(
                    gradient,
                    start: CGPoint(x: 0, y: canvasRect.maxY),
                    end: CGPoint(x: canvasRect.maxX, y: 0),
                    options: []
                )
            }

        case .liquidGlass:
            // Fall back to a dark fill if CI fails for any reason.
            ctx.setFillColor(NSColor(calibratedWhite: 0.1, alpha: 1).cgColor)
            ctx.fill(canvasRect)

            if let backdrop = liquidGlassBackdrop(from: contentImage, targetSize: canvasRect.size) {
                // CGContext.draw(_:in:) renders CGImages right-side-up in a
                // bottom-left CGBitmapContext — no y-flip required. Drawing the
                // downsampled working image directly into `canvasRect` lets Core Graphics
                // upscale in a single pass without allocating a full-size intermediate CGImage.
                ctx.saveGState()
                ctx.interpolationQuality = .high
                ctx.draw(backdrop, in: canvasRect)
                ctx.restoreGState()
            }

            // Subtle white sheen so the glass feels slightly brightened.
            ctx.setFillColor(NSColor.white.withAlphaComponent(0.03).cgColor)
            ctx.fill(canvasRect)

        case .none:
            break
        }

        // The layout has a top-left origin, the context a bottom-left one.
        let imageRect = CGRect(
            x: layout.imageRect.minX,
            y: layout.canvasSize.height - layout.imageRect.maxY,
            width: layout.imageRect.width,
            height: layout.imageRect.height
        )

        let cornerRadius = settings.clampedCornerRadius
        let opaqueSource = isOpaque(contentImage)
        let shadowRadius = settings.clampedShadowRadius
        if shadowRadius > 0 {
            drawFastShadows(
                into: ctx,
                contentImage: contentImage,
                opaqueSource: opaqueSource,
                topLeftImageRect: layout.imageRect,
                imageRect: imageRect,
                canvasRect: canvasRect,
                cornerRadius: cornerRadius,
                shadowRadius: shadowRadius
            )
        }

        // Draw the clipped screenshot once with zero full-canvas transparency layers.
        drawClippedContentImage(
            contentImage,
            into: ctx,
            imageRect: imageRect,
            cornerRadius: cornerRadius,
            opaqueSource: opaqueSource
        )

        return ctx.makeImage()
    }

    /// Draws `contentImage` into `imageRect` clipped to a continuous rounded rect.
    /// For large images with rounded corners, splits into top/bottom corner bands
    /// (clipped to the exact continuous squircle path) plus an unclipped middle band
    /// so CoreGraphics avoids per-scanline path masking across ~98% of the image.
    private static func drawClippedContentImage(
        _ contentImage: CGImage,
        into ctx: CGContext,
        imageRect: CGRect,
        cornerRadius: CGFloat,
        opaqueSource: Bool
    ) {
        if cornerRadius <= 0.001 {
            ctx.saveGState()
            if opaqueSource { ctx.setBlendMode(.copy) }
            ctx.draw(contentImage, in: imageRect)
            ctx.restoreGState()
            return
        }

        let clipPath = Path(
            roundedRect: imageRect, cornerRadius: cornerRadius, style: .continuous
        ).cgPath

        let imgW = contentImage.width
        let imgH = contentImage.height
        // Continuous squircle curvature extends slightly beyond circular `cornerRadius` (~1.53x).
        let bandH = Int(ceil(cornerRadius * 1.6)) + 2
        if imgH > bandH * 2 + 32,
           Int(imageRect.width) == imgW,
           Int(imageRect.height) == imgH,
           let topCrop = contentImage.cropping(to: CGRect(x: 0, y: 0, width: imgW, height: bandH)),
           let midCrop = contentImage.cropping(to: CGRect(x: 0, y: bandH, width: imgW, height: imgH - bandH * 2)),
           let botCrop = contentImage.cropping(to: CGRect(x: 0, y: imgH - bandH, width: imgW, height: bandH)) {
            let midH = CGFloat(imgH - bandH * 2)
            let bandHF = CGFloat(bandH)

            // Unclipped middle band (fast CoreGraphics blit without path mask).
            ctx.saveGState()
            if opaqueSource { ctx.setBlendMode(.copy) }
            ctx.draw(midCrop, in: CGRect(x: imageRect.minX, y: imageRect.minY + bandHF, width: imageRect.width, height: midH))
            ctx.restoreGState()

            // Clipped top and bottom corner bands.
            ctx.saveGState()
            ctx.addPath(clipPath)
            ctx.clip()
            ctx.draw(topCrop, in: CGRect(x: imageRect.minX, y: imageRect.maxY - bandHF, width: imageRect.width, height: bandHF))
            ctx.draw(botCrop, in: CGRect(x: imageRect.minX, y: imageRect.minY, width: imageRect.width, height: bandHF))
            ctx.restoreGState()
            return
        }

        ctx.saveGState()
        ctx.addPath(clipPath)
        ctx.clip()
        ctx.draw(contentImage, in: imageRect)
        ctx.restoreGState()
    }

    // MARK: - vImage Planar8 Dual-Layer Alpha Shadow Engine

    /// Renders both ambient and contact alpha-aware shadows using 1-byte-per-pixel
    /// Planar8 masks, SIMD-accelerated 3-pass `vImageBoxConvolve_Planar8` Gaussian
    /// approximation, `vImageTableLookUp_Planar8` opacity scaling, and L2-cache-resident
    /// strip-based `vImagePremultipliedAlphaBlend_BGRA8888` directly into `ctx.data`
    /// (bypassing CoreGraphics's slow full-canvas `CGContext.clip(to:mask:)` and
    /// `beginTransparencyLayer` buffers).
    private static func drawFastShadows(
        into ctx: CGContext,
        contentImage: CGImage,
        opaqueSource: Bool,
        topLeftImageRect: CGRect,
        imageRect: CGRect,
        canvasRect: CGRect,
        cornerRadius: CGFloat,
        shadowRadius: CGFloat
    ) {
        let ambient = BeautifyShadowLayer.ambient(radius: shadowRadius)
        let contact = BeautifyShadowLayer.contact(radius: shadowRadius)
        let maxDim = max(canvasRect.width, canvasRect.height)

        let contactDownsample = shadowDownsampleFactor(blur: contact.blur, maxDimension: maxDim)
        let ambientDownsample = max(contactDownsample, shadowDownsampleFactor(blur: ambient.blur, maxDimension: maxDim))

        guard let baseMask = makeAlphaMask(
            from: contentImage,
            opaqueSource: opaqueSource,
            imageRect: imageRect,
            canvasSize: canvasRect.size,
            cornerRadius: cornerRadius,
            downsample: contactDownsample
        ) else {
            return
        }

        // Ambient shadow (wider, softer; can downsample the 1-channel base mask further).
        let ambientSource: Planar8Buffer
        if ambientDownsample > contactDownsample,
           let shrunk = scalePlanar8(baseMask, toSize: scaledDimensions(for: canvasRect.size, downsample: ambientDownsample)) {
            ambientSource = shrunk
        } else {
            ambientSource = baseMask
        }

        let ambientScaleUsed = ambientSource.width == baseMask.width ? contactDownsample : ambientDownsample
        let ambientBlurred = gaussianBlurPlanar8(ambientSource, blurRadius: ambient.blur, downsample: ambientScaleUsed)
        let contactBlurred = gaussianBlurPlanar8(baseMask, blurRadius: contact.blur, downsample: contactDownsample)

        // Compute the solid interior rect (in top-left canvas pixel coords) that will be
        // completely overwritten by an opaque screenshot, allowing us to skip ~85–90% of pixels.
        let skipInterior: (minX: Int, maxX: Int, minY: Int, maxY: Int)?
        if opaqueSource {
            let cornerPad = Int(ceil(cornerRadius * 1.6)) + 2
            let minX = Int(ceil(topLeftImageRect.minX)) + cornerPad
            let maxX = Int(floor(topLeftImageRect.maxX)) - cornerPad
            let minY = Int(ceil(topLeftImageRect.minY)) + cornerPad
            let maxY = Int(floor(topLeftImageRect.maxY)) - cornerPad
            if minX < maxX && minY < maxY {
                skipInterior = (minX, maxX, minY, maxY)
            } else {
                skipInterior = nil
            }
        } else {
            skipInterior = nil
        }

        // Reuse one L2-cache-resident 128-row zeroed BGRA scratch strip across both shadow layers.
        let dstW = ctx.width
        let dstH = ctx.height
        let stripH = min(128, max(1, dstH))
        var scratchStrip = [UInt8](repeating: 0, count: dstW * stripH * 4)

        if let ambientBlurred {
            compositeShadowVImage(
                mask: ambientBlurred,
                layer: ambient,
                into: ctx,
                skipInterior: skipInterior,
                scratchStrip: &scratchStrip,
                stripHeight: stripH
            )
        }
        if let contactBlurred {
            compositeShadowVImage(
                mask: contactBlurred,
                layer: contact,
                into: ctx,
                skipInterior: skipInterior,
                scratchStrip: &scratchStrip,
                stripHeight: stripH
            )
        }
    }

    private struct Planar8Buffer {
        let data: Data
        let width: Int
        let height: Int
    }

    private static func shadowDownsampleFactor(blur: CGFloat, maxDimension: CGFloat) -> Int {
        if maxDimension >= 1024, blur >= 14 {
            return 4
        }
        if maxDimension >= 512, blur >= 4 {
            return 2
        }
        return 1
    }

    private static func scaledDimensions(for canvasSize: CGSize, downsample: Int) -> (width: Int, height: Int) {
        let d = CGFloat(max(1, downsample))
        return (
            width: max(1, Int((canvasSize.width / d).rounded())),
            height: max(1, Int((canvasSize.height / d).rounded()))
        )
    }

    private static func isOpaque(_ image: CGImage) -> Bool {
        switch image.alphaInfo {
        case .none, .noneSkipFirst, .noneSkipLast:
            return true
        default:
            return false
        }
    }

    private static func makeAlphaMask(
        from contentImage: CGImage,
        opaqueSource: Bool,
        imageRect: CGRect,
        canvasSize: CGSize,
        cornerRadius: CGFloat,
        downsample: Int
    ) -> Planar8Buffer? {
        let dims = scaledDimensions(for: canvasSize, downsample: downsample)
        let scaleX = CGFloat(dims.width) / max(1, canvasSize.width)
        let scaleY = CGFloat(dims.height) / max(1, canvasSize.height)

        let scaledRect = CGRect(
            x: imageRect.minX * scaleX,
            y: imageRect.minY * scaleY,
            width: imageRect.width * scaleX,
            height: imageRect.height * scaleY
        )
        let scaledCorner = cornerRadius * min(scaleX, scaleY)
        let scaledPath = Path(
            roundedRect: scaledRect, cornerRadius: scaledCorner, style: .continuous
        ).cgPath

        var buffer = Data(count: dims.width * dims.height)

        let rendered: Bool = buffer.withUnsafeMutableBytes { raw in
            guard let ptr = raw.baseAddress else { return false }
            if opaqueSource {
                // Opaque screenshot: its alpha silhouette is identically the rounded-rect clip path.
                // Rasterize directly into 1-byte DeviceGray without touching source screenshot pixels.
                guard let maskCtx = CGContext(
                    data: ptr,
                    width: dims.width,
                    height: dims.height,
                    bitsPerComponent: 8,
                    bytesPerRow: dims.width,
                    space: deviceGrayColorSpace,
                    bitmapInfo: CGImageAlphaInfo.none.rawValue
                ) else { return false }
                maskCtx.setFillColor(CGColor(gray: 1, alpha: 1))
                maskCtx.addPath(scaledPath)
                maskCtx.fillPath()
                return true
            } else {
                // Source has an alpha channel (window corners, cutouts, or translucent content):
                // extract only the 1-byte alpha channel at downsampled resolution.
                guard let alphaCtx = CGContext(
                    data: ptr,
                    width: dims.width,
                    height: dims.height,
                    bitsPerComponent: 8,
                    bytesPerRow: dims.width,
                    space: deviceGrayColorSpace,
                    bitmapInfo: CGImageAlphaInfo.alphaOnly.rawValue
                ) else { return false }
                alphaCtx.interpolationQuality = .low
                alphaCtx.addPath(scaledPath)
                alphaCtx.clip()
                alphaCtx.draw(contentImage, in: scaledRect)
                return true
            }
        }

        guard rendered else { return nil }
        return Planar8Buffer(data: buffer, width: dims.width, height: dims.height)
    }

    private static func scalePlanar8(
        _ source: Planar8Buffer,
        toSize size: (width: Int, height: Int)
    ) -> Planar8Buffer? {
        guard size.width > 0, size.height > 0 else { return nil }
        var dstData = Data(count: size.width * size.height)
        let err: vImage_Error = source.data.withUnsafeBytes { srcRaw in
            dstData.withUnsafeMutableBytes { dstRaw in
                guard let srcPtr = srcRaw.baseAddress, let dstPtr = dstRaw.baseAddress else {
                    return kvImageMemoryAllocationError
                }
                var srcBuf = vImage_Buffer(
                    data: UnsafeMutableRawPointer(mutating: srcPtr),
                    height: vImagePixelCount(source.height),
                    width: vImagePixelCount(source.width),
                    rowBytes: source.width
                )
                var dstBuf = vImage_Buffer(
                    data: dstPtr,
                    height: vImagePixelCount(size.height),
                    width: vImagePixelCount(size.width),
                    rowBytes: size.width
                )
                return vImageScale_Planar8(&srcBuf, &dstBuf, nil, vImage_Flags(kvImageNoFlags))
            }
        }
        guard err == kvImageNoError else { return nil }
        return Planar8Buffer(data: dstData, width: size.width, height: size.height)
    }

    /// 3-pass odd-width box convolution matching Gaussian standard deviation `sigma = blurRadius / (2 * downsample)`.
    private static func gaussianBlurPlanar8(
        _ source: Planar8Buffer,
        blurRadius: CGFloat,
        downsample: Int
    ) -> Planar8Buffer? {
        let sigma = (blurRadius * 0.5) / CGFloat(max(1, downsample))
        guard sigma >= 0.4 else { return source }

        let wIdeal = sqrt(4.0 * sigma * sigma + 1.0)
        var wLower = max(1, Int(floor(wIdeal)))
        if wLower.isMultiple(of: 2) { wLower = max(1, wLower - 1) }
        let wUpper = wLower + 2
        let denom = Double(-4 * wLower - 4)
        let num = 12.0 * Double(sigma * sigma) - Double(3 * wLower * wLower + 12 * wLower + 9)
        let m = max(0, min(3, Int((num / denom).rounded())))
        let kernels: [UInt32] = [
            UInt32(0 < m ? wLower : wUpper),
            UInt32(1 < m ? wLower : wUpper),
            UInt32(2 < m ? wLower : wUpper),
        ]

        let maxKernel = kernels.max() ?? 1
        guard maxKernel >= 3 else { return source }

        let width = source.width
        let height = source.height
        var bufA = source.data
        var bufB = Data(count: width * height)

        let tempBytes: Int = bufA.withUnsafeMutableBytes { aRaw in
            bufB.withUnsafeMutableBytes { bRaw in
                guard let aPtr = aRaw.baseAddress, let bPtr = bRaw.baseAddress else { return -1 }
                var src = vImage_Buffer(data: aPtr, height: vImagePixelCount(height), width: vImagePixelCount(width), rowBytes: width)
                var dst = vImage_Buffer(data: bPtr, height: vImagePixelCount(height), width: vImagePixelCount(width), rowBytes: width)
                return vImageBoxConvolve_Planar8(
                    &src, &dst, nil, 0, 0, maxKernel, maxKernel, 0,
                    vImage_Flags(kvImageBackgroundColorFill | kvImageGetTempBufferSize)
                )
            }
        }
        guard tempBytes >= 0 else { return nil }

        var tempBuf = [UInt8](repeating: 0, count: max(1, tempBytes))
        let flags = vImage_Flags(kvImageBackgroundColorFill)

        let success: Bool = bufA.withUnsafeMutableBytes { aRaw in
            bufB.withUnsafeMutableBytes { bRaw in
                tempBuf.withUnsafeMutableBytes { tRaw in
                    guard let aPtr = aRaw.baseAddress,
                          let bPtr = bRaw.baseAddress,
                          let tPtr = tRaw.baseAddress else { return false }
                    var vA = vImage_Buffer(data: aPtr, height: vImagePixelCount(height), width: vImagePixelCount(width), rowBytes: width)
                    var vB = vImage_Buffer(data: bPtr, height: vImagePixelCount(height), width: vImagePixelCount(width), rowBytes: width)

                    // Pass 1: A -> B
                    if kernels[0] >= 3 {
                        guard vImageBoxConvolve_Planar8(&vA, &vB, tPtr, 0, 0, kernels[0], kernels[0], 0, flags) == kvImageNoError else { return false }
                    } else {
                        memcpy(bPtr, aPtr, width * height)
                    }
                    // Pass 2: B -> A
                    if kernels[1] >= 3 {
                        guard vImageBoxConvolve_Planar8(&vB, &vA, tPtr, 0, 0, kernels[1], kernels[1], 0, flags) == kvImageNoError else { return false }
                    } else {
                        memcpy(aPtr, bPtr, width * height)
                    }
                    // Pass 3: A -> B
                    if kernels[2] >= 3 {
                        guard vImageBoxConvolve_Planar8(&vA, &vB, tPtr, 0, 0, kernels[2], kernels[2], 0, flags) == kvImageNoError else { return false }
                    } else {
                        memcpy(bPtr, aPtr, width * height)
                    }
                    return true
                }
            }
        }

        guard success else { return nil }
        return Planar8Buffer(data: bufB, width: width, height: height)
    }

    /// Scales a Planar8 shadow mask by `layer.opacity` via SIMD `vImageTableLookUp_Planar8`
    /// at downsampled resolution, upscales to canvas dimensions via `vImageScale_Planar8`,
    /// and composites premultiplied black shadow `(0, 0, 0, alpha)` directly into `ctx`'s
    /// BGRA buffer using L2-cache-resident strips of `vImagePremultipliedAlphaBlend_BGRA8888`.
    /// Skips `skipInterior` (top/left/right/bottom bands only) when the source is opaque.
    private static func compositeShadowVImage(
        mask: Planar8Buffer,
        layer: BeautifyShadowLayer,
        into ctx: CGContext,
        skipInterior: (minX: Int, maxX: Int, minY: Int, maxY: Int)?,
        scratchStrip: inout [UInt8],
        stripHeight: Int
    ) {
        guard let rawDst = ctx.data else { return }
        let dstW = ctx.width
        let dstH = ctx.height
        let dstRowBytes = ctx.bytesPerRow
        guard dstW > 0, dstH > 0, mask.width > 0, mask.height > 0, stripHeight > 0 else { return }

        // Apply shadow opacity via SIMD table lookup at the smaller downsampled mask size.
        let opacity = max(0, min(1, layer.opacity))
        var opacityLUT = [Pixel_8](repeating: 0, count: 256)
        for m in 1..<256 {
            opacityLUT[m] = Pixel_8((Double(m) * Double(opacity)).rounded())
        }

        var scaledMask = Data(count: mask.width * mask.height)
        let lutErr: vImage_Error = mask.data.withUnsafeBytes { srcRaw in
            scaledMask.withUnsafeMutableBytes { dstRaw in
                guard let srcPtr = srcRaw.baseAddress, let dstPtr = dstRaw.baseAddress else {
                    return kvImageMemoryAllocationError
                }
                var srcBuf = vImage_Buffer(
                    data: UnsafeMutableRawPointer(mutating: srcPtr),
                    height: vImagePixelCount(mask.height),
                    width: vImagePixelCount(mask.width),
                    rowBytes: mask.width
                )
                var dstBuf = vImage_Buffer(
                    data: dstPtr,
                    height: vImagePixelCount(mask.height),
                    width: vImagePixelCount(mask.width),
                    rowBytes: mask.width
                )
                return opacityLUT.withUnsafeBufferPointer { lutBuf in
                    vImageTableLookUp_Planar8(&srcBuf, &dstBuf, lutBuf.baseAddress!, vImage_Flags(kvImageNoFlags))
                }
            }
        }
        guard lutErr == kvImageNoError else { return }

        let opaqueScaled = Planar8Buffer(data: scaledMask, width: mask.width, height: mask.height)
        let fullMaskData: Data
        if mask.width == dstW && mask.height == dstH {
            fullMaskData = scaledMask
        } else if let upscaled = scalePlanar8(opaqueScaled, toSize: (width: dstW, height: dstH)) {
            fullMaskData = upscaled.data
        } else {
            return
        }

        let offsetY = Int(layer.offsetY.rounded())
        let startDstY = max(0, offsetY)
        let endDstY = min(dstH, dstH + offsetY)
        guard startDstY < endDstY else { return }

        let stripRowBytes = dstW * 4
        let dstBase = rawDst.assumingMemoryBound(to: UInt8.self)
        fullMaskData.withUnsafeBytes { maskRaw in
            guard let maskBase = maskRaw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
            scratchStrip.withUnsafeMutableBytes { stripRaw in
                guard let stripPtr = stripRaw.baseAddress else { return }

                func blendBand(yStart: Int, yEnd: Int, xStart: Int, xEnd: Int) {
                    let bandW = xEnd - xStart
                    guard bandW > 0, yStart < yEnd else { return }
                    var y = yStart
                    while y < yEnd {
                        let bh = min(stripHeight, yEnd - y)
                        let srcY = y - offsetY
                        var mBuf = vImage_Buffer(
                            data: UnsafeMutableRawPointer(mutating: maskBase.advanced(by: srcY * dstW + xStart)),
                            height: vImagePixelCount(bh),
                            width: vImagePixelCount(bandW),
                            rowBytes: dstW
                        )
                        // Fixed rowBytes = dstW * 4 guarantees B,G,R bytes stay 0 across all bands;
                        // copyMask 0x1 overwrites byte 3 (A in BGRA8888) only.
                        var sBuf = vImage_Buffer(
                            data: stripPtr,
                            height: vImagePixelCount(bh),
                            width: vImagePixelCount(bandW),
                            rowBytes: stripRowBytes
                        )
                        var dBuf = vImage_Buffer(
                            data: dstBase.advanced(by: y * dstRowBytes + xStart * 4),
                            height: vImagePixelCount(bh),
                            width: vImagePixelCount(bandW),
                            rowBytes: dstRowBytes
                        )
                        _ = vImageOverwriteChannels_ARGB8888(&mBuf, &sBuf, &sBuf, 0x1, vImage_Flags(kvImageNoFlags))
                        _ = vImagePremultipliedAlphaBlend_BGRA8888(&sBuf, &dBuf, &dBuf, vImage_Flags(kvImageNoFlags))
                        y += bh
                    }
                }

                if let skip = skipInterior {
                    let midStartY = max(startDstY, skip.minY)
                    let midEndY = min(endDstY, skip.maxY)
                    blendBand(yStart: startDstY, yEnd: min(endDstY, skip.minY), xStart: 0, xEnd: dstW)
                    blendBand(yStart: midStartY, yEnd: midEndY, xStart: 0, xEnd: skip.minX)
                    blendBand(yStart: midStartY, yEnd: midEndY, xStart: skip.maxX, xEnd: dstW)
                    blendBand(yStart: max(startDstY, skip.maxY), yEnd: endDstY, xStart: 0, xEnd: dstW)
                } else {
                    blendBand(yStart: startDstY, yEnd: endDstY, xStart: 0, xEnd: dstW)
                }
            }
        }
    }

    /// Build a "liquid glass" backdrop at working resolution: an aspect-fill copy
    /// of the source image, saturation-boosted and heavily Gaussian-blurred.
    /// `CGContext.draw(_:in:)` upscales it directly into `canvasRect` in one pass.
    private static func liquidGlassBackdrop(from image: CGImage, targetSize: CGSize) -> CGImage? {
        FrostedBackdropRenderer.renderWorkingImage(
            from: image,
            targetSize: targetSize,
            overshoot: 1.15,
            saturation: 1.9,
            contrast: 0.95,
            blurRadius: 120.0
        )
    }
}
