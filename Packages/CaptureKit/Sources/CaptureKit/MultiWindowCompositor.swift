import Accelerate
import AppKit
import CoreGraphics
import Foundation
import os
import QuartzCore

/// Pure geometry helpers for compositing multiple window screenshots onto one
/// transparent canvas. Frames use ScreenCaptureKit global coordinates (origin
/// at the top-left of the primary display, Y increasing downward).
enum MultiWindowCompositor {

    /// Continuous corner radius (points) matching recent macOS window chrome.
    static let fallbackCornerRadiusPoints: CGFloat = 16

    /// Inset applied to the corner mask so soft anti-aliased fringe pixels
    /// (often light/white against a dark backdrop) are clipped away.
    static let cornerMaskInsetPoints: CGFloat = 0.75

    /// Alpha below this is forced to 0 after masking — kills residual soft
    /// white halos without touching fully opaque window chrome.
    static let softAlphaThreshold: UInt8 = 24

    struct Layer: Sendable {
        let image: CGImage
        /// Window frame in ScreenCaptureKit global point coordinates.
        let frame: CGRect

        init(image: CGImage, frame: CGRect) {
            self.image = image
            self.frame = frame
        }
    }

    /// Axis-aligned union of the given frames. Returns `nil` when `frames` is empty.
    static func unionBounds(of frames: [CGRect]) -> CGRect? {
        guard let first = frames.first else { return nil }
        return frames.dropFirst().reduce(first) { $0.union($1) }
    }

    /// Composite layers onto a transparent canvas sized to the union of their
    /// frames. `layers` is front-to-back (index 0 = frontmost); drawing walks
    /// the array in reverse so earlier entries end on top.
    ///
    /// Gaps between windows stay fully transparent (alpha 0). Each layer is
    /// pre-masked with a continuous corner silhouette (slightly inset) so
    /// square/white corner fringes do not survive into the composite.
    static func composite(
        layers: [Layer],
        cornerRadiusPoints: CGFloat = fallbackCornerRadiusPoints
    ) -> CGImage? {
        guard !layers.isEmpty else { return nil }
        guard let union = unionBounds(of: layers.map(\.frame)),
              union.width > 0, union.height > 0 else {
            return nil
        }

        let scale = layers.map { layer -> CGFloat in
            guard layer.frame.width > 0 else { return 2 }
            return CGFloat(layer.image.width) / layer.frame.width
        }.max() ?? 2

        let pixelWidth = max(1, Int((union.width * scale).rounded()))
        let pixelHeight = max(1, Int((union.height * scale).rounded()))

        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let context = CGContext(
            data: nil,
            width: pixelWidth,
            height: pixelHeight,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return nil
        }

        context.clear(CGRect(x: 0, y: 0, width: pixelWidth, height: pixelHeight))
        // Prefer crisp edges over soft resampling fringe when sizes differ by a px.
        context.interpolationQuality = .medium

        for layer in layers.reversed() {
            let prepared = prepareLayerImage(
                layer.image,
                pointSize: layer.frame.size,
                cornerRadiusPoints: cornerRadiusPoints
            ) ?? layer.image

            let localX = layer.frame.minX - union.minX
            let localTopY = layer.frame.minY - union.minY
            let localBottomY = union.height - localTopY - layer.frame.height
            let dest = CGRect(
                x: localX * scale,
                y: localBottomY * scale,
                width: layer.frame.width * scale,
                height: layer.frame.height * scale
            )
            context.draw(prepared, in: dest)
        }

        return context.makeImage()
    }

    /// Mask a captured window bitmap to a continuous rounded rect and harden
    /// soft alpha in a single RGBA8 pass. Exposed for unit tests.
    static func prepareLayerImage(
        _ image: CGImage,
        pointSize: CGSize,
        cornerRadiusPoints: CGFloat,
        insetPoints: CGFloat = cornerMaskInsetPoints,
        softAlphaThreshold: UInt8 = softAlphaThreshold
    ) -> CGImage? {
        let pw = image.width
        let ph = image.height
        guard pw > 0, ph > 0 else { return nil }

        let bytesPerPixel = 4
        let bytesPerRow = pw * bytesPerPixel
        let byteCount = bytesPerRow * ph
        // Use malloc (not calloc) since we overwrite every byte via direct copy or `.copy` draw.
        guard let rawBuffer = malloc(byteCount) else { return nil }

        let colorSpace: CGColorSpace = {
            if let cs = image.colorSpace, cs.model == .rgb { return cs }
            return CGColorSpaceCreateDeviceRGB()
        }()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue

        // Fast path: direct RGBA8888 / BGRA8888->RGBA8888 copy without CGContext overhead.
        if !copyToRGBA8888Directly(
            from: image,
            targetColorSpace: colorSpace,
            destination: rawBuffer,
            width: pw,
            height: ph,
            bytesPerRow: bytesPerRow
        ) {
            guard let context = CGContext(
                data: rawBuffer,
                width: pw,
                height: ph,
                bitsPerComponent: 8,
                bytesPerRow: bytesPerRow,
                space: colorSpace,
                bitmapInfo: bitmapInfo
            ) else {
                free(rawBuffer)
                return nil
            }
            context.setBlendMode(.copy)
            context.interpolationQuality = .high
            context.draw(image, in: CGRect(x: 0, y: 0, width: pw, height: ph))
        }

        let pixels = rawBuffer.assumingMemoryBound(to: UInt8.self)

        // Apply continuous rounded-rect corner + inset mask in-place using a tiny
        // cached CALayer corner template (only touches corners + thin inset border,
        // skipping ~99% of the window interior instead of full-size CALayer.render
        // and full-window CGContext.clip(to:mask:)).
        if cornerRadiusPoints > 0, pointSize.width > 0, pointSize.height > 0 {
            applyContinuousCornerMaskInPlace(
                pixels: pixels,
                pixelWidth: pw,
                pixelHeight: ph,
                bytesPerRow: bytesPerRow,
                pointSize: pointSize,
                cornerRadiusPoints: cornerRadiusPoints,
                insetPoints: insetPoints
            )
        }

        // Vectorized SIMD8 alpha-hardening pass (8 RGBA pixels / 32 bytes per iteration).
        // For opaque interior runs, skips all memory writes completely.
        if softAlphaThreshold > 0 {
            hardenSoftAlphaInPlace(
                rawBuffer: rawBuffer,
                pixelCount: pw * ph,
                threshold: softAlphaThreshold
            )
        }

        guard let provider = CGDataProvider(
            dataInfo: nil,
            data: rawBuffer,
            size: byteCount,
            releaseData: { _, data, _ in
                free(UnsafeMutableRawPointer(mutating: data))
            }
        ) else {
            free(rawBuffer)
            return nil
        }

        return CGImage(
            width: pw,
            height: ph,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: bytesPerRow,
            space: colorSpace,
            bitmapInfo: CGBitmapInfo(rawValue: bitmapInfo),
            provider: provider,
            decode: nil,
            shouldInterpolate: false,
            intent: .defaultIntent
        )
    }

    private static func copyToRGBA8888Directly(
        from image: CGImage,
        targetColorSpace: CGColorSpace,
        destination: UnsafeMutableRawPointer,
        width: Int,
        height: Int,
        bytesPerRow: Int
    ) -> Bool {
        guard image.bitsPerComponent == 8,
              image.bitsPerPixel == 32,
              !image.bitmapInfo.contains(.floatComponents),
              image.colorSpace == targetColorSpace,
              let data = image.dataProvider?.data,
              CFDataGetLength(data) == image.bytesPerRow * height,
              let srcBase = CFDataGetBytePtr(data) else {
            return false
        }

        let srcBPR = image.bytesPerRow
        let srcPtr = UnsafeMutableRawPointer(mutating: srcBase)
        let alphaInfo = image.alphaInfo
        let isLittle = image.bitmapInfo.contains(.byteOrder32Little)

        // Exact RGBA8888 premultipliedLast match.
        if !isLittle, alphaInfo == .premultipliedLast {
            if srcBPR == bytesPerRow {
                memcpy(destination, srcPtr, height * bytesPerRow)
            } else {
                for r in 0..<height {
                    memcpy(destination.advanced(by: r * bytesPerRow), srcPtr.advanced(by: r * srcBPR), bytesPerRow)
                }
            }
            return true
        }

        // BGRA8888 premultipliedFirst (common ScreenCaptureKit / macOS format) -> SIMD permute to RGBA8888!
        if isLittle, (alphaInfo == .premultipliedFirst || alphaInfo == .noneSkipFirst) {
            var srcBuf = vImage_Buffer(
                data: srcPtr, height: vImagePixelCount(height),
                width: vImagePixelCount(width), rowBytes: srcBPR
            )
            var dstBuf = vImage_Buffer(
                data: destination, height: vImagePixelCount(height),
                width: vImagePixelCount(width), rowBytes: bytesPerRow
            )
            var permuteMap: [UInt8] = [2, 1, 0, 3]
            let err = vImagePermuteChannels_ARGB8888(
                &srcBuf, &dstBuf, &permuteMap, vImage_Flags(kvImageNoFlags)
            )
            guard err == kvImageNoError else { return false }
            if alphaInfo == .noneSkipFirst {
                let err2 = vImageOverwriteChannelsWithScalar_ARGB8888(
                    255, &dstBuf, &dstBuf, 0x1, vImage_Flags(kvImageNoFlags)
                )
                return err2 == kvImageNoError
            }
            return true
        }

        return false
    }

    private static func hardenSoftAlphaInPlace(
        rawBuffer: UnsafeMutableRawPointer,
        pixelCount: Int,
        threshold: UInt8
    ) {
        let words = rawBuffer.assumingMemoryBound(to: UInt32.self)
        let thresholdU32 = UInt32(threshold)
        let thresholdVec = SIMD8<UInt32>(repeating: thresholdU32)
        let zeroVec = SIMD8<UInt32>.zero
        var i = 0
        let simdLimit = pixelCount & ~7
        while i < simdLimit {
            let chunk = UnsafeRawPointer(words + i).loadUnaligned(as: SIMD8<UInt32>.self)
            let alphas = chunk &>> 24
            let below = alphas .< thresholdVec
            if any(below) {
                let hardened = chunk.replacing(with: zeroVec, where: below)
                UnsafeMutableRawPointer(words + i).storeBytes(of: hardened, as: SIMD8<UInt32>.self)
            }
            i += 8
        }
        while i < pixelCount {
            if (words[i] >> 24) < thresholdU32 {
                words[i] = 0
            }
            i += 1
        }
    }

    // MARK: - Cached Continuous Corner Mask Template

    private struct CornerTemplateKey: Hashable, Sendable {
        let templateW: Int
        let templateH: Int
        let cornerBandX: Int
        let cornerBandY: Int
        /// Quantized to 0.01pt to ensure exact match for floating-point parameters.
        let radiusMilli: Int
        let insetMilli: Int
        let scaleXMilli: Int
        let scaleYMilli: Int
    }

    private struct CornerTemplate: Sendable {
        let width: Int
        let height: Int
        let cornerBandX: Int
        let cornerBandY: Int
        /// Grayscale 8-bit alpha mask of size `width * height` (top-to-bottom).
        let bytes: [UInt8]
        /// Horizontal inset thickness on straight left/right edges where mask < 255.
        let sideEdgeBandX: Int
    }

    private static let cornerTemplateCache = OSAllocatedUnfairLock<[CornerTemplateKey: CornerTemplate]>(
        initialState: [:]
    )

    private static func cornerTemplate(
        pixelWidth: Int,
        pixelHeight: Int,
        pointSize: CGSize,
        cornerRadiusPoints: CGFloat,
        insetPoints: CGFloat
    ) -> CornerTemplate? {
        let scaleX = CGFloat(pixelWidth) / pointSize.width
        let scaleY = CGFloat(pixelHeight) / pointSize.height
        let inset = max(0, insetPoints)
        let drawableSize = CGSize(
            width: max(1, pointSize.width - inset * 2),
            height: max(1, pointSize.height - inset * 2)
        )
        let radius = min(
            cornerRadiusPoints,
            min(drawableSize.width, drawableSize.height) / 2
        )

        // macOS continuous squircle curve settles to a straight line within ~1.6x radius.
        let rawBandX = Int(ceil((radius * 1.75 + inset) * scaleX)) + 4
        let rawBandY = Int(ceil((radius * 1.75 + inset) * scaleY)) + 4
        let useFullSize = (rawBandX * 2 >= pixelWidth) || (rawBandY * 2 >= pixelHeight)
        let templateW = useFullSize ? pixelWidth : (rawBandX * 2 + 2)
        let templateH = useFullSize ? pixelHeight : (rawBandY * 2 + 2)
        let bandX = useFullSize ? pixelWidth : rawBandX
        let bandY = useFullSize ? pixelHeight : rawBandY

        let key = CornerTemplateKey(
            templateW: templateW,
            templateH: templateH,
            cornerBandX: bandX,
            cornerBandY: bandY,
            radiusMilli: Int((radius * 100).rounded()),
            insetMilli: Int((inset * 100).rounded()),
            scaleXMilli: Int((scaleX * 100).rounded()),
            scaleYMilli: Int((scaleY * 100).rounded())
        )

        if let cached = cornerTemplateCache.withLock({ $0[key] }) {
            return cached
        }

        let templatePointW = CGFloat(templateW) / scaleX
        let templatePointH = CGFloat(templateH) / scaleY
        let templateDrawableSize = CGSize(
            width: max(1, templatePointW - inset * 2),
            height: max(1, templatePointH - inset * 2)
        )
        let scale = max(scaleX, scaleY)

        var maskBytes = [UInt8](repeating: 0, count: templateW * templateH)
        let rendered: Bool = maskBytes.withUnsafeMutableBytes { buf in
            guard let base = buf.baseAddress,
                  let context = CGContext(
                      data: base,
                      width: templateW,
                      height: templateH,
                      bitsPerComponent: 8,
                      bytesPerRow: templateW,
                      space: CGColorSpaceCreateDeviceGray(),
                      bitmapInfo: CGImageAlphaInfo.none.rawValue
                  ) else {
                return false
            }
            context.translateBy(x: inset * scaleX, y: inset * scaleY)
            context.scaleBy(x: scaleX, y: scaleY)

            let layer = CALayer()
            layer.frame = CGRect(origin: .zero, size: templateDrawableSize)
            layer.backgroundColor = NSColor.white.cgColor
            layer.cornerRadius = radius
            layer.cornerCurve = .continuous
            layer.contentsScale = scale
            layer.rasterizationScale = scale
            layer.masksToBounds = true
            layer.render(in: context)
            return true
        }
        guard rendered else { return nil }

        // Measure how many pixels along the straight mid-height left/right edges are < 255.
        let midRow = (templateH / 2) * templateW
        var sideBand = 0
        let maxSideScan = min(bandX, templateW / 2)
        for x in 0..<maxSideScan {
            if maskBytes[midRow + x] < 255 || maskBytes[midRow + templateW - 1 - x] < 255 {
                sideBand = x + 1
            }
        }

        let template = CornerTemplate(
            width: templateW,
            height: templateH,
            cornerBandX: bandX,
            cornerBandY: bandY,
            bytes: maskBytes,
            sideEdgeBandX: sideBand
        )
        cornerTemplateCache.withLock { cache in
            if cache.count >= 16 {
                cache.removeAll(keepingCapacity: true)
            }
            cache[key] = template
        }
        return template
    }

    @inline(__always)
    private static func modulatePixel(_ ptr: UnsafeMutablePointer<UInt8>, mask: UInt8) {
        if mask == 255 { return }
        if mask == 0 {
            ptr[0] = 0; ptr[1] = 0; ptr[2] = 0; ptr[3] = 0
            return
        }
        let m = UInt32(mask)
        ptr[0] = UInt8((UInt32(ptr[0]) * m + 127) / 255)
        ptr[1] = UInt8((UInt32(ptr[1]) * m + 127) / 255)
        ptr[2] = UInt8((UInt32(ptr[2]) * m + 127) / 255)
        ptr[3] = UInt8((UInt32(ptr[3]) * m + 127) / 255)
    }

    private static func applyContinuousCornerMaskInPlace(
        pixels: UnsafeMutablePointer<UInt8>,
        pixelWidth: Int,
        pixelHeight: Int,
        bytesPerRow: Int,
        pointSize: CGSize,
        cornerRadiusPoints: CGFloat,
        insetPoints: CGFloat
    ) {
        guard let tmpl = cornerTemplate(
            pixelWidth: pixelWidth,
            pixelHeight: pixelHeight,
            pointSize: pointSize,
            cornerRadiusPoints: cornerRadiusPoints,
            insetPoints: insetPoints
        ) else { return }

        tmpl.bytes.withUnsafeBufferPointer { maskBuf in
            let maskBase = maskBuf.baseAddress!
            let tw = tmpl.width
            let th = tmpl.height

            // Full-size mask case (small window): direct 1:1 modulation.
            if tw == pixelWidth && th == pixelHeight {
                for y in 0..<pixelHeight {
                    let rowPtr = pixels.advanced(by: y * bytesPerRow)
                    let maskRow = maskBase.advanced(by: y * tw)
                    for x in 0..<pixelWidth {
                        let m = maskRow[x]
                        if m != 255 {
                            modulatePixel(rowPtr.advanced(by: x * 4), mask: m)
                        }
                    }
                }
                return
            }

            let bx = tmpl.cornerBandX
            let by = tmpl.cornerBandY
            let midXInTemplate = tw / 2
            let midYInTemplate = th / 2

            // Top band (rows 0 ..< by): left corner, straight top middle, right corner.
            for y in 0..<by {
                let rowPtr = pixels.advanced(by: y * bytesPerRow)
                let maskRow = maskBase.advanced(by: y * tw)
                for x in 0..<bx {
                    let m = maskRow[x]
                    if m != 255 { modulatePixel(rowPtr.advanced(by: x * 4), mask: m) }
                }
                let midMask = maskRow[midXInTemplate]
                if midMask == 0 {
                    memset(rowPtr.advanced(by: bx * 4), 0, (pixelWidth - bx * 2) * 4)
                } else if midMask < 255 {
                    for x in bx..<(pixelWidth - bx) {
                        modulatePixel(rowPtr.advanced(by: x * 4), mask: midMask)
                    }
                }
                let dstRightStart = pixelWidth - bx
                let srcRightStart = tw - bx
                for dx in 0..<bx {
                    let m = maskRow[srcRightStart + dx]
                    if m != 255 { modulatePixel(rowPtr.advanced(by: (dstRightStart + dx) * 4), mask: m) }
                }
            }

            // Bottom band (rows pixelHeight - by ..< pixelHeight).
            let bottomDstStart = pixelHeight - by
            let bottomSrcStart = th - by
            for dy in 0..<by {
                let rowPtr = pixels.advanced(by: (bottomDstStart + dy) * bytesPerRow)
                let maskRow = maskBase.advanced(by: (bottomSrcStart + dy) * tw)
                for x in 0..<bx {
                    let m = maskRow[x]
                    if m != 255 { modulatePixel(rowPtr.advanced(by: x * 4), mask: m) }
                }
                let midMask = maskRow[midXInTemplate]
                if midMask == 0 {
                    memset(rowPtr.advanced(by: bx * 4), 0, (pixelWidth - bx * 2) * 4)
                } else if midMask < 255 {
                    for x in bx..<(pixelWidth - bx) {
                        modulatePixel(rowPtr.advanced(by: x * 4), mask: midMask)
                    }
                }
                let dstRightStart = pixelWidth - bx
                let srcRightStart = tw - bx
                for dx in 0..<bx {
                    let m = maskRow[srcRightStart + dx]
                    if m != 255 { modulatePixel(rowPtr.advanced(by: (dstRightStart + dx) * 4), mask: m) }
                }
            }

            // Middle rows: ONLY touch the thin left/right inset strip (`sideEdgeBandX`, typically 1-2px)!
            let sideBand = tmpl.sideEdgeBandX
            if sideBand > 0 {
                let midMaskRow = maskBase.advanced(by: midYInTemplate * tw)
                let dstRightStart = pixelWidth - sideBand
                let srcRightStart = tw - sideBand
                for y in by..<(pixelHeight - by) {
                    let rowPtr = pixels.advanced(by: y * bytesPerRow)
                    for x in 0..<sideBand {
                        let m = midMaskRow[x]
                        if m != 255 { modulatePixel(rowPtr.advanced(by: x * 4), mask: m) }
                    }
                    for dx in 0..<sideBand {
                        let m = midMaskRow[srcRightStart + dx]
                        if m != 255 { modulatePixel(rowPtr.advanced(by: (dstRightStart + dx) * 4), mask: m) }
                    }
                }
            }
        }
    }
}
