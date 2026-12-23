// Packages/RecordingKit/Sources/RecordingKit/ScreenRecorder.swift

import Foundation
import AVFoundation
import CoreMedia
import CoreVideo
import Observation
import os
import Synchronization
import VideoToolbox
import enum SharedKit.RecordingResolution
import enum SharedKit.VideoCodec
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
    case writerFailed(Error?), notRecording, alreadyRecording, noFramesCaptured
    case windowNotFound(CGWindowID)
    case cameraNotFound(String)

    public var errorDescription: String? {
        switch self {
        case .noMatchingDisplay: return "No matching display."
        case .writerSetupFailed(let r): return "Writer setup: \(r)"
        case .writerFailedToStart: return "Writer failed to start."
        case .writerFailed(let e): return "Writer: \(e?.localizedDescription ?? "?")"
        case .notRecording: return "Not recording."
        case .alreadyRecording: return "Already recording."
        case .noFramesCaptured: return "No frames captured."
        case .windowNotFound(let id): return "Window not found: \(id)."
        case .cameraNotFound(let id): return "Camera not found: \(id)."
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
    /// Whole-second elapsed time for UI labels so SwiftUI only refreshes on second transitions.
    public private(set) var displayedElapsedSeconds: Int = 0

    /// Fires at most once per recording when ScreenCaptureKit stops the stream on its own.
    @ObservationIgnored
    public var onStreamInterrupted: (@MainActor (Error) -> Void)?

    /// Fires at most once per recording when free disk space drops below `DiskSpace.minimumToKeepRecording`.
    @ObservationIgnored
    public var onDiskSpaceLow: (@MainActor () -> Void)?

    /// Fires at most once per recording for each kind of audio problem.
    @ObservationIgnored
    public var onAudioIssue: (@MainActor (AudioIssue) -> Void)?

    /// Called off the main thread with the host time, in seconds, of the frame the video starts on.
    @ObservationIgnored
    public var onFirstVideoFrame: (@Sendable (TimeInterval) -> Void)?

    /// Called when the recording is paused or resumed, with the host time in seconds it happened at.
    @ObservationIgnored
    public var onPauseChanged: (@MainActor (_ isPaused: Bool, _ hostTime: TimeInterval) -> Void)?

    @ObservationIgnored
    let audioMonitor = AudioActivityMonitor()
    @ObservationIgnored
    private(set) var pauseTimeline = PauseTimeline()

    nonisolated private static var inProgressDirectory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Capso/InProgress", isDirectory: true)
    }

    /// Where recordings are written until they are finished. Unlike the temporary
    /// directory, the system never empties it between a crash and the next launch.
    nonisolated public static var recordingDirectory: URL { recordingDirectory(preferred: inProgressDirectory) }

    nonisolated static func recordingDirectory(preferred: URL) -> URL {
        do {
            try FileManager.default.createDirectory(at: preferred, withIntermediateDirectories: true)
            return preferred
        } catch {
            capsoLog("Can't create \(preferred.path): \(error)")
            return FileManager.default.temporaryDirectory
        }
    }

    /// Deletes files that failed recordings left behind long enough ago that nothing can still use them.
    nonisolated public static func removeStaleRecordings() {
        removeStaleRecordings(in: inProgressDirectory, before: Date(timeIntervalSinceNow: -3 * 24 * 60 * 60))
    }

    nonisolated static func removeStaleRecordings(in directory: URL, before cutoff: Date) {
        let files = (try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: [.contentModificationDateKey]
        )) ?? []
        for file in files {
            guard let modified = try? file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
                  modified < cutoff else { continue }
            try? FileManager.default.removeItem(at: file)
        }
    }

    static let diskSpaceCheckInterval: TimeInterval = 10
    static let audioIssueCheckInterval: TimeInterval = 1

    @ObservationIgnored
    var availableDiskBytes: @Sendable (URL) -> Int64? = DiskSpace.availableBytes(at:)
    @ObservationIgnored
    private let diskSpaceQueue = DispatchQueue(label: "com.capso.recording.diskspace", qos: .utility)
    @ObservationIgnored
    private var recordingSessionID: UInt64 = 0
    @ObservationIgnored
    private var diskSpaceCheckInFlight = false
    @ObservationIgnored
    private var pendingDiskSpaceCheckCount = 0
    @ObservationIgnored
    private var diskSpaceCheckWaiters: [CheckedContinuation<Void, Never>] = []
    private var lastDiskSpaceCheck: TimeInterval = 0
    private var lastAudioIssueCheck: TimeInterval = 0
    private var diskSpaceLowReported = false

    private var stream: SCStream?
    private var streamOutput: StreamOutput?
    private var cameraPipeline: CameraCapturePipeline?
    private var recordingQueue: DispatchQueue?
    private let writer = RecordingWriter()
    private var elapsedTimer: Timer?
    @ObservationIgnored
    private var recordingStartUptime: TimeInterval?
    @ObservationIgnored
    private var elapsedTimeBase: TimeInterval = 0
    var outputFileURL: URL?
    var recordingConfig: RecordingConfig?
    private var recordingSourceSize: CGSize?
    private var streamInterrupted = false

    public init() {}

    /// Returns instantaneous monotonic elapsed recording time (excluding paused intervals).
    /// Suitable for high-precision recording markers and final duration calculation.
    public func currentElapsedTime() -> TimeInterval {
        guard state == .recording, let startUptime = recordingStartUptime else {
            return elapsedTime
        }
        return elapsedTimeBase + max(0, ProcessInfo.processInfo.systemUptime - startUptime)
    }

    public func startRecording(
        config: RecordingConfig,
        excludeWindowIDs: [CGWindowID] = []
    ) async throws {
        capsoLog("startRecording target=\(config.target)")
        guard state == .idle else { throw RecordingError.alreadyRecording }

        state = .preparing
        elapsedTime = 0
        displayedElapsedSeconds = 0
        elapsedTimeBase = 0
        recordingSessionID &+= 1
        diskSpaceCheckInFlight = false
        recordingConfig = config
        pauseTimeline = PauseTimeline()

        do {
            let fileURL = Self.recordingDirectory
                .appendingPathComponent("capso_recording_\(UUID().uuidString).mov")
            outputFileURL = fileURL

            if case .cameraOnly(let deviceID) = config.target {
                let (_, normalized) = try CameraCapturePipeline.normalizedConfig(from: config)
                let wr = writer
                let monitor = audioMonitor
                let pipeline = CameraCapturePipeline(
                    writer: wr,
                    audioMonitor: monitor,
                    onInterrupted: { [weak self] interruptionError in
                        Task { @MainActor [weak self] in
                            self?.handleStreamStopped(error: interruptionError)
                        }
                    }
                )
                self.cameraPipeline = pipeline
                self.recordingQueue = pipeline.recordingQueue

                let setup = try await pipeline.configure(deviceID: deviceID, config: normalized)
                recordingSourceSize = setup.sourceSize

                var writerConfig = normalized
                writerConfig.captureMicrophone = normalized.captureMicrophone && setup.hasMicrophoneInput
                recordingConfig = writerConfig

                try await pipeline.setupWriter(
                    outputURL: fileURL,
                    config: writerConfig,
                    dimensions: setup.dimensions,
                    pauseTimeline: pauseTimeline,
                    onFirstVideoFrame: onFirstVideoFrame
                )
                await pipeline.startRunning()
                writer.activate()
                InterruptedRecording.mark(
                    fileURL,
                    cursorTelemetryURL: writerConfig.cursorTelemetryURL,
                    cameraVideoURL: writerConfig.cameraVideoURL,
                    showsCursor: writerConfig.showsCursorInEditor ?? writerConfig.showCursor,
                    recordingAreaSize: setup.sourceSize
                )
                audioMonitor.start(
                    expectMicrophone: writerConfig.captureMicrophone,
                    expectSystemAudio: false,
                    at: Date()
                )
            } else {
                // Set up SCStream first (creates the dispatch queue)
                let streamSetup = try await setupStream(config: config, excludeWindowIDs: excludeWindowIDs)
                recordingSourceSize = streamSetup.sourceSize

                // Create writer ON the recording dispatch queue (thread affinity —
                // AVAssetWriter's AAC encoder must be created and used on same thread)
                let wr = writer
                let cfg = config
                let timeline = pauseTimeline
                let onFirstFrame = onFirstVideoFrame
                let w = streamSetup.dimensions.w; let h = streamSetup.dimensions.h; let url = fileURL
                try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                    self.recordingQueue!.async {
                        do {
                            try wr.setup(
                                outputURL: url, config: cfg, videoWidth: w, videoHeight: h,
                                pauseTimeline: timeline, onFirstVideoFrame: onFirstFrame
                            )
                            cont.resume()
                        } catch { cont.resume(throwing: error) }
                    }
                }
                try await stream?.startCapture()
                writer.activate()
                InterruptedRecording.mark(
                    fileURL,
                    cursorTelemetryURL: config.cursorTelemetryURL,
                    cameraVideoURL: config.cameraVideoURL,
                    showsCursor: config.showsCursorInEditor ?? config.showCursor,
                    recordingAreaSize: streamSetup.sourceSize
                )
                audioMonitor.start(
                    expectMicrophone: config.captureMicrophone,
                    expectSystemAudio: config.captureSystemAudio,
                    at: Date()
                )
            }

            state = .recording
            startElapsedTimer()
            capsoLog("Recording started")
        } catch {
            state = .idle; await cleanup(removeOutputFile: true); throw error
        }
    }

    public func pause() {
        guard state == .recording else { return }
        // The writer stays active: frames captured before this moment may still be on their way,
        // and `pauseTimeline` cuts paused time accurately by PTS across video & audio tracks.
        let now = CMClockGetTime(CMClockGetHostTimeClock())
        pauseTimeline.pause(at: now)
        state = .paused
        audioMonitor.pause(at: Date())
        stopElapsedTimer()
        onPauseChanged?(true, now.seconds)
    }

    public func resume() {
        guard state == .paused else { return }
        let now = CMClockGetTime(CMClockGetHostTimeClock())
        pauseTimeline.resume(at: now)
        state = .recording
        audioMonitor.resume(at: Date())
        startElapsedTimer()
        onPauseChanged?(false, now.seconds)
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
        if let activeCamera = cameraPipeline {
            await activeCamera.stopRunning()
            cameraPipeline = nil
        }

        guard writer.hasWrittenFrames else {
            capsoLog("No frames written"); await cleanup(removeOutputFile: true); state = .idle
            throw RecordingError.noFramesCaptured
        }

        await writer.finalize()

        if let e = writer.error {
            capsoLog("Writer error: \(e)"); await cleanup(removeOutputFile: true); state = .idle
            throw RecordingError.writerFailed(e)
        }

        guard let url = outputFileURL, let cfg = recordingConfig else {
            await cleanup(); state = .idle; throw RecordingError.notRecording
        }

        let result = RecordingResult(
            fileURL: Self.moveToTemporaryDirectory(url),
            duration: elapsedTime,
            format: cfg.format,
            size: recordingSourceSize ?? .zero
        )
        capsoLog("Done: \(url.lastPathComponent) \(elapsedTime)s")
        await cleanup(); state = .idle
        return result
    }

    /// A finished recording needs no crash protection, so it goes where the system cleans up after us.
    public static func moveToTemporaryDirectory(_ url: URL) -> URL {
        let destination = FileManager.default.temporaryDirectory.appendingPathComponent(url.lastPathComponent)
        // `rename` fails rather than copying gigabytes when the directories are on different volumes.
        return rename(url.path, destination.path) == 0 ? destination : url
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
        sc.minimumFrameInterval = RecordingVideoGeometry.minimumFrameInterval(forFPS: config.fps)
        sc.showsCursor = config.showCursor
        sc.queueDepth = config.fps > 30 ? 8 : 5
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
            let peak: AudioActivityMonitor.MicrophonePeakSample = monitor.needsMicrophonePeak
                ? (AudioLevel.peakDecibels(of: buf).map { .measured($0) } ?? .unknownFormat)
                : .skipped
            monitor.microphoneBuffer(peak: peak, at: Date())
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
            throw RecordingError.writerSetupFailed("Camera-only recording must use CameraCapturePipeline.")
        }
    }

    private func shareableContent(excludingWindowIDs excludeSet: Set<CGWindowID>) async throws -> SCShareableContent {
        var content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard !excludeSet.isEmpty else { return content }

        // Only wait for windows that are actually on-screen and shareable.
        // Windows with `sharingType == .none` or ordered out are omitted by ScreenCaptureKit
        // on macOS 14.2+/15+, so retrying on them would burn 8x IPC round-trips + sleeps.
        let retryableIDs = Self.retryableExcludedWindowIDs(from: excludeSet)
        guard !retryableIDs.isEmpty else { return content }

        for attempt in 1...Self.excludedWindowLookupAttempts {
            var missingIDs = retryableIDs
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

    /// Filters `excludeSet` down to window IDs that are currently on-screen and shareable
    /// (`kCGWindowSharingState != .none`), avoiding futile retries for windows ScreenCaptureKit
    /// never enumerates.
    static func retryableExcludedWindowIDs(from excludeSet: Set<CGWindowID>) -> Set<CGWindowID> {
        guard !excludeSet.isEmpty,
              let infoList = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] else {
            return []
        }
        var shareableOnScreen = Set<CGWindowID>()
        shareableOnScreen.reserveCapacity(excludeSet.count)
        let sharingNone = Int(CGWindowSharingType.none.rawValue)
        for info in infoList {
            guard let rawNumber = info[kCGWindowNumber as String] as? NSNumber else { continue }
            let windowID = CGWindowID(rawNumber.uint32Value)
            guard excludeSet.contains(windowID) else { continue }
            if let sharingState = (info[kCGWindowSharingState as String] as? NSNumber)?.intValue,
               sharingState == sharingNone {
                continue
            }
            shareableOnScreen.insert(windowID)
        }
        return shareableOnScreen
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
        recordingStartUptime = ProcessInfo.processInfo.systemUptime
        elapsedTimeBase = elapsedTime
        let wholeSeconds = max(0, Int(elapsedTime))
        if displayedElapsedSeconds != wholeSeconds {
            displayedElapsedSeconds = wholeSeconds
        }
        let timer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.recordingStartUptime != nil else { return }
                let elapsed = self.currentElapsedTime()
                let whole = max(0, Int(elapsed))
                if self.displayedElapsedSeconds != whole {
                    self.displayedElapsedSeconds = whole
                    self.elapsedTime = elapsed
                }
                self.scheduleDiskSpaceCheckIfDue(elapsed: elapsed)
                if elapsed - self.lastAudioIssueCheck >= Self.audioIssueCheckInterval {
                    self.lastAudioIssueCheck = elapsed
                    self.reportAudioIssues(at: Date())
                }
            }
        }
        timer.tolerance = 0.05
        elapsedTimer = timer
    }

    func reportAudioIssues(at now: Date) {
        guard state == .recording else { return }
        for issue in audioMonitor.newIssues(at: now) {
            capsoLog("Audio issue: \(issue)")
            onAudioIssue?(issue)
        }
    }

    func scheduleDiskSpaceCheckIfDue(elapsed: TimeInterval) {
        guard state == .recording, !diskSpaceLowReported, !diskSpaceCheckInFlight,
              elapsed - lastDiskSpaceCheck >= Self.diskSpaceCheckInterval else { return }
        lastDiskSpaceCheck = elapsed
        diskSpaceCheckInFlight = true
        pendingDiskSpaceCheckCount += 1
        let capturedSessionID = recordingSessionID
        let provider = availableDiskBytes
        let exportDirectory = recordingConfig?.exportDirectoryURL
        let recordingDirectory = Self.recordingDirectory
        diskSpaceQueue.async { [weak self] in
            let available = [exportDirectory, recordingDirectory]
                .compactMap { $0 }
                .compactMap(provider)
                .min()
            Task { @MainActor [weak self] in
                guard let self else { return }
                if self.recordingSessionID == capturedSessionID {
                    self.diskSpaceCheckInFlight = false
                }
                self.applyDiskSpaceCheckResult(available: available, sessionID: capturedSessionID)
                self.finishPendingDiskSpaceCheck()
            }
        }
    }

    internal func waitForPendingDiskSpaceCheckForTesting() async {
        guard pendingDiskSpaceCheckCount > 0 else { return }
        await withCheckedContinuation { continuation in
            if pendingDiskSpaceCheckCount == 0 {
                continuation.resume()
            } else {
                diskSpaceCheckWaiters.append(continuation)
            }
        }
    }

    private func finishPendingDiskSpaceCheck() {
        pendingDiskSpaceCheckCount = max(0, pendingDiskSpaceCheckCount - 1)
        guard pendingDiskSpaceCheckCount == 0, !diskSpaceCheckWaiters.isEmpty else { return }
        let waiters = diskSpaceCheckWaiters
        diskSpaceCheckWaiters.removeAll()
        for waiter in waiters {
            waiter.resume()
        }
    }

    private func applyDiskSpaceCheckResult(available: Int64?, sessionID: UInt64) {
        guard recordingSessionID == sessionID,
              state == .recording,
              !diskSpaceLowReported,
              let available,
              available < DiskSpace.minimumToKeepRecording else { return }
        capsoLog("Free disk space low (\(available) bytes), stopping recording")
        diskSpaceLowReported = true
        onDiskSpaceLow?()
    }

    private func stopElapsedTimer() {
        if let start = recordingStartUptime {
            let finalElapsed = elapsedTimeBase + max(0, ProcessInfo.processInfo.systemUptime - start)
            elapsedTime = finalElapsed
            displayedElapsedSeconds = max(0, Int(finalElapsed))
        }
        elapsedTimer?.invalidate(); elapsedTimer = nil; recordingStartUptime = nil
    }

    private func cleanup(removeOutputFile: Bool = false) async {
        recordingSessionID &+= 1
        diskSpaceCheckInFlight = false
        if let activeCamera = cameraPipeline {
            await activeCamera.stopRunning()
            cameraPipeline = nil
        }
        if removeOutputFile, let url = outputFileURL {
            try? FileManager.default.removeItem(at: url)
        }
        outputFileURL = nil
        stream = nil; streamOutput = nil; recordingConfig = nil; recordingQueue = nil; recordingSourceSize = nil
        streamInterrupted = false
        lastDiskSpaceCheck = 0; lastAudioIssueCheck = 0; diskSpaceLowReported = false
        elapsedTimeBase = 0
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
    /// 10% under the frame duration: a frame that VSync jitter brings in slightly early
    /// would otherwise be dropped, costing a whole extra refresh.
    static func minimumFrameInterval(forFPS fps: Int) -> CMTime {
        CMTime(seconds: 0.9 / Double(max(1, fps)), preferredTimescale: 600)
    }
}

// MARK: - RecordingWriter

/// Writer architecture:
/// - All inputs added before startWriting
/// - .mov container with 5s movie fragments for crash resilience
/// - H.264 / HEVC (H.265) video with hardware support fallback
/// - AAC 48kHz 256kbps with quality + strategy keys
/// - startSession deferred to first frame PTS
/// - Paused time is cut out by PTS via `PauseTimeline` (or manual pause offset compensation)
final class RecordingWriter: @unchecked Sendable {
    typealias ClockProvider = @Sendable () -> CMTime

    static let hevcBitrateFactor: Float = 0.65
    static let systemAudioTrackTitle = "System Audio"
    static let microphoneTrackTitle = "Microphone"

    /// Narrow lock protecting lightweight control/state flags (`active`, `sessionStarted`,
    /// pause PTS offsets, and writer references). Never held across `AVAssetWriterInput.append`
    /// or `retimeSampleBuffer` / `createCleanAudioBuffer` so `@MainActor` `pause()`/`resume()`/
    /// `deactivate()`/`hasWrittenFrames` never stall behind VideoToolbox encode or fragment flushes.
    private let stateLock = NSLock()
    /// Serializes `AVAssetWriterInput.append`, `setup`, `finalize` (`markAsFinished`), and `reset`.
    /// Lock ordering invariant: whenever both locks are acquired, always acquire `appendLock` first.
    private let appendLock = NSLock()
    private let clock: ClockProvider
    private var assetWriter: AVAssetWriter?
    private var videoInput: AVAssetWriterInput?
    private var sysAudioInput: AVAssetWriterInput?
    private var micAudioInput: AVAssetWriterInput?
    private var sessionStarted = false
    private var active = false
    private var _written = false
    private var _activeCodec: VideoCodec = .h264
    private var pauseTimeline: PauseTimeline?
    private var onFirstVideoFrame: (@Sendable (TimeInterval) -> Void)?
    private var firstVideoPTS: CMTime?

    // Pause / Resume PTS compensation state
    private var sessionStartPTS: CMTime = .invalid
    // Protected exclusively by `appendLock`:
    private var writtenFlag = false
    private var lastWrittenVideoPTS: CMTime = .invalid
    private var lastWrittenSysAudioPTS: CMTime = .invalid
    private var lastWrittenMicAudioPTS: CMTime = .invalid
    private var accumulatedPauseOffset: CMTime = .zero
    private var pauseStartTime: CMTime = .invalid

    init(clock: @escaping ClockProvider = { CMClockGetTime(CMClockGetHostTimeClock()) }) {
        self.clock = clock
    }

    var hasWrittenFrames: Bool { stateLock.withLock { _written } }
    var activeCodec: VideoCodec { stateLock.withLock { _activeCodec } }
    var currentPauseOffset: CMTime { stateLock.withLock { accumulatedPauseOffset } }
    var error: Error? {
        stateLock.withLock {
            assetWriter?.status == .failed ? assetWriter?.error : nil
        }
    }

    static func effectiveCodec(
        for requested: VideoCodec,
        hevcSupported: Bool = VideoCodec.hevc.isHardwareSupported
    ) -> VideoCodec {
        if requested == .hevc, hevcSupported {
            return .hevc
        }
        return .h264
    }

    static func videoOutputSettings(
        width: Int,
        height: Int,
        fps: Int,
        codec: VideoCodec,
        hevcSupported: Bool = VideoCodec.hevc.isHardwareSupported
    ) -> [String: Any] {
        let resolvedCodec = effectiveCodec(for: codec, hevcSupported: hevcSupported)
        let clampedFPS = max(fps, 1)
        let pixels = Float(width * height)
        let ref = Float(1920 * 1080)
        let fpsR = Float(min(clampedFPS, 60)) / 30.0
        let baseBitrate = 5_000_000 + pixels / ref * 2_000_000 + fpsR * 5_000_000

        switch resolvedCodec {
        case .hevc:
            let hevcBitrate = Int((baseBitrate * hevcBitrateFactor).rounded())
            return [
                AVVideoCodecKey: AVVideoCodecType.hevc,
                AVVideoWidthKey: width,
                AVVideoHeightKey: height,
                AVVideoCompressionPropertiesKey: [
                    AVVideoAverageBitRateKey: hevcBitrate,
                    AVVideoMaxKeyFrameIntervalKey: clampedFPS * 2,
                    AVVideoAllowFrameReorderingKey: false,
                    AVVideoProfileLevelKey: kVTProfileLevel_HEVC_Main_AutoLevel as String,
                ] as [String: Any],
            ]
        case .h264:
            return [
                AVVideoCodecKey: AVVideoCodecType.h264,
                AVVideoWidthKey: width,
                AVVideoHeightKey: height,
                AVVideoCompressionPropertiesKey: [
                    AVVideoAverageBitRateKey: Int(baseBitrate.rounded()),
                    AVVideoMaxKeyFrameIntervalKey: clampedFPS * 2,
                    AVVideoAllowFrameReorderingKey: false,
                    AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel,
                ] as [String: Any],
            ]
        }
    }

    /// Set up the writer with ALL inputs, then startWriting.
    func setup(
        outputURL: URL,
        config: RecordingConfig,
        videoWidth: Int,
        videoHeight: Int,
        hevcSupported: Bool = VideoCodec.hevc.isHardwareSupported,
        pauseTimeline: PauseTimeline? = nil,
        onFirstVideoFrame: (@Sendable (TimeInterval) -> Void)? = nil
    ) throws {
        appendLock.lock(); defer { appendLock.unlock() }
        stateLock.lock(); defer { stateLock.unlock() }

        // .mov container (NOT .mp4)
        let w: AVAssetWriter
        do { w = try AVAssetWriter(outputURL: outputURL, fileType: .mov) }
        catch { throw RecordingError.writerSetupFailed(error.localizedDescription) }
        w.movieFragmentInterval = CMTime(seconds: 5, preferredTimescale: 600)

        let resolvedCodec = Self.effectiveCodec(for: config.codec, hevcSupported: hevcSupported)
        let videoSettings = Self.videoOutputSettings(
            width: videoWidth,
            height: videoHeight,
            fps: config.fps,
            codec: config.codec,
            hevcSupported: hevcSupported
        )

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
            ai.metadata = RecordingAudioTrackMetadata.systemAudio.items
            if w.canAdd(ai) { w.add(ai); sysAudioInput = ai }
        } else { sysAudioInput = nil }

        if config.captureMicrophone {
            let ai = AVAssetWriterInput(mediaType: .audio, outputSettings: audioSettings)
            ai.expectsMediaDataInRealTime = true
            ai.metadata = RecordingAudioTrackMetadata.microphone.items
            if w.canAdd(ai) { w.add(ai); micAudioInput = ai }
        } else { micAudioInput = nil }

        // Start writing — all inputs already added.
        assetWriter = w
        guard w.startWriting() else {
            capsoLog("startWriting FAILED: \(String(describing: w.error))")
            throw RecordingError.writerFailedToStart
        }
        _activeCodec = resolvedCodec
        capsoLog("Writer started: \(videoWidth)x\(videoHeight) \(resolvedCodec.rawValue), sysAudio=\(sysAudioInput != nil), mic=\(micAudioInput != nil)")

        resetTimingLocked()
        self.pauseTimeline = pauseTimeline
        self.onFirstVideoFrame = onFirstVideoFrame
    }

    private func resetTimingLocked() {
        sessionStarted = false
        active = false
        _written = false
        writtenFlag = false
        firstVideoPTS = nil
        onFirstVideoFrame = nil
        pauseTimeline = nil
        sessionStartPTS = .invalid
        lastWrittenVideoPTS = .invalid
        lastWrittenSysAudioPTS = .invalid
        lastWrittenMicAudioPTS = .invalid
        accumulatedPauseOffset = .zero
        pauseStartTime = .invalid
        sysAudioLogCount = 0
        micAudioLogCount = 0
    }

    func activate() {
        stateLock.withLock {
            active = true
        }
    }

    func deactivate() {
        stateLock.withLock {
            active = false
            pauseStartTime = .invalid
        }
    }

    func pause() {
        stateLock.withLock {
            guard active else { return }
            active = false
            if sessionStarted {
                let now = clock()
                pauseStartTime = (now.isValid && !now.isIndefinite) ? now : .invalid
            } else {
                pauseStartTime = .invalid
            }
        }
    }

    func resume() {
        stateLock.withLock {
            guard !active else { return }
            if sessionStarted, pauseStartTime.isValid, !pauseStartTime.isIndefinite {
                let pauseDuration = CMTimeSubtract(clock(), pauseStartTime)
                if pauseDuration.isValid,
                   !pauseDuration.isIndefinite,
                   CMTimeCompare(pauseDuration, .zero) > 0 {
                    accumulatedPauseOffset = CMTimeAdd(accumulatedPauseOffset, pauseDuration)
                    capsoLog("Resume PTS offset += \(pauseDuration.seconds)s (total \(accumulatedPauseOffset.seconds)s)")
                }
            }
            pauseStartTime = .invalid
            active = true
        }
    }

    func appendVideo(_ buf: CMSampleBuffer) {
        let firstFrameCallback: ((@Sendable (TimeInterval) -> Void), TimeInterval)? = appendLock.withLock {
            let snapshot: (
                writer: AVAssetWriter,
                videoInput: AVAssetWriterInput,
                sessionStarted: Bool,
                sessionStartPTS: CMTime,
                pauseOffset: CMTime,
                pauseTimeline: PauseTimeline?,
                onFirstVideoFrame: (@Sendable (TimeInterval) -> Void)?
            )? = stateLock.withLock {
                guard active, let w = assetWriter, let vi = videoInput else { return nil }
                return (w, vi, sessionStarted, sessionStartPTS, accumulatedPauseOffset, pauseTimeline, onFirstVideoFrame)
            }
            guard let snapshot else { return nil }
            let w = snapshot.writer
            let vi = snapshot.videoInput
            guard w.status == .writing, vi.isReadyForMoreMediaData else { return nil }

            let rawPTS = CMSampleBufferGetPresentationTimeStamp(buf)
            guard rawPTS.isValid, !rawPTS.isIndefinite else { return nil }

            let adjustedPTS: CMTime
            let bufferToWrite: CMSampleBuffer
            if let timeline = snapshot.pauseTimeline {
                guard let adjusted = timeline.adjustedTime(for: rawPTS),
                      adjusted.isValid, !adjusted.isIndefinite else { return nil }
                if snapshot.sessionStarted {
                    if snapshot.sessionStartPTS.isValid, CMTimeCompare(adjusted, snapshot.sessionStartPTS) < 0 {
                        return nil
                    }
                    if lastWrittenVideoPTS.isValid, CMTimeCompare(adjusted, lastWrittenVideoPTS) <= 0 {
                        return nil
                    }
                }
                // Skip CMSampleBufferCreateCopyWithNewTiming when no pause offset shifted PTS.
                if CMTimeCompare(adjusted, rawPTS) == 0 {
                    bufferToWrite = buf
                } else {
                    guard let retimed = Self.copy(buf, presentationTime: adjusted) else { return nil }
                    bufferToWrite = retimed
                }
                adjustedPTS = adjusted
            } else {
                let adjusted = CMTimeSubtract(rawPTS, snapshot.pauseOffset)
                guard adjusted.isValid, !adjusted.isIndefinite else { return nil }
                if snapshot.sessionStarted {
                    if snapshot.sessionStartPTS.isValid, CMTimeCompare(adjusted, snapshot.sessionStartPTS) < 0 {
                        capsoLog("Dropping video frame before session start: \(adjusted.seconds)s < \(snapshot.sessionStartPTS.seconds)s")
                        return nil
                    }
                    if lastWrittenVideoPTS.isValid, CMTimeCompare(adjusted, lastWrittenVideoPTS) <= 0 {
                        capsoLog("Dropping non-monotonic video frame: \(adjusted.seconds)s <= \(lastWrittenVideoPTS.seconds)s")
                        return nil
                    }
                }
                if CMTimeCompare(snapshot.pauseOffset, .zero) != 0 {
                    guard let retimed = Self.retimeSampleBuffer(buf, subtracting: snapshot.pauseOffset) else {
                        capsoLog("Failed to retime video sample buffer")
                        return nil
                    }
                    bufferToWrite = retimed
                } else {
                    bufferToWrite = buf
                }
                adjustedPTS = adjusted
            }

            let startedNow: Bool
            if !snapshot.sessionStarted {
                let stillActive = stateLock.withLock { () -> Bool in
                    guard active else { return false }
                    sessionStarted = true
                    sessionStartPTS = adjustedPTS
                    firstVideoPTS = rawPTS
                    return true
                }
                guard stillActive else { return nil }
                w.startSession(atSourceTime: adjustedPTS)
                startedNow = true

                if let pb = CMSampleBufferGetImageBuffer(buf) {
                    capsoLog("Session started: \(CVPixelBufferGetWidth(pb))x\(CVPixelBufferGetHeight(pb)) at \(adjustedPTS.seconds)s")
                }
            } else {
                startedNow = false
            }

            if !vi.append(bufferToWrite) {
                capsoLog("Video append FAILED: \(String(describing: w.error))")
            } else {
                lastWrittenVideoPTS = adjustedPTS
                if !writtenFlag {
                    writtenFlag = true
                    stateLock.withLock { _written = true }
                }
            }

            if startedNow, let cb = snapshot.onFirstVideoFrame {
                return (cb, rawPTS.seconds)
            }
            return nil
        }

        if let (callback, rawSeconds) = firstFrameCallback {
            callback(rawSeconds)
        }
    }

    private static func copy(_ buf: CMSampleBuffer, presentationTime: CMTime) -> CMSampleBuffer? {
        var timing = CMSampleTimingInfo(
            duration: CMSampleBufferGetDuration(buf),
            presentationTimeStamp: presentationTime,
            decodeTimeStamp: .invalid
        )
        var copy: CMSampleBuffer?
        guard CMSampleBufferCreateCopyWithNewTiming(
            allocator: nil, sampleBuffer: buf,
            sampleTimingEntryCount: 1, sampleTimingArray: &timing,
            sampleBufferOut: &copy
        ) == noErr else { return nil }
        return copy
    }

    private var sysAudioLogCount = 0
    private var micAudioLogCount = 0

    func appendSystemAudio(_ buf: CMSampleBuffer) {
        appendLock.lock(); defer { appendLock.unlock() }
        appendAudio(
            buf,
            isMicrophone: false,
            lastWrittenPTS: &lastWrittenSysAudioPTS,
            label: "sys",
            logCount: &sysAudioLogCount
        )
    }

    func appendMicAudio(_ buf: CMSampleBuffer) {
        appendLock.lock(); defer { appendLock.unlock() }
        appendAudio(
            buf,
            isMicrophone: true,
            lastWrittenPTS: &lastWrittenMicAudioPTS,
            label: "mic",
            logCount: &micAudioLogCount
        )
    }

    private func appendAudio(
        _ buf: CMSampleBuffer,
        isMicrophone: Bool,
        lastWrittenPTS: inout CMTime,
        label: String,
        logCount: inout Int
    ) {
        // Drop audio while paused or before video starts the session.
        let snapshot: (
            writer: AVAssetWriter,
            audioInput: AVAssetWriterInput,
            sessionStartPTS: CMTime,
            pauseOffset: CMTime,
            pauseTimeline: PauseTimeline?
        )? = stateLock.withLock {
            guard active, sessionStarted,
                  let w = assetWriter,
                  let ai = isMicrophone ? micAudioInput : sysAudioInput else { return nil }
            return (w, ai, sessionStartPTS, accumulatedPauseOffset, pauseTimeline)
        }
        guard let snapshot else { return }
        let w = snapshot.writer
        let ai = snapshot.audioInput
        guard w.status == .writing else { return }

        if let timeline = snapshot.pauseTimeline {
            guard let formatDesc = CMSampleBufferGetFormatDescription(buf),
                  let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(formatDesc)?.pointee,
                  asbd.mSampleRate > 0 else { return }
            let sampleCount = CMSampleBufferGetNumSamples(buf)
            if logCount == 0 {
                capsoLog("\(label) audio: rate=\(asbd.mSampleRate) ch=\(asbd.mChannelsPerFrame) flags=\(asbd.mFormatFlags) samples=\(sampleCount)")
            }
            timeline.forEachAudioSegment(
                pts: CMSampleBufferGetPresentationTimeStamp(buf),
                duration: CMTime(value: CMTimeValue(sampleCount), timescale: CMTimeScale(asbd.mSampleRate)),
                sampleCount: sampleCount
            ) { segment in
                if snapshot.sessionStartPTS.isValid, CMTimeCompare(segment.presentationTime, snapshot.sessionStartPTS) < 0 {
                    return
                }
                if lastWrittenPTS.isValid, CMTimeCompare(segment.presentationTime, lastWrittenPTS) <= 0 {
                    return
                }
                guard ai.isReadyForMoreMediaData,
                      let clean = Self.createCleanAudioBuffer(buf, segment: segment, formatDesc: formatDesc, asbd: asbd)
                else { return }
                if ai.append(clean) {
                    lastWrittenPTS = segment.presentationTime
                    if logCount == 0 { capsoLog("\(label) append OK"); logCount += 1 }
                } else if logCount < 3 {
                    capsoLog("\(label) append FAILED: \(String(describing: w.error))"); logCount += 1
                }
            }
            return
        }

        guard ai.isReadyForMoreMediaData else { return }

        let rawPTS = CMSampleBufferGetPresentationTimeStamp(buf)
        guard rawPTS.isValid, !rawPTS.isIndefinite else { return }

        let adjustedPTS = CMTimeSubtract(rawPTS, snapshot.pauseOffset)
        guard adjustedPTS.isValid, !adjustedPTS.isIndefinite else { return }

        if snapshot.sessionStartPTS.isValid, CMTimeCompare(adjustedPTS, snapshot.sessionStartPTS) < 0 {
            return
        }
        if lastWrittenPTS.isValid, CMTimeCompare(adjustedPTS, lastWrittenPTS) <= 0 {
            return
        }

        let formatLabel = logCount == 0 ? label : nil
        guard let bufferToWrite = Self.createCleanAudioBuffer(
            buf,
            presentationTimeStamp: adjustedPTS,
            logFormatAs: formatLabel
        ) else { return }

        if ai.append(bufferToWrite) {
            lastWrittenPTS = adjustedPTS
            guard logCount == 0 else { return }
            capsoLog("\(label) audio append OK")
        } else {
            guard logCount < 3 else { return }
            capsoLog("\(label) audio append FAILED: \(String(describing: w.error))")
        }
        logCount += 1
    }

    /// Creates a copy of `sampleBuffer` with every timing entry's PTS (and valid DTS)
    /// shifted backward by `offset` using `CMSampleBufferCreateCopyWithNewTiming`.
    static func retimeSampleBuffer(_ sampleBuffer: CMSampleBuffer, subtracting offset: CMTime) -> CMSampleBuffer? {
        guard offset.isValid, !offset.isIndefinite else { return nil }
        guard CMTimeCompare(offset, .zero) != 0 else { return sampleBuffer }

        var timingCount: CMItemCount = 0
        guard CMSampleBufferGetSampleTimingInfoArray(
            sampleBuffer,
            entryCount: 0,
            arrayToFill: nil,
            entriesNeededOut: &timingCount
        ) == noErr, timingCount > 0 else {
            return nil
        }

        // Stack fast path for the common single-frame video buffer (zero heap allocation).
        if timingCount == 1 {
            var timing = CMSampleTimingInfo()
            guard CMSampleBufferGetSampleTimingInfo(sampleBuffer, at: 0, timingInfoOut: &timing) == noErr else {
                return nil
            }
            if timing.presentationTimeStamp.isValid, !timing.presentationTimeStamp.isIndefinite {
                timing.presentationTimeStamp = CMTimeSubtract(timing.presentationTimeStamp, offset)
            }
            if timing.decodeTimeStamp.isValid, !timing.decodeTimeStamp.isIndefinite {
                timing.decodeTimeStamp = CMTimeSubtract(timing.decodeTimeStamp, offset)
            }
            var retimed: CMSampleBuffer?
            let status = CMSampleBufferCreateCopyWithNewTiming(
                allocator: kCFAllocatorDefault,
                sampleBuffer: sampleBuffer,
                sampleTimingEntryCount: 1,
                sampleTimingArray: &timing,
                sampleBufferOut: &retimed
            )
            guard status == noErr else { return nil }
            return retimed
        }

        var timings = Array(repeating: CMSampleTimingInfo(), count: timingCount)
        guard CMSampleBufferGetSampleTimingInfoArray(
            sampleBuffer,
            entryCount: timingCount,
            arrayToFill: &timings,
            entriesNeededOut: &timingCount
        ) == noErr else {
            return nil
        }

        for index in 0..<timings.count {
            if timings[index].presentationTimeStamp.isValid, !timings[index].presentationTimeStamp.isIndefinite {
                timings[index].presentationTimeStamp = CMTimeSubtract(timings[index].presentationTimeStamp, offset)
            }
            if timings[index].decodeTimeStamp.isValid, !timings[index].decodeTimeStamp.isIndefinite {
                timings[index].decodeTimeStamp = CMTimeSubtract(timings[index].decodeTimeStamp, offset)
            }
        }

        var retimed: CMSampleBuffer?
        let status = CMSampleBufferCreateCopyWithNewTiming(
            allocator: kCFAllocatorDefault,
            sampleBuffer: sampleBuffer,
            sampleTimingEntryCount: timings.count,
            sampleTimingArray: &timings,
            sampleBufferOut: &retimed
        )
        guard status == noErr else { return nil }
        return retimed
    }

    /// Bounded, unfair-lock-protected reusable backing-buffer pool for 48 kHz audio `CMBlockBuffer`s.
    ///
    /// Uses one page-aligned custom `CFAllocator` per power-of-2 size bucket (`customBlockSource: nil`)
    /// so backing pointers stay naturally page/cacheline-aligned with zero inline header overhead,
    /// zero per-chunk `malloc`/`free` churn, and strict CoreMedia ownership lifetimes.
    final class AudioBlockBufferPool: @unchecked Sendable {
        static let shared = AudioBlockBufferPool()

        /// Power-of-2 bucket sizes covering typical 48 kHz mono/stereo chunks (4 KB .. 64 KB).
        static let bucketSizes: [Int] = [4_096, 8_192, 16_384, 32_768, 65_536]
        static let maxPoolableBytes = 65_536

        private final class BucketContext: @unchecked Sendable {
            let core: PoolCore
            /// `0..<bucketSizes.count` for pooled buckets, `-1` for oversized non-pooled blocks.
            let bucketIndex: Int

            init(core: PoolCore, bucketIndex: Int) {
                self.core = core
                self.bucketIndex = bucketIndex
            }
        }

        private final class PoolCore: @unchecked Sendable {
            private let lockPtr: UnsafeMutablePointer<os_unfair_lock_s>
            private let maxSlotsPerBucket: Int
            private let maxTotalPooledBytes: Int
            private let bucketStorage: UnsafeMutablePointer<UnsafeMutableRawPointer?>
            private var bucketCounts: (Int, Int, Int, Int, Int) = (0, 0, 0, 0, 0)
            private var pooledBytes = 0
            private var hits = 0
            private var misses = 0
            private var inFlightCount = 0
            private var oversizedCount = 0
            var onDeinitForTesting: (@Sendable () -> Void)?

            init(maxSlotsPerBucket: Int, maxTotalPooledBytes: Int) {
                self.maxSlotsPerBucket = maxSlotsPerBucket
                self.maxTotalPooledBytes = maxTotalPooledBytes
                self.lockPtr = UnsafeMutablePointer<os_unfair_lock_s>.allocate(capacity: 1)
                self.lockPtr.initialize(to: os_unfair_lock_s())
                let totalSlots = AudioBlockBufferPool.bucketSizes.count * maxSlotsPerBucket
                self.bucketStorage = UnsafeMutablePointer<UnsafeMutableRawPointer?>.allocate(capacity: totalSlots)
                self.bucketStorage.initialize(repeating: nil, count: totalSlots)
            }

            deinit {
                os_unfair_lock_lock(lockPtr)
                let totalSlots = AudioBlockBufferPool.bucketSizes.count * maxSlotsPerBucket
                for idx in 0..<AudioBlockBufferPool.bucketSizes.count {
                    let count = bucketCount(idx)
                    let base = idx * maxSlotsPerBucket
                    for j in 0..<count {
                        if let raw = bucketStorage[base + j] {
                            free(raw)
                            bucketStorage[base + j] = nil
                        }
                    }
                    setBucketCount(idx, 0)
                }
                pooledBytes = 0
                os_unfair_lock_unlock(lockPtr)

                bucketStorage.deinitialize(count: totalSlots)
                bucketStorage.deallocate()
                lockPtr.deinitialize(count: 1)
                lockPtr.deallocate()
                onDeinitForTesting?()
            }

            @inline(__always)
            private func bucketCount(_ index: Int) -> Int {
                switch index {
                case 0: return bucketCounts.0
                case 1: return bucketCounts.1
                case 2: return bucketCounts.2
                case 3: return bucketCounts.3
                default: return bucketCounts.4
                }
            }

            @inline(__always)
            private func setBucketCount(_ index: Int, _ value: Int) {
                switch index {
                case 0: bucketCounts.0 = value
                case 1: bucketCounts.1 = value
                case 2: bucketCounts.2 = value
                case 3: bucketCounts.3 = value
                default: bucketCounts.4 = value
                }
            }

            @inline(__always)
            static func bucketIndex(for size: Int) -> Int? {
                if size <= 4_096 { return 0 }
                if size <= 8_192 { return 1 }
                if size <= 16_384 { return 2 }
                if size <= 32_768 { return 3 }
                if size <= 65_536 { return 4 }
                return nil
            }

            var stats: (hits: Int, misses: Int, inFlightCount: Int, pooledCount: Int, pooledBytes: Int, oversizedCount: Int) {
                os_unfair_lock_lock(lockPtr)
                let count = bucketCounts.0 + bucketCounts.1 + bucketCounts.2 + bucketCounts.3 + bucketCounts.4
                let result = (hits, misses, inFlightCount, count, pooledBytes, oversizedCount)
                os_unfair_lock_unlock(lockPtr)
                return result
            }

            func drain() {
                var toFree: [UnsafeMutableRawPointer] = []
                os_unfair_lock_lock(lockPtr)
                for idx in 0..<AudioBlockBufferPool.bucketSizes.count {
                    let count = bucketCount(idx)
                    let base = idx * maxSlotsPerBucket
                    for j in 0..<count {
                        if let raw = bucketStorage[base + j] {
                            toFree.append(raw)
                            bucketStorage[base + j] = nil
                        }
                    }
                    setBucketCount(idx, 0)
                }
                pooledBytes = 0
                os_unfair_lock_unlock(lockPtr)
                for ptr in toFree {
                    free(ptr)
                }
            }

            @inline(__always)
            func acquire(dataLength: Int) -> (pointer: UnsafeMutableRawPointer, capacity: Int, bucketIndex: Int)? {
                if let bucketIdx = Self.bucketIndex(for: dataLength) {
                    let capacity = AudioBlockBufferPool.bucketSizes[bucketIdx]
                    os_unfair_lock_lock(lockPtr)
                    inFlightCount &+= 1
                    let count = bucketCount(bucketIdx)
                    if count > 0 {
                        let newCount = count - 1
                        let slotIdx = bucketIdx * maxSlotsPerBucket + newCount
                        let ptr = bucketStorage[slotIdx]!
                        bucketStorage[slotIdx] = nil
                        setBucketCount(bucketIdx, newCount)
                        pooledBytes -= capacity
                        hits &+= 1
                        os_unfair_lock_unlock(lockPtr)
                        return (ptr, capacity, bucketIdx)
                    }
                    misses &+= 1
                    os_unfair_lock_unlock(lockPtr)

                    guard let allocated = malloc(capacity) else {
                        os_unfair_lock_lock(lockPtr)
                        inFlightCount -= 1
                        os_unfair_lock_unlock(lockPtr)
                        return nil
                    }
                    return (allocated, capacity, bucketIdx)
                }

                os_unfair_lock_lock(lockPtr)
                inFlightCount &+= 1
                oversizedCount &+= 1
                os_unfair_lock_unlock(lockPtr)
                guard let allocated = malloc(dataLength) else {
                    os_unfair_lock_lock(lockPtr)
                    inFlightCount -= 1
                    os_unfair_lock_unlock(lockPtr)
                    return nil
                }
                return (allocated, dataLength, -1)
            }

            @inline(__always)
            func recycle(pointer: UnsafeMutableRawPointer, bucketIndex: Int) {
                var shouldFree = true
                os_unfair_lock_lock(lockPtr)
                inFlightCount -= 1
                if bucketIndex >= 0 {
                    let capacity = AudioBlockBufferPool.bucketSizes[bucketIndex]
                    let count = bucketCount(bucketIndex)
                    if count < maxSlotsPerBucket && pooledBytes + capacity <= maxTotalPooledBytes {
                        bucketStorage[bucketIndex * maxSlotsPerBucket + count] = pointer
                        setBucketCount(bucketIndex, count + 1)
                        pooledBytes += capacity
                        shouldFree = false
                    }
                }
                os_unfair_lock_unlock(lockPtr)

                if shouldFree {
                    free(pointer)
                }
            }
        }

        private let core: PoolCore
        private let bucketAllocators: [CFAllocator]
        private let oversizedAllocator: CFAllocator

        private static func makeBucketAllocator(core: PoolCore, bucketIndex: Int) -> CFAllocator {
            let ctxObj = BucketContext(core: core, bucketIndex: bucketIndex)
            return withExtendedLifetime(ctxObj) {
                var context = CFAllocatorContext(
                    version: 0,
                    info: Unmanaged.passUnretained(ctxObj).toOpaque(),
                    retain: { info in
                        guard let info else { return nil }
                        _ = Unmanaged<BucketContext>.fromOpaque(info).retain()
                        return UnsafeRawPointer(info)
                    },
                    release: { info in
                        guard let info else { return }
                        Unmanaged<BucketContext>.fromOpaque(info).release()
                    },
                    copyDescription: nil,
                    // Strictly a deallocator for pre-allocated fixed-bucket `memoryBlock`s:
                    // reject any direct `CFAllocatorAllocate` so arbitrary-sized blocks can
                    // never be recycled into a bucket or underflow `inFlightCount`.
                    allocate: { _, _, _ in nil },
                    reallocate: nil,
                    deallocate: { ptr, info in
                        guard let ptr else { return }
                        guard let info else {
                            free(ptr)
                            return
                        }
                        let ctx = Unmanaged<BucketContext>.fromOpaque(info).takeUnretainedValue()
                        ctx.core.recycle(pointer: ptr, bucketIndex: ctx.bucketIndex)
                    },
                    preferredSize: nil
                )
                return CFAllocatorCreate(kCFAllocatorDefault, &context).takeRetainedValue()
            }
        }

        init(
            maxSlotsPerBucket: Int = 16,
            maxTotalPooledBytes: Int = 512 * 1024,
            onCoreDeinitForTesting: (@Sendable () -> Void)? = nil
        ) {
            let slots = max(1, maxSlotsPerBucket)
            let maxBytes = max(Self.bucketSizes[0], maxTotalPooledBytes)
            let core = PoolCore(maxSlotsPerBucket: slots, maxTotalPooledBytes: maxBytes)
            core.onDeinitForTesting = onCoreDeinitForTesting
            self.core = core
            self.bucketAllocators = (0..<Self.bucketSizes.count).map {
                Self.makeBucketAllocator(core: core, bucketIndex: $0)
            }
            self.oversizedAllocator = Self.makeBucketAllocator(core: core, bucketIndex: -1)
        }

        var stats: (hits: Int, misses: Int, inFlightCount: Int, pooledCount: Int, pooledBytes: Int, oversizedCount: Int) {
            core.stats
        }

        internal var bucketAllocatorsForTesting: [CFAllocator] { bucketAllocators }

        func drain() {
            core.drain()
        }

        func makeBlockBuffer(dataLength: Int) -> (blockBuffer: CMBlockBuffer, pointer: UnsafeMutablePointer<CChar>)? {
            guard dataLength > 0, let (ptr, capacity, bucketIdx) = core.acquire(dataLength: dataLength) else {
                return nil
            }

            let allocator = bucketIdx >= 0 ? bucketAllocators[bucketIdx] : oversizedAllocator
            var block: CMBlockBuffer?
            let status = CMBlockBufferCreateWithMemoryBlock(
                allocator: kCFAllocatorDefault,
                memoryBlock: ptr,
                blockLength: capacity,
                blockAllocator: allocator,
                customBlockSource: nil,
                offsetToData: 0,
                dataLength: dataLength,
                flags: 0,
                blockBufferOut: &block
            )

            guard status == noErr, let block else {
                // CoreMedia did not take ownership on failure: recycle/free immediately.
                core.recycle(pointer: ptr, bucketIndex: bucketIdx)
                return nil
            }

            return (block, ptr.assumingMemoryBound(to: CChar.self))
        }
    }

    /// Creates a clean CMSampleBuffer holding `segment` of the SCStream audio data,
    /// preserving the channel layout.
    static func createCleanAudioBuffer(
        _ buf: CMSampleBuffer,
        segment: PauseTimeline.AudioSegment,
        formatDesc: CMFormatDescription,
        asbd: AudioStreamBasicDescription,
        pool: AudioBlockBufferPool = .shared
    ) -> CMSampleBuffer? {
        guard let source = CMSampleBufferGetDataBuffer(buf) else { return nil }

        // Non-interleaved audio stores each channel's samples one after the other.
        let isPlanar = asbd.mFormatFlags & kAudioFormatFlagIsNonInterleaved != 0
        let planes = isPlanar ? Int(asbd.mChannelsPerFrame) : 1
        let bytesPerFrame = Int(asbd.mBytesPerFrame)
        guard planes > 0, bytesPerFrame > 0 else { return nil }
        let sourceTotalLength = CMBlockBufferGetDataLength(source)
        let sourceStride = sourceTotalLength / planes
        let planeLength = segment.sampleRange.count * bytesPerFrame
        guard segment.sampleRange.upperBound * bytesPerFrame <= sourceStride else { return nil }
        let totalCopyBytes = planeLength * planes

        guard let (block, destination) = pool.makeBlockBuffer(dataLength: totalCopyBytes) else {
            return nil
        }

        // Fast path: direct `memcpy` when source CMBlockBuffer is contiguous in memory.
        var srcLengthAtOffset = 0
        var srcPointer: UnsafeMutablePointer<CChar>?
        if CMBlockBufferGetDataPointer(
            source, atOffset: 0, lengthAtOffsetOut: &srcLengthAtOffset,
            totalLengthOut: nil, dataPointerOut: &srcPointer
        ) == noErr, let srcPointer, srcLengthAtOffset >= sourceTotalLength {
            if segment.sampleRange.lowerBound == 0 && planeLength == sourceStride {
                // Full buffer across all planes: single contiguous memcpy.
                memcpy(destination, srcPointer, totalCopyBytes)
            } else {
                let lowerOffset = segment.sampleRange.lowerBound * bytesPerFrame
                for plane in 0..<planes {
                    memcpy(
                        destination + plane * planeLength,
                        srcPointer + plane * sourceStride + lowerOffset,
                        planeLength
                    )
                }
            }
        } else {
            let lowerOffset = segment.sampleRange.lowerBound * bytesPerFrame
            for plane in 0..<planes {
                guard CMBlockBufferCopyDataBytes(
                    source,
                    atOffset: plane * sourceStride + lowerOffset,
                    dataLength: planeLength,
                    destination: destination + plane * planeLength
                ) == noErr else { return nil }
            }
        }

        var timing = CMSampleTimingInfo(
            duration: CMTime(value: 1, timescale: CMTimeScale(asbd.mSampleRate)),
            presentationTimeStamp: segment.presentationTime,
            decodeTimeStamp: .invalid
        )
        var result: CMSampleBuffer?
        guard CMSampleBufferCreate(
            allocator: nil, dataBuffer: block, dataReady: true,
            makeDataReadyCallback: nil, refcon: nil,
            formatDescription: formatDesc,
            sampleCount: segment.sampleRange.count,
            sampleTimingEntryCount: 1, sampleTimingArray: &timing,
            sampleSizeEntryCount: 0, sampleSizeArray: nil,
            sampleBufferOut: &result
        ) == noErr else { return nil }
        return result
    }

    /// Creates a clean CMSampleBuffer from SCStream / AVCapture audio data by deep-copying
    /// the raw PCM bytes into a new contiguous CMBlockBuffer, preserving the original format
    /// description and per-sample duration while writing `presentationTimeStamp` directly.
    static func createCleanAudioBuffer(
        _ buf: CMSampleBuffer,
        presentationTimeStamp: CMTime? = nil,
        logFormatAs label: String? = nil,
        pool: AudioBlockBufferPool = .shared
    ) -> CMSampleBuffer? {
        guard let formatDesc = CMSampleBufferGetFormatDescription(buf),
              let srcASBD = CMAudioFormatDescriptionGetStreamBasicDescription(formatDesc) else { return nil }

        let numSamples = CMSampleBufferGetNumSamples(buf)
        guard numSamples > 0 else { return nil }

        guard let dataBuffer = CMSampleBufferGetDataBuffer(buf) else { return nil }
        let dataLength = CMBlockBufferGetDataLength(dataBuffer)
        guard dataLength > 0 else { return nil }

        guard let (nb, dstPtr) = pool.makeBlockBuffer(dataLength: dataLength) else {
            return nil
        }

        var srcLengthAtOffset = 0
        var srcPointer: UnsafeMutablePointer<CChar>?
        if CMBlockBufferGetDataPointer(
            dataBuffer, atOffset: 0, lengthAtOffsetOut: &srcLengthAtOffset,
            totalLengthOut: nil, dataPointerOut: &srcPointer
        ) == noErr, let srcPointer, srcLengthAtOffset >= dataLength {
            memcpy(dstPtr, srcPointer, dataLength)
        } else {
            guard CMBlockBufferCopyDataBytes(
                dataBuffer, atOffset: 0, dataLength: dataLength, destination: dstPtr
            ) == noErr else { return nil }
        }

        let pts = presentationTimeStamp ?? CMSampleBufferGetPresentationTimeStamp(buf)
        var srcTiming = CMSampleTimingInfo()
        let perSampleDuration: CMTime
        if CMSampleBufferGetSampleTimingInfo(buf, at: 0, timingInfoOut: &srcTiming) == noErr,
           srcTiming.duration.isValid, !srcTiming.duration.isIndefinite,
           CMTimeCompare(srcTiming.duration, .zero) > 0 {
            perSampleDuration = srcTiming.duration
        } else {
            perSampleDuration = CMTime(value: 1, timescale: CMTimeScale(max(srcASBD.pointee.mSampleRate, 1)))
        }
        var timing = CMSampleTimingInfo(
            duration: perSampleDuration,
            presentationTimeStamp: pts,
            decodeTimeStamp: .invalid
        )
        var newSampleBuf: CMSampleBuffer?
        guard CMSampleBufferCreate(
            allocator: nil, dataBuffer: nb, dataReady: true,
            makeDataReadyCallback: nil, refcon: nil,
            formatDescription: formatDesc,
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

    private static func makeTrackTitleMetadataItem(_ title: String) -> AVMetadataItem {
        let item = AVMutableMetadataItem()
        item.identifier = .commonIdentifierTitle
        item.value = title as NSString
        item.extendedLanguageTag = "und"
        return (item.copy() as? AVMetadataItem) ?? item
    }

    private struct Refs { let w: AVAssetWriter?; let v: AVAssetWriterInput?; let sa: AVAssetWriterInput?; let ma: AVAssetWriterInput? }
    private func refs() -> Refs {
        stateLock.withLock {
            Refs(w: assetWriter, v: videoInput, sa: sysAudioInput, ma: micAudioInput)
        }
    }

    func finalize() async {
        stateLock.withLock {
            active = false
            pauseStartTime = .invalid
        }
        // Acquire `appendLock` so any in-flight `appendVideo`/`appendAudio` finishes before
        // calling `markAsFinished()` on the inputs.
        let writerToFinish: AVAssetWriter? = appendLock.withLock {
            let r = refs()
            r.v?.markAsFinished(); r.sa?.markAsFinished(); r.ma?.markAsFinished()
            return r.w
        }
        if let w = writerToFinish, w.status == .writing { await w.finishWriting() }
    }

    func reset() {
        appendLock.lock(); defer { appendLock.unlock() }
        stateLock.lock(); defer { stateLock.unlock() }
        assetWriter = nil; videoInput = nil; sysAudioInput = nil; micAudioInput = nil
        _activeCodec = .h264
        resetTimingLocked()
    }
}

// MARK: - StreamOutput

final class StreamOutput: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    var onVideo: ((CMSampleBuffer) -> Void)?
    var onSystemAudio: ((CMSampleBuffer) -> Void)?
    var onMicAudio: ((CMSampleBuffer) -> Void)?
    var onStreamStopped: (@Sendable (Error) -> Void)?
    private let pausedFlag = Atomic<Bool>(false)
    private var sysAudioCount = 0
    private var micAudioCount = 0

    func setPaused(_ paused: Bool) {
        pausedFlag.store(paused, ordering: .releasing)
    }

    var isPaused: Bool {
        pausedFlag.load(ordering: .acquiring)
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        capsoLog("SCStream error: \(error)")
        onStreamStopped?(error)
    }

    /// Immortal retained CFString pointer for `SCStreamFrameInfo.status.rawValue`
    /// so `CFDictionaryGetValue` runs without bridging or ARC traffic per frame.
    private nonisolated(unsafe) static let frameStatusKey: UnsafeRawPointer =
        UnsafeRawPointer(Unmanaged.passRetained(SCStreamFrameInfo.status.rawValue as CFString).toOpaque())

    /// Zero-bridging CoreFoundation lookup of `SCStreamFrameInfo.status == .complete`,
    /// avoiding `CFArray -> [[SCStreamFrameInfo: Any]]` bridging on every 60fps video frame.
    @inline(__always)
    static func isCompleteVideoFrame(_ buf: CMSampleBuffer) -> Bool {
        guard let attachments = CMSampleBufferGetSampleAttachmentsArray(buf, createIfNecessary: false),
              CFArrayGetCount(attachments) > 0,
              let rawDict = CFArrayGetValueAtIndex(attachments, 0) else {
            return false
        }
        let dict = unsafeBitCast(rawDict, to: CFDictionary.self)
        guard let rawValue = CFDictionaryGetValue(dict, frameStatusKey) else {
            return false
        }
        var statusValue: Int = -1
        let cfNum = unsafeBitCast(rawValue, to: CFNumber.self)
        guard CFGetTypeID(cfNum) == CFNumberGetTypeID(),
              CFNumberGetValue(cfNum, .nsIntegerType, &statusValue) else {
            return false
        }
        return statusValue == SCFrameStatus.complete.rawValue
    }

    func stream(_ s: SCStream, didOutputSampleBuffer buf: CMSampleBuffer, of type: SCStreamOutputType) {
        guard !pausedFlag.load(ordering: .acquiring), buf.isValid else { return }
        switch type {
        case .screen:
            guard Self.isCompleteVideoFrame(buf) else { return }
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
