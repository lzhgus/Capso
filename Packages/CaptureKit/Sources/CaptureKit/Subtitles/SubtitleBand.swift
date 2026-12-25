import CoreGraphics

/// A full-width strip, measured in source pixels from the top of the video.
public struct SubtitleBand: Equatable, Sendable {
    public let frameHeight: Int
    public private(set) var rows: Range<Int>

    public init(frameHeight: Int) {
        precondition(frameHeight > 0)
        self.frameHeight = frameHeight
        self.rows = (frameHeight * 4 / 5)..<frameHeight
    }

    /// Normalized vertical bounds `[0, 1]` relative to `frameHeight`, used to preserve
    /// the subtitle strip position proportionally when resizing a screen selection.
    public var normalizedRange: ClosedRange<CGFloat> {
        let height = CGFloat(frameHeight)
        let lower = min(max(CGFloat(rows.lowerBound) / height, 0), 1)
        let upper = min(max(CGFloat(rows.upperBound) / height, lower), 1)
        return lower...upper
    }

    public init(frameHeight: Int, normalizedRange: ClosedRange<CGFloat>) {
        precondition(frameHeight > 0)
        self.frameHeight = frameHeight
        let minimum = max(1, frameHeight / 50)
        let clampedLower = min(max(normalizedRange.lowerBound, 0), 1)
        let clampedUpper = min(max(normalizedRange.upperBound, clampedLower), 1)
        var lower = Int((clampedLower * CGFloat(frameHeight)).rounded())
        var upper = Int((clampedUpper * CGFloat(frameHeight)).rounded())
        lower = min(max(0, lower), max(0, frameHeight - minimum))
        upper = min(frameHeight, max(lower + minimum, upper))
        if upper - lower < minimum {
            lower = max(0, upper - minimum)
        }
        self.rows = lower..<upper
    }

    /// Apply each drag to the band at mouse-down, so a handle can never switch mid-drag.
    public func dragged(from start: CGFloat, to end: CGFloat, previewHeight: CGFloat) -> Self {
        guard previewHeight > 0 else { return self }
        let scale = CGFloat(frameHeight) / previewHeight
        let anchor = Int((start * scale).rounded())
        let target = min(frameHeight, max(0, Int((end * scale).rounded())))
        let top = rows.lowerBound
        let bottom = rows.upperBound
        let grip = min(CGFloat(rows.count) / 3, 9 * scale)
        let minimum = max(1, frameHeight / 50)
        var band = self
        if CGFloat(abs(anchor - top)) <= grip {
            band.rows = min(target, bottom - minimum)..<bottom
        } else if CGFloat(abs(anchor - bottom)) <= grip {
            band.rows = top..<max(target, top + minimum)
        } else if rows.contains(anchor) {
            let y = min(frameHeight - rows.count, max(0, top + target - anchor))
            band.rows = y..<(y + rows.count)
        } else {
            let y = max(0, min(anchor, target, frameHeight - minimum))
            band.rows = y..<min(frameHeight, max(anchor, target, y + minimum))
        }
        return band
    }
}
