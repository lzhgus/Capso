// Packages/CaptureKit/Sources/CaptureKit/Scrolling/ScrollStitcher.swift
import CoreGraphics
import Foundation

public enum StitchResult: Sendable {
    case stitched(yOffset: Int)
    case noChange
    case reversedScroll
    case alignmentFailed
}

/// Incrementally stitches captured frames into a single tall image.
/// The offset is detected externally (by ScrollCaptureController via Vision)
/// and passed in. This class only handles the pixel compositing.
///
/// Rows inside a sticky footer are never appended while scrolling; the most
/// recent frame's footer is added once at the bottom of `mergedImage`.
public final class ScrollStitcher: @unchecked Sendable {
    private static let bitmapInfo: UInt32 =
        CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue

    private let lock = NSLock()
    private var bodyBytes: UnsafeMutableRawPointer?
    private var capacityRows = 0
    private var width = 0
    private var bytesPerRow = 0
    private var bodyHeight = 0
    private var footerHeight = 0
    private var colorSpace: CGColorSpace = CGColorSpaceCreateDeviceRGB()
    private var lastFrame: CGImage?
    private var cachedMergedImage: CGImage?
    private var _totalHeight = 0

    var totalHeight: Int {
        lock.withLock { _totalHeight }
    }

    public init() {}

    deinit {
        free(bodyBytes)
    }

    /// The stitched page including the sticky footer, if any.
    var mergedImage: CGImage? {
        lock.withLock {
            if let cachedMergedImage {
                return cachedMergedImage
            }
            guard width > 0, _totalHeight > 0 else { return nil }

            if footerHeight > 0,
               let lastFrame,
               let footer = lastFrame.cropping(to: CGRect(
                   x: 0,
                   y: lastFrame.height - footerHeight,
                   width: lastFrame.width,
                   height: footerHeight
               )) {
                guard ensureCapacityLocked(rows: bodyHeight + footerHeight),
                      let base = bodyBytes else { return nil }
                draw(footer, into: base.advanced(by: bodyHeight * bytesPerRow), height: footerHeight)
            }

            guard let base = bodyBytes else { return nil }
            let byteCount = _totalHeight * bytesPerRow
            let snapshot = Data(bytes: base, count: byteCount)
            guard let provider = CGDataProvider(data: snapshot as CFData),
                  let image = CGImage(
                      width: width,
                      height: _totalHeight,
                      bitsPerComponent: 8,
                      bitsPerPixel: 32,
                      bytesPerRow: bytesPerRow,
                      space: colorSpace,
                      bitmapInfo: CGBitmapInfo(rawValue: Self.bitmapInfo),
                      provider: provider,
                      decode: nil,
                      shouldInterpolate: false,
                      intent: .defaultIntent
                  ) else {
                return nil
            }
            cachedMergedImage = image
            return image
        }
    }

    public func setInitialFrame(_ frame: CGImage) {
        lock.withLock {
            setInitialFrameLocked(frame)
        }
    }

    /// Excludes the bottom `height` rows of every frame from the stitched body.
    func setFooterHeight(_ height: Int) {
        lock.withLock {
            guard bodyBytes != nil, height > 0, height < bodyHeight else { return }
            footerHeight = height
            bodyHeight -= height
            _totalHeight = bodyHeight + footerHeight
            cachedMergedImage = nil
        }
    }

    /// Stitch a new frame that is scrolled `detectedOffset` pixel rows further down.
    public func stitch(newFrame: CGImage, detectedOffset: Int) -> StitchResult {
        lock.withLock {
            guard bodyBytes != nil else {
                setInitialFrameLocked(newFrame)
                return .stitched(yOffset: 0)
            }
            guard detectedOffset > 0 else { return detectedOffset < 0 ? .reversedScroll : .noChange }

            let contentBottom = newFrame.height - footerHeight
            guard detectedOffset < contentBottom,
                  let newRows = newFrame.cropping(to: CGRect(
                      x: 0, y: contentBottom - detectedOffset,
                      width: newFrame.width, height: detectedOffset
                  )),
                  ensureCapacityLocked(rows: bodyHeight + detectedOffset + footerHeight),
                  let base = bodyBytes else {
                return .alignmentFailed
            }

            guard draw(newRows, into: base.advanced(by: bodyHeight * bytesPerRow), height: detectedOffset) else {
                return .alignmentFailed
            }

            bodyHeight += detectedOffset
            lastFrame = newFrame
            _totalHeight = bodyHeight + footerHeight
            cachedMergedImage = nil
            return .stitched(yOffset: detectedOffset)
        }
    }

    private func setInitialFrameLocked(_ frame: CGImage) {
        free(bodyBytes)
        bodyBytes = nil
        capacityRows = 0
        cachedMergedImage = nil

        guard frame.width > 0, frame.height > 0 else {
            width = 0
            bytesPerRow = 0
            bodyHeight = 0
            footerHeight = 0
            lastFrame = nil
            _totalHeight = 0
            return
        }

        width = frame.width
        bytesPerRow = width * 4
        colorSpace = frame.colorSpace.flatMap { $0.model == .rgb ? $0 : nil } ?? CGColorSpaceCreateDeviceRGB()
        footerHeight = 0
        bodyHeight = frame.height
        lastFrame = frame
        _totalHeight = frame.height

        let initialRows = max(frame.height * 2, 1024)
        guard ensureCapacityLocked(rows: initialRows), let base = bodyBytes else {
            bodyHeight = 0
            _totalHeight = 0
            return
        }
        draw(frame, into: base, height: frame.height)
    }

    private func ensureCapacityLocked(rows requiredRows: Int) -> Bool {
        guard requiredRows > 0, bytesPerRow > 0 else { return false }
        if bodyBytes != nil, capacityRows >= requiredRows {
            return true
        }
        let nextRows = max(requiredRows, capacityRows * 2, 1024)
        let nextByteCount = nextRows * bytesPerRow
        guard let resized = realloc(bodyBytes, nextByteCount) else { return false }
        bodyBytes = resized
        capacityRows = nextRows
        return true
    }

    @discardableResult
    private func draw(_ image: CGImage, into destination: UnsafeMutableRawPointer, height: Int) -> Bool {
        guard let ctx = CGContext(
            data: destination,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: bytesPerRow,
            space: colorSpace,
            bitmapInfo: Self.bitmapInfo
        ) else { return false }
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return true
    }
}
