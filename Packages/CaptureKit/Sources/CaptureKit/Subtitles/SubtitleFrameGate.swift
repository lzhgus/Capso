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
                if forceRecheckInterval > 0, consecutiveIdenticalFrames + 1 >= forceRecheckInterval {
                    // Defer resetting the recheck counter until commit so a
                    // cancelled recheck retries on the next identical frame.
                    return Evaluation(
                        shouldRecognize: true,
                        pixels: nil,
                        width: dimensions.width,
                        height: dimensions.height,
                        wasIdentical: true
                    )
                }
                consecutiveIdenticalFrames += 1
                return Evaluation(
                    shouldRecognize: false,
                    pixels: nil,
                    width: dimensions.width,
                    height: dimensions.height,
                    wasIdentical: true
                )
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
            // Clear first so transparent regions are deterministic across buffer reuses.
            context.clear(CGRect(x: 0, y: 0, width: width, height: height))
            context.draw(bandCrop, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        return drawn ? (width, height) : nil
    }
}
