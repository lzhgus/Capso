import AppKit
import CoreGraphics

/// Works out which standard shape the system cursor currently has.
///
/// Other apps' cursors arrive as plain images, so they are compared with AppKit's own.
@MainActor
public enum CursorShapeDetector {
    /// A cursor further than this from every standard one is unknown. The same cursor at another
    /// resolution stays below 0.03. Open and closed hands are only about 0.05 apart, so the
    /// closest match decides between known cursors, not this limit.
    private static let matchThreshold = 0.06
    private static let fingerprintSide = 16
    private static let pixelByteCount = fingerprintSide * fingerprintSide * 4 // 1024
    private static let simdChunkCount = pixelByteCount / 16 // 64
    private static let pixelNormScale = 1.0 / Double(pixelByteCount * 255)

    private struct ReferenceEntry {
        let shape: CursorShape
        let fingerprint: CursorFingerprint
    }

    private struct ImageCacheEntry {
        let image: CGImage
        let hotSpot: CGPoint
        let size: CGSize
        let shape: CursorShape
    }

    private struct CursorCacheEntry {
        let cursor: NSCursor
        let shape: CursorShape
    }

    /// Persistent 16-byte-aligned 16×16 RGBA scratch buffer & CGContext reused across uncached
    /// classifications (safe without locking because `CursorShapeDetector` is `@MainActor`).
    private static let scratchRawBuffer: UnsafeMutableRawPointer = {
        let ptr = UnsafeMutableRawPointer.allocate(
            byteCount: pixelByteCount,
            alignment: MemoryLayout<SIMD16<UInt8>>.alignment
        )
        memset(ptr, 0, pixelByteCount)
        return ptr
    }()

    private static var scratchBuffer: UnsafeMutablePointer<UInt8> {
        scratchRawBuffer.assumingMemoryBound(to: UInt8.self)
    }

    private static let scratchContext: CGContext? = {
        let ctx = CGContext(
            data: scratchRawBuffer,
            width: fingerprintSide,
            height: fingerprintSide,
            bitsPerComponent: 8,
            bytesPerRow: fingerprintSide * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )
        ctx?.interpolationQuality = .high
        return ctx
    }()

    private static var imageCache: [ImageCacheEntry] = []
    private static let maxImageCacheEntries = 16
    private static var cursorCache: [CursorCacheEntry] = []
    private static let maxCursorCacheEntries = 16
    private static var lastMatchedReferenceIndex = 0

    private static let references: [ReferenceEntry] = {
        // Without a connection to the window server, cursors have no images.
        _ = NSApplication.shared
        let cursors: [(CursorShape, NSCursor)] = [
            (.arrow, .arrow),
            // Arrows with a badge, which would otherwise be mistaken for `operationNotAllowed`.
            (.arrow, .contextualMenu), (.arrow, .dragCopy), (.arrow, .disappearingItem),
            (.iBeam, .iBeam),
            (.pointingHand, .pointingHand),
            (.openHand, .openHand),
            (.closedHand, .closedHand),
            (.crosshair, .crosshair),
            (.resizeLeftRight, .resizeLeftRight),
            (.resizeLeftRight, .columnResize),
            (.resizeLeftRight, .columnResize(directions: .left)),
            (.resizeLeftRight, .columnResize(directions: .right)),
            (.resizeLeftRight, .frameResize(position: .left, directions: .all)),
            (.resizeLeftRight, .frameResize(position: .right, directions: .all)),
            (.resizeUpDown, .resizeUpDown),
            (.resizeUpDown, .rowResize),
            (.resizeUpDown, .rowResize(directions: .up)),
            (.resizeUpDown, .rowResize(directions: .down)),
            (.resizeUpDown, .frameResize(position: .top, directions: .all)),
            (.resizeUpDown, .frameResize(position: .bottom, directions: .all)),
            (.operationNotAllowed, .operationNotAllowed),
        ]
        return cursors.compactMap { shape, cursor in
            let image = cursor.image
            guard let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil),
                  let fp = CursorFingerprint(cgImage: cgImage, hotSpot: cursor.hotSpot, size: image.size) else {
                return nil
            }
            return ReferenceEntry(shape: shape, fingerprint: fp)
        }
    }()

    /// The shape of the cursor on screen, or `nil` when the system doesn't report one.
    public static func currentShape() -> CursorShape? {
        NSCursor.currentSystem.map(classify)
    }

    static func classify(_ cursor: NSCursor) -> CursorShape {
        // Fast identity check against recent NSCursors (hotSpot and image are immutable on NSCursor).
        for idx in cursorCache.indices {
            if cursorCache[idx].cursor === cursor {
                let shape = cursorCache[idx].shape
                if idx > 0 {
                    let hit = cursorCache.remove(at: idx)
                    cursorCache.insert(hit, at: 0)
                }
                return shape
            }
        }

        let image = cursor.image
        guard let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
            return .arrow
        }
        let shape = classify(cgImage: cgImage, hotSpot: cursor.hotSpot, size: image.size)
        if cgImage.width <= 256 && cgImage.height <= 256 {
            if cursorCache.count >= maxCursorCacheEntries {
                cursorCache.removeLast()
            }
            cursorCache.insert(CursorCacheEntry(cursor: cursor, shape: shape), at: 0)
        }
        return shape
    }

    /// - Parameters:
    ///   - hotSpot: The hot spot in the units of `size`, from the top left.
    ///   - size: The cursor's size in points.
    /// - Returns: The closest standard shape, or `.arrow` when none is close.
    public static func classify(cgImage: CGImage, hotSpot: CGPoint, size: CGSize) -> CursorShape {
        guard size.width > 0, size.height > 0 else { return .arrow }

        // Fast MRU identity cache for repeated polling of the same immutable CGImage.
        for idx in imageCache.indices {
            let entry = imageCache[idx]
            if entry.image === cgImage && entry.hotSpot == hotSpot && entry.size == size {
                if idx > 0 {
                    imageCache.remove(at: idx)
                    imageCache.insert(entry, at: 0)
                }
                return entry.shape
            }
        }

        // Ensure references are initialized before reusing scratchBuffer.
        let refs = references
        guard !refs.isEmpty, let ctx = scratchContext else { return .arrow }

        if !downsampleDirectToScratch(cgImage) {
            memset(scratchBuffer, 0, pixelByteCount)
            ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: fingerprintSide, height: fingerprintSide))
        }

        let normHotX = Double(hotSpot.x / size.width)
        let normHotY = Double(hotSpot.y / size.height)
        let aspectRatio = Double(size.width / size.height)

        let shape = closestShapeFromScratch(
            refs: refs,
            normHotX: normHotX,
            normHotY: normHotY,
            aspectRatio: aspectRatio
        )

        if cgImage.width <= 256 && cgImage.height <= 256 {
            if imageCache.count >= maxImageCacheEntries {
                imageCache.removeLast()
            }
            imageCache.insert(
                ImageCacheEntry(image: cgImage, hotSpot: hotSpot, size: size, shape: shape),
                at: 0
            )
        }
        return shape
    }

    private static func closestShapeFromScratch(
        refs: [ReferenceEntry],
        normHotX: Double,
        normHotY: Double,
        aspectRatio: Double
    ) -> CursorShape {
        var bestDistance = matchThreshold.nextUp
        var bestShape: CursorShape = .arrow
        var bestIndex = -1

        let refCount = refs.count
        let startIndex = lastMatchedReferenceIndex < refCount ? lastMatchedReferenceIndex : 0

        let scratchRaw = UnsafeRawPointer(scratchBuffer)

        @inline(__always)
        func evaluate(_ index: Int) {
            let entry = refs[index]
            let fp = entry.fingerprint
            let dx = normHotX - fp.hotSpotX
            let dy = normHotY - fp.hotSpotY
            let geo = 0.5 * hypot(dx, dy) + 0.1 * abs(aspectRatio - fp.aspectRatio)
            // Branch-and-bound lower bound: skip 1024-byte pixel comparison whenever geometry alone exceeds bestDistance.
            guard geo < bestDistance else { return }

            let maxAllowedPixelDiff = Int((bestDistance - geo) * Double(pixelByteCount * 255))
            let diff = fp.pixelSAD(against: scratchRaw, earlyExitLimit: maxAllowedPixelDiff)
            if diff <= maxAllowedPixelDiff {
                let total = Double(diff) * pixelNormScale + geo
                if total < bestDistance {
                    bestDistance = total
                    bestShape = entry.shape
                    bestIndex = index
                }
            }
        }

        // Check most recently matched reference first to tighten the bound immediately.
        evaluate(startIndex)
        for i in 0..<refCount where i != startIndex {
            evaluate(i)
        }

        if bestIndex >= 0 && bestDistance <= matchThreshold {
            lastMatchedReferenceIndex = bestIndex
            return bestShape
        }
        return .arrow
    }

    /// Direct 2×2 or 4×4 box downsample into `scratchBuffer` (16×16 premultiplied RGBA) for
    /// standard 32×32 and 64×64 8-bpc 32-bpp cursor bitmaps, bypassing `CGContext.draw`.
    internal static func downsampleDirectToScratch(_ image: CGImage) -> Bool {
        let w = image.width
        let h = image.height
        guard (w == 32 && h == 32) || (w == 64 && h == 64) || (w == 16 && h == 16),
              image.bitsPerComponent == 8,
              image.bitsPerPixel == 32 else {
            return false
        }

        let alpha = image.alphaInfo
        let order = image.byteOrderInfo
        // Restrict to premultiplied alpha formats so `.noneSkip*` (whose unused alpha byte may be 0)
        // falls back to `CGContext.draw`, which materializes opaque alpha = 255.
        let isRGBA = alpha == .premultipliedLast
            && (order == .orderDefault || order == .order32Big)
        let isBGRA = alpha == .premultipliedFirst
            && order == .order32Little
        guard isRGBA || isBGRA else { return false }

        // Only bypass CGContext color conversion for DeviceRGB / sRGB images.
        // Unnamed ICC / calibrated display profiles (`cs.name == nil`) and wide-gamut
        // spaces must fall back to `CGContext.draw` unless the space is literally DeviceRGB.
        guard let cs = image.colorSpace else { return false }
        if cs != CGColorSpaceCreateDeviceRGB() {
            guard let name = cs.name, name == CGColorSpace.sRGB else { return false }
        }

        guard let cfData = image.dataProvider?.data,
              let src = CFDataGetBytePtr(cfData) else {
            return false
        }
        let rowBytes = image.bytesPerRow
        let expectedBytes = h * rowBytes
        let dataLen = CFDataGetLength(cfData)
        // Guard against cropped CGImages backed by a larger parent buffer (where pixel (0,0) is offset).
        guard dataLen == expectedBytes else { return false }

        let dst = scratchBuffer
        if w == 16 {
            for y in 0..<16 {
                let sRow = src.advanced(by: y * rowBytes)
                let dRow = dst.advanced(by: y * 64)
                if isRGBA {
                    memcpy(dRow, sRow, 64)
                } else {
                    for x in 0..<16 {
                        let o = x &* 4
                        dRow[o] = sRow[o &+ 2]
                        dRow[o &+ 1] = sRow[o &+ 1]
                        dRow[o &+ 2] = sRow[o]
                        dRow[o &+ 3] = sRow[o &+ 3]
                    }
                }
            }
            return true
        }

        let step = w >> 4 // 2 for 32x32, 4 for 64x64
        let shift = step == 2 ? 2 : 4 // /4 or /16
        let half = 1 << (shift - 1)

        if step == 2 {
            for oy in 0..<16 {
                let r0 = src.advanced(by: (oy &* 2) &* rowBytes)
                let r1 = r0.advanced(by: rowBytes)
                let dRow = dst.advanced(by: oy &* 64)
                for ox in 0..<16 {
                    let sx = ox &* 8
                    let c0 = Int(r0[sx]) &+ Int(r0[sx &+ 4]) &+ Int(r1[sx]) &+ Int(r1[sx &+ 4]) &+ 2
                    let c1 = Int(r0[sx &+ 1]) &+ Int(r0[sx &+ 5]) &+ Int(r1[sx &+ 1]) &+ Int(r1[sx &+ 5]) &+ 2
                    let c2 = Int(r0[sx &+ 2]) &+ Int(r0[sx &+ 6]) &+ Int(r1[sx &+ 2]) &+ Int(r1[sx &+ 6]) &+ 2
                    let c3 = Int(r0[sx &+ 3]) &+ Int(r0[sx &+ 7]) &+ Int(r1[sx &+ 3]) &+ Int(r1[sx &+ 7]) &+ 2
                    let dx = ox &* 4
                    if isRGBA {
                        dRow[dx] = UInt8(c0 >> 2)
                        dRow[dx &+ 1] = UInt8(c1 >> 2)
                        dRow[dx &+ 2] = UInt8(c2 >> 2)
                        dRow[dx &+ 3] = UInt8(c3 >> 2)
                    } else {
                        dRow[dx] = UInt8(c2 >> 2)
                        dRow[dx &+ 1] = UInt8(c1 >> 2)
                        dRow[dx &+ 2] = UInt8(c0 >> 2)
                        dRow[dx &+ 3] = UInt8(c3 >> 2)
                    }
                }
            }
            return true
        }

        // 4×4 box downsample for 64×64 cursors.
        for oy in 0..<16 {
            let baseY = oy &* 4
            let dRow = dst.advanced(by: oy &* 64)
            for ox in 0..<16 {
                let baseX = ox &* 16
                var c0 = half
                var c1 = half
                var c2 = half
                var c3 = half
                for dy in 0..<4 {
                    let row = src.advanced(by: (baseY &+ dy) &* rowBytes &+ baseX)
                    c0 &+= Int(row[0]) &+ Int(row[4]) &+ Int(row[8]) &+ Int(row[12])
                    c1 &+= Int(row[1]) &+ Int(row[5]) &+ Int(row[9]) &+ Int(row[13])
                    c2 &+= Int(row[2]) &+ Int(row[6]) &+ Int(row[10]) &+ Int(row[14])
                    c3 &+= Int(row[3]) &+ Int(row[7]) &+ Int(row[11]) &+ Int(row[15])
                }
                let dx = ox &* 4
                if isRGBA {
                    dRow[dx] = UInt8(c0 >> shift)
                    dRow[dx &+ 1] = UInt8(c1 >> shift)
                    dRow[dx &+ 2] = UInt8(c2 >> shift)
                    dRow[dx &+ 3] = UInt8(c3 >> shift)
                } else {
                    dRow[dx] = UInt8(c2 >> shift)
                    dRow[dx &+ 1] = UInt8(c1 >> shift)
                    dRow[dx &+ 2] = UInt8(c0 >> shift)
                    dRow[dx &+ 3] = UInt8(c3 >> shift)
                }
            }
        }
        return true
    }
}

/// A cursor reduced to a small grid, so it compares equal at any resolution or pointer size.
struct CursorFingerprint: Sendable {
    private static let side = 16
    private static let byteCount = side * side * 4 // 1024

    /// Premultiplied RGBA stored as 64 × SIMD16<UInt8> chunks for vectorized SAD.
    private let chunks: [SIMD16<UInt8>]
    let hotSpotX: Double
    let hotSpotY: Double
    let aspectRatio: Double

    init?(cgImage: CGImage, hotSpot: CGPoint, size: CGSize) {
        guard size.width > 0, size.height > 0 else { return nil }
        let side = Self.side
        var chunks = [SIMD16<UInt8>](repeating: .zero, count: Self.byteCount / 16)
        let isDrawn = chunks.withUnsafeMutableBytes { buffer in
            guard let context = CGContext(
                data: buffer.baseAddress, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side * 4,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else { return false }
            context.interpolationQuality = .high
            context.draw(cgImage, in: CGRect(x: 0, y: 0, width: side, height: side))
            return true
        }
        guard isDrawn else { return nil }
        self.chunks = chunks
        self.hotSpotX = Double(hotSpot.x / size.width)
        self.hotSpotY = Double(hotSpot.y / size.height)
        self.aspectRatio = Double(size.width / size.height)
    }

    /// Vectorized Sum of Absolute Differences against a 1024-byte raw RGBA buffer,
    /// exiting early as soon as the partial sum exceeds `earlyExitLimit`.
    @inline(__always)
    func pixelSAD(against otherRaw: UnsafeRawPointer, earlyExitLimit: Int) -> Int {
        return chunks.withUnsafeBufferPointer { buf in
            guard let base = buf.baseAddress else { return 0 }
            var total = 0
            // Process 4 blocks of 16 SIMD16<UInt8> vectors (256 bytes per block, 1024 bytes total).
            // Max per lane in 16 vectors = 16 * 255 = 4080, which safely fits in UInt16 without overflow.
            for block in 0..<4 {
                let offset = block &* 16
                var acc = SIMD16<UInt16>.zero
                for j in 0..<16 {
                    let idx = offset &+ j
                    let a = base[idx]
                    let b = otherRaw.loadUnaligned(fromByteOffset: idx &* 16, as: SIMD16<UInt8>.self)
                    let diff = pointwiseMax(a, b) &- pointwiseMin(a, b)
                    acc &+= SIMD16<UInt16>(truncatingIfNeeded: diff)
                }
                total &+= Int(acc.wrappedSum())
                if total > earlyExitLimit {
                    return total
                }
            }
            return total
        }
    }

    /// 0 for identical cursors; unrelated ones are typically above 0.1.
    func distance(to other: CursorFingerprint) -> Double {
        let diff = other.chunks.withUnsafeBytes { raw -> Int in
            guard let base = raw.baseAddress else { return 0 }
            return pixelSAD(against: base, earlyExitLimit: Int.max)
        }
        return Double(diff) / Double(Self.byteCount * 255)
            + 0.5 * hypot(hotSpotX - other.hotSpotX, hotSpotY - other.hotSpotY)
            + 0.1 * abs(aspectRatio - other.aspectRatio)
    }
}
