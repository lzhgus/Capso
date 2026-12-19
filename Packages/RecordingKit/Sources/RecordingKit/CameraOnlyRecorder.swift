// Packages/RecordingKit/Sources/RecordingKit/CameraOnlyRecorder.swift

@preconcurrency import AVFoundation
import CoreMedia
import CoreVideo
import Foundation
import Observation
import enum SharedKit.RecordingResolution

// MARK: - Camera Format Selection

struct CameraFormatCandidate: Equatable, Sendable {
    let index: Int
    let width: Int
    let height: Int
    let minFPS: Double
    let maxFPS: Double
    let isNV12: Bool

    var pixelCount: Int { width * height }

    func supports(fps: Double) -> Bool {
        fps >= minFPS - 0.01 && fps <= maxFPS + 0.01
    }
}

struct CameraCaptureSetup: Sendable {
    let dimensions: RecordingVideoDimensions
    let sourceSize: CGSize
    let hasMicrophoneInput: Bool
}

// MARK: - CameraOnlyRecorder

/// Captures video from a selected `AVCaptureDevice` (NV12) and optional microphone audio
/// into the shared `RecordingWriter`, supporting pause/resume PTS offset compensation,
/// HEVC/H.264 encoding, elapsed time tracking, disk space monitoring, and crash recovery.
@MainActor
@Observable
public final class CameraOnlyRecorder {
    public internal(set) var state: RecordingState = .idle
    public private(set) var elapsedTime: TimeInterval = 0
    public private(set) var error: Error?

    /// Fires at most once per recording when the capture session is interrupted or errors out.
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

    public static var recordingDirectory: URL { ScreenRecorder.recordingDirectory }
    static let diskSpaceCheckInterval: TimeInterval = ScreenRecorder.diskSpaceCheckInterval
    static let audioIssueCheckInterval: TimeInterval = ScreenRecorder.audioIssueCheckInterval

    @ObservationIgnored
    var availableDiskBytes: (URL) -> Int64? = DiskSpace.availableBytes(at:)
    private var lastDiskSpaceCheck: TimeInterval = 0
    private var lastAudioIssueCheck: TimeInterval = 0
    private var diskSpaceLowReported = false

    private var pipeline: CameraCapturePipeline?
    private let writer = RecordingWriter()
    private var elapsedTimer: Timer?
    private var recordingStartTime: Date?
    private var elapsedTimeBase: TimeInterval = 0
    var outputFileURL: URL?
    private var recordingConfig: RecordingConfig?
    private var recordingSourceSize: CGSize?
    private var captureInterrupted = false

    public init() {}

    /// Lists video capture devices available on this Mac.
    nonisolated public static func availableVideoDevices() -> [AVCaptureDevice] {
        AVCaptureDevice.DiscoverySession(
            deviceTypes: [.builtInWideAngleCamera, .external, .continuityCamera],
            mediaType: .video,
            position: .unspecified
        ).devices
    }

    /// Normalizes a `RecordingConfig` for camera-only capture (system audio & cursor are always off).
    nonisolated static func normalizedConfig(from config: RecordingConfig) throws -> (deviceID: String, config: RecordingConfig) {
        guard case .cameraOnly(let deviceID) = config.target else {
            throw RecordingError.writerSetupFailed("CameraOnlyRecorder requires a .cameraOnly recording target.")
        }
        var normalized = config
        normalized.captureSystemAudio = false
        normalized.showCursor = false
        if normalized.format == .gif {
            normalized.captureMicrophone = false
        }
        return (deviceID, normalized)
    }

    /// Resolves output video dimensions for a camera's natural pixel dimensions and requested resolution.
    nonisolated static func resolvedDimensions(
        naturalSize: CGSize,
        resolution: RecordingResolution
    ) -> RecordingVideoDimensions {
        RecordingVideoGeometry.dimensions(
            for: CGRect(origin: .zero, size: naturalSize),
            pointPixelScale: 1,
            resolution: resolution
        )
    }

    /// Selects the best candidate format index for the desired resolution and frame rate.
    nonisolated static func selectBestFormatIndex(
        from candidates: [CameraFormatCandidate],
        resolution: RecordingResolution,
        targetFPS: Int
    ) -> Int? {
        guard !candidates.isEmpty else { return nil }
        let fps = Double(max(targetFPS, 1))
        let fpsMatching = candidates.filter { $0.supports(fps: fps) }
        let pool = fpsMatching.isEmpty ? candidates : fpsMatching

        if let bounds = resolution.bounds {
            let targetLong = Int(max(bounds.width, bounds.height))
            let targetShort = Int(min(bounds.width, bounds.height))
            let targetPixels = targetLong * targetShort

            // Prefer the smallest format >= target bounds (no unnecessary downscaling or upscaling).
            let sufficient = pool.filter { candidate in
                let longSide = max(candidate.width, candidate.height)
                let shortSide = min(candidate.width, candidate.height)
                return longSide >= targetLong && shortSide >= targetShort
            }
            if let bestSufficient = sufficient.min(by: { lhs, rhs in
                if lhs.pixelCount != rhs.pixelCount { return lhs.pixelCount < rhs.pixelCount }
                if lhs.isNV12 != rhs.isNV12 { return lhs.isNV12 && !rhs.isNV12 }
                return lhs.maxFPS > rhs.maxFPS
            }) {
                return bestSufficient.index
            }

            // Otherwise pick the format closest to target pixels (preferring larger over smaller).
            return pool.min(by: { lhs, rhs in
                let lhsDiff = abs(lhs.pixelCount - targetPixels)
                let rhsDiff = abs(rhs.pixelCount - targetPixels)
                if lhsDiff != rhsDiff { return lhsDiff < rhsDiff }
                if lhs.pixelCount != rhs.pixelCount { return lhs.pixelCount > rhs.pixelCount }
                return lhs.isNV12 && !rhs.isNV12
            })?.index
        }

        // For `.original`, pick the highest-resolution format supporting the requested FPS.
        return pool.max(by: { lhs, rhs in
            if lhs.pixelCount != rhs.pixelCount { return lhs.pixelCount < rhs.pixelCount }
            if lhs.isNV12 != rhs.isNV12 { return !lhs.isNV12 && rhs.isNV12 }
            return lhs.maxFPS < rhs.maxFPS
        })?.index
    }

    public func startRecording(config: RecordingConfig) async throws {
        capsoLog("CameraOnlyRecorder.startRecording target=\(config.target)")
        guard state == .idle else { throw RecordingError.alreadyRecording }

        let (deviceID, normalized) = try Self.normalizedConfig(from: config)

        state = .preparing
        error = nil
        elapsedTime = 0
        elapsedTimeBase = 0
        recordingConfig = normalized

        do {
            let fileURL = Self.recordingDirectory
                .appendingPathComponent("capso_camera_\(UUID().uuidString).mov")
            outputFileURL = fileURL

            let wr = writer
            let monitor = audioMonitor
            let capturePipeline = CameraCapturePipeline(
                writer: wr,
                audioMonitor: monitor,
                onInterrupted: { [weak self] interruptionError in
                    Task { @MainActor [weak self] in
                        self?.handleCaptureInterrupted(error: interruptionError)
                    }
                }
            )
            self.pipeline = capturePipeline

            let setup = try await capturePipeline.configure(deviceID: deviceID, config: normalized)
            recordingSourceSize = setup.sourceSize

            var writerConfig = normalized
            writerConfig.captureMicrophone = normalized.captureMicrophone && setup.hasMicrophoneInput
            recordingConfig = writerConfig

            try await capturePipeline.setupWriter(
                outputURL: fileURL,
                config: writerConfig,
                dimensions: setup.dimensions
            )

            await capturePipeline.startRunning()
            writer.activate()
            InterruptedRecording.mark(fileURL)
            audioMonitor.start(
                expectMicrophone: writerConfig.captureMicrophone,
                expectSystemAudio: false,
                at: Date()
            )

            state = .recording
            startElapsedTimer()
            capsoLog("Camera-only recording started")
        } catch {
            state = .idle
            self.error = error
            await cleanupAsync(removeOutputFile: true)
            throw error
        }
    }

    public func pause() {
        guard state == .recording else { return }
        state = .paused
        writer.pause()
        stopElapsedTimer()
    }

    public func resume() {
        guard state == .paused else { return }
        state = .recording
        writer.resume()
        startElapsedTimer()
    }

    public func stopRecording() async throws -> RecordingResult {
        capsoLog("CameraOnlyRecorder.stopRecording state=\(state.rawValue)")
        guard state == .recording || state == .paused else { throw RecordingError.notRecording }

        state = .stopping
        stopElapsedTimer()
        writer.deactivate()

        if let activePipeline = pipeline {
            await activePipeline.stopRunning()
        }

        guard writer.hasWrittenFrames else {
            capsoLog("CameraOnlyRecorder: No frames written")
            await cleanupAsync(removeOutputFile: true)
            state = .idle
            throw RecordingError.noFramesCaptured
        }

        await writer.finalize()

        if let e = writer.error {
            capsoLog("CameraOnlyRecorder writer error: \(e)")
            await cleanupAsync(removeOutputFile: true)
            state = .idle
            throw RecordingError.writerFailed(e)
        }

        guard let url = outputFileURL, let cfg = recordingConfig else {
            await cleanupAsync()
            state = .idle
            throw RecordingError.notRecording
        }

        let result = RecordingResult(
            fileURL: url,
            duration: elapsedTime,
            format: cfg.format,
            size: recordingSourceSize ?? .zero
        )
        capsoLog("CameraOnlyRecorder done: \(url.lastPathComponent) \(elapsedTime)s")
        await cleanupAsync()
        state = .idle
        return result
    }

    func handleCaptureInterrupted(error: Error) {
        guard state.isActive, !captureInterrupted else {
            capsoLog("Ignoring camera interruption in state=\(state.rawValue)")
            return
        }
        capsoLog("Camera capture interrupted: \(error)")
        captureInterrupted = true
        writer.deactivate()
        stopElapsedTimer()
        onStreamInterrupted?(error)
    }

    private func startElapsedTimer() {
        recordingStartTime = Date()
        elapsedTimeBase = elapsedTime
        elapsedTimer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, let start = self.recordingStartTime else { return }
                let now = Date()
                self.elapsedTime = self.elapsedTimeBase + now.timeIntervalSince(start)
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
            capsoLog("Camera audio issue: \(issue)")
            onAudioIssue?(issue)
        }
    }

    func checkDiskSpaceIfDue(elapsed: TimeInterval) {
        guard state == .recording, !diskSpaceLowReported,
              elapsed - lastDiskSpaceCheck >= Self.diskSpaceCheckInterval else { return }
        lastDiskSpaceCheck = elapsed
        guard let available = availableDiskBytes(Self.recordingDirectory),
              available < DiskSpace.minimumToKeepRecording else { return }
        capsoLog("Free disk space low (\(available) bytes), stopping camera recording")
        diskSpaceLowReported = true
        onDiskSpaceLow?()
    }

    private func stopElapsedTimer() {
        if let start = recordingStartTime {
            elapsedTime = elapsedTimeBase + Date().timeIntervalSince(start)
        }
        elapsedTimer?.invalidate()
        elapsedTimer = nil
        recordingStartTime = nil
    }

    private func cleanupAsync(removeOutputFile: Bool = false) async {
        if let activePipeline = pipeline {
            await activePipeline.stopRunning()
            pipeline = nil
        }
        if removeOutputFile, let url = outputFileURL {
            try? FileManager.default.removeItem(at: url)
        }
        outputFileURL = nil
        recordingConfig = nil
        recordingSourceSize = nil
        captureInterrupted = false
        lastDiskSpaceCheck = 0
        lastAudioIssueCheck = 0
        diskSpaceLowReported = false
        elapsedTimeBase = 0
        writer.reset()
        stopElapsedTimer()
        InterruptedRecording.clear()
    }
}

// MARK: - CameraCapturePipeline

/// Manages `AVCaptureSession` + NV12 `AVCaptureVideoDataOutput` + optional microphone
/// `AVCaptureAudioDataOutput`, routing sample buffers into `RecordingWriter` on a dedicated
/// serial recording queue. Shared by both `CameraOnlyRecorder` and `ScreenRecorder`.
final class CameraCapturePipeline: @unchecked Sendable {
    private let sessionQueue = DispatchQueue(label: "com.capso.camera-session", qos: .userInitiated)
    let recordingQueue = DispatchQueue(label: "com.capso.camera-recording", qos: .userInteractive)

    private let writer: RecordingWriter
    private let audioMonitor: AudioActivityMonitor
    private let onInterrupted: @Sendable (Error) -> Void

    private let lock = NSLock()
    private var session: AVCaptureSession?
    private var outputDelegate: CameraCaptureOutput?
    private var observers: [NSObjectProtocol] = []

    init(
        writer: RecordingWriter,
        audioMonitor: AudioActivityMonitor,
        onInterrupted: @escaping @Sendable (Error) -> Void
    ) {
        self.writer = writer
        self.audioMonitor = audioMonitor
        self.onInterrupted = onInterrupted
    }

    deinit {
        removeObservers()
    }

    static func resolveVideoDevice(deviceID: String) -> AVCaptureDevice? {
        let trimmed = deviceID.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty || trimmed == "default" {
            return AVCaptureDevice.default(for: .video) ?? CameraOnlyRecorder.availableVideoDevices().first
        }
        return AVCaptureDevice(uniqueID: trimmed)
    }

    static func resolveAudioDevice(deviceID: String?) -> AVCaptureDevice? {
        if let id = deviceID?.trimmingCharacters(in: .whitespacesAndNewlines), !id.isEmpty {
            return AVCaptureDevice(uniqueID: id) ?? AVCaptureDevice.default(for: .audio)
        }
        return AVCaptureDevice.default(for: .audio)
    }

    func configure(deviceID: String, config: RecordingConfig) async throws -> CameraCaptureSetup {
        try await withCheckedThrowingContinuation { cont in
            sessionQueue.async { [self] in
                do {
                    let setup = try self.configureSessionOnQueue(deviceID: deviceID, config: config)
                    cont.resume(returning: setup)
                } catch {
                    cont.resume(throwing: error)
                }
            }
        }
    }

    func setupWriter(
        outputURL: URL,
        config: RecordingConfig,
        dimensions: RecordingVideoDimensions
    ) async throws {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            recordingQueue.async { [self] in
                do {
                    try self.writer.setup(
                        outputURL: outputURL,
                        config: config,
                        videoWidth: dimensions.w,
                        videoHeight: dimensions.h
                    )
                    cont.resume()
                } catch {
                    cont.resume(throwing: error)
                }
            }
        }
    }

    func startRunning() async {
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            sessionQueue.async { [self] in
                let activeSession = self.lock.withLock { self.session }
                if let activeSession, !activeSession.isRunning {
                    activeSession.startRunning()
                }
                cont.resume()
            }
        }
    }

    func stopRunning() async {
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            sessionQueue.async { [self] in
                let activeSession = self.lock.withLock { self.session }
                if let activeSession, activeSession.isRunning {
                    activeSession.stopRunning()
                }
                self.removeObservers()
                self.lock.withLock {
                    self.session = nil
                    self.outputDelegate = nil
                }
                // Drain in-flight sample buffer callbacks on recordingQueue before returning.
                self.recordingQueue.async {
                    cont.resume()
                }
            }
        }
    }

    private func configureSessionOnQueue(
        deviceID: String,
        config: RecordingConfig
    ) throws -> CameraCaptureSetup {
        guard let videoDevice = Self.resolveVideoDevice(deviceID: deviceID) else {
            throw RecordingError.cameraNotFound(deviceID)
        }

        let captureSession = AVCaptureSession()
        captureSession.beginConfiguration()
        defer { captureSession.commitConfiguration() }

        let videoInput: AVCaptureDeviceInput
        do {
            videoInput = try AVCaptureDeviceInput(device: videoDevice)
        } catch {
            throw RecordingError.writerSetupFailed("Unable to open camera input: \(error.localizedDescription)")
        }

        guard captureSession.canAddInput(videoInput) else {
            throw RecordingError.writerSetupFailed("Unable to add camera input to capture session.")
        }
        captureSession.addInput(videoInput)

        // Configure best camera format and frame rate if possible.
        let naturalSize = configureVideoDevice(videoDevice, resolution: config.resolution, fps: config.fps)
        let dimensions = CameraOnlyRecorder.resolvedDimensions(
            naturalSize: naturalSize,
            resolution: config.resolution
        )

        let delegate = CameraCaptureOutput()
        let wr = writer
        delegate.onVideo = { buf in
            wr.appendVideo(buf)
        }

        let videoOutput = AVCaptureVideoDataOutput()
        var videoSettings: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange),
        ]
        if dimensions.w != Int(naturalSize.width) || dimensions.h != Int(naturalSize.height) {
            videoSettings[kCVPixelBufferWidthKey as String] = dimensions.w
            videoSettings[kCVPixelBufferHeightKey as String] = dimensions.h
        }
        videoOutput.videoSettings = videoSettings
        videoOutput.alwaysDiscardsLateVideoFrames = true
        videoOutput.setSampleBufferDelegate(delegate, queue: recordingQueue)

        guard captureSession.canAddOutput(videoOutput) else {
            throw RecordingError.writerSetupFailed("Unable to add camera video output to capture session.")
        }
        captureSession.addOutput(videoOutput)

        var hasMic = false
        if config.captureMicrophone {
            if let audioDevice = Self.resolveAudioDevice(deviceID: config.microphoneDeviceID) {
                do {
                    let audioInput = try AVCaptureDeviceInput(device: audioDevice)
                    let audioOutput = AVCaptureAudioDataOutput()
                    let monitor = audioMonitor
                    delegate.onAudio = { buf in
                        let peak = monitor.needsMicrophonePeak ? AudioLevel.peakDecibels(of: buf) : nil
                        monitor.microphoneBuffer(peakDecibels: peak, at: Date())
                        wr.appendMicAudio(buf)
                    }
                    audioOutput.setSampleBufferDelegate(delegate, queue: recordingQueue)

                    if captureSession.canAddInput(audioInput), captureSession.canAddOutput(audioOutput) {
                        captureSession.addInput(audioInput)
                        captureSession.addOutput(audioOutput)
                        hasMic = true
                    } else {
                        capsoLog("CameraCapturePipeline: could not attach microphone input/output")
                    }
                } catch {
                    capsoLog("CameraCapturePipeline: microphone setup failed: \(error)")
                }
            } else {
                capsoLog("CameraCapturePipeline: no microphone device available")
            }
        }

        installObservers(for: captureSession, videoDeviceUniqueID: videoDevice.uniqueID)
        lock.withLock {
            self.session = captureSession
            self.outputDelegate = delegate
        }

        capsoLog("Camera pipeline configured: \(dimensions.w)x\(dimensions.h) NV12, mic=\(hasMic)")
        return CameraCaptureSetup(
            dimensions: dimensions,
            sourceSize: CGSize(width: dimensions.w, height: dimensions.h),
            hasMicrophoneInput: hasMic
        )
    }

    private func configureVideoDevice(
        _ device: AVCaptureDevice,
        resolution: RecordingResolution,
        fps: Int
    ) -> CGSize {
        let formats = device.formats
        let candidates: [CameraFormatCandidate] = formats.enumerated().compactMap { index, format in
            let dims = CMVideoFormatDescriptionGetDimensions(format.formatDescription)
            guard dims.width > 0, dims.height > 0 else { return nil }
            let ranges = format.videoSupportedFrameRateRanges
            let minFPS = ranges.map(\.minFrameRate).min() ?? 1
            let maxFPS = ranges.map(\.maxFrameRate).max() ?? 30
            let subType = CMFormatDescriptionGetMediaSubType(format.formatDescription)
            let isNV12 = subType == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
                || subType == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
            return CameraFormatCandidate(
                index: index,
                width: Int(dims.width),
                height: Int(dims.height),
                minFPS: minFPS,
                maxFPS: maxFPS,
                isNV12: isNV12
            )
        }

        if let bestIndex = CameraOnlyRecorder.selectBestFormatIndex(
            from: candidates,
            resolution: resolution,
            targetFPS: fps
        ) {
            let bestFormat = formats[bestIndex]
            do {
                try device.lockForConfiguration()
                defer { device.unlockForConfiguration() }
                device.activeFormat = bestFormat

                let desiredFPS = Double(max(fps, 1))
                if let range = bestFormat.videoSupportedFrameRateRanges.first(where: {
                    desiredFPS >= $0.minFrameRate - 0.01 && desiredFPS <= $0.maxFrameRate + 0.01
                }) ?? bestFormat.videoSupportedFrameRateRanges.max(by: { $0.maxFrameRate < $1.maxFrameRate }) {
                    let clampedFPS = min(max(desiredFPS, range.minFrameRate), range.maxFrameRate)
                    let frameDuration = CMTime(value: 1, timescale: CMTimeScale(clampedFPS.rounded()))
                    device.activeVideoMinFrameDuration = frameDuration
                    device.activeVideoMaxFrameDuration = frameDuration
                }
            } catch {
                capsoLog("CameraCapturePipeline: failed to lock camera for format configuration: \(error)")
            }
        }

        let activeDims = CMVideoFormatDescriptionGetDimensions(device.activeFormat.formatDescription)
        if activeDims.width > 0, activeDims.height > 0 {
            return CGSize(width: Int(activeDims.width), height: Int(activeDims.height))
        }
        return CGSize(width: 1280, height: 720)
    }

    private func installObservers(for captureSession: AVCaptureSession, videoDeviceUniqueID: String) {
        removeObservers()
        let onInterrupted = self.onInterrupted

        let runtimeObserver = NotificationCenter.default.addObserver(
            forName: AVCaptureSession.runtimeErrorNotification,
            object: captureSession,
            queue: nil
        ) { notification in
            let err: Error = (notification.userInfo?[AVCaptureSessionErrorKey] as? NSError)
                ?? RecordingError.writerFailed(nil)
            onInterrupted(err)
        }

        let disconnectObserver = NotificationCenter.default.addObserver(
            forName: AVCaptureDevice.wasDisconnectedNotification,
            object: nil,
            queue: nil
        ) { notification in
            guard let device = notification.object as? AVCaptureDevice,
                  device.uniqueID == videoDeviceUniqueID else { return }
            onInterrupted(RecordingError.cameraNotFound(videoDeviceUniqueID))
        }

        lock.withLock {
            observers = [runtimeObserver, disconnectObserver]
        }
    }

    private func removeObservers() {
        let existing = lock.withLock { () -> [NSObjectProtocol] in
            let copy = observers
            observers.removeAll()
            return copy
        }
        for observer in existing {
            NotificationCenter.default.removeObserver(observer)
        }
    }
}

// MARK: - CameraCaptureOutput

private final class CameraCaptureOutput: NSObject,
    AVCaptureVideoDataOutputSampleBufferDelegate,
    AVCaptureAudioDataOutputSampleBufferDelegate,
    @unchecked Sendable
{
    var onVideo: ((CMSampleBuffer) -> Void)?
    var onAudio: ((CMSampleBuffer) -> Void)?

    func captureOutput(
        _ output: AVCaptureOutput,
        didOutput sampleBuffer: CMSampleBuffer,
        from connection: AVCaptureConnection
    ) {
        guard sampleBuffer.isValid else { return }
        if output is AVCaptureVideoDataOutput {
            onVideo?(sampleBuffer)
        } else if output is AVCaptureAudioDataOutput {
            onAudio?(sampleBuffer)
        }
    }
}
