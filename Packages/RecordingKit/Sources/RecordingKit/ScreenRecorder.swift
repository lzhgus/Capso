// Packages/RecordingKit/Sources/RecordingKit/ScreenRecorder.swift

import Foundation
import AVFoundation
import CoreMedia
import CoreVideo
import Observation
import enum SharedKit.RecordingResolution
@preconcurrency import ScreenCaptureKit

// MARK: - Debug Log

func capsoLog(_ msg: String) {
    #if DEBUG
    NSLog("[Capso] %@", msg)
    #endif
}

// MARK: - Errors

public enum RecordingError: Error, LocalizedError {
    case noMatchingDisplay, writerSetupFailed(String), writerFailedToStart
    case writerFailed(Error?), notRecording, alreadyRecording, cancelled, noFramesCaptured
    case windowNotFound(CGWindowID)

    public var errorDescription: String? {
        switch self {
        case .noMatchingDisplay: return "No matching display."
        case .writerSetupFailed(let r): return "Writer setup: \(r)"
        case .writerFailedToStart: return "Writer failed to start."
        case .writerFailed(let e): return "Writer: \(e?.localizedDescription ?? "?")"
        case .notRecording: return "Not recording."
        case .alreadyRecording: return "Already recording."
        case .cancelled: return "Cancelled."
        case .noFramesCaptured: return "No frames captured."
        case .windowNotFound(let id): return "Window not found: \(id)."
        }
    }
}

// MARK: - ScreenRecorder

@MainActor
@Observable
public final class ScreenRecorder {
    private static let excludedWindowLookupDelay: Duration = .milliseconds(30)
    private static let excludedWindowLookupAttempts = 8

    public internal(set) var state: RecordingState = .idle
    public private(set) var elapsedTime: TimeInterval = 0
    public private(set) var error: Error?

    /// Fires at most once per recording when ScreenCaptureKit stops the stream on its own.
    @ObservationIgnored
    public var onStreamInterrupted: (@MainActor (Error) -> Void)?

    /// Fires at most once per recording when free disk space drops below `DiskSpace.minimumToKeepRecording`.
    @ObservationIgnored
    public var onDiskSpaceLow: (@MainActor () -> Void)?

    /// Fires at most once per recording for each kind of audio problem.
    @ObservationIgnored
    public var onAudioIssue: (@MainActor (AudioIssue) -> Void)?

    @ObservationIgnored
    let audioMonitor = AudioActivityMonitor()

    public static var recordingDirectory: URL { FileManager.default.temporaryDirectory }
    static let diskSpaceCheckInterval: TimeInterval = 10
    static let audioIssueCheckInterval: TimeInterval = 1

    @ObservationIgnored
    var availableDiskBytes: (URL) -> Int64? = DiskSpace.availableBytes(at:)
    private var lastDiskSpaceCheck: TimeInterval = 0
    private var lastAudioIssueCheck: TimeInterval = 0
    private var diskSpaceLowReported = false

    private var stream: SCStream?
    private var streamOutput: StreamOutput?
    private var recordingQueue: DispatchQueue?
    private let writer = RecordingWriter()
    private var elapsedTimer: Timer?
    private var recordingStartTime: Date?
    var outputFileURL: URL?
    private var recordingConfig: RecordingConfig?
    private var recordingSourceSize: CGSize?
    private var streamInterrupted = false

    public init() {}

    public func startRecording(
        config: RecordingConfig,
        excludeWindowIDs: [CGWindowID] = []
    ) async throws {
        capsoLog("startRecording target=\(config.target)")
        guard state == .idle else { throw RecordingError.alreadyRecording }

        state = .preparing
        error = nil
        elapsedTime = 0
        recordingConfig = config

        do {
            let fileURL = Self.recordingDirectory
                .appendingPathComponent("capso_recording_\(UUID().uuidString).mov")
            outputFileURL = fileURL

            // Set up SCStream first (creates the dispatch queue)
            let streamSetup = try await setupStream(config: config, excludeWindowIDs: excludeWindowIDs)
            recordingSourceSize = streamSetup.sourceSize

            // Create writer ON the recording dispatch queue (thread affinity —
            // AVAssetWriter's AAC encoder must be created and used on same thread)
            let wr = writer
            let cfg = config
            let w = streamSetup.dimensions.w; let h = streamSetup.dimensions.h; let url = fileURL
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                self.recordingQueue!.async {
                    do {
                        try wr.setup(outputURL: url, config: cfg, videoWidth: w, videoHeight: h)
                        cont.resume()
                    } catch { cont.resume(throwing: error) }
                }
            }
            try await stream?.startCapture()
            writer.activate()
            InterruptedRecording.mark(fileURL)
            audioMonitor.start(
                expectMicrophone: config.captureMicrophone,
                expectSystemAudio: config.captureSystemAudio,
                at: Date()
            )

            state = .recording
            recordingStartTime = Date()
            startElapsedTimer()
            capsoLog("Recording started")
        } catch {
            state = .idle; self.error = error; cleanup(removeOutputFile: true); throw error
        }
    }

    public func pause() {
        guard state == .recording else { return }
        state = .paused; writer.deactivate(); stopElapsedTimer()
    }

    public func resume() {
        guard state == .paused else { return }
        state = .recording; writer.activate(); startElapsedTimer()
    }

    public func stopRecording() async throws -> RecordingResult {
        capsoLog("stopRecording state=\(state.rawValue)")
        guard state == .recording || state == .paused else { throw RecordingError.notRecording }

        state = .stopping
        stopElapsedTimer()
        writer.deactivate()
        if let s = stream, !streamInterrupted {
            do {
                try await s.stopCapture()
            } catch {
                capsoLog("stopCapture failed (continuing to finalize): \(error)")
            }
        }

        guard writer.hasWrittenFrames else {
            capsoLog("No frames written"); cleanup(removeOutputFile: true); state = .idle
            throw RecordingError.noFramesCaptured
        }

        await writer.finalize()

        if let e = writer.error {
            capsoLog("Writer error: \(e)"); cleanup(removeOutputFile: true); state = .idle
            throw RecordingError.writerFailed(e)
        }

        guard let url = outputFileURL, let cfg = recordingConfig else {
            cleanup(); state = .idle; throw RecordingError.notRecording
        }

        let result = RecordingResult(
            fileURL: url,
            duration: elapsedTime,
            format: cfg.format,
            size: recordingSourceSize ?? .zero
        )
        capsoLog("Done: \(url.lastPathComponent) \(elapsedTime)s")
        cleanup(); state = .idle
        return result
    }

    // MARK: - SCStream

    private func setupStream(config: RecordingConfig, excludeWindowIDs: [CGWindowID]) async throws -> RecordingStreamSetup {
        let excludeSet = Set(excludeWindowIDs)
        let content = try await shareableContent(excludingWindowIDs: excludeSet)
        let target = try makeStreamTarget(for: config, content: content, excludeSet: excludeSet)
        let sc = SCStreamConfiguration()

        sc.width = target.dimensions.w
        sc.height = target.dimensions.h
        if let sourceRect = target.sourceRect {
            sc.sourceRect = sourceRect
        }
        sc.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(config.fps))
        sc.showsCursor = config.showCursor
        sc.queueDepth = 5
        sc.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange  // NV12
        sc.ignoreShadowsSingleWindow = true

        if config.captureSystemAudio {
            sc.capturesAudio = true
            sc.sampleRate = 48000
            sc.excludesCurrentProcessAudio = true
            // Don't set channelCount — use default (stereo).
        }
        if config.captureMicrophone {
            sc.captureMicrophone = true
            sc.microphoneCaptureDeviceID = config.microphoneDeviceID
        }

        capsoLog("Stream: \(target.dimensions.w)x\(target.dimensions.h) NV12")

        let output = StreamOutput()
        let captureStream = SCStream(filter: target.filter, configuration: sc, delegate: output)

        let wr = writer
        output.onVideo = { buf in wr.appendVideo(buf) }
        let monitor = audioMonitor
        output.onSystemAudio = { buf in
            monitor.systemAudioBuffer(at: Date())
            wr.appendSystemAudio(buf)
        }
        output.onMicAudio = { buf in
            let peak = monitor.needsMicrophonePeak ? AudioLevel.peakDecibels(of: buf) : nil
            monitor.microphoneBuffer(peakDecibels: peak, at: Date())
            wr.appendMicAudio(buf)
        }
        let outputID = ObjectIdentifier(output)
        output.onStreamStopped = { [weak self] error in
            Task { @MainActor [weak self] in
                guard let self, self.streamOutput.map(ObjectIdentifier.init) == outputID else { return }
                self.handleStreamStopped(error: error)
            }
        }

        let queue = DispatchQueue(label: "com.capso.recording", qos: .userInteractive)
        self.recordingQueue = queue
        try captureStream.addStreamOutput(output, type: .screen, sampleHandlerQueue: queue)
        if config.captureSystemAudio {
            try captureStream.addStreamOutput(output, type: .audio, sampleHandlerQueue: queue)
        }
        if config.captureMicrophone {
            try captureStream.addStreamOutput(output, type: .microphone, sampleHandlerQueue: queue)
        }

        self.stream = captureStream; self.streamOutput = output
        return RecordingStreamSetup(dimensions: target.dimensions, sourceSize: target.sourceSize)
    }

    private func makeStreamTarget(
        for config: RecordingConfig,
        content: SCShareableContent,
        excludeSet: Set<CGWindowID>
    ) throws -> RecordingResolvedTarget {
        switch config.target {
        case .displayArea(let displayID, let rect):
            guard let display = content.displays.first(where: { $0.displayID == displayID }) else {
                throw RecordingError.noMatchingDisplay
            }

            // Two layers of window exclusion:
            // 1. Per-window `sharingType = .none` on Capso's recording chrome.
            // 2. `SCContentFilter(excludingWindows:)` for OS versions or
            //    windows not covered by sharingType.
            let excludedWindows = excludeSet.isEmpty
                ? []
                : content.windows.filter { excludeSet.contains($0.windowID) }
            if !excludeSet.isEmpty, excludedWindows.count != excludeSet.count {
                let missingIDs = excludeSet.subtracting(excludedWindows.map(\.windowID))
                capsoLog("Proceeding without excluding windows: \(missingIDs)")
            }
            let filter = SCContentFilter(display: display, excludingWindows: excludedWindows)
            let dimensions = RecordingVideoGeometry.dimensions(
                for: rect,
                pointPixelScale: CGFloat(filter.pointPixelScale),
                resolution: config.resolution
            )
            return RecordingResolvedTarget(
                filter: filter,
                sourceRect: rect,
                dimensions: dimensions,
                sourceSize: rect.size
            )

        case .window(let windowID):
            guard let window = content.windows.first(where: { $0.windowID == windowID }) else {
                throw RecordingError.windowNotFound(windowID)
            }
            let filter = SCContentFilter(desktopIndependentWindow: window)
            let sourceSize = filter.contentRect.size
            let dimensions = RecordingVideoGeometry.dimensions(
                for: CGRect(origin: .zero, size: sourceSize),
                pointPixelScale: CGFloat(filter.pointPixelScale),
                resolution: config.resolution
            )
            return RecordingResolvedTarget(
                filter: filter,
                sourceRect: nil,
                dimensions: dimensions,
                sourceSize: sourceSize
            )

        case .cameraOnly:
            throw RecordingError.writerSetupFailed("Camera-only recording is not implemented yet.")
        }
    }

    private func shareableContent(excludingWindowIDs excludeSet: Set<CGWindowID>) async throws -> SCShareableContent {
        var content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard !excludeSet.isEmpty else { return content }

        for attempt in 1...Self.excludedWindowLookupAttempts {
            var missingIDs = excludeSet
            for window in content.windows {
                if missingIDs.remove(window.windowID) != nil, missingIDs.isEmpty {
                    break
                }
            }
            if missingIDs.isEmpty {
                if attempt > 1 {
                    capsoLog("Excluded windows became visible after \(attempt) attempts")
                }
                return content
            }

            if attempt == Self.excludedWindowLookupAttempts {
                capsoLog("Timed out waiting for excluded windows: \(missingIDs)")
                return content
            }

            try? await Task.sleep(for: Self.excludedWindowLookupDelay)
            content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        }

        return content
    }

    func handleStreamStopped(error: Error) {
        guard state.isActive, !streamInterrupted else {
            capsoLog("Ignoring stream stop in state=\(state.rawValue)")
            return
        }
        capsoLog("Stream stopped unexpectedly: \(error)")
        streamInterrupted = true
        writer.deactivate()
        stopElapsedTimer()
        onStreamInterrupted?(error)
    }

    private func startElapsedTimer() {
        recordingStartTime = Date()
        let base = elapsedTime
        elapsedTimer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, let s = self.recordingStartTime else { return }
                let now = Date()
                self.elapsedTime = base + now.timeIntervalSince(s)
                self.checkDiskSpaceIfDue(elapsed: self.elapsedTime)
                if self.elapsedTime - self.lastAudioIssueCheck >= Self.audioIssueCheckInterval {
                    self.lastAudioIssueCheck = self.elapsedTime
                    self.reportAudioIssues(at: now)
                }
            }
        }
    }

    func reportAudioIssues(at now: Date) {
        guard state == .recording else { return }
        for issue in audioMonitor.newIssues(at: now) {
            capsoLog("Audio issue: \(issue)")
            onAudioIssue?(issue)
        }
    }

    func checkDiskSpaceIfDue(elapsed: TimeInterval) {
        guard state == .recording, !diskSpaceLowReported,
              elapsed - lastDiskSpaceCheck >= Self.diskSpaceCheckInterval else { return }
        lastDiskSpaceCheck = elapsed
        guard let available = availableDiskBytes(Self.recordingDirectory),
              available < DiskSpace.minimumToKeepRecording else { return }
        capsoLog("Free disk space low (\(available) bytes), stopping recording")
        diskSpaceLowReported = true
        onDiskSpaceLow?()
    }

    private func stopElapsedTimer() {
        elapsedTimer?.invalidate(); elapsedTimer = nil; recordingStartTime = nil
    }

    private func cleanup(removeOutputFile: Bool = false) {
        if removeOutputFile, let url = outputFileURL {
            try? FileManager.default.removeItem(at: url)
        }
        outputFileURL = nil
        stream = nil; streamOutput = nil; recordingConfig = nil; recordingQueue = nil; recordingSourceSize = nil
        streamInterrupted = false
        lastDiskSpaceCheck = 0; lastAudioIssueCheck = 0; diskSpaceLowReported = false
        writer.reset(); stopElapsedTimer()
        InterruptedRecording.clear()
    }
}

private struct RecordingStreamSetup: Sendable {
    let dimensions: RecordingVideoDimensions
    let sourceSize: CGSize
}

private struct RecordingResolvedTarget {
    let filter: SCContentFilter
    let sourceRect: CGRect?
    let dimensions: RecordingVideoDimensions
    let sourceSize: CGSize
}

public struct RecordingVideoDimensions: Sendable, Equatable {
    public let w: Int
    public let h: Int
}

public enum RecordingVideoGeometry {
    public static func dimensions(
        for rect: CGRect,
        pointPixelScale: CGFloat,
        resolution: RecordingResolution = .original
    ) -> RecordingVideoDimensions {
        let scale = max(pointPixelScale, 1)
        let width = rect.width * scale
        let height = rect.height * scale
        if let bounds = resolution.bounds {
            let maxWidth = width >= height ? bounds.width : bounds.height
            let maxHeight = width >= height ? bounds.height : bounds.width
            let ratio = min(maxWidth / max(width, 1), maxHeight / max(height, 1))
            if ratio < 1 {
                // Round each scaled side to the nearest even pixel for NV12 / H.264.
                return RecordingVideoDimensions(
                    w: max(2, Int((width * ratio / 2).rounded()) * 2),
                    h: max(2, Int((height * ratio / 2).rounded()) * 2)
                )
            }
        }
        return RecordingVideoDimensions(
            w: max(2, Int(ceil(width / 2)) * 2),
            h: max(2, Int(ceil(height / 2)) * 2)
        )
    }
}

// MARK: - RecordingWriter

/// Writer architecture:
/// - All inputs added before startWriting
/// - .mov container
/// - AAC 48kHz 256kbps with quality + strategy keys
/// - startSession deferred to first frame PTS
final class RecordingWriter: @unchecked Sendable {
    private let lock = NSLock()
    private var assetWriter: AVAssetWriter?
    private var videoInput: AVAssetWriterInput?
    private var sysAudioInput: AVAssetWriterInput?
    private var micAudioInput: AVAssetWriterInput?
    private var sessionStarted = false
    private var active = false
    private var _written = false

    var hasWrittenFrames: Bool { lock.lock(); defer { lock.unlock() }; return _written }
    var error: Error? {
        lock.lock(); defer { lock.unlock() }
        return assetWriter?.status == .failed ? assetWriter?.error : nil
    }

    /// Set up the writer with ALL inputs, then startWriting.
    func setup(outputURL: URL, config: RecordingConfig, videoWidth: Int, videoHeight: Int) throws {
        lock.lock(); defer { lock.unlock() }

        // .mov container (NOT .mp4)
        let w: AVAssetWriter
        do { w = try AVAssetWriter(outputURL: outputURL, fileType: .mov) }
        catch { throw RecordingError.writerSetupFailed(error.localizedDescription) }
        w.movieFragmentInterval = CMTime(seconds: 5, preferredTimescale: 600)

        // Video input: H.264, no B-frames
        let pixels = Float(videoWidth * videoHeight)
        let ref = Float(1920 * 1080)
        let fpsR = Float(min(config.fps, 60)) / 30.0
        let bitrate = 5_000_000 + pixels / ref * 2_000_000 + fpsR * 5_000_000

        let videoSettings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: videoWidth,
            AVVideoHeightKey: videoHeight,
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: bitrate,
                AVVideoMaxKeyFrameIntervalKey: config.fps * 2,
                AVVideoAllowFrameReorderingKey: false,
                AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel,
            ] as [String: Any],
        ]

        let vi = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
        vi.expectsMediaDataInRealTime = true
        guard w.canAdd(vi) else { throw RecordingError.writerSetupFailed("Can't add video input") }
        w.add(vi)
        videoInput = vi

        // Two separate audio inputs: one for system audio, one for the microphone.
        let audioSettings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: 48000,
            AVNumberOfChannelsKey: 2,
            AVEncoderAudioQualityKey: AVAudioQuality.high.rawValue,
            AVEncoderBitRateKey: 256_000,
            AVEncoderBitRateStrategyKey: AVAudioBitRateStrategy_Constant,
        ]

        if config.captureSystemAudio {
            let ai = AVAssetWriterInput(mediaType: .audio, outputSettings: audioSettings)
            ai.expectsMediaDataInRealTime = true
            if w.canAdd(ai) { w.add(ai); sysAudioInput = ai }
        } else { sysAudioInput = nil }

        if config.captureMicrophone {
            let ai = AVAssetWriterInput(mediaType: .audio, outputSettings: audioSettings)
            ai.expectsMediaDataInRealTime = true
            if w.canAdd(ai) { w.add(ai); micAudioInput = ai }
        } else { micAudioInput = nil }

        // Start writing — all inputs already added.
        assetWriter = w
        guard w.startWriting() else {
            capsoLog("startWriting FAILED: \(String(describing: w.error))")
            throw RecordingError.writerFailedToStart
        }
        capsoLog("Writer started: \(videoWidth)x\(videoHeight), sysAudio=\(sysAudioInput != nil), mic=\(micAudioInput != nil)")

        sessionStarted = false; active = false; _written = false
    }

    func activate() { lock.lock(); active = true; lock.unlock() }
    func deactivate() { lock.lock(); active = false; lock.unlock() }

    func appendVideo(_ buf: CMSampleBuffer) {
        lock.lock(); defer { lock.unlock() }
        guard active, let w = assetWriter, w.status == .writing else { return }

        // Start session on first frame PTS
        if !sessionStarted {
            let pts = CMSampleBufferGetPresentationTimeStamp(buf)
            w.startSession(atSourceTime: pts)
            sessionStarted = true

            if let pb = CMSampleBufferGetImageBuffer(buf) {
                capsoLog("Session started: \(CVPixelBufferGetWidth(pb))x\(CVPixelBufferGetHeight(pb)) at \(pts.seconds)s")
            }
        }

        guard let vi = videoInput, vi.isReadyForMoreMediaData else { return }
        if !vi.append(buf) {
            capsoLog("Video append FAILED: \(String(describing: w.error))")
        } else {
            _written = true
        }
    }

    private var sysAudioLogCount = 0
    private var micAudioLogCount = 0

    func appendSystemAudio(_ buf: CMSampleBuffer) {
        lock.withLock {
            appendAudio(buf, to: sysAudioInput, label: "sys", logCount: &sysAudioLogCount)
        }
    }

    func appendMicAudio(_ buf: CMSampleBuffer) {
        lock.withLock {
            appendAudio(buf, to: micAudioInput, label: "mic", logCount: &micAudioLogCount)
        }
    }

    private func appendAudio(
        _ buf: CMSampleBuffer,
        to input: AVAssetWriterInput?,
        label: String,
        logCount: inout Int
    ) {
        guard active, sessionStarted else { return }
        guard let w = assetWriter, w.status == .writing else { return }
        guard let ai = input, ai.isReadyForMoreMediaData else { return }
        let formatLabel = logCount == 0 ? label : nil
        guard let converted = Self.createCleanAudioBuffer(buf, logFormatAs: formatLabel) else { return }
        if ai.append(converted) {
            guard logCount == 0 else { return }
            capsoLog("\(label) audio append OK")
        } else {
            guard logCount < 3 else { return }
            capsoLog("\(label) audio append FAILED: \(String(describing: w.error))")
        }
        logCount += 1
    }

    /// Creates a clean CMSampleBuffer from SCStream audio data by copying
    /// the plane data sequentially into a new CMBlockBuffer, preserving the
    /// non-interleaved layout. We deep-copy the sample data so AVAssetWriter
    /// doesn't hold on to buffers owned by the SCStream lifecycle.
    private static func createCleanAudioBuffer(_ buf: CMSampleBuffer, logFormatAs label: String?) -> CMSampleBuffer? {
        guard let formatDesc = CMSampleBufferGetFormatDescription(buf),
              let srcASBD = CMAudioFormatDescriptionGetStreamBasicDescription(formatDesc) else { return nil }

        let numSamples = CMSampleBufferGetNumSamples(buf)

        // Get the raw audio data via CMSampleBufferGetDataBuffer (flat data, no ABL needed)
        guard let dataBuffer = CMSampleBufferGetDataBuffer(buf) else { return nil }

        var dataLength = 0
        var dataPointer: UnsafeMutablePointer<CChar>?
        guard CMBlockBufferGetDataPointer(dataBuffer, atOffset: 0, lengthAtOffsetOut: nil,
                                          totalLengthOut: &dataLength,
                                          dataPointerOut: &dataPointer) == noErr,
              let srcPtr = dataPointer else { return nil }

        // Create a NEW block buffer with a copy of the data.
        var newBlockBuf: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(
            allocator: nil, memoryBlock: nil, blockLength: dataLength,
            blockAllocator: nil, customBlockSource: nil,
            offsetToData: 0, dataLength: dataLength,
            flags: kCMBlockBufferAssureMemoryNowFlag,
            blockBufferOut: &newBlockBuf
        ) == noErr, let nb = newBlockBuf else { return nil }

        guard CMBlockBufferReplaceDataBytes(
            with: srcPtr, blockBuffer: nb,
            offsetIntoDestination: 0, dataLength: dataLength
        ) == noErr else { return nil }

        // Use the SAME format description from the original buffer
        let pts = CMSampleBufferGetPresentationTimeStamp(buf)
        let dur = CMSampleBufferGetDuration(buf)
        var timing = CMSampleTimingInfo(
            duration: dur.isValid ? dur : CMTime(value: 1, timescale: CMTimeScale(srcASBD.pointee.mSampleRate)),
            presentationTimeStamp: pts,
            decodeTimeStamp: .invalid
        )

        var newSampleBuf: CMSampleBuffer?
        // sampleSize = 0 means "figure it out from the format description"
        guard CMSampleBufferCreate(
            allocator: nil, dataBuffer: nb, dataReady: true,
            makeDataReadyCallback: nil, refcon: nil,
            formatDescription: formatDesc,  // Reuse original format description
            sampleCount: numSamples,
            sampleTimingEntryCount: 1, sampleTimingArray: &timing,
            sampleSizeEntryCount: 0, sampleSizeArray: nil,
            sampleBufferOut: &newSampleBuf
        ) == noErr else { return nil }

        if let label {
            let a = srcASBD.pointee
            capsoLog(
                "\(label) audio: rate=\(a.mSampleRate) ch=\(a.mChannelsPerFrame) flags=\(a.mFormatFlags) " +
                "samples=\(numSamples) bps=\(a.mBitsPerChannel / 8)"
            )
        }
        return newSampleBuf
    }

    private struct Refs { let w: AVAssetWriter?; let v: AVAssetWriterInput?; let sa: AVAssetWriterInput?; let ma: AVAssetWriterInput? }
    private func refs() -> Refs {
        lock.lock(); defer { lock.unlock() }
        return Refs(w: assetWriter, v: videoInput, sa: sysAudioInput, ma: micAudioInput)
    }

    func finalize() async {
        let r = refs()
        r.v?.markAsFinished(); r.sa?.markAsFinished(); r.ma?.markAsFinished()
        if let w = r.w, w.status == .writing { await w.finishWriting() }
    }

    func reset() {
        lock.lock(); defer { lock.unlock() }
        assetWriter = nil; videoInput = nil; sysAudioInput = nil; micAudioInput = nil
        sessionStarted = false; active = false; _written = false
        sysAudioLogCount = 0; micAudioLogCount = 0
    }
}

// MARK: - StreamOutput

private final class StreamOutput: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    var onVideo: ((CMSampleBuffer) -> Void)?
    var onSystemAudio: ((CMSampleBuffer) -> Void)?
    var onMicAudio: ((CMSampleBuffer) -> Void)?
    var onStreamStopped: (@Sendable (Error) -> Void)?
    private var sysAudioCount = 0
    private var micAudioCount = 0

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        capsoLog("SCStream error: \(error)")
        onStreamStopped?(error)
    }

    func stream(_ s: SCStream, didOutputSampleBuffer buf: CMSampleBuffer, of type: SCStreamOutputType) {
        guard buf.isValid else { return }
        switch type {
        case .screen:
            guard let att = CMSampleBufferGetSampleAttachmentsArray(buf, createIfNecessary: false)
                    as? [[SCStreamFrameInfo: Any]],
                  let sv = att.first?[.status] as? Int,
                  let st = SCFrameStatus(rawValue: sv), st == .complete else { return }
            onVideo?(buf)
        case .audio:
            sysAudioCount += 1
            if sysAudioCount <= 3 { capsoLog("System audio frame #\(sysAudioCount)") }
            onSystemAudio?(buf)
        case .microphone:
            micAudioCount += 1
            if micAudioCount <= 3 { capsoLog("Mic audio frame #\(micAudioCount)") }
            onMicAudio?(buf)
        @unknown default: break
        }
    }
}
