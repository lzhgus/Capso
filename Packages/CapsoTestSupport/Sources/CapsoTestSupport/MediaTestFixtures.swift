import Accelerate
import AVFoundation
import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation

// MARK: - Configuration & Metadata Types

/// Specification for one synthetic audio track in `makeVideoFile`.
public struct AudioTrackFixtureConfig: Sendable {
    public enum Signal: Sendable {
        case silence
        case sine(frequency: Double = 440, amplitude: Float = 0.25)
        /// Time-varying sample generator returning a normalized sample in `-1...1` for a given time in seconds.
        case custom(@Sendable (Double) -> Float)
    }

    public var sampleRate: Double
    public var channels: UInt32
    public var signal: Signal
    /// Time range covered by this track; `nil` covers the full `0...duration` of the video.
    public var timeRange: ClosedRange<Double>?

    public init(
        sampleRate: Double = 48_000,
        channels: UInt32 = 2,
        signal: Signal = .sine(),
        timeRange: ClosedRange<Double>? = nil
    ) {
        self.sampleRate = sampleRate
        self.channels = channels
        self.signal = signal
        self.timeRange = timeRange
    }

    fileprivate func sampleValue(at timeSeconds: Double) -> Float {
        switch signal {
        case .silence:
            return 0
        case let .sine(frequency, amplitude):
            return amplitude * Float(sin(2.0 * Double.pi * frequency * timeSeconds))
        case let .custom(generator):
            return generator(timeSeconds)
        }
    }
}

/// Audio configuration for `makeVideoFile` supporting zero, single, or multi-track audio.
public struct VideoAudioConfig: Sendable {
    public var tracks: [AudioTrackFixtureConfig]

    public init(tracks: [AudioTrackFixtureConfig]) {
        self.tracks = tracks
    }

    public static let none = VideoAudioConfig(tracks: [])

    public static func mono(
        sampleRate: Double = 48_000,
        frequency: Double = 440,
        amplitude: Float = 0.25
    ) -> VideoAudioConfig {
        VideoAudioConfig(tracks: [
            AudioTrackFixtureConfig(
                sampleRate: sampleRate,
                channels: 1,
                signal: .sine(frequency: frequency, amplitude: amplitude)
            ),
        ])
    }

    public static func stereo(
        sampleRate: Double = 48_000,
        frequency: Double = 440,
        amplitude: Float = 0.25
    ) -> VideoAudioConfig {
        VideoAudioConfig(tracks: [
            AudioTrackFixtureConfig(
                sampleRate: sampleRate,
                channels: 2,
                signal: .sine(frequency: frequency, amplitude: amplitude)
            ),
        ])
    }

    public static func silent(
        tracks: Int = 1,
        channels: UInt32 = 2,
        sampleRate: Double = 48_000
    ) -> VideoAudioConfig {
        VideoAudioConfig(
            tracks: (0..<max(0, tracks)).map { _ in
                AudioTrackFixtureConfig(sampleRate: sampleRate, channels: channels, signal: .silence)
            }
        )
    }

    public static func dualTrack(
        sampleRate: Double = 48_000,
        channels: UInt32 = 2,
        track0Frequency: Double = 440,
        track0Amplitude: Float = 0.25,
        track1Frequency: Double = 880,
        track1Amplitude: Float = 0.25
    ) -> VideoAudioConfig {
        VideoAudioConfig(tracks: [
            AudioTrackFixtureConfig(
                sampleRate: sampleRate,
                channels: channels,
                signal: .sine(frequency: track0Frequency, amplitude: track0Amplitude)
            ),
            AudioTrackFixtureConfig(
                sampleRate: sampleRate,
                channels: channels,
                signal: .sine(frequency: track1Frequency, amplitude: track1Amplitude)
            ),
        ])
    }
}

/// A timed tone or silence segment for `makeWAVFile(url:sampleRate:channels:segments:)`.
public struct AudioToneSegment: Sendable, Equatable {
    public var duration: TimeInterval
    public var amplitude: Float
    public var frequency: Double

    public init(duration: TimeInterval, amplitude: Float = 0.5, frequency: Double = 440) {
        self.duration = duration
        self.amplitude = amplitude
        self.frequency = frequency
    }

    public static func silence(duration: TimeInterval) -> AudioToneSegment {
        AudioToneSegment(duration: duration, amplitude: 0, frequency: 0)
    }

    public static func tone(duration: TimeInterval, frequency: Double = 440, amplitude: Float = 0.5) -> AudioToneSegment {
        AudioToneSegment(duration: duration, amplitude: amplitude, frequency: frequency)
    }
}

/// Summary metadata returned by `videoTrackInfo(url:)`.
public struct VideoTrackInfo: Sendable, Equatable {
    public var duration: TimeInterval
    public var naturalSize: CGSize
    public var preferredTransform: CGAffineTransform
    public var displaySize: CGSize
    public var videoTrackCount: Int
    public var audioTrackCount: Int

    public init(
        duration: TimeInterval,
        naturalSize: CGSize,
        preferredTransform: CGAffineTransform = .identity,
        displaySize: CGSize? = nil,
        videoTrackCount: Int,
        audioTrackCount: Int
    ) {
        self.duration = duration
        self.naturalSize = naturalSize
        self.preferredTransform = preferredTransform
        if let displaySize {
            self.displaySize = displaySize
        } else {
            self.displaySize = CGRect(origin: .zero, size: naturalSize)
                .applying(preferredTransform)
                .standardized
                .size
        }
        self.videoTrackCount = videoTrackCount
        self.audioTrackCount = audioTrackCount
    }
}

// MARK: - Synthetic Video Generation

/// Generates an H.264 `.mov` or `.mp4` video file with optional mono, stereo, or multi-track AAC audio.
///
/// Uses event-driven `AVAssetWriterInput.requestMediaDataWhenReady(on:)` (zero polling sleeps) and finishes
/// via `await writer.finishWriting()`.
@discardableResult
public func makeVideoFile(
    url: URL,
    width: Int = 160,
    height: Int = 120,
    fps: Int32 = 30,
    duration: TimeInterval = 0.5,
    color: TestRGBA = .black,
    frameColor: (@Sendable (_ frameIndex: Int, _ timeSeconds: Double) -> TestRGBA)? = nil,
    audioConfig: VideoAudioConfig = .none,
    frameTimestamps: [Double]? = nil,
    transform: CGAffineTransform = .identity,
    fileType: AVFileType? = nil
) async throws -> URL {
    try await makeVideoFileImpl(
        url: url,
        width: width,
        height: height,
        fps: fps,
        duration: duration,
        color: color,
        frameColor: frameColor,
        audioConfig: audioConfig,
        frameTimestamps: frameTimestamps,
        transform: transform,
        fileType: fileType
    )
}

/// Internal identifier recording which path won the first terminal transition of `AssetWriterMediaPump`.
internal enum AssetWriterTerminalSource: Sendable, Equatable {
    case normal
    case kvo
    case initialStatusCheck
    case taskCancellation
    case videoDrain
    case audioDrain
}

/// Internal implementation supporting deterministic backpressure and writer-status KVO tests.
@discardableResult
internal func makeVideoFileImpl(
    url: URL,
    width: Int = 160,
    height: Int = 120,
    fps: Int32 = 30,
    duration: TimeInterval = 0.5,
    color: TestRGBA = .black,
    frameColor: (@Sendable (_ frameIndex: Int, _ timeSeconds: Double) -> TestRGBA)? = nil,
    audioConfig: VideoAudioConfig = .none,
    frameTimestamps: [Double]? = nil,
    transform: CGAffineTransform = .identity,
    fileType: AVFileType? = nil,
    stallAudioDrainForTesting: Bool = false,
    onVideoBackpressure: (@Sendable () -> Void)? = nil,
    onWriterHandle: (@Sendable (_ cancelWriter: @escaping @Sendable () -> Void) -> Void)? = nil,
    onTerminalSource: (@Sendable (AssetWriterTerminalSource) -> Void)? = nil
) async throws -> URL {
    guard width > 0, height > 0 else {
        throw CapsoTestSupportError.invalidDimensions(width: width, height: height)
    }
    guard fps > 0 else {
        throw CapsoTestSupportError.invalidParameter("fps must be > 0, got \(fps)")
    }
    guard duration > 0 else {
        throw CapsoTestSupportError.invalidParameter("duration must be > 0, got \(duration)")
    }

    let videoTimes: [CMTime]
    let effectiveDuration: TimeInterval
    if let frameTimestamps {
        guard !frameTimestamps.isEmpty else {
            throw CapsoTestSupportError.invalidParameter("frameTimestamps must not be empty")
        }
        var previous: Double = -Double.infinity
        for ts in frameTimestamps {
            guard ts.isFinite, ts >= 0 else {
                throw CapsoTestSupportError.invalidParameter("frameTimestamps values must be finite and >= 0, got \(ts)")
            }
            guard ts >= previous else {
                throw CapsoTestSupportError.invalidParameter("frameTimestamps must be non-decreasing (\(ts) < \(previous))")
            }
            previous = ts
        }
        videoTimes = frameTimestamps.map { CMTime(seconds: $0, preferredTimescale: 600) }
        effectiveDuration = max(duration, (frameTimestamps.last ?? 0) + 1.0 / Double(fps))
    } else {
        let frameCount = max(1, Int((Double(fps) * duration).rounded()))
        videoTimes = (0..<frameCount).map { CMTime(value: CMTimeValue($0), timescale: fps) }
        effectiveDuration = duration
    }

    let parentDir = url.deletingLastPathComponent()
    try FileManager.default.createDirectory(at: parentDir, withIntermediateDirectories: true)
    try? FileManager.default.removeItem(at: url)

    let resolvedFileType: AVFileType
    if let fileType {
        resolvedFileType = fileType
    } else if url.pathExtension.lowercased() == "mp4" {
        resolvedFileType = .mp4
    } else {
        resolvedFileType = .mov
    }

    let writer = try AVAssetWriter(outputURL: url, fileType: resolvedFileType)

    let videoInput = AVAssetWriterInput(mediaType: .video, outputSettings: [
        AVVideoCodecKey: AVVideoCodecType.h264,
        AVVideoWidthKey: width,
        AVVideoHeightKey: height,
    ])
    videoInput.expectsMediaDataInRealTime = false
    videoInput.transform = transform
    guard writer.canAdd(videoInput) else {
        throw CapsoTestSupportError.assetWriterSetupFailed("Cannot add video input")
    }
    writer.add(videoInput)

    let pixelBufferAdaptor = AVAssetWriterInputPixelBufferAdaptor(
        assetWriterInput: videoInput,
        sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: width,
            kCVPixelBufferHeightKey as String: height,
            kCVPixelBufferMetalCompatibilityKey as String: true,
            kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any],
        ]
    )

    var audioInputs: [(input: AVAssetWriterInput, config: AudioTrackFixtureConfig)] = []
    for (index, trackConfig) in audioConfig.tracks.enumerated() {
        guard trackConfig.sampleRate > 0, trackConfig.channels > 0 else {
            throw CapsoTestSupportError.invalidParameter("Invalid audio track \(index) sampleRate/channels")
        }
        let bitRate = trackConfig.channels == 1 ? 64_000 : 128_000
        let audioSettings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: trackConfig.sampleRate,
            AVNumberOfChannelsKey: trackConfig.channels,
            AVEncoderBitRateKey: bitRate,
        ]
        let input = AVAssetWriterInput(mediaType: .audio, outputSettings: audioSettings)
        input.expectsMediaDataInRealTime = false
        guard writer.canAdd(input) else {
            throw CapsoTestSupportError.assetWriterSetupFailed("Cannot add audio input \(index)")
        }
        writer.add(input)
        audioInputs.append((input, trackConfig))
    }

    guard writer.startWriting() else {
        throw CapsoTestSupportError.assetWriterFailed(writer.error)
    }
    writer.startSession(atSourceTime: .zero)

    let pump = AssetWriterMediaPump(
        writer: writer,
        videoInput: videoInput,
        pixelBufferAdaptor: pixelBufferAdaptor,
        videoWidth: width,
        videoHeight: height,
        videoTimes: videoTimes,
        solidColor: color,
        frameColor: frameColor,
        audioTracks: audioInputs,
        defaultDuration: effectiveDuration,
        stallAudioDrainForTesting: stallAudioDrainForTesting,
        onVideoBackpressure: onVideoBackpressure,
        onWriterHandle: onWriterHandle,
        onTerminalSource: onTerminalSource
    )

    try await pump.runAllTracks()

    let endTime = CMTime(seconds: effectiveDuration, preferredTimescale: 600)
    writer.endSession(atSourceTime: endTime)
    await writer.finishWriting()

    guard writer.status == .completed else {
        throw CapsoTestSupportError.assetWriterFailed(writer.error)
    }
    return url
}

/// Serial-queue coordinator that feeds video and audio lanes via `requestMediaDataWhenReady(on:)`,
/// observes `AVAssetWriter.status` via KVO, and handles task cancellation deterministically.
private final class AssetWriterMediaPump: @unchecked Sendable {
    private let queue = DispatchQueue(label: "capso.test-support.asset-writer-pump")
    private let writer: AVAssetWriter
    private let videoInput: AVAssetWriterInput
    private let pixelBufferAdaptor: AVAssetWriterInputPixelBufferAdaptor
    private let videoWidth: Int
    private let videoHeight: Int
    private let videoTimes: [CMTime]
    private let solidColor: TestRGBA
    private let frameColor: (@Sendable (_ frameIndex: Int, _ timeSeconds: Double) -> TestRGBA)?
    private let audioTracks: [(input: AVAssetWriterInput, config: AudioTrackFixtureConfig)]
    private let defaultDuration: TimeInterval
    private let stallAudioDrainForTesting: Bool
    private let onVideoBackpressure: (@Sendable () -> Void)?
    private let onWriterHandle: (@Sendable (_ cancelWriter: @escaping @Sendable () -> Void) -> Void)?
    private let onTerminalSource: (@Sendable (AssetWriterTerminalSource) -> Void)?

    private var videoIndex = 0
    private var videoFinished = false
    private var audioCursors: [Int]
    private var audioEndFrames: [Int]
    private var audioFinished: [Bool]
    private var remainingTracks: Int
    private var statusObservation: NSKeyValueObservation?
    private var continuation: CheckedContinuation<Void, any Error>?
    private var didResume = false
    private var cancelledBeforeStart = false
    private var initialStatusCheckDone = false
    private var firedBackpressureHook = false

    init(
        writer: AVAssetWriter,
        videoInput: AVAssetWriterInput,
        pixelBufferAdaptor: AVAssetWriterInputPixelBufferAdaptor,
        videoWidth: Int,
        videoHeight: Int,
        videoTimes: [CMTime],
        solidColor: TestRGBA,
        frameColor: (@Sendable (_ frameIndex: Int, _ timeSeconds: Double) -> TestRGBA)?,
        audioTracks: [(input: AVAssetWriterInput, config: AudioTrackFixtureConfig)],
        defaultDuration: TimeInterval,
        stallAudioDrainForTesting: Bool = false,
        onVideoBackpressure: (@Sendable () -> Void)? = nil,
        onWriterHandle: (@Sendable (_ cancelWriter: @escaping @Sendable () -> Void) -> Void)? = nil,
        onTerminalSource: (@Sendable (AssetWriterTerminalSource) -> Void)? = nil
    ) {
        self.writer = writer
        self.videoInput = videoInput
        self.pixelBufferAdaptor = pixelBufferAdaptor
        self.videoWidth = videoWidth
        self.videoHeight = videoHeight
        self.videoTimes = videoTimes
        self.solidColor = solidColor
        self.frameColor = frameColor
        self.audioTracks = audioTracks
        self.defaultDuration = defaultDuration
        self.stallAudioDrainForTesting = stallAudioDrainForTesting
        self.onVideoBackpressure = onVideoBackpressure
        self.onWriterHandle = onWriterHandle
        self.onTerminalSource = onTerminalSource

        self.audioCursors = audioTracks.map { track in
            let range = track.config.timeRange ?? (0...defaultDuration)
            return max(0, Int((range.lowerBound * track.config.sampleRate).rounded()))
        }
        self.audioEndFrames = audioTracks.map { track in
            let range = track.config.timeRange ?? (0...defaultDuration)
            return max(0, Int((range.upperBound * track.config.sampleRate).rounded()))
        }
        self.audioFinished = Array(repeating: false, count: audioTracks.count)
        self.remainingTracks = 1 + audioTracks.count
    }

    func runAllTracks() async throws {
        if Task.isCancelled {
            writer.cancelWriting()
            onTerminalSource?(.taskCancellation)
            throw CancellationError()
        }

        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, any Error>) in
                queue.async {
                    self.continuation = cont
                    if self.cancelledBeforeStart || Task.isCancelled {
                        self.terminate(with: .failure(CancellationError()), cancelWriter: true, source: .taskCancellation)
                        return
                    }

                    self.statusObservation = self.writer.observe(\.status, options: [.initial, .new]) { [weak self] _, _ in
                        guard let self else { return }
                        self.queue.async {
                            self.checkWriterStatus(source: .kvo)
                        }
                    }

                    self.videoInput.requestMediaDataWhenReady(on: self.queue) { [self] in
                        self.drainVideo()
                    }
                    if !self.stallAudioDrainForTesting {
                        for trackIndex in self.audioTracks.indices {
                            let input = self.audioTracks[trackIndex].input
                            input.requestMediaDataWhenReady(on: self.queue) { [self] in
                                self.drainAudio(trackIndex: trackIndex)
                            }
                        }
                    }

                    // Immediate post-registration status check in case the writer failed or cancelled synchronously.
                    self.checkWriterStatus(source: .initialStatusCheck)
                    self.initialStatusCheckDone = true
                    self.onWriterHandle?({ [weak self] in
                        self?.writer.cancelWriting()
                    })
                }
            }
        } onCancel: {
            self.queue.async {
                self.cancelledBeforeStart = true
                if self.continuation != nil {
                    self.terminate(with: .failure(CancellationError()), cancelWriter: true, source: .taskCancellation)
                }
            }
        }
    }

    private func checkWriterStatus(source: AssetWriterTerminalSource) {
        guard !didResume else { return }
        switch writer.status {
        case .failed:
            terminate(with: .failure(CapsoTestSupportError.assetWriterFailed(writer.error)), cancelWriter: true, source: source)
        case .cancelled:
            terminate(with: .failure(CapsoTestSupportError.assetWriterFailed(writer.error)), cancelWriter: false, source: source)
        default:
            break
        }
    }

    private func drainVideo() {
        guard !videoFinished, !didResume else { return }
        checkWriterStatus(source: .videoDrain)
        guard !didResume else { return }

        while videoInput.isReadyForMoreMediaData {
            guard !didResume else { return }
            if videoIndex >= videoTimes.count {
                videoFinished = true
                videoInput.markAsFinished()
                markTrackComplete()
                return
            }

            let pts = videoTimes[videoIndex]
            let fill = frameColor?(videoIndex, pts.seconds) ?? solidColor
            videoIndex += 1

            do {
                let pixelBuffer = try makeBGRAPixelBuffer(width: videoWidth, height: videoHeight, fill: fill)
                guard pixelBufferAdaptor.append(pixelBuffer, withPresentationTime: pts) else {
                    terminate(with: .failure(CapsoTestSupportError.assetWriterFailed(writer.error)), cancelWriter: true, source: .videoDrain)
                    return
                }
            } catch {
                terminate(with: .failure(error), cancelWriter: true, source: .videoDrain)
                return
            }
        }

        // Exited while loop with frames remaining => videoInput is genuinely backpressured.
        if !videoFinished, !didResume, initialStatusCheckDone, !firedBackpressureHook {
            firedBackpressureHook = true
            let hook = onVideoBackpressure
            DispatchQueue.global().async {
                hook?()
            }
        }
    }

    private func drainAudio(trackIndex: Int) {
        guard !audioFinished[trackIndex], !didResume else { return }
        checkWriterStatus(source: .audioDrain)
        guard !didResume else { return }

        let input = audioTracks[trackIndex].input
        let config = audioTracks[trackIndex].config
        let endFrame = audioEndFrames[trackIndex]
        let chunkSize = 1024

        while input.isReadyForMoreMediaData {
            guard !didResume else { return }
            let cursor = audioCursors[trackIndex]
            if cursor >= endFrame {
                audioFinished[trackIndex] = true
                input.markAsFinished()
                markTrackComplete()
                return
            }

            let frames = min(chunkSize, endFrame - cursor)
            let sampleRate = config.sampleRate
            let pts = CMTime(value: CMTimeValue(cursor), timescale: CMTimeScale(sampleRate))
            audioCursors[trackIndex] = cursor + frames

            do {
                let sampleBuffer = try makeAudioSampleBuffer(
                    sampleRate: sampleRate,
                    channels: config.channels,
                    frameCount: frames,
                    pts: pts,
                    value: { frameIndex, _ in
                        let t = Double(cursor + frameIndex) / sampleRate
                        return config.sampleValue(at: t)
                    },
                    interleaved: true
                )
                guard input.append(sampleBuffer) else {
                    terminate(with: .failure(CapsoTestSupportError.assetWriterFailed(writer.error)), cancelWriter: true, source: .audioDrain)
                    return
                }
            } catch {
                terminate(with: .failure(error), cancelWriter: true, source: .audioDrain)
                return
            }
        }
    }

    private func markTrackComplete() {
        remainingTracks -= 1
        if remainingTracks == 0 {
            terminate(with: .success(()), cancelWriter: false, source: .normal)
        }
    }

    private func terminate(
        with result: Result<Void, any Error>,
        cancelWriter: Bool,
        source: AssetWriterTerminalSource
    ) {
        guard !didResume else { return }
        didResume = true
        statusObservation?.invalidate()
        statusObservation = nil
        videoFinished = true
        for i in audioFinished.indices {
            audioFinished[i] = true
        }
        if cancelWriter, writer.status == .writing {
            writer.cancelWriting()
        }
        onTerminalSource?(source)
        let cont = continuation
        continuation = nil
        cont?.resume(with: result)
    }
}

// MARK: - Audio Sample Buffer & WAV Builders

/// Creates a 32-bit float Linear PCM `CMSampleBuffer` filled with a constant sample `value` (default silence).
public func makeAudioSampleBuffer(
    sampleRate: Double = 48_000,
    channels: UInt32 = 2,
    frameCount: Int = 1024,
    pts: CMTime = .zero,
    value: Float = 0,
    interleaved: Bool = true
) throws -> CMSampleBuffer {
    try makeAudioSampleBuffer(
        sampleRate: sampleRate,
        channels: channels,
        frameCount: frameCount,
        pts: pts,
        value: { _, _ in value },
        interleaved: interleaved
    )
}

/// Creates a 32-bit float Linear PCM `CMSampleBuffer` populated by `value(frameIndex, channelIndex)`.
///
/// Supports both interleaved (`interleaved: true`) and planar/non-interleaved (`interleaved: false`) layouts.
public func makeAudioSampleBuffer(
    sampleRate: Double = 48_000,
    channels: UInt32 = 2,
    frameCount: Int = 1024,
    pts: CMTime = .zero,
    value: (_ frameIndex: Int, _ channelIndex: Int) -> Float,
    interleaved: Bool = true
) throws -> CMSampleBuffer {
    guard sampleRate > 0 else {
        throw CapsoTestSupportError.invalidParameter("sampleRate must be > 0, got \(sampleRate)")
    }
    guard channels > 0 else {
        throw CapsoTestSupportError.invalidParameter("channels must be > 0, got \(channels)")
    }
    guard frameCount > 0 else {
        throw CapsoTestSupportError.invalidParameter("frameCount must be > 0, got \(frameCount)")
    }

    let channelCount = Int(channels)
    let layoutFlag: AudioFormatFlags = interleaved ? 0 : kAudioFormatFlagIsNonInterleaved
    let bytesPerFrame: UInt32 = interleaved ? (4 * channels) : 4
    var asbd = AudioStreamBasicDescription(
        mSampleRate: sampleRate,
        mFormatID: kAudioFormatLinearPCM,
        mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked | layoutFlag,
        mBytesPerPacket: bytesPerFrame,
        mFramesPerPacket: 1,
        mBytesPerFrame: bytesPerFrame,
        mChannelsPerFrame: channels,
        mBitsPerChannel: 32,
        mReserved: 0
    )

    var formatDescription: CMAudioFormatDescription?
    let formatStatus = CMAudioFormatDescriptionCreate(
        allocator: kCFAllocatorDefault,
        asbd: &asbd,
        layoutSize: 0,
        layout: nil,
        magicCookieSize: 0,
        magicCookie: nil,
        extensions: nil,
        formatDescriptionOut: &formatDescription
    )
    guard formatStatus == noErr, let formatDescription else {
        throw CapsoTestSupportError.audioBufferCreationFailed("CMAudioFormatDescriptionCreate failed: \(formatStatus)")
    }

    let totalFloats = frameCount * channelCount
    var samples = [Float](repeating: 0, count: totalFloats)
    if interleaved {
        for frame in 0..<frameCount {
            let base = frame * channelCount
            for channel in 0..<channelCount {
                samples[base + channel] = value(frame, channel)
            }
        }
    } else {
        for channel in 0..<channelCount {
            let base = channel * frameCount
            for frame in 0..<frameCount {
                samples[base + frame] = value(frame, channel)
            }
        }
    }

    let byteLength = totalFloats * MemoryLayout<Float>.size
    var blockBuffer: CMBlockBuffer?
    let blockStatus = CMBlockBufferCreateWithMemoryBlock(
        allocator: kCFAllocatorDefault,
        memoryBlock: nil,
        blockLength: byteLength,
        blockAllocator: nil,
        customBlockSource: nil,
        offsetToData: 0,
        dataLength: byteLength,
        flags: kCMBlockBufferAssureMemoryNowFlag,
        blockBufferOut: &blockBuffer
    )
    guard blockStatus == kCMBlockBufferNoErr, let blockBuffer else {
        throw CapsoTestSupportError.audioBufferCreationFailed("CMBlockBufferCreateWithMemoryBlock failed: \(blockStatus)")
    }

    let replaceStatus = samples.withUnsafeBytes { rawBuffer in
        CMBlockBufferReplaceDataBytes(
            with: rawBuffer.baseAddress!,
            blockBuffer: blockBuffer,
            offsetIntoDestination: 0,
            dataLength: byteLength
        )
    }
    guard replaceStatus == kCMBlockBufferNoErr else {
        throw CapsoTestSupportError.audioBufferCreationFailed("CMBlockBufferReplaceDataBytes failed: \(replaceStatus)")
    }

    var timing = CMSampleTimingInfo(
        duration: CMTime(value: 1, timescale: CMTimeScale(sampleRate)),
        presentationTimeStamp: pts,
        decodeTimeStamp: .invalid
    )
    var sampleBuffer: CMSampleBuffer?
    let sampleStatus: OSStatus
    if interleaved {
        var sampleSize = Int(bytesPerFrame)
        sampleStatus = CMSampleBufferCreate(
            allocator: kCFAllocatorDefault,
            dataBuffer: blockBuffer,
            dataReady: true,
            makeDataReadyCallback: nil,
            refcon: nil,
            formatDescription: formatDescription,
            sampleCount: CMItemCount(frameCount),
            sampleTimingEntryCount: 1,
            sampleTimingArray: &timing,
            sampleSizeEntryCount: 1,
            sampleSizeArray: &sampleSize,
            sampleBufferOut: &sampleBuffer
        )
    } else {
        sampleStatus = CMSampleBufferCreate(
            allocator: kCFAllocatorDefault,
            dataBuffer: blockBuffer,
            dataReady: true,
            makeDataReadyCallback: nil,
            refcon: nil,
            formatDescription: formatDescription,
            sampleCount: CMItemCount(frameCount),
            sampleTimingEntryCount: 1,
            sampleTimingArray: &timing,
            sampleSizeEntryCount: 0,
            sampleSizeArray: nil,
            sampleBufferOut: &sampleBuffer
        )
    }
    guard sampleStatus == noErr, let sampleBuffer else {
        throw CapsoTestSupportError.audioBufferCreationFailed("CMSampleBufferCreate failed: \(sampleStatus)")
    }
    return sampleBuffer
}

/// Writes a 16-bit integer Linear PCM WAV file containing a continuous sine tone (or silence when `amplitude <= 0`).
@discardableResult
public func makeWAVFile(
    url: URL,
    sampleRate: Double = 16_000,
    channels: UInt32 = 1,
    duration: TimeInterval = 1.0,
    frequency: Double = 440,
    amplitude: Float = 0.5
) throws -> URL {
    try makeWAVFile(
        url: url,
        sampleRate: sampleRate,
        channels: channels,
        segments: [AudioToneSegment(duration: duration, amplitude: amplitude, frequency: frequency)]
    )
}

/// Writes a 16-bit integer Linear PCM WAV file composed of sequential tone/silence `segments`.
@discardableResult
public func makeWAVFile(
    url: URL,
    sampleRate: Double = 16_000,
    channels: UInt32 = 1,
    segments: [AudioToneSegment]
) throws -> URL {
    guard sampleRate > 0 else {
        throw CapsoTestSupportError.invalidParameter("sampleRate must be > 0, got \(sampleRate)")
    }
    guard channels > 0 else {
        throw CapsoTestSupportError.invalidParameter("channels must be > 0, got \(channels)")
    }
    guard !segments.isEmpty else {
        throw CapsoTestSupportError.invalidParameter("segments must not be empty")
    }

    let parentDir = url.deletingLastPathComponent()
    try FileManager.default.createDirectory(at: parentDir, withIntermediateDirectories: true)
    try? FileManager.default.removeItem(at: url)

    let fileSettings: [String: Any] = [
        AVFormatIDKey: kAudioFormatLinearPCM,
        AVSampleRateKey: sampleRate,
        AVNumberOfChannelsKey: channels,
        AVLinearPCMBitDepthKey: 16,
        AVLinearPCMIsFloatKey: false,
        AVLinearPCMIsBigEndianKey: false,
    ]

    guard let processingFormat = AVAudioFormat(
        commonFormat: .pcmFormatFloat32,
        sampleRate: sampleRate,
        channels: AVAudioChannelCount(channels),
        interleaved: false
    ) else {
        throw CapsoTestSupportError.audioBufferCreationFailed("Failed to create AVAudioFormat")
    }

    let totalFrames = segments.reduce(0) { partial, segment in
        partial + max(0, Int((segment.duration * sampleRate).rounded()))
    }
    guard totalFrames > 0 else {
        throw CapsoTestSupportError.invalidParameter("Total WAV frame count must be > 0")
    }

    guard let buffer = AVAudioPCMBuffer(
        pcmFormat: processingFormat,
        frameCapacity: AVAudioFrameCount(totalFrames)
    ), let channelData = buffer.floatChannelData else {
        throw CapsoTestSupportError.audioBufferCreationFailed("Failed to allocate AVAudioPCMBuffer")
    }
    buffer.frameLength = AVAudioFrameCount(totalFrames)

    var writeIndex = 0
    for segment in segments {
        let count = max(0, Int((segment.duration * sampleRate).rounded()))
        for i in 0..<count {
            let sample: Float
            if segment.amplitude <= 0 || segment.frequency <= 0 {
                sample = 0
            } else {
                let phase = 2.0 * Double.pi * segment.frequency * Double(i) / sampleRate
                sample = segment.amplitude * Float(sin(phase))
            }
            for channel in 0..<Int(channels) {
                channelData[channel][writeIndex] = sample
            }
            writeIndex += 1
        }
    }

    let audioFile = try AVAudioFile(
        forWriting: url,
        settings: fileSettings,
        commonFormat: .pcmFormatFloat32,
        interleaved: false
    )
    try audioFile.write(from: buffer)
    return url
}

// MARK: - Media Inspection Helpers

/// Extracts a single upright video frame (`appliesPreferredTrackTransform = true`) at `seconds`.
public func extractFrame(
    from url: URL,
    at seconds: TimeInterval,
    tolerance: CMTime = .zero
) async throws -> CGImage {
    let asset = AVURLAsset(url: url)
    let generator = AVAssetImageGenerator(asset: asset)
    generator.appliesPreferredTrackTransform = true
    generator.requestedTimeToleranceBefore = tolerance
    generator.requestedTimeToleranceAfter = tolerance

    let requestedTime = CMTime(seconds: seconds, preferredTimescale: 600)
    let result = try await generator.image(at: requestedTime)
    return result.image
}

/// Loads duration, natural/display size, preferred transform, and video/audio track counts for a media asset.
public func videoTrackInfo(url: URL) async throws -> VideoTrackInfo {
    let asset = AVURLAsset(url: url)
    let duration = try await asset.load(.duration).seconds
    let videoTracks = try await asset.loadTracks(withMediaType: .video)
    let audioTracks = try await asset.loadTracks(withMediaType: .audio)

    let naturalSize: CGSize
    let preferredTransform: CGAffineTransform
    if let firstVideo = videoTracks.first {
        naturalSize = try await firstVideo.load(.naturalSize)
        preferredTransform = try await firstVideo.load(.preferredTransform)
    } else {
        naturalSize = .zero
        preferredTransform = .identity
    }

    return VideoTrackInfo(
        duration: duration,
        naturalSize: naturalSize,
        preferredTransform: preferredTransform,
        videoTrackCount: videoTracks.count,
        audioTrackCount: audioTracks.count
    )
}

/// Measures the overall RMS amplitude (in `0...1`) of the audio mix in `url` over `timeRange` (or the full asset when `nil`).
///
/// When `requireSamples` is `true`, throws `CapsoTestSupportError` if the asset has no audio tracks or decodes zero samples,
/// preventing truncated or missing audio from masquerading as silence (`0`).
public func measureAudioRMS(
    url: URL,
    timeRange: CMTimeRange? = nil,
    requireSamples: Bool = false
) async throws -> Float {
    let asset = AVURLAsset(url: url)
    let audioTracks = try await asset.loadTracks(withMediaType: .audio)
    guard !audioTracks.isEmpty else {
        if requireSamples {
            throw CapsoTestSupportError.audioBufferCreationFailed("Asset has no audio tracks: \(url.lastPathComponent)")
        }
        return 0
    }

    let reader = try AVAssetReader(asset: asset)
    if let timeRange {
        reader.timeRange = timeRange
    }

    let outputSettings: [String: Any] = [
        AVFormatIDKey: kAudioFormatLinearPCM,
        AVLinearPCMBitDepthKey: 32,
        AVLinearPCMIsFloatKey: true,
        AVLinearPCMIsNonInterleaved: false,
        AVLinearPCMIsBigEndianKey: false,
    ]
    let output = AVAssetReaderAudioMixOutput(audioTracks: audioTracks, audioSettings: outputSettings)
    guard reader.canAdd(output) else {
        throw CapsoTestSupportError.audioBufferCreationFailed("Cannot add AVAssetReaderAudioMixOutput")
    }
    reader.add(output)
    guard reader.startReading() else {
        throw CapsoTestSupportError.audioBufferCreationFailed(reader.error?.localizedDescription ?? "AVAssetReader failed to start")
    }

    var sumSquares = 0.0
    var sampleCount = 0
    var scratch: [Float] = []

    while let sampleBuffer = output.copyNextSampleBuffer() {
        guard let blockBuffer = CMSampleBufferGetDataBuffer(sampleBuffer) else { continue }
        let totalLength = CMBlockBufferGetDataLength(blockBuffer)
        let floatCount = totalLength / MemoryLayout<Float>.size
        guard floatCount > 0 else { continue }

        if scratch.count < floatCount {
            scratch = [Float](repeating: 0, count: floatCount)
        }
        let copyByteCount = floatCount * MemoryLayout<Float>.size
        let copyStatus: OSStatus = scratch.withUnsafeMutableBytes { dst in
            guard let baseAddress = dst.baseAddress else { return kCMBlockBufferBadPointerParameterErr }
            return CMBlockBufferCopyDataBytes(
                blockBuffer,
                atOffset: 0,
                dataLength: copyByteCount,
                destination: baseAddress
            )
        }
        guard copyStatus == kCMBlockBufferNoErr else {
            throw CapsoTestSupportError.audioBufferCreationFailed("CMBlockBufferCopyDataBytes failed: \(copyStatus)")
        }

        var chunkMeanSquare: Float = 0
        scratch.withUnsafeBufferPointer { src in
            guard let baseAddress = src.baseAddress else { return }
            vDSP_measqv(baseAddress, 1, &chunkMeanSquare, vDSP_Length(floatCount))
        }
        sumSquares += Double(chunkMeanSquare) * Double(floatCount)
        sampleCount += floatCount
    }

    guard reader.status == .completed else {
        throw CapsoTestSupportError.audioBufferCreationFailed(
            "AVAssetReader did not complete (status=\(reader.status.rawValue)): \(reader.error?.localizedDescription ?? "unknown error")"
        )
    }

    guard sampleCount > 0 else {
        if requireSamples {
            throw CapsoTestSupportError.audioBufferCreationFailed("AVAssetReader decoded 0 audio samples from \(url.lastPathComponent)")
        }
        return 0
    }
    return Float(sqrt(sumSquares / Double(sampleCount)))
}
