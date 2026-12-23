// Packages/CaptureKit/Sources/CaptureKit/Scrolling/ScrollCaptureController.swift
import Accelerate
import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import os
import Synchronization
import Vision
@preconcurrency import ScreenCaptureKit

public struct ScrollCaptureConfig: Sendable {
    public let captureRect: CGRect
    public let displayID: CGDirectDisplayID
    public let maxHeight: Int
    public let maxPixels: Int
    public let maxBitmapBytes: Int

    public init(
        captureRect: CGRect,
        displayID: CGDirectDisplayID,
        maxHeight: Int = ScrollStitcher.defaultMaxHeight,
        maxPixels: Int = ScrollStitcher.defaultMaxPixels,
        maxBitmapBytes: Int = ScrollStitcher.defaultMaxBitmapBytes
    ) {
        self.captureRect = captureRect
        self.displayID = displayID
        self.maxHeight = maxHeight
        self.maxPixels = maxPixels
        self.maxBitmapBytes = maxBitmapBytes
    }
}

public struct ScrollCaptureProgress: Sendable {
    public let currentHeight: Int
    public let maxHeight: Int
    public let frameCount: Int
    public let previewImage: CGImage?

    public init(
        currentHeight: Int,
        maxHeight: Int,
        frameCount: Int,
        previewImage: CGImage? = nil
    ) {
        self.currentHeight = currentHeight
        self.maxHeight = maxHeight
        self.frameCount = frameCount
        self.previewImage = previewImage
    }
}

public final class ScrollCaptureController: @unchecked Sendable {
    public enum CaptureTransport: Equatable, Sendable {
        case liveStream
        case polling
    }

    private static let defaultLivePreviewMinInterval: Duration = .milliseconds(66)

    private let config: ScrollCaptureConfig
    private let stitcher: ScrollStitcher
    private enum StopRequest { case finish, discard }
    private let stopRequest = Mutex<StopRequest?>(nil)
    private let frameProvider: (@Sendable () async -> CGImage?)?
    private let pixelBufferStreamProvider: (@Sendable () async -> (any PixelBufferStreamSource)?)?
    private let livePreviewMinInterval: Duration
    private let activeStreamMailbox = OSAllocatedUnfairLock<StreamFrameMailbox?>(initialState: nil)
    private let activeTransportLock = OSAllocatedUnfairLock<CaptureTransport>(initialState: .polling)
    private var frameCount = 0
    private var lastLivePreviewInstant: ContinuousClock.Instant?

    /// A/B frame model. `shotA` is the last frame that was stitched (polling path).
    private var shotA: CGImage?
    private var shotAData: CFData?
    private var shotACropped: CGImage?
    /// Owned reusable packed BGRA reference buffer for the zero-copy `CVPixelBuffer` stream path.
    private var shotARaw: RawBGRAFrame?
    /// Cached 32-column strips for `shotARaw` once `fixedRegions` is locked.
    private var shotAStrips: SampledFrameStrips?
    private var fixedRegions: FixedRegions?

    /// Cached ScreenCaptureKit objects (created once, reused)
    private var cachedCapture: (filter: SCContentFilter, configuration: SCStreamConfiguration)?

    public var currentPreviewImage: CGImage? { stitcher.previewImage }
    /// Whether this controller attempts the live 60 Hz `SCStream` zero-copy `CVPixelBuffer`
    /// path by default (before falling back to `SCScreenshotManager` polling if unavailable).
    public var prefersLiveStream: Bool { (pixelBufferStreamProvider != nil) || (frameProvider == nil) }
    /// The transport currently active (or most recently used) by this controller.
    public var activeTransport: CaptureTransport { activeTransportLock.withLock { $0 } }
    internal var lockedFixedRegionsForTesting: FixedRegions? { fixedRegions }
    internal private(set) var didFallbackToPollingForTesting = false

    public init(config: ScrollCaptureConfig, frameProvider: (@Sendable () async -> CGImage?)? = nil) {
        self.config = config
        self.stitcher = ScrollStitcher(
            maxHeight: config.maxHeight,
            maxPixels: config.maxPixels,
            maxBitmapBytes: config.maxBitmapBytes
        )
        self.frameProvider = frameProvider
        self.pixelBufferStreamProvider = nil
        self.livePreviewMinInterval = Self.defaultLivePreviewMinInterval
    }

    internal init(
        config: ScrollCaptureConfig,
        pixelBufferStreamProvider: (@Sendable () async -> (any PixelBufferStreamSource)?)?,
        fallbackFrameProvider: (@Sendable () async -> CGImage?)? = nil,
        livePreviewMinInterval: Duration = defaultLivePreviewMinInterval
    ) {
        self.config = config
        self.stitcher = ScrollStitcher(
            maxHeight: config.maxHeight,
            maxPixels: config.maxPixels,
            maxBitmapBytes: config.maxBitmapBytes
        )
        self.frameProvider = fallbackFrameProvider
        self.pixelBufferStreamProvider = pixelBufferStreamProvider
        self.livePreviewMinInterval = livePreviewMinInterval
    }

    @discardableResult
    public func start(
        onProgress: @escaping @Sendable (ScrollCaptureProgress) -> Void,
        onComplete: @escaping @Sendable (CGImage?) -> Void
    ) -> Task<Void, Never> {
        Task.detached(priority: .utility) { [self] in
            let result = await self.runCaptureLoop(onProgress: onProgress)
            guard !isDiscarded else { return }
            onComplete(result)
        }
    }

    /// Finish with the stitched image. Discard always wins if both actions arrive.
    public func stop() {
        stopRequest.withLock { if $0 == nil { $0 = .finish } }
        let mailbox = activeStreamMailbox.withLock { $0 }
        mailbox?.signalStop()
    }

    public func cancel() {
        stopRequest.withLock { $0 = .discard }
        let mailbox = activeStreamMailbox.withLock { $0 }
        mailbox?.signalStop()
    }

    private var isStopped: Bool { Task.isCancelled || stopRequest.withLock { $0 != nil } }
    private var isDiscarded: Bool { Task.isCancelled || stopRequest.withLock { $0 == .discard } }

    // MARK: - Capture Loop

    private enum StreamingLoopOutcome {
        case completed
        case fallbackToPolling
    }

    private func runCaptureLoop(
        onProgress: @escaping @Sendable (ScrollCaptureProgress) -> Void
    ) async -> CGImage? {
        // When a custom CGImage frameProvider is injected without a stream provider,
        // stay on the deterministic polling path (used by mock/unit tests).
        if prefersLiveStream, !isStopped {
            if let stream = await startPixelBufferStream() {
                activeTransportLock.withLock { $0 = .liveStream }
                activeStreamMailbox.withLock { $0 = stream.mailbox }
                defer {
                    activeStreamMailbox.withLock {
                        if $0 === stream.mailbox { $0 = nil }
                    }
                }
                let outcome = await runStreamingLoop(stream: stream, onProgress: onProgress)
                await stream.stop()
                switch outcome {
                case .completed:
                    return isDiscarded ? nil : stitcher.finish()
                case .fallbackToPolling:
                    didFallbackToPollingForTesting = true
                    bridgeRawReferenceToPollingIfNeeded()
                }
            } else {
                didFallbackToPollingForTesting = true
            }
        }

        activeTransportLock.withLock { $0 = .polling }
        return await runPollingLoop(onProgress: onProgress)
    }

    private func runStreamingLoop(
        stream: any PixelBufferStreamSource,
        onProgress: @escaping @Sendable (ScrollCaptureProgress) -> Void
    ) async -> StreamingLoopOutcome {
        var hasPendingTrailingPreview = false
        var trailingPreviewTask: Task<Void, Never>?
        defer { trailingPreviewTask?.cancel() }

        while !isStopped {
            let effectiveMaxHeight = stitcher.effectiveMaxHeight
            if frameCount > 0, stitcher.totalHeight >= effectiveMaxHeight {
                return .completed
            }

            let event = await stream.nextEvent()
            guard !isStopped else { return .completed }

            switch event {
            case .stopped:
                return .completed
            case .streamEnded(let hadError):
                return ((hadError || frameCount == 0) && !isStopped) ? .fallbackToPolling : .completed
            case .previewFlush:
                guard hasPendingTrailingPreview, frameCount > 0 else { continue }
                hasPendingTrailingPreview = false
                trailingPreviewTask = nil
                lastLivePreviewInstant = ContinuousClock.now
                onProgress(ScrollCaptureProgress(
                    currentHeight: stitcher.totalHeight,
                    maxHeight: stitcher.effectiveMaxHeight,
                    frameCount: frameCount,
                    previewImage: stitcher.previewImage
                ))
            case .frame(let pixelBuffer):
                let step = processStreamingPixelBuffer(pixelBuffer)
                switch step {
                case .progress(let progress):
                    if progress.previewImage != nil {
                        hasPendingTrailingPreview = false
                        trailingPreviewTask?.cancel()
                        trailingPreviewTask = nil
                    } else if !hasPendingTrailingPreview {
                        hasPendingTrailingPreview = true
                        let delay = livePreviewMinInterval
                        let mailbox = stream.mailbox
                        trailingPreviewTask?.cancel()
                        trailingPreviewTask = Task.detached(priority: .utility) {
                            try? await Task.sleep(for: delay)
                            guard !Task.isCancelled else { return }
                            mailbox.signalPreviewFlush()
                        }
                    }
                    onProgress(progress)
                    if stitcher.totalHeight >= stitcher.effectiveMaxHeight {
                        return .completed
                    }
                case .limitReached:
                    return .completed
                case .noChange:
                    break
                case .unsupportedFormat:
                    return .fallbackToPolling
                }
            }
        }
        return .completed
    }

    private enum StreamStepResult {
        case noChange
        case progress(ScrollCaptureProgress)
        case limitReached
        case unsupportedFormat
    }

    private func processStreamingPixelBuffer(_ pixelBuffer: CVPixelBuffer) -> StreamStepResult {
        guard CVPixelBufferGetPixelFormatType(pixelBuffer) == kCVPixelFormatType_32BGRA else {
            return .unsupportedFormat
        }
        guard CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly) == kCVReturnSuccess else {
            return .noChange
        }
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }

        guard let rawBase = CVPixelBufferGetBaseAddress(pixelBuffer) else {
            return .noChange
        }
        let pbBase = rawBase.assumingMemoryBound(to: UInt8.self)
        let pbWidth = CVPixelBufferGetWidth(pixelBuffer)
        let pbHeight = CVPixelBufferGetHeight(pixelBuffer)
        let pbBPR = CVPixelBufferGetBytesPerRow(pixelBuffer)
        guard pbWidth > 0, pbHeight > 0, pbBPR >= pbWidth * 4 else { return .noChange }

        if frameCount == 0 {
            let pbColorSpace = Self.resolveColorSpace(for: pixelBuffer)
            stitcher.setInitialRawBGRA(
                baseAddress: rawBase,
                width: pbWidth,
                height: pbHeight,
                bytesPerRow: pbBPR,
                colorSpace: pbColorSpace
            )
            guard stitcher.totalHeight > 0 else { return .limitReached }
            let rawFrame = RawBGRAFrame(
                width: pbWidth,
                height: pbHeight,
                colorSpace: pbColorSpace
            )
            rawFrame.update(from: pbBase, width: pbWidth, height: pbHeight, srcBytesPerRow: pbBPR, colorSpace: pbColorSpace)
            shotARaw = rawFrame
            shotAStrips = nil
            frameCount = 1
            lastLivePreviewInstant = ContinuousClock.now
            return .progress(ScrollCaptureProgress(
                currentHeight: stitcher.totalHeight,
                maxHeight: stitcher.effectiveMaxHeight,
                frameCount: frameCount,
                previewImage: stitcher.previewImage
            ))
        }

        guard let shotARaw,
              shotARaw.width == pbWidth,
              shotARaw.height == pbHeight else {
            return .noChange
        }

        // Fast identical-frame skip directly on locked IOSurface memory (zero CGImage).
        if shotARaw.isIdentical(to: pbBase, width: pbWidth, height: pbHeight, srcBytesPerRow: pbBPR) {
            return .noChange
        }

        let candidateRegions: FixedRegions
        if let locked = fixedRegions {
            candidateRegions = locked
        } else {
            let detected = shotARaw.pixels.withUnsafeBufferPointer { bufA in
                HeaderDetector.detectFixedRegions(
                    ptr1: bufA.baseAddress!,
                    bpr1: shotARaw.bytesPerRow,
                    ptr2: pbBase,
                    bpr2: pbBPR,
                    width: pbWidth,
                    height: pbHeight,
                    bpp: 4
                )
            }
            candidateRegions = FixedRegions(header: detected.header, footer: detected.footer)
        }

        guard let area = candidateRegions.scrollingArea(width: pbWidth, height: pbHeight) else {
            return .noChange
        }

        let rowStart = Int(area.minY)
        let areaHeight = Int(area.height)
        guard pbWidth >= 16, areaHeight >= 16, rowStart >= 0, rowStart + areaHeight <= pbHeight else {
            return .noChange
        }

        let cols = Self.sampledColumnIndices(width: pbWidth)
        let stripsA: SampledFrameStrips
        if fixedRegions != nil, let cachedStrips = shotAStrips, cachedStrips.height == areaHeight {
            stripsA = cachedStrips
        } else {
            stripsA = shotARaw.pixels.withUnsafeBufferPointer { bufA in
                Self.extractStrips(
                    ptr: bufA.baseAddress!,
                    bytesPerRow: shotARaw.bytesPerRow,
                    rowStart: rowStart,
                    height: areaHeight,
                    cols: cols,
                    channelOffsets: (2, 1, 0)
                )
            }
            if fixedRegions != nil {
                shotAStrips = stripsA
            }
        }

        let stripsB = Self.extractStrips(
            ptr: pbBase,
            bytesPerRow: pbBPR,
            rowStart: rowStart,
            height: areaHeight,
            cols: cols,
            channelOffsets: (2, 1, 0)
        )

        let offset: Int?
        if let fast = Self.matchStrips(earlier: stripsA, later: stripsB) {
            offset = fast
        } else if let croppedA = shotARaw.makeCroppedCGImage(rowStart: rowStart, rowCount: areaHeight),
                  let croppedB = Self.makeCroppedBGRACGImage(
                      ptr: pbBase,
                      width: pbWidth,
                      bytesPerRow: pbBPR,
                      rowStart: rowStart,
                      rowCount: areaHeight,
                      colorSpace: shotARaw.colorSpace
                  ) {
            offset = Self.visionVerticalOffset(croppedEarlier: croppedA, croppedLater: croppedB)
        } else {
            offset = nil
        }

        guard let offset, offset >= 3 else { return .noChange }

        if fixedRegions == nil {
            let effectiveFooter = (candidateRegions.footer > 0 && candidateRegions.footer < pbHeight)
                ? candidateRegions.footer
                : 0
            guard offset < pbHeight - effectiveFooter else { return .noChange }
            fixedRegions = candidateRegions
            stitcher.setFooterHeight(candidateRegions.footer)
            shotAStrips = nil
        }

        switch stitcher.stitchRawBGRA(
            baseAddress: rawBase,
            width: pbWidth,
            height: pbHeight,
            bytesPerRow: pbBPR,
            colorSpace: shotARaw.colorSpace,
            detectedOffset: offset
        ) {
        case .stitched:
            shotARaw.update(from: pbBase, width: pbWidth, height: pbHeight, srcBytesPerRow: pbBPR, colorSpace: shotARaw.colorSpace)
            shotAStrips = (fixedRegions != nil) ? stripsB : nil
            frameCount += 1
            let now = ContinuousClock.now
            let shouldSnapshotPreview: Bool
            if let last = lastLivePreviewInstant {
                shouldSnapshotPreview = (now - last) >= livePreviewMinInterval
            } else {
                shouldSnapshotPreview = true
            }
            let preview: CGImage?
            if shouldSnapshotPreview {
                lastLivePreviewInstant = now
                preview = stitcher.previewImage
            } else {
                preview = nil
            }
            return .progress(ScrollCaptureProgress(
                currentHeight: stitcher.totalHeight,
                maxHeight: stitcher.effectiveMaxHeight,
                frameCount: frameCount,
                previewImage: preview
            ))
        case .limitReached:
            return .limitReached
        case .noChange, .reversedScroll, .alignmentFailed:
            return .noChange
        }
    }

    /// Converts the last stitched raw BGRA reference frame into `shotA`/`shotAData`
    /// if a live `SCStream` drops mid-session and we continue via polling fallback.
    private func bridgeRawReferenceToPollingIfNeeded() {
        guard shotA == nil, let raw = shotARaw,
              let image = raw.makeCroppedCGImage(rowStart: 0, rowCount: raw.height) else { return }
        shotA = image
        shotAData = image.dataProvider?.data
        shotACropped = nil
    }

    private func runPollingLoop(
        onProgress: @escaping @Sendable (ScrollCaptureProgress) -> Void
    ) async -> CGImage? {
        if frameCount == 0 {
            // Capture initial frame
            guard !isDiscarded, let firstFrame = await captureFrame(), !isDiscarded else { return nil }
            stitcher.setInitialFrame(firstFrame)
            guard stitcher.totalHeight > 0 else { return nil }
            shotA = firstFrame
            shotAData = firstFrame.dataProvider?.data
            shotACropped = nil
            frameCount = 1

            onProgress(ScrollCaptureProgress(
                currentHeight: stitcher.totalHeight,
                maxHeight: stitcher.effectiveMaxHeight,
                frameCount: frameCount,
                previewImage: stitcher.previewImage
            ))
        }

        let effectiveMaxHeight = stitcher.effectiveMaxHeight

        // A pause in scrolling keeps the capture open.
        captureLoop: while !isStopped {
            if stitcher.totalHeight >= effectiveMaxHeight { break }

            try? await Task.sleep(for: .milliseconds(150))
            guard !isStopped else { break }

            guard let shotB = await captureFrame() else { continue }
            guard !isStopped else { break }

            // Skip if identical (user not scrolling); reuse cached shotA bytes.
            let dataB = shotB.dataProvider?.data
            if let dataA = shotAData,
               let dataB,
               CFDataGetLength(dataA) == CFDataGetLength(dataB),
               memcmp(CFDataGetBytePtr(dataA)!, CFDataGetBytePtr(dataB)!, CFDataGetLength(dataA)) == 0 {
                continue
            }

            // Defer locking sticky header/footer until a real downward scroll
            // (offset >= 3) is confirmed so pre-scroll cursor blinks or clock
            // ticks cannot permanently freeze bogus fixed regions.
            let candidateRegions = fixedRegions ?? FixedRegions.detect(
                frame1: shotA!,
                data1: shotAData,
                frame2: shotB,
                data2: dataB
            )

            guard let area = candidateRegions.scrollingArea(in: shotA!) else { continue }
            let rawAttempt: RawRegistrationAttempt = if let dataA = shotAData, let dataB {
                Self.verticalOffsetFromRawFrames(
                    frameA: shotA!, dataA: dataA,
                    frameB: shotB, dataB: dataB,
                    area: area
                )
            } else {
                .unsupported
            }

            let offset: Int?
            switch rawAttempt {
            case .matched(let fast):
                offset = fast
            case .lowConfidence, .unsupported:
                let croppedA: CGImage
                if fixedRegions != nil, let cached = shotACropped {
                    croppedA = cached
                } else {
                    guard let fresh = shotA!.cropping(to: area) else { continue }
                    if fixedRegions != nil {
                        shotACropped = fresh
                    }
                    croppedA = fresh
                }
                guard let croppedB = shotB.cropping(to: area) else { continue }
                // Avoid re-running FFT+MAD when raw registration already concluded low confidence.
                if case .lowConfidence = rawAttempt {
                    offset = Self.visionVerticalOffset(croppedEarlier: croppedA, croppedLater: croppedB)
                } else {
                    offset = Self.verticalOffset(croppedEarlier: croppedA, croppedLater: croppedB)
                }
            }
            guard let offset, offset >= 3 else { continue }

            if fixedRegions == nil {
                let effectiveFooter = (candidateRegions.footer > 0 && candidateRegions.footer < shotB.height)
                    ? candidateRegions.footer
                    : 0
                guard offset < shotB.height - effectiveFooter else { continue }
                fixedRegions = candidateRegions
                stitcher.setFooterHeight(candidateRegions.footer)
                shotACropped = nil
            }

            switch stitcher.stitch(newFrame: shotB, detectedOffset: offset) {
            case .stitched:
                shotA = shotB
                shotAData = dataB
                shotACropped = nil
                frameCount += 1
                onProgress(ScrollCaptureProgress(
                    currentHeight: stitcher.totalHeight,
                    maxHeight: effectiveMaxHeight,
                    frameCount: frameCount,
                    previewImage: stitcher.previewImage
                ))
            case .limitReached:
                break captureLoop
            case .noChange, .reversedScroll, .alignmentFailed:
                break
            }
        }

        return isDiscarded ? nil : stitcher.finish()
    }

    // MARK: - Live SCStream & Polling Frame Capture

    private func resolveCaptureFilterAndConfig() async throws -> (filter: SCContentFilter, configuration: SCStreamConfiguration)? {
        if let cachedCapture {
            return cachedCapture
        }
        let content = try await SCShareableContent.excludingDesktopWindows(
            false, onScreenWindowsOnly: false
        )
        guard let display = content.displays.first(where: {
            $0.displayID == config.displayID
        }) else {
            return nil
        }

        let excludedBundleIDs: Set<String> = [
            "com.apple.dock",
            "com.apple.controlcenter",
            "com.apple.notificationcenterui",
            "com.apple.Spotlight",
        ]
        // The user can show a preview window after the first capture.
        let pid = ProcessInfo.processInfo.processIdentifier
        let excludedApps = content.applications.filter {
            $0.processID == pid || excludedBundleIDs.contains($0.bundleIdentifier)
        }
        let filter = SCContentFilter(display: display, excludingApplications: excludedApps, exceptingWindows: [])
        let streamConfig = SCStreamConfiguration()
        streamConfig.captureResolution = .best
        streamConfig.showsCursor = false
        streamConfig.sourceRect = config.captureRect
        let scale = CGFloat(filter.pointPixelScale)
        streamConfig.width = max(1, Int((config.captureRect.width * scale).rounded()))
        streamConfig.height = max(1, Int((config.captureRect.height * scale).rounded()))

        if excludedApps.contains(where: { $0.processID == pid }) {
            cachedCapture = (filter, streamConfig)
        }
        return (filter, streamConfig)
    }

    private func startPixelBufferStream() async -> (any PixelBufferStreamSource)? {
        if let pixelBufferStreamProvider {
            return await pixelBufferStreamProvider()
        }
        do {
            guard let (filter, baseConfig) = try await resolveCaptureFilterAndConfig() else {
                return nil
            }
            return try await LiveScrollStream.start(filter: filter, baseConfiguration: baseConfig)
        } catch {
            return nil
        }
    }

    private func captureFrame() async -> CGImage? {
        if let frameProvider { return await frameProvider() }
        do {
            guard let (filter, streamConfig) = try await resolveCaptureFilterAndConfig() else {
                return nil
            }
            return try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: streamConfig)
        } catch {
            return nil
        }
    }

    // MARK: - Vision Offset Detection

    /// Rows that stay put while the page scrolls.
    struct FixedRegions: Equatable {
        var header = 0
        var footer = 0

        static func detect(
            frame1: CGImage,
            data1: CFData? = nil,
            frame2: CGImage,
            data2: CFData? = nil
        ) -> FixedRegions {
            let detected = HeaderDetector.detectFixedRegions(
                frame1: frame1,
                data1: data1,
                frame2: frame2,
                data2: data2
            )
            return FixedRegions(header: detected.header, footer: detected.footer)
        }

        func scrollingArea(in frame: CGImage) -> CGRect? {
            scrollingArea(width: frame.width, height: frame.height)
        }

        func scrollingArea(width: Int, height: Int) -> CGRect? {
            let rect = CGRect(
                x: 0, y: header,
                width: width, height: height - header - footer
            )
            return rect.height > 0 ? rect : nil
        }
    }

    // MARK: - Fast Vertical Offset Registration (vDSP FFT + RGB SAD, Vision Fallback)

    private struct SendableFFTSetup: @unchecked Sendable {
        let setup: FFTSetup
    }

    private static let sampleColumnCount = 32
    private static let bandCount = 4
    private static let fftSetupCache = OSAllocatedUnfairLock<[vDSP_Length: SendableFFTSetup]>(initialState: [:])

    private static func cachedFFTSetup(log2n: vDSP_Length) -> FFTSetup? {
        let box: SendableFFTSetup? = fftSetupCache.withLock { cache in
            if let existing = cache[log2n] {
                return existing
            }
            guard let created = vDSP_create_fftsetup(log2n, FFTRadix(kFFTRadix2)) else {
                return nil
            }
            let wrapped = SendableFFTSetup(setup: created)
            cache[log2n] = wrapped
            return wrapped
        }
        return box?.setup
    }

    /// Extracted compact 32-column RGB samples (`height * 32 * 3` bytes) plus
    /// 4 horizontal-band luminance projections (`4 * height` floats) for FFT.
    private struct SampledFrameStrips {
        let height: Int
        /// Interleaved 3-byte channels per sampled column: `[row * 32 * 3 + col * 3 + 0..2]`.
        let rgbSamples: [UInt8]
        /// 4 contiguous arrays of `height` floats (`bands[b * height + row]`).
        let bands: [Float]
    }

    private static func isDirect8Bit32BPP(_ image: CGImage) -> Bool {
        image.bitsPerComponent == 8
            && image.bitsPerPixel == 32
            && !image.bitmapInfo.contains(.floatComponents)
    }

    private static func sampledColumnIndices(width: Int) -> [Int] {
        // Exclude the rightmost ~6% where macOS scrollbars sit, while spanning
        // the interior content width evenly across `sampleColumnCount` columns.
        let leftMargin = max(0, width / 50)
        let rightMargin = max(1, (width * 6) / 100)
        let startCol = min(leftMargin, max(0, width - 1))
        let endCol = max(startCol, width - 1 - rightMargin)
        let span = max(0, endCol - startCol)
        var cols = [Int](repeating: 0, count: sampleColumnCount)
        if sampleColumnCount == 1 {
            cols[0] = startCol
        } else {
            for k in 0..<sampleColumnCount {
                cols[k] = startCol + (k * span) / (sampleColumnCount - 1)
            }
        }
        return cols
    }

    private static func extractStrips(
        ptr: UnsafePointer<UInt8>,
        bytesPerRow: Int,
        rowStart: Int,
        height: Int,
        cols: [Int],
        channelOffsets: (Int, Int, Int)
    ) -> SampledFrameStrips {
        let c0 = channelOffsets.0
        let c1 = channelOffsets.1
        let c2 = channelOffsets.2
        let colsPerBand = sampleColumnCount / bandCount
        var rgb = [UInt8](repeating: 0, count: height * sampleColumnCount * 3)
        var bands = [Float](repeating: 0, count: bandCount * height)

        rgb.withUnsafeMutableBufferPointer { rgbBuf in
            bands.withUnsafeMutableBufferPointer { bandBuf in
                let rgbBase = rgbBuf.baseAddress!
                let bandBase = bandBuf.baseAddress!
                for r in 0..<height {
                    let rowPtr = ptr.advanced(by: (rowStart + r) * bytesPerRow)
                    let dstRow = rgbBase.advanced(by: r * sampleColumnCount * 3)
                    for b in 0..<bandCount {
                        let kStart = b * colsPerBand
                        let kEnd = kStart + colsPerBand
                        var bandSum: Int = 0
                        for k in kStart..<kEnd {
                            let px = rowPtr.advanced(by: cols[k] * 4)
                            let v0 = px[c0]
                            let v1 = px[c1]
                            let v2 = px[c2]
                            let dst = dstRow.advanced(by: k * 3)
                            dst[0] = v0
                            dst[1] = v1
                            dst[2] = v2
                            bandSum &+= Int(v0) &+ (Int(v1) << 1) &+ Int(v2)
                        }
                        bandBase[b * height + r] = Float(bandSum)
                    }
                }
            }
        }
        return SampledFrameStrips(height: height, rgbSamples: rgb, bands: bands)
    }

    private static func rgbChannelOffsets(for image: CGImage) -> (Int, Int, Int) {
        let alphaInfo = image.alphaInfo
        let isLittle = image.bitmapInfo.contains(.byteOrder32Little)
        switch (alphaInfo, isLittle) {
        case (.premultipliedFirst, true), (.first, true), (.noneSkipFirst, true):
            // BGRA in memory -> R=2, G=1, B=0
            return (2, 1, 0)
        case (.premultipliedFirst, false), (.first, false), (.noneSkipFirst, false):
            // ARGB in memory -> R=1, G=2, B=3
            return (1, 2, 3)
        case (.premultipliedLast, true), (.last, true), (.noneSkipLast, true):
            // ABGR in memory -> R=3, G=2, B=1
            return (3, 2, 1)
        default:
            // RGBA in memory -> R=0, G=1, B=2
            return (0, 1, 2)
        }
    }

    private static func extractStripsViaCGContext(_ image: CGImage) -> SampledFrameStrips? {
        let width = image.width
        let height = image.height
        guard width > 0, height > 0 else { return nil }
        // Crop off the rightmost ~6% scrollbar region before sampling into 32×H.
        let leftMargin = max(0, width / 50)
        let rightMargin = max(1, (width * 6) / 100)
        let usableWidth = max(1, width - leftMargin - rightMargin)
        let source = (leftMargin > 0 || rightMargin > 0)
            ? (image.cropping(to: CGRect(x: leftMargin, y: 0, width: usableWidth, height: height)) ?? image)
            : image

        let sampleW = sampleColumnCount
        let bpr = sampleW * 4
        var raw = [UInt8](repeating: 0, count: height * bpr)
        let colorSpace = source.colorSpace.flatMap { $0.model == .rgb ? $0 : nil } ?? CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        let ok: Bool = raw.withUnsafeMutableBytes { buf in
            guard let base = buf.baseAddress,
                  let ctx = CGContext(
                      data: base,
                      width: sampleW,
                      height: height,
                      bitsPerComponent: 8,
                      bytesPerRow: bpr,
                      space: colorSpace,
                      bitmapInfo: bitmapInfo
                  ) else { return false }
            ctx.setBlendMode(.copy)
            ctx.interpolationQuality = .none
            ctx.draw(source, in: CGRect(x: 0, y: 0, width: sampleW, height: height))
            return true
        }
        guard ok else { return nil }
        let identityCols = Array(0..<sampleW)
        return raw.withUnsafeBufferPointer { buf in
            extractStrips(
                ptr: buf.baseAddress!,
                bytesPerRow: bpr,
                rowStart: 0,
                height: height,
                cols: identityCols,
                channelOffsets: (2, 1, 0)
            )
        }
    }

    private static func extractStrips(from image: CGImage) -> SampledFrameStrips? {
        if isDirect8Bit32BPP(image),
           let data = image.dataProvider?.data,
           CFDataGetLength(data) == image.bytesPerRow * image.height,
           let ptr = CFDataGetBytePtr(data) {
            let cols = sampledColumnIndices(width: image.width)
            return extractStrips(
                ptr: ptr,
                bytesPerRow: image.bytesPerRow,
                rowStart: 0,
                height: image.height,
                cols: cols,
                channelOffsets: rgbChannelOffsets(for: image)
            )
        }
        return extractStripsViaCGContext(image)
    }

    enum RawRegistrationAttempt: Equatable {
        case matched(Int)
        case lowConfidence
        case unsupported
    }

    /// Direct zero-crop fast path used by `runCaptureLoop` when full-frame `CFData`
    /// buffers are already available.
    static func verticalOffsetFromRawFrames(
        frameA: CGImage,
        dataA: CFData,
        frameB: CGImage,
        dataB: CFData,
        area: CGRect
    ) -> RawRegistrationAttempt {
        let rowStart = Int(area.minY)
        let height = Int(area.height)
        let width = min(frameA.width, frameB.width)
        guard frameA.width == frameB.width,
              frameA.height == frameB.height,
              width >= 16, height >= 16,
              rowStart >= 0, rowStart + height <= frameA.height,
              isDirect8Bit32BPP(frameA), isDirect8Bit32BPP(frameB),
              CFDataGetLength(dataA) == frameA.bytesPerRow * frameA.height,
              CFDataGetLength(dataB) == frameB.bytesPerRow * frameB.height,
              let ptrA = CFDataGetBytePtr(dataA),
              let ptrB = CFDataGetBytePtr(dataB) else {
            return .unsupported
        }

        let cols = sampledColumnIndices(width: width)
        let stripsA = extractStrips(
            ptr: ptrA,
            bytesPerRow: frameA.bytesPerRow,
            rowStart: rowStart,
            height: height,
            cols: cols,
            channelOffsets: rgbChannelOffsets(for: frameA)
        )
        let stripsB = extractStrips(
            ptr: ptrB,
            bytesPerRow: frameB.bytesPerRow,
            rowStart: rowStart,
            height: height,
            cols: cols,
            channelOffsets: rgbChannelOffsets(for: frameB)
        )
        if let matched = matchStrips(earlier: stripsA, later: stripsB) {
            return .matched(matched)
        }
        return .lowConfidence
    }

    private static func matchStrips(earlier a: SampledFrameStrips, later b: SampledFrameStrips) -> Int? {
        let height = a.height
        guard height == b.height, height >= 16 else { return nil }

        // Next power of 2 >= 2 * height for linear (non-circular) cross-correlation.
        var fftLen = 1
        while fftLen < height * 2 { fftLen <<= 1 }
        let log2n = vDSP_Length(fftLen.trailingZeroBitCount)
        let halfN = fftLen / 2
        guard let fftSetup = cachedFFTSetup(log2n: log2n) else { return nil }

        var accReal = [Float](repeating: 0, count: halfN)
        var accImag = [Float](repeating: 0, count: halfN)
        var tmpAReal = [Float](repeating: 0, count: halfN)
        var tmpAImag = [Float](repeating: 0, count: halfN)
        var tmpBReal = [Float](repeating: 0, count: halfN)
        var tmpBImag = [Float](repeating: 0, count: halfN)
        var bandA = [Float](repeating: 0, count: fftLen)
        var bandB = [Float](repeating: 0, count: fftLen)

        var energyPrefixA = [Double](repeating: 0, count: height + 1)
        var energyPrefixB = [Double](repeating: 0, count: height + 1)

        var totalEnergyA: Double = 0
        var totalEnergyB: Double = 0

        for band in 0..<bandCount {
            let baseIdx = band * height
            var meanA: Float = 0
            var meanB: Float = 0
            a.bands.withUnsafeBufferPointer { ptr in
                vDSP_meanv(ptr.baseAddress! + baseIdx, 1, &meanA, vDSP_Length(height))
            }
            b.bands.withUnsafeBufferPointer { ptr in
                vDSP_meanv(ptr.baseAddress! + baseIdx, 1, &meanB, vDSP_Length(height))
            }
            var negMeanA = -meanA
            var negMeanB = -meanB
            bandA.withUnsafeMutableBufferPointer { dst in
                a.bands.withUnsafeBufferPointer { src in
                    vDSP_vsadd(src.baseAddress! + baseIdx, 1, &negMeanA, dst.baseAddress!, 1, vDSP_Length(height))
                }
                if fftLen > height {
                    memset(dst.baseAddress! + height, 0, (fftLen - height) * MemoryLayout<Float>.size)
                }
            }
            bandB.withUnsafeMutableBufferPointer { dst in
                b.bands.withUnsafeBufferPointer { src in
                    vDSP_vsadd(src.baseAddress! + baseIdx, 1, &negMeanB, dst.baseAddress!, 1, vDSP_Length(height))
                }
                if fftLen > height {
                    memset(dst.baseAddress! + height, 0, (fftLen - height) * MemoryLayout<Float>.size)
                }
            }

            // Accumulate per-row signal energy across all bands.
            var runA: Double = 0
            var runB: Double = 0
            for r in 0..<height {
                let va = Double(bandA[r])
                let vb = Double(bandB[r])
                runA += va * va
                runB += vb * vb
                energyPrefixA[r + 1] += runA
                energyPrefixB[r + 1] += runB
            }
            totalEnergyA += runA
            totalEnergyB += runB

            // Pack even/odd into split complex and run forward real FFT.
            tmpAReal.withUnsafeMutableBufferPointer { ar in
                tmpAImag.withUnsafeMutableBufferPointer { ai in
                    tmpBReal.withUnsafeMutableBufferPointer { br in
                        tmpBImag.withUnsafeMutableBufferPointer { bi in
                            var splitA = DSPSplitComplex(realp: ar.baseAddress!, imagp: ai.baseAddress!)
                            var splitB = DSPSplitComplex(realp: br.baseAddress!, imagp: bi.baseAddress!)
                            bandA.withUnsafeBytes { bytes in
                                let complexPtr = bytes.bindMemory(to: DSPComplex.self).baseAddress!
                                vDSP_ctoz(complexPtr, 2, &splitA, 1, vDSP_Length(halfN))
                            }
                            bandB.withUnsafeBytes { bytes in
                                let complexPtr = bytes.bindMemory(to: DSPComplex.self).baseAddress!
                                vDSP_ctoz(complexPtr, 2, &splitB, 1, vDSP_Length(halfN))
                            }
                            vDSP_fft_zrip(fftSetup, &splitA, 1, log2n, FFTDirection(kFFTDirection_Forward))
                            vDSP_fft_zrip(fftSetup, &splitB, 1, log2n, FFTDirection(kFFTDirection_Forward))

                            // Accumulate A * conj(B) across bands (packed real-FFT format).
                            accReal[0] += ar[0] * br[0]
                            accImag[0] += ai[0] * bi[0]
                            for k in 1..<halfN {
                                let aR = ar[k], aI = ai[k]
                                let bR = br[k], bI = bi[k]
                                accReal[k] += aR * bR + aI * bI
                                accImag[k] += aI * bR - aR * bI
                            }
                        }
                    }
                }
            }
        }

        // Nearly flat/uniform region -> let Vision handle or check zero shift.
        guard totalEnergyA > 1e-2, totalEnergyB > 1e-2 else {
            return nil
        }

        // Single inverse real FFT for the summed cross-correlation across all 4 bands.
        var corr = [Float](repeating: 0, count: fftLen)
        accReal.withUnsafeMutableBufferPointer { cr in
            accImag.withUnsafeMutableBufferPointer { ci in
                var splitC = DSPSplitComplex(realp: cr.baseAddress!, imagp: ci.baseAddress!)
                vDSP_fft_zrip(fftSetup, &splitC, 1, log2n, FFTDirection(kFFTDirection_Inverse))
                corr.withUnsafeMutableBytes { bytes in
                    let outPtr = bytes.bindMemory(to: DSPComplex.self).baseAddress!
                    vDSP_ztoc(&splitC, 1, outPtr, 2, vDSP_Length(halfN))
                }
            }
        }

        let invScale = 1.0 / Double(2 * fftLen)
        let minOverlap = max(16, height / 10)
        let maxShift = height - minOverlap

        // Collect top-K peak candidates by squared normalized cross-correlation
        // (avoids 1600+ `sqrt` calls and skips negative-correlation shifts immediately).
        let topK = 4
        var topCandidates: [(dy: Int, scoreSq: Double)] = []
        topCandidates.reserveCapacity(topK + 1)

        corr.withUnsafeBufferPointer { corrBuf in
            energyPrefixA.withUnsafeBufferPointer { eABuf in
                energyPrefixB.withUnsafeBufferPointer { eBBuf in
                    let corrPtr = corrBuf.baseAddress!
                    let eAPtr = eABuf.baseAddress!
                    let eBPtr = eBBuf.baseAddress!
                    let eATotal = eAPtr[height]
                    let eBTotal = eBPtr[height]
                    let invScaleSq = invScale * invScale

                    for dy in -maxShift...maxShift {
                        let corrIdx = dy >= 0 ? dy : (fftLen + dy)
                        let rawDot = Double(corrPtr[corrIdx])
                        guard rawDot > 0 else { continue }
                        let eA: Double
                        let eB: Double
                        if dy >= 0 {
                            eA = eATotal - eAPtr[dy]
                            eB = eBPtr[height - dy]
                        } else {
                            let k = -dy
                            eA = eAPtr[height - k]
                            eB = eBTotal - eBPtr[k]
                        }
                        let denom = eA * eB
                        guard denom > 1e-4 else { continue }
                        let nccSq = (rawDot * rawDot * invScaleSq) / denom
                        if topCandidates.count < topK || nccSq > topCandidates[topCandidates.count - 1].scoreSq {
                            if let existingIdx = topCandidates.firstIndex(where: { abs($0.dy - dy) <= 2 }) {
                                if nccSq > topCandidates[existingIdx].scoreSq {
                                    topCandidates[existingIdx] = (dy, nccSq)
                                    topCandidates.sort { $0.scoreSq > $1.scoreSq }
                                }
                            } else {
                                topCandidates.append((dy, nccSq))
                                topCandidates.sort { $0.scoreSq > $1.scoreSq }
                                if topCandidates.count > topK {
                                    topCandidates.removeLast()
                                }
                            }
                        }
                    }
                }
            }
        }

        // Exact multi-column RGB Mean Absolute Difference (MAD) verification
        // using SIMD16<UInt16> lane accumulators (reduces every 32 rows to avoid overflow).
        let rowStride = sampleColumnCount * 3
        func meanAbsoluteDifference(for dy: Int, rowStep: Int = 1) -> Double {
            let overlap = height - abs(dy)
            guard overlap > 0 else { return .infinity }
            let startA = dy >= 0 ? dy : 0
            let startB = dy >= 0 ? 0 : -dy
            var totalDiff: Int = 0
            var rowsSampled = 0
            a.rgbSamples.withUnsafeBufferPointer { bufA in
                b.rgbSamples.withUnsafeBufferPointer { bufB in
                    let baseA = bufA.baseAddress!
                    let baseB = bufB.baseAddress!
                    var acc = SIMD16<UInt16>.zero
                    var batchRows = 0
                    var r = 0
                    while r < overlap {
                        let ptrA = baseA + (startA + r) * rowStride
                        let ptrB = baseB + (startB + r) * rowStride
                        var i = 0
                        while i < rowStride {
                            let va = UnsafeRawPointer(ptrA + i).loadUnaligned(as: SIMD16<UInt8>.self)
                            let vb = UnsafeRawPointer(ptrB + i).loadUnaligned(as: SIMD16<UInt8>.self)
                            let hi = va.replacing(with: vb, where: va .< vb)
                            let lo = vb.replacing(with: va, where: va .< vb)
                            acc &+= SIMD16<UInt16>(truncatingIfNeeded: hi &- lo)
                            i += 16
                        }
                        rowsSampled += 1
                        batchRows += 1
                        if batchRows == 32 {
                            let sum32 = SIMD8<UInt32>(truncatingIfNeeded: acc.lowHalf)
                                &+ SIMD8<UInt32>(truncatingIfNeeded: acc.highHalf)
                            totalDiff &+= Int(sum32.wrappedSum())
                            acc = .zero
                            batchRows = 0
                        }
                        r += rowStep
                    }
                    if batchRows > 0 {
                        let sum32 = SIMD8<UInt32>(truncatingIfNeeded: acc.lowHalf)
                            &+ SIMD8<UInt32>(truncatingIfNeeded: acc.highHalf)
                        totalDiff &+= Int(sum32.wrappedSum())
                    }
                }
            }
            return Double(totalDiff) / Double(rowsSampled * rowStride)
        }

        // Coarse check on top-K FFT peaks + dy=0 (step=4 -> 4x fewer rows scanned).
        let coarseStep = height >= 128 ? 4 : 1
        var bestDy = 0
        var bestMAD = meanAbsoluteDifference(for: 0, rowStep: coarseStep)
        let zeroMAD = bestMAD
        var secondBestMAD = Double.infinity

        for cand in topCandidates where cand.dy != 0 {
            let mad = meanAbsoluteDifference(for: cand.dy, rowStep: coarseStep)
            if mad < bestMAD {
                if abs(cand.dy - bestDy) > 2 {
                    secondBestMAD = bestMAD
                }
                bestMAD = mad
                bestDy = cand.dy
            } else if abs(cand.dy - bestDy) > 2 && mad < secondBestMAD {
                secondBestMAD = mad
            }
        }

        // Fine full-row verification on winning shift ± 1.
        let centerDy = bestDy
        bestMAD = meanAbsoluteDifference(for: centerDy, rowStep: 1)
        for delta in [-1, 1] {
            let d = centerDy + delta
            guard abs(d) <= maxShift else { continue }
            let mad = meanAbsoluteDifference(for: d, rowStep: 1)
            if mad < bestMAD {
                bestMAD = mad
                bestDy = d
            }
        }

        // High-confidence vertical match check:
        // - Per-channel MAD <= 10.0 (out of 255)
        // - Not ambiguous with a completely different shift (e.g. uniform/periodic texture)
        guard bestMAD <= 10.0 else {
            return nil
        }
        let refinedZeroMAD = bestDy == 0 ? bestMAD : (zeroMAD <= 12.0 ? meanAbsoluteDifference(for: 0, rowStep: 1) : zeroMAD)
        if bestDy != 0 && refinedZeroMAD <= bestMAD + 0.5 {
            return 0
        }
        if bestDy != 0 && secondBestMAD <= bestMAD + 0.5 && bestMAD > 0.25 {
            return nil
        }
        return bestDy
    }

    /// Zero-copy vertical scroll registration directly on two 32BGRA `CVPixelBuffer`s,
    /// avoiding `CGImage` allocation on the common FFT + SIMD16 matching path.
    public static func verticalOffset(
        earlier: CVPixelBuffer,
        later: CVPixelBuffer,
        area: CGRect? = nil
    ) -> Int? {
        guard CVPixelBufferGetPixelFormatType(earlier) == kCVPixelFormatType_32BGRA,
              CVPixelBufferGetPixelFormatType(later) == kCVPixelFormatType_32BGRA else {
            return nil
        }
        guard CVPixelBufferLockBaseAddress(earlier, .readOnly) == kCVReturnSuccess else {
            return nil
        }
        defer { CVPixelBufferUnlockBaseAddress(earlier, .readOnly) }
        guard CVPixelBufferLockBaseAddress(later, .readOnly) == kCVReturnSuccess else {
            return nil
        }
        defer { CVPixelBufferUnlockBaseAddress(later, .readOnly) }

        let widthA = CVPixelBufferGetWidth(earlier)
        let heightA = CVPixelBufferGetHeight(earlier)
        let widthB = CVPixelBufferGetWidth(later)
        let heightB = CVPixelBufferGetHeight(later)
        guard widthA == widthB, heightA == heightB, widthA >= 16, heightA >= 16,
              let ptrA = CVPixelBufferGetBaseAddress(earlier)?.assumingMemoryBound(to: UInt8.self),
              let ptrB = CVPixelBufferGetBaseAddress(later)?.assumingMemoryBound(to: UInt8.self) else {
            return nil
        }

        let bprA = CVPixelBufferGetBytesPerRow(earlier)
        let bprB = CVPixelBufferGetBytesPerRow(later)
        let rowStart = area.map { Int($0.minY) } ?? 0
        let height = area.map { Int($0.height) } ?? heightA
        guard rowStart >= 0, height >= 16, rowStart + height <= heightA else { return nil }

        let cols = sampledColumnIndices(width: widthA)
        let stripsA = extractStrips(
            ptr: ptrA,
            bytesPerRow: bprA,
            rowStart: rowStart,
            height: height,
            cols: cols,
            channelOffsets: (2, 1, 0)
        )
        let stripsB = extractStrips(
            ptr: ptrB,
            bytesPerRow: bprB,
            rowStart: rowStart,
            height: height,
            cols: cols,
            channelOffsets: (2, 1, 0)
        )
        if let fast = matchStrips(earlier: stripsA, later: stripsB) {
            return fast
        }
        // Rare low-confidence fallback to Vision on cropped CGImages.
        let csA = resolveColorSpace(for: earlier)
        let csB = resolveColorSpace(for: later)
        guard let croppedA = makeCroppedBGRACGImage(
            ptr: ptrA, width: widthA, bytesPerRow: bprA,
            rowStart: rowStart, rowCount: height, colorSpace: csA
        ),
        let croppedB = makeCroppedBGRACGImage(
            ptr: ptrB, width: widthB, bytesPerRow: bprB,
            rowStart: rowStart, rowCount: height, colorSpace: csB
        ) else {
            return nil
        }
        return visionVerticalOffset(croppedEarlier: croppedA, croppedLater: croppedB)
    }

    private static func resolveColorSpace(for pixelBuffer: CVPixelBuffer) -> CGColorSpace {
        if let attachment = CVBufferCopyAttachment(pixelBuffer, kCVImageBufferCGColorSpaceKey, nil),
           CFGetTypeID(attachment) == CGColorSpace.typeID {
            let cs = attachment as! CGColorSpace
            if cs.model == .rgb {
                return cs
            }
        }
        return CGColorSpaceCreateDeviceRGB()
    }

    private static func makeCroppedBGRACGImage(
        ptr: UnsafePointer<UInt8>,
        width: Int,
        bytesPerRow: Int,
        rowStart: Int,
        rowCount: Int,
        colorSpace: CGColorSpace
    ) -> CGImage? {
        guard width > 0, rowCount > 0 else { return nil }
        let packedBPR = width * 4
        var packed = Data(count: rowCount * packedBPR)
        packed.withUnsafeMutableBytes { dstRaw in
            let dst = dstRaw.baseAddress!
            let src = ptr.advanced(by: rowStart * bytesPerRow)
            if bytesPerRow == packedBPR {
                memcpy(dst, src, rowCount * packedBPR)
            } else {
                for r in 0..<rowCount {
                    memcpy(dst.advanced(by: r * packedBPR), src.advanced(by: r * bytesPerRow), packedBPR)
                }
            }
        }
        guard let provider = CGDataProvider(data: packed as CFData) else { return nil }
        let bitmapInfo = CGBitmapInfo(
            rawValue: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        )
        return CGImage(
            width: width,
            height: rowCount,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: packedBPR,
            space: colorSpace,
            bitmapInfo: bitmapInfo,
            provider: provider,
            decode: nil,
            shouldInterpolate: false,
            intent: .defaultIntent
        )
    }

    /// How many pixel rows `later` is scrolled down relative to `earlier`
    /// (negative when scrolled up), measured inside pre-cropped scrolling areas.
    static func verticalOffset(croppedEarlier a: CGImage, croppedLater b: CGImage) -> Int? {
        if a.width == b.width, a.height == b.height, a.width >= 16, a.height >= 16,
           let stripsA = extractStrips(from: a),
           let stripsB = extractStrips(from: b),
           let fastOffset = matchStrips(earlier: stripsA, later: stripsB) {
            return fastOffset
        }
        return visionVerticalOffset(croppedEarlier: a, croppedLater: b)
    }

    private static func visionVerticalOffset(croppedEarlier a: CGImage, croppedLater b: CGImage) -> Int? {
        let request = VNTranslationalImageRegistrationRequest(targetedCGImage: a)
        do {
            try VNImageRequestHandler(cgImage: b, options: [:]).perform([request])
        } catch {
            return nil
        }
        guard let observation = request.results?.first as? VNImageTranslationAlignmentObservation else {
            return nil
        }
        return Int(observation.alignmentTransform.ty.rounded())
    }
}

// MARK: - Live SCStream Support & Bounded Coalescing Mailbox

extension ScrollCaptureController {
    internal enum StreamEvent: @unchecked Sendable {
        case frame(CVPixelBuffer)
        case previewFlush
        case streamEnded(hadError: Bool)
        case stopped
    }

    /// Single-slot bounded latest-frame mailbox providing drop-while-busy backpressure
    /// and zero-polling wakeup between the `SCStreamOutput` queue and the capture task.
    internal final class StreamFrameMailbox: @unchecked Sendable {
        private struct PixelBufferBox: @unchecked Sendable {
            let buffer: CVPixelBuffer
        }

        private struct State: @unchecked Sendable {
            var latestFrame: PixelBufferBox?
            var previewFlushPending = false
            var droppedFrameCount = 0
            var isStopped = false
            var endedWithError: Bool?
            var waiter: CheckedContinuation<StreamEvent, Never>?
        }

        private let state = OSAllocatedUnfairLock<State>(initialState: State())

        internal var droppedFrameCount: Int {
            state.withLock { $0.droppedFrameCount }
        }

        internal func deliver(_ pixelBuffer: CVPixelBuffer) {
            let box = PixelBufferBox(buffer: pixelBuffer)
            let waiterToResume: CheckedContinuation<StreamEvent, Never>? = state.withLock { s in
                guard !s.isStopped, s.endedWithError == nil else { return nil }
                if let waiter = s.waiter {
                    s.waiter = nil
                    return waiter
                }
                if s.latestFrame != nil {
                    s.droppedFrameCount &+= 1
                }
                s.latestFrame = box
                return nil
            }
            waiterToResume?.resume(returning: .frame(box.buffer))
        }

        internal func signalPreviewFlush() {
            let waiterToResume: CheckedContinuation<StreamEvent, Never>? = state.withLock { s in
                guard !s.isStopped, s.endedWithError == nil else { return nil }
                if let waiter = s.waiter {
                    s.waiter = nil
                    return waiter
                }
                s.previewFlushPending = true
                return nil
            }
            waiterToResume?.resume(returning: .previewFlush)
        }

        internal func markStreamEnded(hadError: Bool) {
            let waiterToResume: CheckedContinuation<StreamEvent, Never>? = state.withLock { s in
                guard !s.isStopped, s.endedWithError == nil else { return nil }
                s.endedWithError = hadError
                s.previewFlushPending = false
                if hadError {
                    s.latestFrame = nil
                }
                let waiter = s.waiter
                s.waiter = nil
                return waiter
            }
            waiterToResume?.resume(returning: .streamEnded(hadError: hadError))
        }

        internal func signalStop() {
            let waiterToResume: CheckedContinuation<StreamEvent, Never>? = state.withLock { s in
                s.isStopped = true
                s.latestFrame = nil
                s.previewFlushPending = false
                let waiter = s.waiter
                s.waiter = nil
                return waiter
            }
            waiterToResume?.resume(returning: .stopped)
        }

        internal func nextEvent() async -> StreamEvent {
            if Task.isCancelled {
                signalStop()
                return .stopped
            }
            return await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    let immediate: StreamEvent? = state.withLock { s in
                        if s.isStopped {
                            return .stopped
                        }
                        if let box = s.latestFrame {
                            s.latestFrame = nil
                            return .frame(box.buffer)
                        }
                        if s.previewFlushPending {
                            s.previewFlushPending = false
                            return .previewFlush
                        }
                        if let hadError = s.endedWithError {
                            return .streamEnded(hadError: hadError)
                        }
                        s.waiter = continuation
                        return nil
                    }
                    if let immediate {
                        continuation.resume(returning: immediate)
                    }
                }
            } onCancel: {
                self.signalStop()
            }
        }
    }

    internal protocol PixelBufferStreamSource: AnyObject, Sendable {
        var mailbox: StreamFrameMailbox { get }
        func nextEvent() async -> StreamEvent
        func stop() async
    }

    /// Owned reusable tightly-packed 32BGRA reference buffer for the last stitched frame.
    /// Avoids retaining ScreenCaptureKit IOSurfaces across idle pauses while enabling
    /// zero-CGImage comparison, header detection, and strip extraction.
    private final class RawBGRAFrame {
        var width: Int
        var height: Int
        var bytesPerRow: Int
        var pixels: [UInt8]
        var colorSpace: CGColorSpace

        init(width: Int, height: Int, colorSpace: CGColorSpace) {
            self.width = width
            self.height = height
            self.bytesPerRow = width * 4
            self.pixels = [UInt8](repeating: 0, count: height * width * 4)
            self.colorSpace = colorSpace
        }

        func update(
            from srcBase: UnsafePointer<UInt8>,
            width: Int,
            height: Int,
            srcBytesPerRow: Int,
            colorSpace: CGColorSpace
        ) {
            let needed = height * width * 4
            if pixels.count != needed {
                pixels = [UInt8](repeating: 0, count: needed)
            }
            self.width = width
            self.height = height
            self.bytesPerRow = width * 4
            self.colorSpace = colorSpace
            let dstBPR = self.bytesPerRow
            pixels.withUnsafeMutableBufferPointer { dstBuf in
                let dst = dstBuf.baseAddress!
                if srcBytesPerRow == dstBPR {
                    memcpy(dst, srcBase, needed)
                } else {
                    for r in 0..<height {
                        memcpy(dst.advanced(by: r * dstBPR), srcBase.advanced(by: r * srcBytesPerRow), dstBPR)
                    }
                }
            }
        }

        func isIdentical(
            to srcBase: UnsafePointer<UInt8>,
            width: Int,
            height: Int,
            srcBytesPerRow: Int
        ) -> Bool {
            guard self.width == width, self.height == height else { return false }
            let rowBytes = bytesPerRow
            return pixels.withUnsafeBufferPointer { bufA in
                let ptrA = bufA.baseAddress!
                // Probe 16 evenly spaced rows first to reject scrolling frames in ~2µs.
                let probeCount = min(16, height)
                if probeCount > 0 {
                    let step = max(1, height / probeCount)
                    var r = step / 2
                    while r < height {
                        if memcmp(ptrA.advanced(by: r * rowBytes), srcBase.advanced(by: r * srcBytesPerRow), rowBytes) != 0 {
                            return false
                        }
                        r += step
                    }
                }
                if srcBytesPerRow == rowBytes {
                    return memcmp(ptrA, srcBase, height * rowBytes) == 0
                }
                for r in 0..<height {
                    if memcmp(ptrA.advanced(by: r * rowBytes), srcBase.advanced(by: r * srcBytesPerRow), rowBytes) != 0 {
                        return false
                    }
                }
                return true
            }
        }

        func makeCroppedCGImage(rowStart: Int, rowCount: Int) -> CGImage? {
            guard rowStart >= 0, rowCount > 0, rowStart + rowCount <= height else { return nil }
            return pixels.withUnsafeBufferPointer { buf in
                ScrollCaptureController.makeCroppedBGRACGImage(
                    ptr: buf.baseAddress!,
                    width: width,
                    bytesPerRow: bytesPerRow,
                    rowStart: rowStart,
                    rowCount: rowCount,
                    colorSpace: colorSpace
                )
            }
        }
    }

    /// Live `SCStream` output wrapper delivering IOSurface-backed `CVPixelBuffer`s at up to 60 Hz.
    private final class LiveScrollStream: NSObject, SCStreamOutput, SCStreamDelegate, PixelBufferStreamSource, @unchecked Sendable {
        let mailbox = StreamFrameMailbox()
        private let outputQueue = DispatchQueue(label: "com.capso.scrollcapture.stream", qos: .userInitiated)
        private var stream: SCStream?
        private let stopLock = OSAllocatedUnfairLock<Bool>(initialState: false)

        static func start(
            filter: SCContentFilter,
            baseConfiguration: SCStreamConfiguration
        ) async throws -> LiveScrollStream {
            let streamConfig = SCStreamConfiguration()
            streamConfig.captureResolution = baseConfiguration.captureResolution
            streamConfig.showsCursor = baseConfiguration.showsCursor
            streamConfig.sourceRect = baseConfiguration.sourceRect
            streamConfig.width = baseConfiguration.width
            streamConfig.height = baseConfiguration.height
            streamConfig.pixelFormat = kCVPixelFormatType_32BGRA
            streamConfig.minimumFrameInterval = CMTime(value: 1, timescale: 60)
            streamConfig.queueDepth = 3

            let live = LiveScrollStream()
            let scStream = SCStream(filter: filter, configuration: streamConfig, delegate: live)
            live.stream = scStream
            try scStream.addStreamOutput(live, type: .screen, sampleHandlerQueue: live.outputQueue)
            do {
                try await scStream.startCapture()
            } catch {
                live.mailbox.signalStop()
                live.stream = nil
                throw error
            }
            return live
        }

        /// Immortal retained CFString pointer for `SCStreamFrameInfo.status.rawValue`
        /// so `CFDictionaryGetValue` runs without bridging or ARC traffic at 60 Hz.
        private nonisolated(unsafe) static let frameStatusKey: UnsafeRawPointer =
            UnsafeRawPointer(Unmanaged.passRetained(SCStreamFrameInfo.status.rawValue as CFString).toOpaque())

        @inline(__always)
        private static func isCompleteFrame(_ sampleBuffer: CMSampleBuffer) -> Bool {
            guard let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false),
                  CFArrayGetCount(attachments) > 0,
                  let rawDict = CFArrayGetValueAtIndex(attachments, 0) else {
                return true
            }
            let dict = unsafeBitCast(rawDict, to: CFDictionary.self)
            guard let rawValue = CFDictionaryGetValue(dict, frameStatusKey) else {
                return true
            }
            var statusValue: Int = -1
            let cfNum = unsafeBitCast(rawValue, to: CFNumber.self)
            guard CFGetTypeID(cfNum) == CFNumberGetTypeID(),
                  CFNumberGetValue(cfNum, .nsIntegerType, &statusValue) else {
                return true
            }
            return statusValue == SCFrameStatus.complete.rawValue
        }

        func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
            guard type == .screen else { return }
            guard Self.isCompleteFrame(sampleBuffer) else { return }
            guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
            mailbox.deliver(pixelBuffer)
        }

        func stream(_ stream: SCStream, didStopWithError error: Error) {
            mailbox.markStreamEnded(hadError: true)
        }

        func nextEvent() async -> StreamEvent {
            await mailbox.nextEvent()
        }

        func stop() async {
            mailbox.signalStop()
            let shouldStop = stopLock.withLock { stopped -> Bool in
                if stopped { return false }
                stopped = true
                return true
            }
            guard shouldStop, let scStream = stream else { return }
            stream = nil
            try? await scStream.stopCapture()
        }
    }
}
