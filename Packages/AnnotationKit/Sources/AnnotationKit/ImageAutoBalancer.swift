// Packages/AnnotationKit/Sources/AnnotationKit/ImageAutoBalancer.swift
import Foundation
import CoreGraphics
import IOSurface

/// Finds the crop that evens out a screenshot's flat-colored borders.
public enum ImageAutoBalancer: Sendable {
    private static let deviceRGB = CGColorSpaceCreateDeviceRGB()

    /// Supported 32-bit interleaved pixel layouts for zero-copy border scanning.
    public enum PixelFormat: Sendable, Equatable {
        case rgba8Premultiplied
        case rgba8NoneSkipLast
        case bgra8Premultiplied
        case bgra8NoneSkipFirst

        var isRGBA: Bool {
            switch self {
            case .rgba8Premultiplied, .rgba8NoneSkipLast: true
            case .bgra8Premultiplied, .bgra8NoneSkipFirst: false
            }
        }

        var ignoreAlpha: Bool {
            switch self {
            case .rgba8NoneSkipLast, .bgra8NoneSkipFirst: true
            case .rgba8Premultiplied, .bgra8Premultiplied: false
            }
        }
    }

    /// Zero-copy border scanner operating directly on caller-owned 32-bit RGBA/BGRA
    /// pixel memory (e.g., an existing `CGContext.data`, `CVPixelBuffer`, or locked
    /// `IOSurface`) without invoking `CGDataProviderCopyData` or allocating bitmaps.
    /// Returns the balanced crop rect in top-left pixel coordinates, or `nil` when
    /// no balancing trim applies.
    public static func balancedCropRect(
        pixels: UnsafePointer<UInt8>,
        width: Int,
        height: Int,
        bytesPerRow: Int,
        pixelFormat: PixelFormat = .rgba8Premultiplied,
        tolerance: Int = 14
    ) -> CGRect? {
        guard width >= 40, height >= 40, bytesPerRow >= width * 4, tolerance >= 0 else {
            return nil
        }

        let isRGBA = pixelFormat.isRGBA
        let ignoreAlpha = pixelFormat.ignoreAlpha
        let lastRowOffset = (height - 1) &* bytesPerRow
        let lastColOffset = (width - 1) &* 4
        let c0 = 0
        let c1 = lastColOffset
        let c2 = lastRowOffset
        let c3 = lastRowOffset &+ lastColOffset

        let ch0Avg = (Int(pixels[c0]) + Int(pixels[c1]) + Int(pixels[c2]) + Int(pixels[c3])) / 4
        let ch1Avg = (Int(pixels[c0 &+ 1]) + Int(pixels[c1 &+ 1]) + Int(pixels[c2 &+ 1]) + Int(pixels[c3 &+ 1])) / 4
        let ch2Avg = (Int(pixels[c0 &+ 2]) + Int(pixels[c1 &+ 2]) + Int(pixels[c2 &+ 2]) + Int(pixels[c3 &+ 2])) / 4
        let ch3Avg = ignoreAlpha
            ? 255
            : (Int(pixels[c0 &+ 3]) + Int(pixels[c1 &+ 3]) + Int(pixels[c2 &+ 3]) + Int(pixels[c3 &+ 3])) / 4

        let matcher = BorderMatcher(
            r: ch0Avg,
            g: ch1Avg,
            b: ch2Avg,
            a: ignoreAlpha ? 128 : ch3Avg,
            tolerance: tolerance,
            alphaTolerance: ignoreAlpha ? 255 : tolerance
        )

        // Verify all 4 corners agree within tolerance before scanning rows.
        for off in [c0, c1, c2, c3] {
            let aVal: UInt8 = ignoreAlpha ? 128 : pixels[off &+ 3]
            guard matcher.matches(pixels[off], pixels[off &+ 1], pixels[off &+ 2], aVal) else {
                return nil
            }
        }

        _ = isRGBA // Matcher channels are already aligned to buffer byte order (RGBA or BGRA).
        return scanRawPixels(
            basePtr: pixels,
            width: width,
            height: height,
            bytesPerRow: bytesPerRow,
            matcher: matcher
        )
    }

    /// Zero-copy border scanner reading directly from a GPU-backed `IOSurface`
    /// under a read-only lock, avoiding `CGImage` / `CGDataProviderCopyData` copies.
    public static func balancedCropRect(
        ioSurface: IOSurfaceRef,
        pixelFormat: PixelFormat = .bgra8Premultiplied,
        tolerance: Int = 14
    ) -> CGRect? {
        let width = IOSurfaceGetWidth(ioSurface)
        let height = IOSurfaceGetHeight(ioSurface)
        let bytesPerRow = IOSurfaceGetBytesPerRow(ioSurface)
        guard width >= 40, height >= 40, bytesPerRow >= width * 4, tolerance >= 0 else {
            return nil
        }
        guard IOSurfaceLock(ioSurface, .readOnly, nil) == kIOReturnSuccess else {
            return nil
        }
        defer { IOSurfaceUnlock(ioSurface, .readOnly, nil) }
        let basePtr = IOSurfaceGetBaseAddress(ioSurface).assumingMemoryBound(to: UInt8.self)
        return balancedCropRect(
            pixels: basePtr,
            width: width,
            height: height,
            bytesPerRow: bytesPerRow,
            pixelFormat: pixelFormat,
            tolerance: tolerance
        )
    }

    /// The crop that trims every border down to the narrowest one, in pixels with a
    /// top-left origin (ready for `CGImage.cropping(to:)`). Nil when the corners don't
    /// share one color, fewer than two sides have a border, or the borders are already even.
    public static func balancedCropRect(in image: CGImage, tolerance: Int = 14) -> CGRect? {
        let w = image.width
        let h = image.height
        guard w >= 40, h >= 40, tolerance >= 0 else { return nil }

        // Fast 4-corner pre-check using a 16-byte 4×1 bitmap context before decoding
        // any interior pixels. Rejects non-bordered screenshots in ~8–20 µs.
        var cornerRGBA: (UInt32, UInt32, UInt32, UInt32) = (0, 0, 0, 0)
        let cornerOK: Bool = withUnsafeMutableBytes(of: &cornerRGBA) { raw in
            guard let cornerCtx = CGContext(
                data: raw.baseAddress,
                width: 4,
                height: 1,
                bitsPerComponent: 8,
                bytesPerRow: 16,
                space: Self.deviceRGB,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else { return false }
            cornerCtx.setBlendMode(.copy)
            let coords = [(0, 0), (w - 1, 0), (0, h - 1), (w - 1, h - 1)]
            for (idx, (cx, cy)) in coords.enumerated() {
                guard let pxImg = image.cropping(to: CGRect(x: cx, y: cy, width: 1, height: 1)) else {
                    return false
                }
                cornerCtx.draw(pxImg, in: CGRect(x: idx, y: 0, width: 1, height: 1))
            }
            return true
        }
        guard cornerOK else { return nil }

        var rAvg = 0, gAvg = 0, bAvg = 0, aAvg = 0
        let matcherOrNil: BorderMatcher? = withUnsafeBytes(of: cornerRGBA) { raw in
            let p = raw.bindMemory(to: UInt8.self)
            let r = (Int(p[0]) + Int(p[4]) + Int(p[8]) + Int(p[12])) / 4
            let g = (Int(p[1]) + Int(p[5]) + Int(p[9]) + Int(p[13])) / 4
            let b = (Int(p[2]) + Int(p[6]) + Int(p[10]) + Int(p[14])) / 4
            let a = (Int(p[3]) + Int(p[7]) + Int(p[11]) + Int(p[15])) / 4
            rAvg = r; gAvg = g; bAvg = b; aAvg = a
            let m = BorderMatcher(r: r, g: g, b: b, a: a, tolerance: tolerance)
            for idx in 0..<4 {
                let base = idx * 4
                guard m.matches(p[base], p[base + 1], p[base + 2], p[base + 3]) else {
                    return nil
                }
            }
            return m
        }
        guard let matcher = matcherOrNil else { return nil }

        // Zero-copy fast path: when `image` is already a tightly-packed 32-bit DeviceRGB
        // RGBA/BGRA bitmap whose raw corners match the rendered DeviceRGB corners byte-for-byte,
        // scan its data provider directly with SIMD16 without allocating/blitting any CGContext.
        if let directResult = scanDirectBufferIfCompatible(
            image: image,
            width: w,
            height: h,
            cornerRGBA: cornerRGBA,
            r: rAvg, g: gAvg, b: bAvg, a: aAvg,
            tolerance: tolerance
        ) {
            return directResult
        }

        // Reusable uninitialized strip buffer — avoids full-image allocation and zero-fill memset.
        var scratchPtr: UnsafeMutableRawPointer?
        var scratchCap = 0
        defer { scratchPtr?.deallocate() }

        @inline(__always)
        func decodeRect(_ rect: CGRect) -> UnsafePointer<UInt8>? {
            let rw = Int(rect.width)
            let rh = Int(rect.height)
            guard rw > 0, rh > 0, let sub = image.cropping(to: rect) else { return nil }
            let byteCount = rw * rh * 4
            if byteCount > scratchCap {
                scratchPtr?.deallocate()
                scratchPtr = UnsafeMutableRawPointer.allocate(byteCount: byteCount, alignment: 16)
                scratchCap = byteCount
            }
            guard let ptr = scratchPtr,
                  let ctx = CGContext(
                    data: ptr,
                    width: rw,
                    height: rh,
                    bitsPerComponent: 8,
                    bytesPerRow: rw * 4,
                    space: Self.deviceRGB,
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                  ) else { return nil }
            ctx.setBlendMode(.copy)
            ctx.draw(sub, in: CGRect(x: 0, y: 0, width: rw, height: rh))
            return UnsafePointer(ptr.assumingMemoryBound(to: UInt8.self))
        }

        // Step 1: Scan top border in growing horizontal strips (128 -> 256 -> 512 rows).
        var top = h
        var leftUpper = w
        var rightUpper = w
        do {
            var y = 0
            var stripHeight = 128
            while y < h {
                let rh = min(stripHeight, h - y)
                guard let basePtr = decodeRect(CGRect(x: 0, y: y, width: w, height: rh)) else {
                    return nil
                }
                let strideBytes = w * 4
                var found = false
                for localY in 0..<rh {
                    let rowPtr = basePtr.advanced(by: localY * strideBytes)
                    if let xLeft = matcher.firstMismatch(in: rowPtr, startX: 0, endX: w) {
                        top = y + localY
                        leftUpper = xLeft
                        if let xRight = matcher.lastMismatch(in: rowPtr, startX: xLeft, endX: w) {
                            rightUpper = w - 1 - xRight
                        }
                        found = true
                        break
                    }
                }
                if found { break }
                y += rh
                stripHeight = min(stripHeight * 2, 512)
            }
        }
        guard top < h else { return nil }

        // Step 2: Scan bottom border in growing horizontal strips from the bottom up.
        var bottom = h
        do {
            var scanned = 0
            var stripHeight = 128
            let maxScan = h - top
            while scanned < maxScan {
                let rh = min(stripHeight, maxScan - scanned)
                let stripY = h - scanned - rh
                guard let basePtr = decodeRect(CGRect(x: 0, y: stripY, width: w, height: rh)) else {
                    return nil
                }
                let strideBytes = w * 4
                var found = false
                for localY in stride(from: rh - 1, through: 0, by: -1) {
                    let rowPtr = basePtr.advanced(by: localY * strideBytes)
                    if let xLeft = matcher.firstMismatch(in: rowPtr, startX: 0, endX: w) {
                        bottom = h - 1 - (stripY + localY)
                        if xLeft < leftUpper { leftUpper = xLeft }
                        if let xRight = matcher.lastMismatch(in: rowPtr, startX: xLeft, endX: w) {
                            let rDist = w - 1 - xRight
                            if rDist < rightUpper { rightUpper = rDist }
                        }
                        found = true
                        break
                    }
                }
                if found { break }
                scanned += rh
                stripHeight = min(stripHeight * 2, 512)
            }
        }

        guard h - top - bottom >= 20 else { return nil }

        // Step 3: When leftUpper or rightUpper is wide (>128px), probe midpoint row
        // to tighten bounds before decoding vertical strips.
        let innerStart = top + 1
        let innerEnd = h - bottom - 1
        let innerCount = innerEnd - innerStart
        if innerCount > 0 && (leftUpper > 128 || rightUpper > 128) {
            let py = innerStart + innerCount / 2
            guard let rowPtr = decodeRect(CGRect(x: 0, y: py, width: w, height: 1)) else {
                return nil
            }
            if leftUpper > 0, let xLeft = matcher.firstMismatch(in: rowPtr, startX: 0, endX: leftUpper) {
                leftUpper = xLeft
            }
            if rightUpper > 0 {
                let rightStart = w - rightUpper
                if let xRight = matcher.lastMismatch(in: rowPtr, startX: rightStart, endX: w) {
                    rightUpper = w - 1 - xRight
                }
            }
        }

        // Step 4: Exact left border scan over columns 0..<leftUpper (row-major, SIMD16).
        // Decode in one pass when small (<= 1M pixels), otherwise in 512-row chunks.
        var left = leftUpper
        if left > 0 && innerCount > 0 {
            let chunkRows = (left * innerCount <= 1_048_576) ? innerCount : 512
            var y = innerStart
            while y < innerEnd && left > 0 {
                let rh = min(chunkRows, innerEnd - y)
                let stripW = left
                guard let basePtr = decodeRect(CGRect(x: 0, y: y, width: stripW, height: rh)) else {
                    return nil
                }
                let strideBytes = stripW * 4
                for localY in 0..<rh {
                    let rowPtr = basePtr.advanced(by: localY * strideBytes)
                    if let xLeft = matcher.firstMismatch(in: rowPtr, startX: 0, endX: left) {
                        left = xLeft
                        if left == 0 { break }
                    }
                }
                y += rh
            }
        }

        // Step 5: Exact right border scan over columns (w - rightUpper)..<w (row-major, SIMD16).
        var right = rightUpper
        if right > 0 && innerCount > 0 {
            let chunkRows = (right * innerCount <= 1_048_576) ? innerCount : 512
            var y = innerStart
            while y < innerEnd && right > 0 {
                let rh = min(chunkRows, innerEnd - y)
                let stripW = right
                let stripX = w - stripW
                guard let basePtr = decodeRect(CGRect(x: stripX, y: y, width: stripW, height: rh)) else {
                    return nil
                }
                let strideBytes = stripW * 4
                for localY in 0..<rh {
                    let rowPtr = basePtr.advanced(by: localY * strideBytes)
                    let scanStart = stripW - right
                    if let localX = matcher.lastMismatch(in: rowPtr, startX: scanStart, endX: stripW) {
                        right = stripW - 1 - localX
                        if right == 0 { break }
                    }
                }
                y += rh
            }
        }

        guard w - left - right >= 20, h - top - bottom >= 20 else { return nil }
        let nonZeroCount = (top > 0 ? 1 : 0) + (bottom > 0 ? 1 : 0) + (left > 0 ? 1 : 0) + (right > 0 ? 1 : 0)
        guard nonZeroCount >= 2 else { return nil }
        let target = min(min(top, bottom), min(left, right))
        guard top > target || bottom > target || left > target || right > target else { return nil }

        return CGRect(
            x: left - target,
            y: top - target,
            width: w - left - right + target * 2,
            height: h - top - bottom + target * 2
        )
    }

    /// Grows `rect` to keep every annotation visible within `limit`, all in image coordinates.
    public static func expand(_ rect: CGRect, toInclude objects: [any AnnotationObject], within limit: CGRect) -> CGRect {
        objects.reduce(rect) { result, object in
            // These report their bounds without the stroke, which is centered on the edge.
            let overhang = object is RectangleObject || object is EllipseObject ? object.style.lineWidth / 2 : 0
            let drawn = object.bounds.insetBy(dx: -overhang, dy: -overhang)
            guard drawn.intersects(limit), !rect.contains(drawn.intersection(limit)) else { return result }
            let margin = AnnotationRenderer.canvasMargin
            return result.union(drawn.insetBy(dx: -margin, dy: -margin).integral)
        }
        .intersection(limit)
    }

    /// Returns `Optional<CGRect?>.some(result)` when the direct-buffer fast path handled `image`,
    /// or `nil` when `image` needs color-space/layout conversion via the strip fallback.
    private static func scanDirectBufferIfCompatible(
        image: CGImage,
        width w: Int,
        height h: Int,
        cornerRGBA: (UInt32, UInt32, UInt32, UInt32),
        r: Int, g: Int, b: Int, a: Int,
        tolerance: Int
    ) -> CGRect?? {
        let rowBytes = image.bytesPerRow
        guard image.bitsPerComponent == 8,
              image.bitsPerPixel == 32,
              rowBytes >= w * 4,
              image.colorSpace == Self.deviceRGB else {
            return nil
        }

        let bitmapInfo = image.bitmapInfo
        let alphaInfo = image.alphaInfo
        let byteOrder = bitmapInfo.intersection(.byteOrderMask)
        let isRGBA: Bool
        let ignoreAlpha: Bool
        if (byteOrder == [] || byteOrder == .byteOrder32Big)
            && (alphaInfo == .premultipliedLast || alphaInfo == .noneSkipLast) {
            isRGBA = true
            ignoreAlpha = (alphaInfo == .noneSkipLast)
        } else if byteOrder == .byteOrder32Little
            && (alphaInfo == .premultipliedFirst || alphaInfo == .noneSkipFirst) {
            isRGBA = false
            ignoreAlpha = (alphaInfo == .noneSkipFirst)
        } else {
            return nil
        }

        let minRequiredBytes = (h - 1) * rowBytes + w * 4
        guard let cfData = image.dataProvider?.data,
              CFDataGetLength(cfData) >= minRequiredBytes,
              let basePtr = CFDataGetBytePtr(cfData) else {
            return nil
        }

        // Cross-check all 4 corners against the CGContext-rendered DeviceRGB corners
        // to guarantee exact pixel-order and origin parity.
        let lastRow = (h - 1) * rowBytes
        let lastCol = (w - 1) * 4
        let cornerOffsets = [0, lastCol, lastRow, lastRow + lastCol]
        let cornersMatch: Bool = withUnsafeBytes(of: cornerRGBA) { raw in
            let expected = raw.bindMemory(to: UInt8.self)
            for idx in 0..<4 {
                let off = cornerOffsets[idx]
                let e = idx * 4
                let dr = isRGBA ? basePtr[off] : basePtr[off + 2]
                let dg = basePtr[off + 1]
                let db = isRGBA ? basePtr[off + 2] : basePtr[off]
                let da: UInt8 = ignoreAlpha ? 255 : basePtr[off + 3]
                if dr != expected[e] || dg != expected[e + 1] || db != expected[e + 2] || da != expected[e + 3] {
                    return false
                }
            }
            return true
        }
        guard cornersMatch else { return nil }

        // Build matcher in the buffer's native byte order (RGBA or BGRA).
        let directMatcher = isRGBA
            ? BorderMatcher(r: r, g: g, b: b, a: ignoreAlpha ? 128 : a, tolerance: tolerance, alphaTolerance: ignoreAlpha ? 255 : tolerance)
            : BorderMatcher(r: b, g: g, b: r, a: ignoreAlpha ? 128 : a, tolerance: tolerance, alphaTolerance: ignoreAlpha ? 255 : tolerance)

        return .some(scanRawPixels(
            basePtr: basePtr,
            width: w,
            height: h,
            bytesPerRow: rowBytes,
            matcher: directMatcher
        ))
    }

    private static func scanRawPixels(
        basePtr: UnsafePointer<UInt8>,
        width w: Int,
        height h: Int,
        bytesPerRow strideBytes: Int,
        matcher directMatcher: BorderMatcher
    ) -> CGRect? {
        var top = h
        var left = w
        var right = w
        for y in 0..<h {
            let rowPtr = basePtr.advanced(by: y &* strideBytes)
            if let xLeft = directMatcher.firstMismatch(in: rowPtr, startX: 0, endX: w) {
                top = y
                left = xLeft
                if let xRight = directMatcher.lastMismatch(in: rowPtr, startX: xLeft, endX: w) {
                    right = w - 1 - xRight
                }
                break
            }
        }
        guard top < h else { return nil }

        var bottom = h
        for y in stride(from: h - 1, through: top, by: -1) {
            let rowPtr = basePtr.advanced(by: y &* strideBytes)
            if let xLeft = directMatcher.firstMismatch(in: rowPtr, startX: 0, endX: w) {
                bottom = h - 1 - y
                if xLeft < left { left = xLeft }
                if let xRight = directMatcher.lastMismatch(in: rowPtr, startX: xLeft, endX: w) {
                    let rDist = w - 1 - xRight
                    if rDist < right { right = rDist }
                }
                break
            }
        }
        guard h - top - bottom >= 20 else { return nil }

        // Row-major shrinking-bounds scan of left and right borders only (never touches interior).
        let innerStart = top + 1
        let innerEnd = h - bottom - 1
        if innerStart < innerEnd && (left > 0 || right > 0) {
            for y in innerStart..<innerEnd {
                let rowPtr = basePtr.advanced(by: y &* strideBytes)
                if left > 0, let xLeft = directMatcher.firstMismatch(in: rowPtr, startX: 0, endX: left) {
                    left = xLeft
                }
                if right > 0 {
                    let rStart = w - right
                    if let xRight = directMatcher.lastMismatch(in: rowPtr, startX: rStart, endX: w) {
                        right = w - 1 - xRight
                    }
                }
                if left == 0 && right == 0 { break }
            }
        }

        guard w - left - right >= 20, h - top - bottom >= 20 else { return nil }
        let nonZeroCount = (top > 0 ? 1 : 0) + (bottom > 0 ? 1 : 0) + (left > 0 ? 1 : 0) + (right > 0 ? 1 : 0)
        guard nonZeroCount >= 2 else { return nil }
        let target = min(min(top, bottom), min(left, right))
        guard top > target || bottom > target || left > target || right > target else { return nil }

        return CGRect(
            x: left - target,
            y: top - target,
            width: w - left - right + target * 2,
            height: h - top - bottom + target * 2
        )
    }

    private struct BorderMatcher {
        let lowR: UInt8, highR: UInt8
        let lowG: UInt8, highG: UInt8
        let lowB: UInt8, highB: UInt8
        let lowA: UInt8, highA: UInt8
        let refVec: SIMD16<UInt8>
        let lowVec: SIMD16<UInt8>
        let highVec: SIMD16<UInt8>

        init(r: Int, g: Int, b: Int, a: Int, tolerance: Int, alphaTolerance: Int? = nil) {
            let aTol = alphaTolerance ?? tolerance
            let lR = UInt8(max(0, r - tolerance))
            let hR = UInt8(min(255, r + tolerance))
            let lG = UInt8(max(0, g - tolerance))
            let hG = UInt8(min(255, g + tolerance))
            let lB = UInt8(max(0, b - tolerance))
            let hB = UInt8(min(255, b + tolerance))
            let lA = UInt8(max(0, a - aTol))
            let hA = UInt8(min(255, a + aTol))
            self.lowR = lR; self.highR = hR
            self.lowG = lG; self.highG = hG
            self.lowB = lB; self.highB = hB
            self.lowA = lA; self.highA = hA
            let uR = UInt8(r), uG = UInt8(g), uB = UInt8(b), uA = UInt8(a)
            self.refVec = SIMD16<UInt8>(
                uR, uG, uB, uA, uR, uG, uB, uA,
                uR, uG, uB, uA, uR, uG, uB, uA
            )
            self.lowVec = SIMD16<UInt8>(
                lR, lG, lB, lA, lR, lG, lB, lA,
                lR, lG, lB, lA, lR, lG, lB, lA
            )
            self.highVec = SIMD16<UInt8>(
                hR, hG, hB, hA, hR, hG, hB, hA,
                hR, hG, hB, hA, hR, hG, hB, hA
            )
        }

        @inline(__always)
        func matches(_ r: UInt8, _ g: UInt8, _ b: UInt8, _ a: UInt8) -> Bool {
            r >= lowR && r <= highR
                && g >= lowG && g <= highG
                && b >= lowB && b <= highB
                && a >= lowA && a <= highA
        }

        @inline(__always)
        func matchesAt(_ rowPtr: UnsafePointer<UInt8>, x: Int) -> Bool {
            let off = x &* 4
            return matches(rowPtr[off], rowPtr[off &+ 1], rowPtr[off &+ 2], rowPtr[off &+ 3])
        }

        @inline(__always)
        private func load4Pixels(_ rowPtr: UnsafePointer<UInt8>, x: Int) -> SIMD16<UInt8> {
            let raw = UnsafeRawPointer(rowPtr.advanced(by: x &* 4))
            return raw.loadUnaligned(as: SIMD16<UInt8>.self)
        }

        @inline(__always)
        private func matches4(_ v: SIMD16<UInt8>) -> Bool {
            if v == refVec { return true }
            return all((v .>= lowVec) .& (v .<= highVec))
        }

        func firstMismatch(in rowPtr: UnsafePointer<UInt8>, startX: Int, endX: Int) -> Int? {
            var x = startX
            // Unrolled 64-byte (16-pixel / 1 Apple Silicon cache-line) exact-match fast skip.
            let simd16End = endX &- 16
            while x <= simd16End {
                let v0 = load4Pixels(rowPtr, x: x)
                let v1 = load4Pixels(rowPtr, x: x &+ 4)
                let v2 = load4Pixels(rowPtr, x: x &+ 8)
                let v3 = load4Pixels(rowPtr, x: x &+ 12)
                let diff = (v0 ^ refVec) | (v1 ^ refVec) | (v2 ^ refVec) | (v3 ^ refVec)
                if diff == .zero {
                    x &+= 16
                    continue
                }
                if !matches4(v0) {
                    for dx in 0..<4 where !matchesAt(rowPtr, x: x &+ dx) { return x &+ dx }
                }
                if !matches4(v1) {
                    for dx in 4..<8 where !matchesAt(rowPtr, x: x &+ dx) { return x &+ dx }
                }
                if !matches4(v2) {
                    for dx in 8..<12 where !matchesAt(rowPtr, x: x &+ dx) { return x &+ dx }
                }
                if !matches4(v3) {
                    for dx in 12..<16 where !matchesAt(rowPtr, x: x &+ dx) { return x &+ dx }
                }
                x &+= 16
            }
            let simdEnd = endX &- 4
            while x <= simdEnd {
                if !matches4(load4Pixels(rowPtr, x: x)) {
                    for dx in 0..<4 where !matchesAt(rowPtr, x: x &+ dx) {
                        return x &+ dx
                    }
                }
                x &+= 4
            }
            while x < endX {
                if !matchesAt(rowPtr, x: x) { return x }
                x &+= 1
            }
            return nil
        }

        func lastMismatch(in rowPtr: UnsafePointer<UInt8>, startX: Int, endX: Int) -> Int? {
            var x = endX
            let simd16Limit = startX &+ 16
            while x >= simd16Limit {
                let base = x &- 16
                let v3 = load4Pixels(rowPtr, x: base &+ 12)
                let v2 = load4Pixels(rowPtr, x: base &+ 8)
                let v1 = load4Pixels(rowPtr, x: base &+ 4)
                let v0 = load4Pixels(rowPtr, x: base)
                let diff = (v0 ^ refVec) | (v1 ^ refVec) | (v2 ^ refVec) | (v3 ^ refVec)
                if diff == .zero {
                    x = base
                    continue
                }
                if !matches4(v3) {
                    for dx in stride(from: 15, through: 12, by: -1) where !matchesAt(rowPtr, x: base &+ dx) { return base &+ dx }
                }
                if !matches4(v2) {
                    for dx in stride(from: 11, through: 8, by: -1) where !matchesAt(rowPtr, x: base &+ dx) { return base &+ dx }
                }
                if !matches4(v1) {
                    for dx in stride(from: 7, through: 4, by: -1) where !matchesAt(rowPtr, x: base &+ dx) { return base &+ dx }
                }
                if !matches4(v0) {
                    for dx in stride(from: 3, through: 0, by: -1) where !matchesAt(rowPtr, x: base &+ dx) { return base &+ dx }
                }
                x = base
            }
            let simdLimit = startX &+ 4
            while x >= simdLimit {
                let base = x &- 4
                if !matches4(load4Pixels(rowPtr, x: base)) {
                    for dx in stride(from: 3, through: 0, by: -1) where !matchesAt(rowPtr, x: base &+ dx) {
                        return base &+ dx
                    }
                }
                x = base
            }
            while x > startX {
                x &-= 1
                if !matchesAt(rowPtr, x: x) { return x }
            }
            return nil
        }
    }
}
