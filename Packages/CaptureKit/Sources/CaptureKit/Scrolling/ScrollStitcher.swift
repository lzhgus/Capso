// Packages/CaptureKit/Sources/CaptureKit/Scrolling/ScrollStitcher.swift
import Accelerate
import CoreGraphics
import CoreVideo
import Foundation

public enum StitchResult: Sendable {
    case stitched(yOffset: Int)
    case noChange
    case reversedScroll
    case alignmentFailed
    case limitReached
}

/// Incrementally stitches captured frames into a single tall image.
/// The offset is detected externally (by ScrollCaptureController via Vision)
/// and passed in. This class only handles the pixel compositing.
///
/// Rows inside a sticky footer are never appended while scrolling; the most
/// recent frame's footer is added once at the bottom in `finish()`.
public final class ScrollStitcher: @unchecked Sendable {
    public static let defaultMaxHeight = 30_000
    public static let defaultMaxPixels = 64_000_000
    public static let defaultMaxBitmapBytes = 256 * 1024 * 1024

    private static let bitmapInfo: UInt32 =
        CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
    private static let maxPreviewWidth = 560
    private static let maxPreviewHeight = 2400

    private final class ReleaseCallbackBox: @unchecked Sendable {
        let onRelease: @Sendable () -> Void
        init(_ onRelease: @escaping @Sendable () -> Void) {
            self.onRelease = onRelease
        }
    }

    private static let releaseBodyBuffer: CGDataProviderReleaseDataCallback = { info, data, _ in
        free(UnsafeMutableRawPointer(mutating: data))
        if let info {
            Unmanaged<ReleaseCallbackBox>.fromOpaque(info).takeRetainedValue().onRelease()
        }
    }

    private let lock = NSLock()
    private let maxHeight: Int
    private let maxPixels: Int
    private let maxBitmapBytes: Int
    private var _effectiveMaxHeight = 0
    private var isFinished = false
    private var bodyBytes: UnsafeMutableRawPointer?
    private var capacityRows = 0
    private var width = 0
    private var bytesPerRow = 0
    private var bodyHeight = 0
    private var footerHeight = 0
    private var colorSpace: CGColorSpace = CGColorSpaceCreateDeviceRGB()
    private var lastFrame: CGImage?
    private var footerBytes: UnsafeMutableRawPointer?
    private var footerCapacityBytes = 0
    private var hasRawFooterBytes = false
    private var _totalHeight = 0

    // Incremental downscaled preview buffer (bounded to maxPreviewWidth × maxPreviewHeight).
    private var previewBytes: UnsafeMutableRawPointer?
    private var previewCapacityRows = 0
    private var previewWidth = 0
    private var previewBytesPerRow = 0
    private var previewBodyHeight = 0
    private var previewScale: Double = 1.0
    private var cachedPreviewImage: CGImage?
    private var cachedScaleXMap: [Int] = []
    private var cachedScaleXSrcWidth = 0
    private var cachedScaleXDstWidth = 0

    /// Test hook invoked when the zero-copy buffer handed to `finish()`'s
    /// `CGDataProvider` is released by CoreGraphics.
    internal var onBodyBufferReleased: (@Sendable () -> Void)?

    /// Test seam for `CGDataProvider` construction in `finish()` so failure
    /// recovery after in-place `realloc` shrinking can be exercised directly.
    internal var makeBodyDataProvider: (
        _ info: UnsafeMutableRawPointer?,
        _ data: UnsafeRawPointer,
        _ size: Int,
        _ releaseData: @escaping CGDataProviderReleaseDataCallback
    ) -> CGDataProvider? = { info, data, size, releaseData in
        CGDataProvider(dataInfo: info, data: data, size: size, releaseData: releaseData)
    }

    var totalHeight: Int {
        lock.withLock { _totalHeight }
    }

    public var effectiveMaxHeight: Int {
        lock.withLock { _effectiveMaxHeight }
    }

    internal var allocatedBodyCapacityRowsForTesting: Int {
        lock.withLock { capacityRows }
    }

    internal var hasLiveBodyBufferForTesting: Bool {
        lock.withLock { bodyBytes != nil }
    }

    public init(
        maxHeight: Int = defaultMaxHeight,
        maxPixels: Int = defaultMaxPixels,
        maxBitmapBytes: Int = defaultMaxBitmapBytes
    ) {
        self.maxHeight = max(0, maxHeight)
        self.maxPixels = max(0, maxPixels)
        self.maxBitmapBytes = max(0, maxBitmapBytes)
    }

    deinit {
        free(bodyBytes)
        free(previewBytes)
        free(footerBytes)
    }

    /// Incrementally maintained downscaled preview image (<= 560×2400 px),
    /// including the sticky footer if present. Never copies the full-resolution buffer.
    public var previewImage: CGImage? {
        lock.withLock {
            if let cachedPreviewImage {
                return cachedPreviewImage
            }
            guard let image = buildPreviewImageLocked() else { return nil }
            cachedPreviewImage = image
            return image
        }
    }

    private func buildPreviewImageLocked() -> CGImage? {
        guard previewWidth > 0, _totalHeight > 0, previewBytes != nil else { return nil }

        let previewFooterHeight = footerHeight > 0
            ? min(max(0, Self.maxPreviewHeight - previewBodyHeight), scaledPreviewRows(for: footerHeight))
            : 0
        let totalPreviewHeight = min(Self.maxPreviewHeight, previewBodyHeight + previewFooterHeight)
        guard totalPreviewHeight > 0 else { return nil }

        if previewFooterHeight > 0 {
            guard ensurePreviewCapacityLocked(rows: previewBodyHeight + previewFooterHeight),
                  let previewBase = previewBytes else { return nil }
            let previewFooterDst = previewBase.advanced(by: previewBodyHeight * previewBytesPerRow)
            if hasRawFooterBytes, let footerBase = footerBytes {
                guard scaleBGRA(
                    src: footerBase,
                    srcWidth: width,
                    srcHeight: footerHeight,
                    srcBytesPerRow: bytesPerRow,
                    dst: previewFooterDst,
                    dstWidth: previewWidth,
                    dstHeight: previewFooterHeight,
                    dstBytesPerRow: previewBytesPerRow
                ) else { return nil }
            } else {
                guard let footer = croppedFooter(),
                      draw(
                          footer,
                          into: previewFooterDst,
                          width: previewWidth,
                          bytesPerRow: previewBytesPerRow,
                          height: previewFooterHeight,
                          interpolation: .low
                      ) else { return nil }
            }
        }

        guard let previewBase = previewBytes else { return nil }
        return makeSnapshotImage(
            bytes: previewBase,
            width: previewWidth,
            height: totalPreviewHeight,
            bytesPerRow: previewBytesPerRow
        )
    }

    /// Terminal finalization that writes the sticky footer once and transfers
    /// ownership of `bodyBytes` zero-copy to `CGDataProvider` via a release
    /// callback. After calling `finish()`, no further stitching is permitted.
    public func finish() -> CGImage? {
        lock.withLock {
            guard !isFinished, width > 0, _totalHeight > 0, bytesPerRow > 0, bodyBytes != nil else {
                return nil
            }

            if footerHeight > 0 {
                let (neededRows, overflow) = bodyHeight.addingReportingOverflow(footerHeight)
                guard !overflow,
                      ensureCapacityLocked(rows: neededRows),
                      let base = bodyBytes else {
                    return nil
                }
                let dst = base.advanced(by: bodyHeight * bytesPerRow)
                if hasRawFooterBytes, let footerBase = footerBytes {
                    memcpy(dst, footerBase, footerHeight * bytesPerRow)
                } else {
                    guard let footer = croppedFooter(),
                          draw(footer, into: dst, height: footerHeight) else {
                        return nil
                    }
                }
            }

            guard let currentBytes = bodyBytes else { return nil }
            let (byteCount, countOverflow) = _totalHeight.multipliedReportingOverflow(by: bytesPerRow)
            guard !countOverflow, byteCount > 0, byteCount <= maxBitmapBytes else { return nil }

            // Shrink trailing over-allocated rows in-place when possible before transfer.
            // Update `bodyBytes` and `capacityRows` immediately so a failed provider
            // creation never leaves `capacityRows` larger than the real allocation.
            let ownedBytes: UnsafeMutableRawPointer
            if capacityRows > _totalHeight, let shrunk = realloc(currentBytes, byteCount) {
                ownedBytes = shrunk
                bodyBytes = shrunk
                capacityRows = _totalHeight
            } else {
                ownedBytes = currentBytes
            }

            let info: UnsafeMutableRawPointer? = onBodyBufferReleased.map {
                Unmanaged.passRetained(ReleaseCallbackBox($0)).toOpaque()
            }

            guard let provider = makeBodyDataProvider(
                info,
                ownedBytes,
                byteCount,
                Self.releaseBodyBuffer
            ) else {
                if let info {
                    Unmanaged<ReleaseCallbackBox>.fromOpaque(info).release()
                }
                return nil
            }

            // Freeze the final preview (with sticky footer) before clearing `lastFrame`
            // and releasing `previewBytes`, so post-finish preview reads stay consistent.
            if cachedPreviewImage == nil {
                cachedPreviewImage = buildPreviewImageLocked()
            }
            free(previewBytes)
            previewBytes = nil
            previewCapacityRows = 0
            previewWidth = 0
            previewBytesPerRow = 0
            previewBodyHeight = 0

            // Ownership of `ownedBytes` now belongs solely to `provider`.
            bodyBytes = nil
            capacityRows = 0
            lastFrame = nil
            free(footerBytes)
            footerBytes = nil
            footerCapacityBytes = 0
            hasRawFooterBytes = false
            isFinished = true

            return CGImage(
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
            )
        }
    }

    public func setInitialFrame(_ frame: CGImage) {
        lock.withLock {
            setInitialFrameLocked(frame)
        }
    }

    /// Zero-copy initial frame ingestion directly from a 32BGRA `CVPixelBuffer`
    /// without allocating an intermediate `CGImage`.
    public func setInitialFrame(_ pixelBuffer: CVPixelBuffer, colorSpace: CGColorSpace? = nil) {
        guard CVPixelBufferGetPixelFormatType(pixelBuffer) == kCVPixelFormatType_32BGRA else { return }
        guard CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly) == kCVReturnSuccess else { return }
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(pixelBuffer) else { return }
        let pbWidth = CVPixelBufferGetWidth(pixelBuffer)
        let pbHeight = CVPixelBufferGetHeight(pixelBuffer)
        let pbBPR = CVPixelBufferGetBytesPerRow(pixelBuffer)
        let resolvedColorSpace = Self.resolveColorSpace(for: pixelBuffer, override: colorSpace)
        lock.withLock {
            setInitialRawBGRALocked(
                srcBase: base,
                width: pbWidth,
                height: pbHeight,
                srcBytesPerRow: pbBPR,
                colorSpace: resolvedColorSpace
            )
        }
    }

    /// Excludes the bottom `height` rows of every frame from the stitched body.
    func setFooterHeight(_ height: Int) {
        lock.withLock {
            guard let base = bodyBytes, height > 0, height < bodyHeight else { return }
            footerHeight = height
            bodyHeight -= height
            _totalHeight = bodyHeight + footerHeight

            // Preserve the initial frame's bottom footer rows from `bodyBytes` before
            // subsequent stitches overwrite them (keeps the CVPixelBuffer path 100% CGImage-free).
            if ensureFooterCapacityLocked(rows: height), let dst = footerBytes {
                memcpy(dst, base.advanced(by: bodyHeight * bytesPerRow), height * bytesPerRow)
                hasRawFooterBytes = true
            } else {
                hasRawFooterBytes = false
            }

            previewBodyHeight = min(previewBodyHeight, scaledPreviewRows(for: bodyHeight))
            cachedPreviewImage = nil
        }
    }

    /// Zero-copy stitch directly from a 32BGRA `CVPixelBuffer`, avoiding any
    /// intermediate `CGImage` allocation or `CGContext` draw.
    public func stitch(newFrame pixelBuffer: CVPixelBuffer, detectedOffset: Int) -> StitchResult {
        guard CVPixelBufferGetPixelFormatType(pixelBuffer) == kCVPixelFormatType_32BGRA else {
            return .alignmentFailed
        }
        guard CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly) == kCVReturnSuccess else {
            return .alignmentFailed
        }
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(pixelBuffer) else {
            return .alignmentFailed
        }
        let pbWidth = CVPixelBufferGetWidth(pixelBuffer)
        let pbHeight = CVPixelBufferGetHeight(pixelBuffer)
        let pbBPR = CVPixelBufferGetBytesPerRow(pixelBuffer)
        return lock.withLock {
            let resolvedColorSpace: CGColorSpace = (bodyBytes != nil)
                ? colorSpace
                : Self.resolveColorSpace(for: pixelBuffer, override: nil)
            return stitchRawBGRALocked(
                srcBase: base,
                frameWidth: pbWidth,
                frameHeight: pbHeight,
                srcBytesPerRow: pbBPR,
                colorSpace: resolvedColorSpace,
                detectedOffset: detectedOffset
            )
        }
    }

    /// Internal fast path for stitching from an already-locked 32BGRA raw pointer.
    internal func stitchRawBGRA(
        baseAddress: UnsafeRawPointer,
        width frameWidth: Int,
        height frameHeight: Int,
        bytesPerRow srcBytesPerRow: Int,
        colorSpace: CGColorSpace? = nil,
        detectedOffset: Int
    ) -> StitchResult {
        lock.withLock {
            stitchRawBGRALocked(
                srcBase: baseAddress,
                frameWidth: frameWidth,
                frameHeight: frameHeight,
                srcBytesPerRow: srcBytesPerRow,
                colorSpace: colorSpace ?? self.colorSpace,
                detectedOffset: detectedOffset
            )
        }
    }

    /// Internal fast path for setting initial frame from an already-locked 32BGRA raw pointer.
    internal func setInitialRawBGRA(
        baseAddress: UnsafeRawPointer,
        width frameWidth: Int,
        height frameHeight: Int,
        bytesPerRow srcBytesPerRow: Int,
        colorSpace: CGColorSpace? = nil
    ) {
        lock.withLock {
            setInitialRawBGRALocked(
                srcBase: baseAddress,
                width: frameWidth,
                height: frameHeight,
                srcBytesPerRow: srcBytesPerRow,
                colorSpace: colorSpace ?? CGColorSpaceCreateDeviceRGB()
            )
        }
    }

    /// Stitch a new frame that is scrolled `detectedOffset` pixel rows further down.
    public func stitch(newFrame: CGImage, detectedOffset: Int) -> StitchResult {
        lock.withLock {
            guard !isFinished else { return .alignmentFailed }
            guard bodyBytes != nil else {
                setInitialFrameLocked(newFrame)
                return bodyBytes != nil ? .stitched(yOffset: 0) : .limitReached
            }
            guard detectedOffset > 0 else { return detectedOffset < 0 ? .reversedScroll : .noChange }
            guard newFrame.width == width else { return .alignmentFailed }

            let contentBottom = newFrame.height - footerHeight
            guard detectedOffset < contentBottom else {
                return .alignmentFailed
            }

            let (bodyPlusOffset, o1) = bodyHeight.addingReportingOverflow(detectedOffset)
            let (projectedTotal, o2) = bodyPlusOffset.addingReportingOverflow(footerHeight)
            guard !o1, !o2, projectedTotal <= _effectiveMaxHeight else {
                return .limitReached
            }

            guard ensureCapacityLocked(rows: projectedTotal),
                  let base = bodyBytes else {
                return .limitReached
            }

            let sourceTopRow = contentBottom - detectedOffset
            let dst = base.advanced(by: bodyHeight * bytesPerRow)
            if !copyRowsDirectly(from: newFrame, sourceTopRow: sourceTopRow, rowCount: detectedOffset, into: dst) {
                guard let newRows = newFrame.cropping(to: CGRect(
                          x: 0, y: sourceTopRow,
                          width: newFrame.width, height: detectedOffset
                      )),
                      draw(newRows, into: dst, height: detectedOffset) else {
                    return .alignmentFailed
                }
            }

            let previousBodyHeight = bodyHeight
            bodyHeight += detectedOffset
            lastFrame = newFrame
            hasRawFooterBytes = false
            _totalHeight = bodyHeight + footerHeight

            appendPreviewStripLocked(
                sourceBodyRows: dst,
                sourceRowCount: detectedOffset,
                previousBodyHeight: previousBodyHeight
            )
            return .stitched(yOffset: detectedOffset)
        }
    }

    private func stitchRawBGRALocked(
        srcBase: UnsafeRawPointer,
        frameWidth: Int,
        frameHeight: Int,
        srcBytesPerRow: Int,
        colorSpace: CGColorSpace,
        detectedOffset: Int
    ) -> StitchResult {
        guard !isFinished else { return .alignmentFailed }
        guard bodyBytes != nil else {
            setInitialRawBGRALocked(
                srcBase: srcBase,
                width: frameWidth,
                height: frameHeight,
                srcBytesPerRow: srcBytesPerRow,
                colorSpace: colorSpace
            )
            return bodyBytes != nil ? .stitched(yOffset: 0) : .limitReached
        }
        guard detectedOffset > 0 else { return detectedOffset < 0 ? .reversedScroll : .noChange }
        guard frameWidth == width, srcBytesPerRow >= bytesPerRow else { return .alignmentFailed }

        let contentBottom = frameHeight - footerHeight
        guard detectedOffset < contentBottom else {
            return .alignmentFailed
        }

        let (bodyPlusOffset, o1) = bodyHeight.addingReportingOverflow(detectedOffset)
        let (projectedTotal, o2) = bodyPlusOffset.addingReportingOverflow(footerHeight)
        guard !o1, !o2, projectedTotal <= _effectiveMaxHeight else {
            return .limitReached
        }

        guard ensureCapacityLocked(rows: projectedTotal),
              let base = bodyBytes else {
            return .limitReached
        }

        let sourceTopRow = contentBottom - detectedOffset
        let dst = base.advanced(by: bodyHeight * bytesPerRow)
        Self.copyPackedBGRARows(
            srcBase: srcBase,
            srcBytesPerRow: srcBytesPerRow,
            sourceTopRow: sourceTopRow,
            rowCount: detectedOffset,
            dst: dst,
            dstBytesPerRow: bytesPerRow
        )

        if footerHeight > 0, ensureFooterCapacityLocked(rows: footerHeight), let footerDst = footerBytes {
            Self.copyPackedBGRARows(
                srcBase: srcBase,
                srcBytesPerRow: srcBytesPerRow,
                sourceTopRow: frameHeight - footerHeight,
                rowCount: footerHeight,
                dst: footerDst,
                dstBytesPerRow: bytesPerRow
            )
            hasRawFooterBytes = true
        }

        let previousBodyHeight = bodyHeight
        bodyHeight += detectedOffset
        lastFrame = nil
        _totalHeight = bodyHeight + footerHeight

        appendPreviewStripLocked(
            sourceBodyRows: dst,
            sourceRowCount: detectedOffset,
            previousBodyHeight: previousBodyHeight
        )
        return .stitched(yOffset: detectedOffset)
    }

    private func setInitialRawBGRALocked(
        srcBase: UnsafeRawPointer,
        width frameWidth: Int,
        height frameHeight: Int,
        srcBytesPerRow: Int,
        colorSpace resolvedColorSpace: CGColorSpace
    ) {
        free(bodyBytes)
        bodyBytes = nil
        capacityRows = 0
        isFinished = false

        free(previewBytes)
        previewBytes = nil
        previewCapacityRows = 0
        cachedPreviewImage = nil
        free(footerBytes)
        footerBytes = nil
        footerCapacityBytes = 0
        footerHeight = 0
        hasRawFooterBytes = false

        let (bpr, bprOverflow) = frameWidth.multipliedReportingOverflow(by: 4)
        let effectiveMax = bprOverflow ? 0 : Self.computeEffectiveMaxRows(
            width: frameWidth,
            bytesPerRow: bpr,
            maxHeight: maxHeight,
            maxPixels: maxPixels,
            maxBitmapBytes: maxBitmapBytes
        )
        _effectiveMaxHeight = effectiveMax

        guard frameWidth > 0, frameHeight > 0, !bprOverflow, srcBytesPerRow >= bpr,
              effectiveMax > 0, frameHeight <= effectiveMax else {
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

        width = frameWidth
        bytesPerRow = bpr
        colorSpace = resolvedColorSpace.model == .rgb ? resolvedColorSpace : CGColorSpaceCreateDeviceRGB()
        footerHeight = 0
        bodyHeight = frameHeight
        lastFrame = nil
        _totalHeight = frameHeight

        let doubledInitial = frameHeight.multipliedReportingOverflow(by: 2).overflow
            ? effectiveMax
            : frameHeight * 2
        let initialRows = min(effectiveMax, max(frameHeight, doubledInitial, min(effectiveMax, 1024)))
        guard ensureCapacityLocked(rows: initialRows), let base = bodyBytes else {
            bodyHeight = 0
            _totalHeight = 0
            previewWidth = 0
            previewBytesPerRow = 0
            previewBodyHeight = 0
            previewScale = 1.0
            return
        }

        Self.copyPackedBGRARows(
            srcBase: srcBase,
            srcBytesPerRow: srcBytesPerRow,
            sourceTopRow: 0,
            rowCount: frameHeight,
            dst: base,
            dstBytesPerRow: bytesPerRow
        )

        previewScale = min(
            1.0,
            min(
                Double(Self.maxPreviewWidth) / Double(width),
                Double(Self.maxPreviewHeight) / Double(frameHeight)
            )
        )
        previewWidth = min(Self.maxPreviewWidth, max(1, Int((Double(width) * previewScale).rounded())))
        previewBytesPerRow = previewWidth * 4
        let initialPreviewHeight = min(Self.maxPreviewHeight, scaledPreviewRows(for: frameHeight))
        let initialPreviewCapacity = min(Self.maxPreviewHeight, max(initialPreviewHeight * 2, 512))
        if ensurePreviewCapacityLocked(rows: initialPreviewCapacity), let previewBase = previewBytes {
            if scaleBGRA(
                src: base, srcWidth: width, srcHeight: frameHeight, srcBytesPerRow: bytesPerRow,
                dst: previewBase, dstWidth: previewWidth, dstHeight: initialPreviewHeight, dstBytesPerRow: previewBytesPerRow
            ) {
                previewBodyHeight = initialPreviewHeight
            } else {
                previewBodyHeight = 0
            }
        } else {
            previewBodyHeight = 0
        }
    }

    @inline(__always)
    private static func copyPackedBGRARows(
        srcBase: UnsafeRawPointer,
        srcBytesPerRow: Int,
        sourceTopRow: Int,
        rowCount: Int,
        dst: UnsafeMutableRawPointer,
        dstBytesPerRow: Int
    ) {
        let srcStart = srcBase.advanced(by: sourceTopRow * srcBytesPerRow)
        if srcBytesPerRow == dstBytesPerRow {
            memcpy(dst, srcStart, rowCount * dstBytesPerRow)
        } else {
            for r in 0..<rowCount {
                memcpy(
                    dst.advanced(by: r * dstBytesPerRow),
                    srcStart.advanced(by: r * srcBytesPerRow),
                    dstBytesPerRow
                )
            }
        }
    }

    private static func resolveColorSpace(
        for pixelBuffer: CVPixelBuffer,
        override: CGColorSpace?
    ) -> CGColorSpace {
        if let override, override.model == .rgb {
            return override
        }
        if let attachment = CVBufferCopyAttachment(pixelBuffer, kCVImageBufferCGColorSpaceKey, nil),
           CFGetTypeID(attachment) == CGColorSpace.typeID {
            let cs = attachment as! CGColorSpace
            if cs.model == .rgb {
                return cs
            }
        }
        return CGColorSpaceCreateDeviceRGB()
    }

    private func ensureFooterCapacityLocked(rows requiredRows: Int) -> Bool {
        guard requiredRows > 0, bytesPerRow > 0 else { return false }
        let (byteCount, overflow) = requiredRows.multipliedReportingOverflow(by: bytesPerRow)
        guard !overflow, byteCount > 0 else { return false }
        if footerBytes != nil, footerCapacityBytes >= byteCount {
            return true
        }
        guard let resized = realloc(footerBytes, byteCount) else { return false }
        footerBytes = resized
        footerCapacityBytes = byteCount
        return true
    }

    private func setInitialFrameLocked(_ frame: CGImage) {
        free(bodyBytes)
        bodyBytes = nil
        capacityRows = 0
        isFinished = false

        free(previewBytes)
        previewBytes = nil
        previewCapacityRows = 0
        cachedPreviewImage = nil
        free(footerBytes)
        footerBytes = nil
        footerCapacityBytes = 0
        footerHeight = 0
        hasRawFooterBytes = false

        let (bpr, bprOverflow) = frame.width.multipliedReportingOverflow(by: 4)
        let effectiveMax = bprOverflow ? 0 : Self.computeEffectiveMaxRows(
            width: frame.width,
            bytesPerRow: bpr,
            maxHeight: maxHeight,
            maxPixels: maxPixels,
            maxBitmapBytes: maxBitmapBytes
        )
        _effectiveMaxHeight = effectiveMax

        guard frame.width > 0, frame.height > 0, !bprOverflow,
              effectiveMax > 0, frame.height <= effectiveMax else {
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
        bytesPerRow = bpr
        colorSpace = frame.colorSpace.flatMap { $0.model == .rgb ? $0 : nil } ?? CGColorSpaceCreateDeviceRGB()
        footerHeight = 0
        bodyHeight = frame.height
        lastFrame = frame
        _totalHeight = frame.height

        let doubledInitial = frame.height.multipliedReportingOverflow(by: 2).overflow
            ? effectiveMax
            : frame.height * 2
        let initialRows = min(effectiveMax, max(frame.height, doubledInitial, min(effectiveMax, 1024)))
        guard ensureCapacityLocked(rows: initialRows), let base = bodyBytes else {
            bodyHeight = 0
            _totalHeight = 0
            previewWidth = 0
            previewBytesPerRow = 0
            previewBodyHeight = 0
            previewScale = 1.0
            return
        }
        if !copyRowsDirectly(from: frame, sourceTopRow: 0, rowCount: frame.height, into: base) {
            draw(frame, into: base, height: frame.height)
        }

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
            if !scaleBGRA(
                src: base, srcWidth: width, srcHeight: frame.height, srcBytesPerRow: bytesPerRow,
                dst: previewBase, dstWidth: previewWidth, dstHeight: initialPreviewHeight, dstBytesPerRow: previewBytesPerRow
            ) {
                draw(
                    frame,
                    into: previewBase,
                    width: previewWidth,
                    bytesPerRow: previewBytesPerRow,
                    height: initialPreviewHeight,
                    interpolation: .low
                )
            }
            previewBodyHeight = initialPreviewHeight
        } else {
            previewBodyHeight = 0
        }
    }

    private func scaledPreviewRows(for sourceRows: Int) -> Int {
        guard sourceRows > 0 else { return 0 }
        return max(1, Int((Double(sourceRows) * previewScale).rounded()))
    }

    private func appendPreviewStripLocked(
        sourceBodyRows: UnsafeMutableRawPointer,
        sourceRowCount: Int,
        previousBodyHeight: Int
    ) {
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
        if scaleBGRA(
            src: sourceBodyRows,
            srcWidth: width,
            srcHeight: sourceRowCount,
            srcBytesPerRow: bytesPerRow,
            dst: previewBase.advanced(by: previewBodyHeight * previewBytesPerRow),
            dstWidth: previewWidth,
            dstHeight: stripRows,
            dstBytesPerRow: previewBytesPerRow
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
            _ = scaleBGRA(
                src: oldBytes,
                srcWidth: previewWidth,
                srcHeight: previewBodyHeight,
                srcBytesPerRow: previewBytesPerRow,
                dst: newBuffer,
                dstWidth: nextWidth,
                dstHeight: nextOldBodyRows,
                dstBytesPerRow: nextBytesPerRow
            )
        }

        free(oldBytes)
        previewBytes = newBuffer
        previewCapacityRows = nextCapacityRows
        previewWidth = nextWidth
        previewBytesPerRow = nextBytesPerRow
        previewBodyHeight = nextOldBodyRows
        previewScale = nextScale
    }

    /// Direct raw-buffer row copy / RGBA->BGRA SIMD permute avoiding `CGImage.cropping`
    /// and `CGContext` allocation+draw when source format and color space match.
    private func copyRowsDirectly(
        from frame: CGImage,
        sourceTopRow: Int,
        rowCount: Int,
        into destination: UnsafeMutableRawPointer
    ) -> Bool {
        guard rowCount > 0,
              sourceTopRow >= 0,
              sourceTopRow + rowCount <= frame.height,
              frame.width == width,
              frame.bitsPerComponent == 8,
              frame.bitsPerPixel == 32,
              !frame.bitmapInfo.contains(.floatComponents),
              frame.colorSpace == colorSpace,
              let data = frame.dataProvider?.data,
              CFDataGetLength(data) == frame.bytesPerRow * frame.height,
              let srcBase = CFDataGetBytePtr(data) else {
            return false
        }

        let srcBPR = frame.bytesPerRow
        let srcStart = UnsafeMutableRawPointer(mutating: srcBase.advanced(by: sourceTopRow * srcBPR))
        let alphaInfo = frame.alphaInfo
        let isLittle = frame.bitmapInfo.contains(.byteOrder32Little)

        // Exact BGRA8888 premultipliedFirst match -> zero-conversion memcpy!
        if isLittle, alphaInfo == .premultipliedFirst {
            if srcBPR == bytesPerRow {
                memcpy(destination, srcStart, rowCount * bytesPerRow)
            } else {
                for r in 0..<rowCount {
                    memcpy(destination.advanced(by: r * bytesPerRow), srcStart.advanced(by: r * srcBPR), bytesPerRow)
                }
            }
            return true
        }

        // BGRA8888 noneSkipFirst -> memcpy + force alpha byte (channel 3) = 255.
        if isLittle, alphaInfo == .noneSkipFirst {
            var srcBuf = vImage_Buffer(
                data: srcStart, height: vImagePixelCount(rowCount),
                width: vImagePixelCount(width), rowBytes: srcBPR
            )
            var dstBuf = vImage_Buffer(
                data: destination, height: vImagePixelCount(rowCount),
                width: vImagePixelCount(width), rowBytes: bytesPerRow
            )
            let err = vImageOverwriteChannelsWithScalar_ARGB8888(
                255, &srcBuf, &dstBuf, 0x1, vImage_Flags(kvImageNoFlags)
            )
            return err == kvImageNoError
        }

        // RGBA8888 premultipliedLast / noneSkipLast (byteOrderDefault / 32Big) -> SIMD permute R<->B!
        if !isLittle, (alphaInfo == .premultipliedLast || alphaInfo == .noneSkipLast) {
            var srcBuf = vImage_Buffer(
                data: srcStart, height: vImagePixelCount(rowCount),
                width: vImagePixelCount(width), rowBytes: srcBPR
            )
            var dstBuf = vImage_Buffer(
                data: destination, height: vImagePixelCount(rowCount),
                width: vImagePixelCount(width), rowBytes: bytesPerRow
            )
            var permuteMap: [UInt8] = [2, 1, 0, 3]
            let err = vImagePermuteChannels_ARGB8888(
                &srcBuf, &dstBuf, &permuteMap, vImage_Flags(kvImageNoFlags)
            )
            guard err == kvImageNoError else { return false }
            if alphaInfo == .noneSkipLast {
                let err2 = vImageOverwriteChannelsWithScalar_ARGB8888(
                    255, &dstBuf, &dstBuf, 0x1, vImage_Flags(kvImageNoFlags)
                )
                return err2 == kvImageNoError
            }
            return true
        }

        return false
    }

    @discardableResult
    private func scaleBGRA(
        src: UnsafeMutableRawPointer,
        srcWidth: Int,
        srcHeight: Int,
        srcBytesPerRow: Int,
        dst: UnsafeMutableRawPointer,
        dstWidth: Int,
        dstHeight: Int,
        dstBytesPerRow: Int
    ) -> Bool {
        guard srcWidth > 0, srcHeight > 0, dstWidth > 0, dstHeight > 0 else { return false }
        // Fast fixed-point 32-bit word downsample for incremental live preview (~20x faster than
        // Lanczos-3 vImageScale_ARGB8888 and ~10x faster than CGContext.draw), zero scratch allocs.
        if cachedScaleXSrcWidth != srcWidth || cachedScaleXDstWidth != dstWidth {
            let xStep = (UInt64(srcWidth) << 16) / UInt64(dstWidth)
            let xInit = xStep >> 1
            let maxSrcX = srcWidth - 1
            if cachedScaleXMap.count != dstWidth {
                cachedScaleXMap = [Int](repeating: 0, count: dstWidth)
            }
            var xPos = xInit
            for dx in 0..<dstWidth {
                let sx = Int(xPos >> 16)
                cachedScaleXMap[dx] = sx <= maxSrcX ? sx : maxSrcX
                xPos &+= xStep
            }
            cachedScaleXSrcWidth = srcWidth
            cachedScaleXDstWidth = dstWidth
        }

        let yStep = (UInt64(srcHeight) << 16) / UInt64(dstHeight)
        let yInit = yStep >> 1
        let maxSrcY = srcHeight - 1

        let srcBase = src.assumingMemoryBound(to: UInt8.self)
        let dstBase = dst.assumingMemoryBound(to: UInt8.self)
        cachedScaleXMap.withUnsafeBufferPointer { xMap in
            let mapPtr = xMap.baseAddress!
            var yPos = yInit
            for dy in 0..<dstHeight {
                let rawY = Int(yPos >> 16)
                let sy = rawY <= maxSrcY ? rawY : maxSrcY
                let srcRow = UnsafeRawPointer(srcBase + sy * srcBytesPerRow).assumingMemoryBound(to: UInt32.self)
                let dstRow = UnsafeMutableRawPointer(dstBase + dy * dstBytesPerRow).assumingMemoryBound(to: UInt32.self)
                for dx in 0..<dstWidth {
                    dstRow[dx] = srcRow[mapPtr[dx]]
                }
                yPos &+= yStep
            }
        }
        return true
    }

    private static func computeEffectiveMaxRows(
        width: Int,
        bytesPerRow: Int,
        maxHeight: Int,
        maxPixels: Int,
        maxBitmapBytes: Int
    ) -> Int {
        guard width > 0, bytesPerRow > 0, maxHeight > 0, maxPixels > 0, maxBitmapBytes > 0 else {
            return 0
        }
        return min(maxHeight, maxPixels / width, maxBitmapBytes / bytesPerRow)
    }

    private func ensureCapacityLocked(rows requiredRows: Int) -> Bool {
        guard requiredRows > 0, bytesPerRow > 0,
              _effectiveMaxHeight > 0, requiredRows <= _effectiveMaxHeight else {
            return false
        }
        if bodyBytes != nil, capacityRows >= requiredRows {
            return true
        }
        let doubled = capacityRows.multipliedReportingOverflow(by: 2).overflow
            ? _effectiveMaxHeight
            : capacityRows * 2
        let baseline = min(_effectiveMaxHeight, 1024)
        let nextRows = min(_effectiveMaxHeight, max(requiredRows, doubled, baseline))
        let (nextByteCount, byteOverflow) = nextRows.multipliedReportingOverflow(by: bytesPerRow)
        guard !byteOverflow, nextByteCount > 0, nextByteCount <= maxBitmapBytes else {
            return false
        }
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
        ctx.setBlendMode(.copy)
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return true
    }

    private func croppedFooter() -> CGImage? {
        guard footerHeight > 0, let lastFrame else { return nil }
        return lastFrame.cropping(to: CGRect(
            x: 0,
            y: lastFrame.height - footerHeight,
            width: lastFrame.width,
            height: footerHeight
        ))
    }

    private func makeSnapshotImage(
        bytes: UnsafeRawPointer,
        width: Int,
        height: Int,
        bytesPerRow: Int
    ) -> CGImage? {
        guard width > 0, height > 0, bytesPerRow > 0 else { return nil }
        let byteCount = height * bytesPerRow
        let snapshot = Data(bytes: bytes, count: byteCount)
        guard let provider = CGDataProvider(data: snapshot as CFData) else { return nil }
        return CGImage(
            width: width,
            height: height,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: bytesPerRow,
            space: colorSpace,
            bitmapInfo: CGBitmapInfo(rawValue: Self.bitmapInfo),
            provider: provider,
            decode: nil,
            shouldInterpolate: false,
            intent: .defaultIntent
        )
    }
}
