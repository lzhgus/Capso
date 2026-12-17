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
    private static let maxPreviewWidth = 560
    private static let maxPreviewHeight = 2400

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

    // Incremental downscaled preview buffer (bounded to maxPreviewWidth × maxPreviewHeight).
    private var previewBytes: UnsafeMutableRawPointer?
    private var previewCapacityRows = 0
    private var previewWidth = 0
    private var previewBytesPerRow = 0
    private var previewBodyHeight = 0
    private var previewScale: Double = 1.0
    private var cachedPreviewImage: CGImage?

    var totalHeight: Int {
        lock.withLock { _totalHeight }
    }

    public init() {}

    deinit {
        free(bodyBytes)
        free(previewBytes)
    }

    /// Incrementally maintained downscaled preview image (<= 560×2400 px),
    /// including the sticky footer if present. Never copies the full-resolution buffer.
    public var previewImage: CGImage? {
        lock.withLock {
            if let cachedPreviewImage {
                return cachedPreviewImage
            }
            guard previewWidth > 0, _totalHeight > 0 else { return nil }

            let previewFooterHeight = footerHeight > 0
                ? min(max(0, Self.maxPreviewHeight - previewBodyHeight), scaledPreviewRows(for: footerHeight))
                : 0
            let totalPreviewHeight = min(Self.maxPreviewHeight, previewBodyHeight + previewFooterHeight)
            guard totalPreviewHeight > 0 else { return nil }

            if previewFooterHeight > 0,
               let lastFrame,
               let footer = lastFrame.cropping(to: CGRect(
                   x: 0,
                   y: lastFrame.height - footerHeight,
                   width: lastFrame.width,
                   height: footerHeight
               )) {
                guard ensurePreviewCapacityLocked(rows: previewBodyHeight + previewFooterHeight),
                      let previewBase = previewBytes else { return nil }
                draw(
                    footer,
                    into: previewBase.advanced(by: previewBodyHeight * previewBytesPerRow),
                    width: previewWidth,
                    bytesPerRow: previewBytesPerRow,
                    height: previewFooterHeight,
                    interpolation: .low
                )
            }

            guard let previewBase = previewBytes else { return nil }
            let byteCount = totalPreviewHeight * previewBytesPerRow
            let snapshot = Data(bytes: previewBase, count: byteCount)
            guard let provider = CGDataProvider(data: snapshot as CFData),
                  let image = CGImage(
                      width: previewWidth,
                      height: totalPreviewHeight,
                      bitsPerComponent: 8,
                      bitsPerPixel: 32,
                      bytesPerRow: previewBytesPerRow,
                      space: colorSpace,
                      bitmapInfo: CGBitmapInfo(rawValue: Self.bitmapInfo),
                      provider: provider,
                      decode: nil,
                      shouldInterpolate: false,
                      intent: .defaultIntent
                  ) else {
                return nil
            }
            cachedPreviewImage = image
            return image
        }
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

            previewBodyHeight = min(previewBodyHeight, scaledPreviewRows(for: bodyHeight))
            cachedPreviewImage = nil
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

            let previousBodyHeight = bodyHeight
            bodyHeight += detectedOffset
            lastFrame = newFrame
            _totalHeight = bodyHeight + footerHeight
            cachedMergedImage = nil

            appendPreviewStripLocked(newRows: newRows, previousBodyHeight: previousBodyHeight)
            return .stitched(yOffset: detectedOffset)
        }
    }

    private func setInitialFrameLocked(_ frame: CGImage) {
        free(bodyBytes)
        bodyBytes = nil
        capacityRows = 0
        cachedMergedImage = nil

        free(previewBytes)
        previewBytes = nil
        previewCapacityRows = 0
        cachedPreviewImage = nil

        guard frame.width > 0, frame.height > 0 else {
            width = 0
            bytesPerRow = 0
            bodyHeight = 0
            footerHeight = 0
            lastFrame = nil
            _totalHeight = 0
            previewWidth = 0
            previewBytesPerRow = 0
            previewBodyHeight = 0
            previewScale = 1.0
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
            previewWidth = 0
            previewBytesPerRow = 0
            previewBodyHeight = 0
            previewScale = 1.0
            return
        }
        draw(frame, into: base, height: frame.height)

        // Initialize incremental preview buffer scaled to fit maxPreviewWidth × maxPreviewHeight.
        previewScale = min(
            1.0,
            min(
                Double(Self.maxPreviewWidth) / Double(width),
                Double(Self.maxPreviewHeight) / Double(frame.height)
            )
        )
        previewWidth = min(Self.maxPreviewWidth, max(1, Int((Double(width) * previewScale).rounded())))
        previewBytesPerRow = previewWidth * 4
        let initialPreviewHeight = min(Self.maxPreviewHeight, scaledPreviewRows(for: frame.height))
        let initialPreviewCapacity = min(Self.maxPreviewHeight, max(initialPreviewHeight * 2, 512))
        if ensurePreviewCapacityLocked(rows: initialPreviewCapacity), let previewBase = previewBytes {
            draw(
                frame,
                into: previewBase,
                width: previewWidth,
                bytesPerRow: previewBytesPerRow,
                height: initialPreviewHeight,
                interpolation: .low
            )
            previewBodyHeight = initialPreviewHeight
        } else {
            previewBodyHeight = 0
        }
    }

    private func scaledPreviewRows(for sourceRows: Int) -> Int {
        guard sourceRows > 0 else { return 0 }
        return max(1, Int((Double(sourceRows) * previewScale).rounded()))
    }

    private func appendPreviewStripLocked(newRows: CGImage, previousBodyHeight: Int) {
        cachedPreviewImage = nil
        guard previewWidth > 0, previewBytes != nil else { return }

        let projectedFooterRows = scaledPreviewRows(for: footerHeight)
        let projectedBodyRows = scaledPreviewRows(for: bodyHeight)
        if projectedBodyRows + projectedFooterRows > Self.maxPreviewHeight {
            compactPreviewLocked(previousBodyHeight: previousBodyHeight, targetTotalHeight: _totalHeight)
        }

        let footerRows = scaledPreviewRows(for: footerHeight)
        let maxBodyRows = max(1, Self.maxPreviewHeight - footerRows)
        let targetBodyRows = min(maxBodyRows, scaledPreviewRows(for: bodyHeight))
        let stripRows = targetBodyRows - previewBodyHeight
        guard stripRows > 0 else { return }

        guard ensurePreviewCapacityLocked(rows: targetBodyRows + footerRows),
              let previewBase = previewBytes else { return }
        if draw(
            newRows,
            into: previewBase.advanced(by: previewBodyHeight * previewBytesPerRow),
            width: previewWidth,
            bytesPerRow: previewBytesPerRow,
            height: stripRows,
            interpolation: .low
        ) {
            previewBodyHeight = targetBodyRows
        }
    }

    private func compactPreviewLocked(previousBodyHeight: Int, targetTotalHeight: Int) {
        guard let oldBytes = previewBytes, previewWidth > 0 else { return }

        let footerReserve = footerHeight > 0 ? 2 : 1
        let fitScale = Double(max(1, Self.maxPreviewHeight - footerReserve)) / Double(max(1, targetTotalHeight))
        let nextScale = min(previewScale * 0.5, fitScale)
        let nextWidth = min(Self.maxPreviewWidth, max(1, Int((Double(width) * nextScale).rounded())))
        let nextBytesPerRow = nextWidth * 4
        let nextFooterRows = footerHeight > 0 ? max(1, Int((Double(footerHeight) * nextScale).rounded())) : 0
        let maxBodyRows = max(1, Self.maxPreviewHeight - nextFooterRows)
        let nextOldBodyRows = previousBodyHeight > 0
            ? min(maxBodyRows, max(1, Int((Double(previousBodyHeight) * nextScale).rounded())))
            : 0
        let targetBodyRows = min(maxBodyRows, max(1, Int((Double(bodyHeight) * nextScale).rounded())))
        let nextCapacityRows = min(
            Self.maxPreviewHeight,
            max(targetBodyRows + nextFooterRows, nextOldBodyRows * 2, 512)
        )

        guard let newBuffer = malloc(nextCapacityRows * nextBytesPerRow) else { return }

        if previewBodyHeight > 0, nextOldBodyRows > 0 {
            let oldSnapshot: CGImage? = CGContext(
                data: oldBytes,
                width: previewWidth,
                height: previewBodyHeight,
                bitsPerComponent: 8,
                bytesPerRow: previewBytesPerRow,
                space: colorSpace,
                bitmapInfo: Self.bitmapInfo
            )?.makeImage()
            if let oldSnapshot {
                draw(
                    oldSnapshot,
                    into: newBuffer,
                    width: nextWidth,
                    bytesPerRow: nextBytesPerRow,
                    height: nextOldBodyRows,
                    interpolation: .low
                )
            }
        }

        free(oldBytes)
        previewBytes = newBuffer
        previewCapacityRows = nextCapacityRows
        previewWidth = nextWidth
        previewBytesPerRow = nextBytesPerRow
        previewBodyHeight = nextOldBodyRows
        previewScale = nextScale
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

    private func ensurePreviewCapacityLocked(rows requiredRows: Int) -> Bool {
        let clampedRequired = min(Self.maxPreviewHeight, requiredRows)
        guard clampedRequired > 0, previewBytesPerRow > 0 else { return false }
        if previewBytes != nil, previewCapacityRows >= clampedRequired {
            return true
        }
        let nextRows = min(Self.maxPreviewHeight, max(clampedRequired, previewCapacityRows * 2, 512))
        let nextByteCount = nextRows * previewBytesPerRow
        guard let resized = realloc(previewBytes, nextByteCount) else { return false }
        previewBytes = resized
        previewCapacityRows = nextRows
        return true
    }

    @discardableResult
    private func draw(
        _ image: CGImage,
        into destination: UnsafeMutableRawPointer,
        height: Int
    ) -> Bool {
        draw(image, into: destination, width: width, bytesPerRow: bytesPerRow, height: height)
    }

    @discardableResult
    private func draw(
        _ image: CGImage,
        into destination: UnsafeMutableRawPointer,
        width: Int,
        bytesPerRow: Int,
        height: Int,
        interpolation: CGInterpolationQuality? = nil
    ) -> Bool {
        guard width > 0, height > 0,
              let ctx = CGContext(
                  data: destination,
                  width: width,
                  height: height,
                  bitsPerComponent: 8,
                  bytesPerRow: bytesPerRow,
                  space: colorSpace,
                  bitmapInfo: Self.bitmapInfo
              ) else { return false }
        if let interpolation {
            ctx.interpolationQuality = interpolation
        }
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return true
    }
}
