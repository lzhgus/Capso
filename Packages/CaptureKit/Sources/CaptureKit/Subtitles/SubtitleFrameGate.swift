import Accelerate
import CoreGraphics
import Foundation

/// Conservative pixel-diff gate for automatic subtitle scanning.
///
/// Accepts only the cropped subtitle band, renders it into a tightly packed
/// reusable RGBA buffer (ignoring source row padding and avoiding copying the
/// parent frame's full `CGDataProvider` backing store), skips OCR when pixels
/// are identical, and periodically forces a recheck to guard against missed
/// subtitle transitions.
public struct SubtitleFrameGate: Sendable {
    public struct Evaluation: Sendable {
        public let shouldRecognize: Bool
        fileprivate let pixels: [UInt8]?
        fileprivate let width: Int
        fileprivate let height: Int
        fileprivate let wasIdentical: Bool
    }

    private static let bitmapInfo: UInt32 =
        CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue

    /// Number of consecutive identical samples before forcing an OCR recheck.
    /// Values `<= 0` disable periodic rechecks; `1` forces OCR on every frame.
    public let forceRecheckInterval: Int

    private var previousPixels: [UInt8] = []
    private var scratchPixels: [UInt8] = []
    private var lastWidth = 0
    private var lastHeight = 0
    private var consecutiveIdenticalFrames = 0

    public init(forceRecheckInterval: Int = 10) {
        self.forceRecheckInterval = forceRecheckInterval
    }

    public mutating func reset() {
        lastWidth = 0
        lastHeight = 0
        consecutiveIdenticalFrames = 0
        previousPixels.removeAll(keepingCapacity: true)
    }

    /// Seeds the gate with a subtitle band that has already been recognized so
    /// immediately following identical frames can skip redundant OCR.
    public mutating func seed(with bandCrop: CGImage) {
        guard let dimensions = rasterize(bandCrop, into: &previousPixels) else {
            reset()
            return
        }
        lastWidth = dimensions.width
        lastHeight = dimensions.height
        consecutiveIdenticalFrames = 0
    }

    /// Compares `bandCrop` against the last committed subtitle band without
    /// advancing `previousPixels`. Callers must call `commit(_:)` only after
    /// OCR, compact strip creation, and stack append have all completed so a
    /// cancelled or failed pass never suppresses the same subtitle on retry.
    public mutating func evaluate(_ bandCrop: CGImage) -> Evaluation {
        let width = bandCrop.width
        let height = bandCrop.height
        guard width > 0, height > 0 else {
            return Evaluation(shouldRecognize: true, pixels: nil, width: 0, height: 0, wasIdentical: false)
        }

        // Zero-write direct BGRA fast path: compare row-by-row directly against
        // `previousPixels` without allocating a CGContext or touching `scratchPixels`
        // when the frame is identical (90%+ of subtitle scan ticks).
        if width == lastWidth,
           height == lastHeight,
           !previousPixels.isEmpty,
           let directMatch = compareDirectBGRA(bandCrop, against: previousPixels, width: width, height: height) {
            if directMatch {
                return identicalEvaluation(width: width, height: height)
            }
        }

        guard let dimensions = rasterize(bandCrop, into: &scratchPixels) else {
            return Evaluation(
                shouldRecognize: true,
                pixels: nil,
                width: 0,
                height: 0,
                wasIdentical: false
            )
        }

        if dimensions.width == lastWidth,
           dimensions.height == lastHeight,
           previousPixels.count == scratchPixels.count,
           !previousPixels.isEmpty {
            let identical = previousPixels.withUnsafeBytes { prev in
                scratchPixels.withUnsafeBytes { curr in
                    guard let prevBase = prev.baseAddress, let currBase = curr.baseAddress else {
                        return false
                    }
                    return memcmp(prevBase, currBase, prev.count) == 0
                }
            }
            if identical {
                return identicalEvaluation(width: dimensions.width, height: dimensions.height)
            }
        }

        return Evaluation(
            shouldRecognize: true,
            pixels: scratchPixels,
            width: dimensions.width,
            height: dimensions.height,
            wasIdentical: false
        )
    }

    private mutating func identicalEvaluation(width: Int, height: Int) -> Evaluation {
        if forceRecheckInterval > 0, consecutiveIdenticalFrames + 1 >= forceRecheckInterval {
            // Defer resetting the recheck counter until commit so a
            // cancelled recheck retries on the next identical frame.
            return Evaluation(
                shouldRecognize: true,
                pixels: nil,
                width: width,
                height: height,
                wasIdentical: true
            )
        }
        consecutiveIdenticalFrames += 1
        return Evaluation(
            shouldRecognize: false,
            pixels: nil,
            width: width,
            height: height,
            wasIdentical: true
        )
    }

    /// Advances the gate baseline after an evaluation's OCR + append pipeline
    /// completes.
    public mutating func commit(_ evaluation: Evaluation) {
        guard evaluation.shouldRecognize else { return }
        if let pixels = evaluation.pixels {
            previousPixels = pixels
            lastWidth = evaluation.width
            lastHeight = evaluation.height
            consecutiveIdenticalFrames = 0
        } else if evaluation.wasIdentical {
            consecutiveIdenticalFrames = 0
        } else {
            reset()
        }
    }

    /// Single-step convenience for callers that immediately commit the frame.
    public mutating func shouldRecognize(_ bandCrop: CGImage) -> Bool {
        let evaluation = evaluate(bandCrop)
        if evaluation.shouldRecognize {
            commit(evaluation)
        }
        return evaluation.shouldRecognize
    }

    /// Returns `true`/`false` if `bandCrop` is an uncropped BGRA8888 `premultipliedFirst`
    /// buffer that can be directly compared row-by-row (ignoring trailing row padding),
    /// or `nil` when full rasterization is needed.
    private func compareDirectBGRA(
        _ bandCrop: CGImage,
        against previous: [UInt8],
        width: Int,
        height: Int
    ) -> Bool? {
        guard bandCrop.bitsPerComponent == 8,
              bandCrop.bitsPerPixel == 32,
              !bandCrop.bitmapInfo.contains(.floatComponents),
              bandCrop.bitmapInfo.contains(.byteOrder32Little),
              bandCrop.alphaInfo == .premultipliedFirst,
              bandCrop.colorSpace?.model == .rgb else {
            return nil
        }
        let tightBPR = width * 4
        guard previous.count == tightBPR * height,
              bandCrop.bytesPerRow >= tightBPR,
              let data = bandCrop.dataProvider?.data,
              CFDataGetLength(data) == bandCrop.bytesPerRow * height,
              let srcBase = CFDataGetBytePtr(data) else {
            return nil
        }
        let srcBPR = bandCrop.bytesPerRow
        return previous.withUnsafeBytes { prevRaw in
            guard let prevBase = prevRaw.baseAddress else { return false }
            if srcBPR == tightBPR {
                return memcmp(prevBase, srcBase, tightBPR * height) == 0
            }
            for r in 0..<height {
                if memcmp(prevBase.advanced(by: r * tightBPR), srcBase.advanced(by: r * srcBPR), tightBPR) != 0 {
                    return false
                }
            }
            return true
        }
    }

    private func rasterize(_ bandCrop: CGImage, into buffer: inout [UInt8]) -> (width: Int, height: Int)? {
        let width = bandCrop.width
        let height = bandCrop.height
        guard width > 0, height > 0 else { return nil }
        let (bytesPerRow, bprOverflow) = width.multipliedReportingOverflow(by: 4)
        guard !bprOverflow else { return nil }
        let (byteCount, countOverflow) = bytesPerRow.multipliedReportingOverflow(by: height)
        guard !countOverflow, byteCount > 0 else { return nil }

        if buffer.count != byteCount {
            buffer = [UInt8](repeating: 0, count: byteCount)
        }

        // Fast path: direct copy / SIMD RGBA->BGRA permute for uncropped 8-bit 32bpp RGB buffers.
        if bandCrop.bitsPerComponent == 8,
           bandCrop.bitsPerPixel == 32,
           !bandCrop.bitmapInfo.contains(.floatComponents),
           bandCrop.colorSpace?.model == .rgb,
           bandCrop.bytesPerRow >= bytesPerRow,
           let data = bandCrop.dataProvider?.data,
           CFDataGetLength(data) == bandCrop.bytesPerRow * height,
           let srcBase = CFDataGetBytePtr(data) {
            let srcBPR = bandCrop.bytesPerRow
            let isLittle = bandCrop.bitmapInfo.contains(.byteOrder32Little)
            let alphaInfo = bandCrop.alphaInfo

            if isLittle, alphaInfo == .premultipliedFirst {
                buffer.withUnsafeMutableBytes { dstRaw in
                    let dstBase = dstRaw.baseAddress!
                    if srcBPR == bytesPerRow {
                        memcpy(dstBase, srcBase, byteCount)
                    } else {
                        for r in 0..<height {
                            memcpy(dstBase.advanced(by: r * bytesPerRow), srcBase.advanced(by: r * srcBPR), bytesPerRow)
                        }
                    }
                }
                return (width, height)
            }

            if !isLittle, alphaInfo == .premultipliedLast {
                let permuted: Bool = buffer.withUnsafeMutableBytes { dstRaw in
                    var srcBuf = vImage_Buffer(
                        data: UnsafeMutableRawPointer(mutating: srcBase),
                        height: vImagePixelCount(height),
                        width: vImagePixelCount(width),
                        rowBytes: srcBPR
                    )
                    var dstBuf = vImage_Buffer(
                        data: dstRaw.baseAddress!,
                        height: vImagePixelCount(height),
                        width: vImagePixelCount(width),
                        rowBytes: bytesPerRow
                    )
                    var permuteMap: [UInt8] = [2, 1, 0, 3]
                    return vImagePermuteChannels_ARGB8888(
                        &srcBuf, &dstBuf, &permuteMap, vImage_Flags(kvImageNoFlags)
                    ) == kvImageNoError
                }
                if permuted {
                    return (width, height)
                }
            }
        }

        let colorSpace = bandCrop.colorSpace.flatMap { $0.model == .rgb ? $0 : nil }
            ?? CGColorSpaceCreateDeviceRGB()

        let drawn: Bool = buffer.withUnsafeMutableBytes { rawBuffer in
            guard let baseAddress = rawBuffer.baseAddress,
                  let context = CGContext(
                      data: baseAddress,
                      width: width,
                      height: height,
                      bitsPerComponent: 8,
                      bytesPerRow: bytesPerRow,
                      space: colorSpace,
                      bitmapInfo: Self.bitmapInfo
                  ) else {
                return false
            }
            // `.copy` overwrites every pixel (including transparent ones) without needing `clear`.
            context.setBlendMode(.copy)
            context.draw(bandCrop, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        return drawn ? (width, height) : nil
    }
}
