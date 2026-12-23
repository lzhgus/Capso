// Packages/SpeechKit/Sources/SpeechKit/LocalSpeechTranscriber.swift

@preconcurrency import AVFoundation
import EditorKit
import Foundation
import os
@preconcurrency import Speech

/// Audio track selection policy when extracting speech from multi-track recordings.
public enum AudioTrackSelection: String, CaseIterable, Codable, Sendable, Equatable, Hashable {
    /// Prefer the microphone/voice track (Capso track index 1 when 2+ tracks exist, else track 0).
    case microphone
    /// Prefer the system audio track (Capso track index 0).
    case system
    /// Mix all available audio tracks into a single mono 16kHz stream.
    case mixed
}

/// Tuning parameters for turning word-level timestamps into readable subtitle cues.
public struct CueSegmentationOptions: Sendable, Equatable {
    /// Silence gap (in seconds) between consecutive words that triggers a cue break.
    public var pauseGapThreshold: TimeInterval
    /// Maximum target characters per cue for CJK scripts.
    public var maxCJKCharacters: Int
    /// Maximum target characters per cue for Latin and other non-CJK scripts.
    public var maxLatinCharacters: Int
    /// Maximum duration (in seconds) of a single cue before forcing a break.
    public var maxCueDuration: TimeInterval
    /// Minimum duration (in seconds) for a cue to avoid zero-length flashes.
    public var minCueDuration: TimeInterval

    public init(
        pauseGapThreshold: TimeInterval = 0.45,
        maxCJKCharacters: Int = 18,
        maxLatinCharacters: Int = 44,
        maxCueDuration: TimeInterval = 6.0,
        minCueDuration: TimeInterval = 0.2
    ) {
        self.pauseGapThreshold = pauseGapThreshold
        self.maxCJKCharacters = max(1, maxCJKCharacters)
        self.maxLatinCharacters = max(1, maxLatinCharacters)
        self.maxCueDuration = max(0.5, maxCueDuration)
        self.minCueDuration = max(0, minCueDuration)
    }

    public static let `default` = CueSegmentationOptions()
}

/// Options governing local audio extraction, on-device speech recognition, and cue segmentation.
public struct SpeechTranscriptionOptions: Sendable, Equatable {
    public var localeIdentifier: String
    public var trackSelection: AudioTrackSelection
    /// When `true` (default), strictly requires macOS on-device recognition and throws
    /// ``SpeechTranscriptionError/onDeviceRecognitionUnavailable(localeIdentifier:)`` if unsupported.
    public var requireOnDevice: Bool
    public var addsPunctuation: Bool
    public var segmentation: CueSegmentationOptions

    public init(
        localeIdentifier: String = Locale.current.identifier,
        trackSelection: AudioTrackSelection = .microphone,
        requireOnDevice: Bool = true,
        addsPunctuation: Bool = true,
        segmentation: CueSegmentationOptions = .default
    ) {
        self.localeIdentifier = localeIdentifier
        self.trackSelection = trackSelection
        self.requireOnDevice = requireOnDevice
        self.addsPunctuation = addsPunctuation
        self.segmentation = segmentation
    }
}

/// Typed errors surfaced by ``LocalSpeechTranscriber`` and its supporting components.
public enum SpeechTranscriptionError: Error, Sendable, Equatable, LocalizedError {
    case permissionDenied
    case unsupportedLocale(String)
    case onDeviceRecognitionUnavailable(localeIdentifier: String)
    case recognizerUnavailable(localeIdentifier: String)
    case noAudioTrack
    case audioExtractionFailed(String)
    case recognitionFailed(String)
    case cancelled

    public var errorDescription: String? {
        switch self {
        case .permissionDenied:
            return "Speech Recognition permission is required to transcribe audio."
        case .unsupportedLocale(let id):
            return "Speech Recognition does not support locale \"\(id)\"."
        case .onDeviceRecognitionUnavailable(let id):
            return "On-device speech recognition is unavailable for locale \"\(id)\". Download the offline voice model in System Settings or choose a supported on-device locale."
        case .recognizerUnavailable(let id):
            return "Speech recognizer for locale \"\(id)\" is currently unavailable."
        case .noAudioTrack:
            return "The selected media file does not contain an audio track."
        case .audioExtractionFailed(let detail):
            return "Failed to extract audio for transcription: \(detail)"
        case .recognitionFailed(let detail):
            return "Speech recognition failed: \(detail)"
        case .cancelled:
            return "Speech transcription was cancelled."
        }
    }
}

/// Raw word-level output produced by a ``SpeechRecognitionEngine``.
public struct SpeechRecognitionOutput: Sendable, Equatable {
    public let words: [TranscriptWord]
    public let formattedText: String

    public init(words: [TranscriptWord], formattedText: String) {
        self.words = words
        self.formattedText = formattedText
    }
}

/// End-to-end result returned by ``LocalSpeechTranscriber``.
public struct SpeechTranscriptionResult: Sendable, Equatable {
    public let words: [TranscriptWord]
    public let cues: [SubtitleCue]
    public let localeIdentifier: String
    public let formattedText: String

    public init(
        words: [TranscriptWord],
        cues: [SubtitleCue],
        localeIdentifier: String,
        formattedText: String
    ) {
        self.words = words
        self.cues = cues
        self.localeIdentifier = localeIdentifier
        self.formattedText = formattedText
    }
}

/// Metadata and optional 10 ms RMS dBFS envelope captured during a single-pass streaming PCM decode.
public struct StreamingPCMDecodeResult: Sendable, Equatable {
    /// 10 ms `vDSP` RMS dBFS envelope (empty if `captureEnvelope` was `false`).
    public let envelopeDBFS: [Float]
    /// Frame step in seconds used for `envelopeDBFS` (default `0.01` = 10 ms).
    public let frameDuration: TimeInterval
    /// Total decoded audio duration in seconds.
    public let totalDuration: TimeInterval
    /// Total 16 kHz mono samples decoded.
    public let totalSamplesRead: Int

    public init(
        envelopeDBFS: [Float],
        frameDuration: TimeInterval = 0.01,
        totalDuration: TimeInterval,
        totalSamplesRead: Int
    ) {
        self.envelopeDBFS = envelopeDBFS
        self.frameDuration = frameDuration
        self.totalDuration = totalDuration
        self.totalSamplesRead = totalSamplesRead
    }
}

/// Combined result of single-pass streaming transcription + simultaneous 10 ms RMS envelope capture.
public struct SpeechTranscriptionWithEnvelopeResult: Sendable, Equatable {
    public let transcription: SpeechTranscriptionResult
    public let envelopeDBFS: [Float]
    public let envelopeFrameDuration: TimeInterval
    public let totalDuration: TimeInterval

    public init(
        transcription: SpeechTranscriptionResult,
        envelopeDBFS: [Float],
        envelopeFrameDuration: TimeInterval = 0.01,
        totalDuration: TimeInterval
    ) {
        self.transcription = transcription
        self.envelopeDBFS = envelopeDBFS
        self.envelopeFrameDuration = envelopeFrameDuration
        self.totalDuration = totalDuration
    }
}

/// Abstraction for extracting a temporary 16kHz mono PCM audio file from a video or audio URL.
public protocol AudioTrackExtracting: Sendable {
    /// Extracts the requested audio track(s) into a temporary 16kHz mono PCM audio file.
    /// The caller is responsible for deleting the returned temporary file when finished.
    func extractMono16kAudio(
        from mediaURL: URL,
        selection: AudioTrackSelection
    ) async throws -> URL
}

/// Streaming single-pass PCM extractor that yields 16 kHz mono Float32 `AVAudioPCMBuffer`s directly
/// to callers (eliminating temp `.wav` disk I/O) while optionally capturing a `vDSP` RMS dBFS envelope.
public protocol StreamingAudioTrackExtracting: Sendable {
    func streamMono16kAudio(
        from mediaURL: URL,
        selection: AudioTrackSelection,
        captureEnvelope: Bool,
        envelopeFrameDuration: TimeInterval,
        onBuffer: @escaping @Sendable (AVAudioPCMBuffer) -> Void
    ) async throws -> StreamingPCMDecodeResult
}

/// Abstraction over macOS `SFSpeechRecognizer` so transcription pipelines are unit-testable
/// without requiring live microphone/Speech Recognition entitlements.
public protocol SpeechRecognitionEngine: Sendable {
    func recognize(
        audioFileURL: URL,
        options: SpeechTranscriptionOptions,
        progress: (@Sendable (Double) -> Void)?
    ) async throws -> SpeechRecognitionOutput
}

/// Streaming speech recognition engine accepting decoded `AVAudioPCMBuffer`s directly via
/// `SFSpeechAudioBufferRecognitionRequest` (no temporary `.wav` file on disk).
public protocol StreamingSpeechRecognitionEngine: Sendable {
    func recognize(
        stream: @escaping @Sendable (@escaping @Sendable (AVAudioPCMBuffer) -> Void) async throws -> StreamingPCMDecodeResult,
        options: SpeechTranscriptionOptions,
        progress: (@Sendable (Double) -> Void)?
    ) async throws -> (output: SpeechRecognitionOutput, decodeResult: StreamingPCMDecodeResult)
}

// MARK: - Track Selection Helper

enum AudioTrackSelector {
    /// Selects the target audio tracks from an asset's audio tracks according to `selection`.
    static func selectTracks(
        from audioTracks: [AVAssetTrack],
        selection: AudioTrackSelection
    ) async -> [AVAssetTrack] {
        guard !audioTracks.isEmpty else { return [] }
        if audioTracks.count == 1 {
            return [audioTracks[0]]
        }

        switch selection {
        case .mixed:
            return audioTracks
        case .microphone:
            if let tagged = await findTrack(in: audioTracks, matchingKeywords: ["mic", "microphone", "voice"]) {
                return [tagged]
            }
            // Capso RecordingWriter adds system audio first (index 0) and microphone second (index 1).
            return [audioTracks[1]]
        case .system:
            if let tagged = await findTrack(in: audioTracks, matchingKeywords: ["system", "desktop", "display"]) {
                return [tagged]
            }
            return [audioTracks[0]]
        }
    }

    private static func findTrack(
        in tracks: [AVAssetTrack],
        matchingKeywords keywords: [String]
    ) async -> AVAssetTrack? {
        for track in tracks {
            if let metadata = try? await track.load(.commonMetadata) {
                for item in metadata {
                    if let title = try? await item.load(.stringValue)?.lowercased() {
                        if keywords.contains(where: { title.contains($0) }) {
                            return track
                        }
                    }
                }
            }
        }
        return nil
    }
}

// MARK: - AVFoundation 16kHz Mono Audio Extractor

/// Extracts or streams target audio track(s) from a video or audio URL as 16 kHz mono PCM.
public struct AVAudioTrackExtractor: AudioTrackExtracting, StreamingAudioTrackExtracting, Sendable {
    private static let sampleRate: Double = 16_000.0

    private let pcmExecutor: SpeechPCMExecutor
    private let onSampleBufferRead: (@Sendable () -> Void)?

    public init() {
        self.pcmExecutor = .shared
        self.onSampleBufferRead = nil
    }

    init(
        pcmExecutor: SpeechPCMExecutor = .shared,
        onSampleBufferRead: (@Sendable () -> Void)? = nil
    ) {
        self.pcmExecutor = pcmExecutor
        self.onSampleBufferRead = onSampleBufferRead
    }

    private struct SendableExtractionContext: @unchecked Sendable {
        let asset: AVURLAsset
        let selectedTracks: [AVAssetTrack]
        let audioMix: AVAudioMix?
        let estimatedDuration: TimeInterval
    }

    /// Streams decoded 16 kHz mono Float32 `AVAudioPCMBuffer`s via `onBuffer` while optionally
    /// computing the `vDSP` RMS dBFS envelope in the same single `AVAssetReader` pass.
    public func streamMono16kAudio(
        from mediaURL: URL,
        selection: AudioTrackSelection,
        captureEnvelope: Bool = true,
        envelopeFrameDuration: TimeInterval = 0.01,
        onBuffer: @escaping @Sendable (AVAudioPCMBuffer) -> Void
    ) async throws -> StreamingPCMDecodeResult {
        if Task.isCancelled {
            throw SpeechTranscriptionError.cancelled
        }

        let asset = AVURLAsset(url: mediaURL)
        let audioTracks: [AVAssetTrack]
        do {
            audioTracks = try await asset.loadTracks(withMediaType: .audio)
        } catch is CancellationError {
            throw SpeechTranscriptionError.cancelled
        }
        let selectedTracks = await AudioTrackSelector.selectTracks(from: audioTracks, selection: selection)
        if Task.isCancelled {
            throw SpeechTranscriptionError.cancelled
        }
        guard !selectedTracks.isEmpty else {
            throw SpeechTranscriptionError.noAudioTrack
        }

        let loadedSeconds = (try? await asset.load(.duration).seconds) ?? 0
        let estimatedDuration = (loadedSeconds.isFinite && loadedSeconds > 0) ? loadedSeconds : 0
        let context = SendableExtractionContext(
            asset: asset,
            selectedTracks: selectedTracks,
            audioMix: nil,
            estimatedDuration: estimatedDuration
        )
        return try await runStreamingDecode(
            context: context,
            captureEnvelope: captureEnvelope,
            envelopeFrameDuration: envelopeFrameDuration,
            onBuffer: onBuffer
        )
    }

    /// Mix-aware streaming decode respecting `EditorKit.AudioTrackMix` volumes and mutes.
    /// Streams decoded 16 kHz mono Float32 `AVAudioPCMBuffer`s directly without writing temp files.
    public func streamMono16kAudio(
        from mediaURL: URL,
        audioTracks: [AudioTrackMix],
        captureEnvelope: Bool = false,
        envelopeFrameDuration: TimeInterval = 0.01,
        onBuffer: @escaping @Sendable (AVAudioPCMBuffer) -> Void
    ) async throws -> StreamingPCMDecodeResult {
        if Task.isCancelled {
            throw SpeechTranscriptionError.cancelled
        }

        let asset = AVURLAsset(url: mediaURL)
        let tracks: [AVAssetTrack]
        do {
            tracks = try await asset.loadTracks(withMediaType: .audio)
        } catch is CancellationError {
            throw SpeechTranscriptionError.cancelled
        }
        if Task.isCancelled {
            throw SpeechTranscriptionError.cancelled
        }

        var audibleTracks: [AVAssetTrack] = []
        var mixParameters: [AVMutableAudioMixInputParameters] = []
        var needsVolumeMix = false

        for (index, track) in tracks.enumerated() {
            let volume = audioTracks.first { $0.id == index }?.effectiveVolume ?? 1.0
            guard volume > 0 else { continue }
            let range = try await track.load(.timeRange)
            guard range.duration > .zero else { continue }
            audibleTracks.append(track)
            let params = AVMutableAudioMixInputParameters(track: track)
            params.setVolume(volume, at: .zero)
            mixParameters.append(params)
            if abs(volume - 1.0) > 1e-5 {
                needsVolumeMix = true
            }
        }

        guard !audibleTracks.isEmpty else {
            throw SpeechTranscriptionError.noAudioTrack
        }

        let audioMix: AVAudioMix?
        if audibleTracks.count > 1 || needsVolumeMix {
            let mix = AVMutableAudioMix()
            mix.inputParameters = mixParameters
            audioMix = mix
        } else {
            audioMix = nil
        }

        let loadedSeconds = (try? await asset.load(.duration).seconds) ?? 0
        let estimatedDuration = (loadedSeconds.isFinite && loadedSeconds > 0) ? loadedSeconds : 0
        let context = SendableExtractionContext(
            asset: asset,
            selectedTracks: audibleTracks,
            audioMix: audioMix,
            estimatedDuration: estimatedDuration
        )
        return try await runStreamingDecode(
            context: context,
            captureEnvelope: captureEnvelope,
            envelopeFrameDuration: envelopeFrameDuration,
            onBuffer: onBuffer
        )
    }

    private func runStreamingDecode(
        context: SendableExtractionContext,
        captureEnvelope: Bool,
        envelopeFrameDuration: TimeInterval,
        onBuffer: @escaping @Sendable (AVAudioPCMBuffer) -> Void
    ) async throws -> StreamingPCMDecodeResult {
        let onSampleBufferRead = self.onSampleBufferRead
        let safeFrameDuration = max(0.002, envelopeFrameDuration)
        do {
            return try await pcmExecutor.run { flag in
                try Self.streamSynchronously(
                    context: context,
                    captureEnvelope: captureEnvelope,
                    envelopeFrameDuration: safeFrameDuration,
                    cancellationFlag: flag,
                    onSampleBufferRead: onSampleBufferRead,
                    onBuffer: onBuffer
                )
            }
        } catch is CancellationError {
            throw SpeechTranscriptionError.cancelled
        } catch let error as SpeechTranscriptionError {
            throw error
        } catch {
            throw SpeechTranscriptionError.audioExtractionFailed(error.localizedDescription)
        }
    }

    static let maxLeadingSilenceSeconds: TimeInterval = 24.0 * 3600.0

    /// Validates and converts a positive leading PTS into a safe 16 kHz silence frame count,
    /// throwing `audioExtractionFailed` instead of trapping on corrupt huge timestamps.
    static func validatedLeadingSilenceSampleCount(
        ptsSeconds: TimeInterval,
        sampleRate: Double = sampleRate
    ) throws -> Int {
        guard ptsSeconds.isFinite, ptsSeconds > 0, sampleRate.isFinite, sampleRate > 0 else {
            return 0
        }
        guard ptsSeconds <= maxLeadingSilenceSeconds else {
            throw SpeechTranscriptionError.audioExtractionFailed(CocoaError(.fileReadCorruptFile).localizedDescription)
        }
        let rawSamples = (ptsSeconds * sampleRate).rounded()
        guard let samples = Int(exactly: rawSamples), samples >= 0 else {
            throw SpeechTranscriptionError.audioExtractionFailed(CocoaError(.fileReadCorruptFile).localizedDescription)
        }
        return samples
    }

    private static func streamSynchronously(
        context: SendableExtractionContext,
        captureEnvelope: Bool,
        envelopeFrameDuration: TimeInterval,
        cancellationFlag: SpeechCancellationFlag,
        onSampleBufferRead: (@Sendable () -> Void)?,
        onBuffer: @Sendable (AVAudioPCMBuffer) -> Void
    ) throws -> StreamingPCMDecodeResult {
        try cancellationFlag.checkCancellation()

        let reader: AVAssetReader
        do {
            reader = try AVAssetReader(asset: context.asset)
        } catch {
            throw SpeechTranscriptionError.audioExtractionFailed(error.localizedDescription)
        }

        let readerSettings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: Self.sampleRate,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
        ]

        let output: AVAssetReaderOutput
        if context.selectedTracks.count == 1 && context.audioMix == nil {
            let trackOutput = AVAssetReaderTrackOutput(
                track: context.selectedTracks[0],
                outputSettings: readerSettings
            )
            trackOutput.alwaysCopiesSampleData = false
            output = trackOutput
        } else {
            let mixOutput = AVAssetReaderAudioMixOutput(
                audioTracks: context.selectedTracks,
                audioSettings: readerSettings
            )
            mixOutput.audioMix = context.audioMix
            mixOutput.alwaysCopiesSampleData = false
            output = mixOutput
        }

        guard reader.canAdd(output) else {
            throw SpeechTranscriptionError.audioExtractionFailed("Unable to attach AVAssetReader output.")
        }
        reader.add(output)

        guard reader.startReading() else {
            let reason = reader.error?.localizedDescription ?? "Unknown AVAssetReader start failure."
            throw SpeechTranscriptionError.audioExtractionFailed(reason)
        }
        defer {
            if reader.status == .reading {
                reader.cancelReading()
            }
        }

        guard let processingFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: Self.sampleRate,
            channels: 1,
            interleaved: false
        ) else {
            throw SpeechTranscriptionError.audioExtractionFailed("Could not create 16kHz mono AVAudioFormat.")
        }

        let estimatedFrames = context.estimatedDuration > 0
            ? Int((context.estimatedDuration / envelopeFrameDuration).rounded(.up)) + 4
            : 1024
        var envelopeAccumulator: SpeechRMSEnvelopeAccumulator? = captureEnvelope
            ? SpeechRMSEnvelopeAccumulator(
                sampleRate: Self.sampleRate,
                frameDuration: envelopeFrameDuration,
                estimatedFrameCount: estimatedFrames
            )
            : nil
        var totalSamplesRead = 0
        var hasSeenFirstAudioBuffer = false

        while reader.status == .reading {
            try cancellationFlag.checkCancellation()
            let hasMore: Bool = try autoreleasepool {
                guard let sampleBuffer = output.copyNextSampleBuffer() else { return false }
                onSampleBufferRead?()
                guard let blockBuffer = CMSampleBufferGetDataBuffer(sampleBuffer) else { return true }
                let byteLength = CMBlockBufferGetDataLength(blockBuffer)
                let sampleCount = byteLength / MemoryLayout<Float>.size
                guard sampleCount > 0 else { return true }

                if !hasSeenFirstAudioBuffer {
                    hasSeenFirstAudioBuffer = true
                    let firstPTS = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
                    if firstPTS.isValid && firstPTS.isNumeric {
                        let ptsSeconds = CMTimeGetSeconds(firstPTS)
                        let leadingSamples = try Self.validatedLeadingSilenceSampleCount(
                            ptsSeconds: ptsSeconds,
                            sampleRate: Self.sampleRate
                        )
                        if leadingSamples > 0 {
                            let silenceChunkFrames = 4096
                            var remainingSilence = leadingSamples
                            while remainingSilence > 0 {
                                try cancellationFlag.checkCancellation()
                                let frames = min(silenceChunkFrames, remainingSilence)
                                guard let silenceBuffer = AVAudioPCMBuffer(
                                    pcmFormat: processingFormat,
                                    frameCapacity: AVAudioFrameCount(frames)
                                ), let silenceChannel = silenceBuffer.floatChannelData else {
                                    break
                                }
                                silenceBuffer.frameLength = AVAudioFrameCount(frames)
                                memset(silenceChannel[0], 0, frames * MemoryLayout<Float>.size)
                                totalSamplesRead &+= frames
                                envelopeAccumulator?.append(silenceChannel[0], count: frames)
                                onBuffer(silenceBuffer)
                                remainingSilence -= frames
                            }
                        }
                    }
                }

                let frameCount = AVAudioFrameCount(sampleCount)
                guard let pcmBuffer = AVAudioPCMBuffer(
                    pcmFormat: processingFormat,
                    frameCapacity: frameCount
                ), let channelData = pcmBuffer.floatChannelData else {
                    return true
                }
                pcmBuffer.frameLength = frameCount

                let copyStatus = CMBlockBufferCopyDataBytes(
                    blockBuffer,
                    atOffset: 0,
                    dataLength: byteLength,
                    destination: channelData[0]
                )
                guard copyStatus == kCMBlockBufferNoErr else {
                    throw SpeechTranscriptionError.audioExtractionFailed("CMBlockBufferCopyDataBytes failed (\(copyStatus)).")
                }

                totalSamplesRead &+= sampleCount
                // Compute 10 ms RMS envelope on the hot L1-cached buffer before handing it off.
                envelopeAccumulator?.append(channelData[0], count: sampleCount)
                onBuffer(pcmBuffer)
                return true
            }
            try cancellationFlag.checkCancellation()
            if !hasMore { break }
        }

        if reader.status == .failed {
            let reason = reader.error?.localizedDescription ?? "AVAssetReader failed while reading audio."
            throw SpeechTranscriptionError.audioExtractionFailed(reason)
        }

        let envelope: [Float]
        if var acc = envelopeAccumulator {
            let finished = acc.finish()
            envelope = finished.envelope
        } else {
            envelope = []
        }
        let sampleDuration = Double(totalSamplesRead) / Self.sampleRate
        let totalDuration = sampleDuration > 0 ? sampleDuration : context.estimatedDuration

        return StreamingPCMDecodeResult(
            envelopeDBFS: envelope,
            frameDuration: envelopeFrameDuration,
            totalDuration: totalDuration,
            totalSamplesRead: totalSamplesRead
        )
    }

    public func extractMono16kAudio(
        from mediaURL: URL,
        selection: AudioTrackSelection
    ) async throws -> URL {
        if Task.isCancelled {
            throw SpeechTranscriptionError.cancelled
        }

        let asset = AVURLAsset(url: mediaURL)
        let audioTracks: [AVAssetTrack]
        do {
            audioTracks = try await asset.loadTracks(withMediaType: .audio)
        } catch is CancellationError {
            throw SpeechTranscriptionError.cancelled
        }
        let selectedTracks = await AudioTrackSelector.selectTracks(from: audioTracks, selection: selection)
        if Task.isCancelled {
            throw SpeechTranscriptionError.cancelled
        }
        guard !selectedTracks.isEmpty else {
            throw SpeechTranscriptionError.noAudioTrack
        }

        let context = SendableExtractionContext(
            asset: asset,
            selectedTracks: selectedTracks,
            audioMix: nil,
            estimatedDuration: 0
        )
        let onSampleBufferRead = self.onSampleBufferRead
        do {
            return try await pcmExecutor.run { flag in
                try Self.extractSynchronously(
                    context: context,
                    cancellationFlag: flag,
                    onSampleBufferRead: onSampleBufferRead
                )
            }
        } catch is CancellationError {
            throw SpeechTranscriptionError.cancelled
        } catch let error as SpeechTranscriptionError {
            throw error
        } catch {
            throw SpeechTranscriptionError.audioExtractionFailed(error.localizedDescription)
        }
    }

    private static func extractSynchronously(
        context: SendableExtractionContext,
        cancellationFlag: SpeechCancellationFlag,
        onSampleBufferRead: (@Sendable () -> Void)?
    ) throws -> URL {
        try cancellationFlag.checkCancellation()

        let reader: AVAssetReader
        do {
            reader = try AVAssetReader(asset: context.asset)
        } catch {
            throw SpeechTranscriptionError.audioExtractionFailed(error.localizedDescription)
        }

        let readerSettings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: 16_000.0,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
        ]

        let output: AVAssetReaderOutput
        if context.selectedTracks.count == 1 {
            let trackOutput = AVAssetReaderTrackOutput(
                track: context.selectedTracks[0],
                outputSettings: readerSettings
            )
            trackOutput.alwaysCopiesSampleData = false
            output = trackOutput
        } else {
            let mixOutput = AVAssetReaderAudioMixOutput(
                audioTracks: context.selectedTracks,
                audioSettings: readerSettings
            )
            mixOutput.alwaysCopiesSampleData = false
            output = mixOutput
        }

        guard reader.canAdd(output) else {
            throw SpeechTranscriptionError.audioExtractionFailed("Unable to attach AVAssetReaderAudioMixOutput.")
        }
        reader.add(output)

        guard reader.startReading() else {
            let reason = reader.error?.localizedDescription ?? "Unknown AVAssetReader start failure."
            throw SpeechTranscriptionError.audioExtractionFailed(reason)
        }
        defer {
            if reader.status == .reading {
                reader.cancelReading()
            }
        }

        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("capso-speech-\(UUID().uuidString)")
            .appendingPathExtension("wav")

        let fileSettings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: 16_000.0,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
        ]

        guard let processingFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: 16_000.0,
            channels: 1,
            interleaved: false
        ) else {
            throw SpeechTranscriptionError.audioExtractionFailed("Could not create 16kHz mono AVAudioFormat.")
        }

        let audioFile: AVAudioFile
        do {
            audioFile = try AVAudioFile(
                forWriting: tempURL,
                settings: fileSettings,
                commonFormat: .pcmFormatFloat32,
                interleaved: false
            )
        } catch {
            throw SpeechTranscriptionError.audioExtractionFailed(error.localizedDescription)
        }

        var reusablePCMBuffer: AVAudioPCMBuffer?

        do {
            while reader.status == .reading {
                try cancellationFlag.checkCancellation()
                let hasMore: Bool = try autoreleasepool {
                    guard let sampleBuffer = output.copyNextSampleBuffer() else { return false }
                    onSampleBufferRead?()
                    guard let blockBuffer = CMSampleBufferGetDataBuffer(sampleBuffer) else { return true }
                    let byteLength = CMBlockBufferGetDataLength(blockBuffer)
                    let sampleCount = byteLength / MemoryLayout<Float>.size
                    guard sampleCount > 0 else { return true }

                    let frameCount = AVAudioFrameCount(sampleCount)
                    let pcmBuffer: AVAudioPCMBuffer
                    if let existing = reusablePCMBuffer, existing.frameCapacity >= frameCount {
                        pcmBuffer = existing
                    } else if let allocated = AVAudioPCMBuffer(
                        pcmFormat: processingFormat,
                        frameCapacity: frameCount
                    ) {
                        reusablePCMBuffer = allocated
                        pcmBuffer = allocated
                    } else {
                        return true
                    }

                    guard let channelData = pcmBuffer.floatChannelData else { return true }
                    pcmBuffer.frameLength = frameCount
                    let copyStatus = CMBlockBufferCopyDataBytes(
                        blockBuffer,
                        atOffset: 0,
                        dataLength: byteLength,
                        destination: channelData[0]
                    )
                    guard copyStatus == kCMBlockBufferNoErr else {
                        throw SpeechTranscriptionError.audioExtractionFailed("CMBlockBufferCopyDataBytes failed (\(copyStatus)).")
                    }

                    try audioFile.write(from: pcmBuffer)
                    return true
                }
                try cancellationFlag.checkCancellation()
                if !hasMore { break }
            }
            audioFile.close()
        } catch is CancellationError {
            audioFile.close()
            reader.cancelReading()
            try? FileManager.default.removeItem(at: tempURL)
            throw SpeechTranscriptionError.cancelled
        } catch {
            audioFile.close()
            reader.cancelReading()
            try? FileManager.default.removeItem(at: tempURL)
            if let transcriptionError = error as? SpeechTranscriptionError {
                throw transcriptionError
            }
            throw SpeechTranscriptionError.audioExtractionFailed(error.localizedDescription)
        }

        if reader.status == .failed {
            try? FileManager.default.removeItem(at: tempURL)
            let reason = reader.error?.localizedDescription ?? "AVAssetReader failed while reading audio."
            throw SpeechTranscriptionError.audioExtractionFailed(reason)
        }

        return tempURL
    }
}

// MARK: - Cancellation State Machine

/// Lock-protected cancellation state machine for callback-based speech recognition tasks.
///
/// Guarantees:
/// - The awaiting continuation is resumed **at most once** (and immediately on cancellation,
///   even if the underlying recognizer never invokes a terminal callback).
/// - Late-bound recognition tasks registered after cancellation are cancelled immediately
///   outside the lock so no orphaned task continues running.
/// - Duplicate or late callbacks after termination/cancellation are dropped cleanly.
final class SpeechRecognitionCancellationCoordinator<Output: Sendable>: @unchecked Sendable {
    private struct State {
        var continuation: CheckedContinuation<Output, Error>?
        var cancelTask: (@Sendable () -> Void)?
        var isCancelled = false
        var isTerminated = false
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    var isActive: Bool {
        state.withLock { !$0.isCancelled && !$0.isTerminated }
    }

    func installContinuation(_ continuation: CheckedContinuation<Output, Error>) -> Bool {
        let shouldCancelImmediately = state.withLock { s -> Bool in
            if s.isCancelled || s.isTerminated {
                s.isTerminated = true
                return true
            }
            s.continuation = continuation
            return false
        }
        if shouldCancelImmediately {
            continuation.resume(throwing: SpeechTranscriptionError.cancelled)
            return false
        }
        return true
    }

    func registerTaskCancel(_ cancelTask: @escaping @Sendable () -> Void) {
        let shouldCancelNow = state.withLock { s -> Bool in
            if s.isCancelled {
                return true
            }
            if s.isTerminated {
                return false
            }
            s.cancelTask = cancelTask
            return false
        }
        if shouldCancelNow {
            cancelTask()
        }
    }

    @discardableResult
    func finish(
        returning output: Output,
        beforeResume: (() -> Void)? = nil
    ) -> Bool {
        let continuation = state.withLock { s -> CheckedContinuation<Output, Error>? in
            guard !s.isTerminated, !s.isCancelled else { return nil }
            s.isTerminated = true
            s.cancelTask = nil
            let cont = s.continuation
            s.continuation = nil
            return cont
        }
        guard let continuation else { return false }
        beforeResume?()
        continuation.resume(returning: output)
        return true
    }

    @discardableResult
    func finish(
        throwing error: Error,
        beforeResume: (() -> Void)? = nil
    ) -> Bool {
        let (continuation, wasCancelled) = state.withLock { s -> (CheckedContinuation<Output, Error>?, Bool) in
            guard !s.isTerminated else { return (nil, s.isCancelled) }
            s.isTerminated = true
            s.cancelTask = nil
            let cont = s.continuation
            s.continuation = nil
            return (cont, s.isCancelled)
        }
        guard let continuation else { return false }
        beforeResume?()
        continuation.resume(throwing: wasCancelled ? SpeechTranscriptionError.cancelled : error)
        return true
    }

    func cancel() {
        let (cancelTask, continuation) = state.withLock {
            s -> ((@Sendable () -> Void)?, CheckedContinuation<Output, Error>?) in
            s.isCancelled = true
            let task = s.cancelTask
            s.cancelTask = nil
            if s.isTerminated {
                return (task, nil)
            }
            s.isTerminated = true
            let cont = s.continuation
            s.continuation = nil
            return (task, cont)
        }
        cancelTask?()
        continuation?.resume(throwing: SpeechTranscriptionError.cancelled)
    }

    static func run(
        start: (SpeechRecognitionCancellationCoordinator<Output>) -> (@Sendable () -> Void)
    ) async throws -> Output {
        if Task.isCancelled {
            throw SpeechTranscriptionError.cancelled
        }
        let coordinator = SpeechRecognitionCancellationCoordinator<Output>()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                guard coordinator.installContinuation(continuation) else {
                    return
                }
                let cancelHandle = start(coordinator)
                coordinator.registerTaskCancel(cancelHandle)
            }
        } onCancel: {
            coordinator.cancel()
        }
    }
}

/// Serializes `SFSpeechAudioBufferRecognitionRequest.append(_:)` and `endAudio()` so
/// buffer appends stop atomically once recognition ends and `endAudio()` is called at most once.
final class SerializedAudioBufferRequest: @unchecked Sendable {
    private let lock = NSLock()
    private let request: SFSpeechAudioBufferRecognitionRequest
    private var ended = false

    init(_ request: SFSpeechAudioBufferRecognitionRequest) {
        self.request = request
    }

    var isEnded: Bool {
        lock.lock()
        defer { lock.unlock() }
        return ended
    }

    func append(_ buffer: AVAudioPCMBuffer) {
        lock.lock()
        defer { lock.unlock() }
        guard !ended else { return }
        request.append(buffer)
    }

    func endAudio() {
        lock.lock()
        defer { lock.unlock() }
        guard !ended else { return }
        ended = true
        request.endAudio()
    }
}

/// Synchronizes lifecycle of a throwing streaming audio feeder task against early recognition
/// completion, errors, and cancellation so a feeder registered after termination is cancelled immediately.
final class StreamingFeederState<Success: Sendable>: @unchecked Sendable {
    private struct State {
        var task: Task<Success, Error>?
        var terminated = false
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    func register(_ task: Task<Success, Error>) {
        let shouldCancel = state.withLock { s -> Bool in
            if s.terminated {
                return true
            }
            s.task = task
            return false
        }
        if shouldCancel {
            task.cancel()
        }
    }

    func terminateAndCancel() {
        let task = state.withLock { s -> Task<Success, Error>? in
            s.terminated = true
            let current = s.task
            s.task = nil
            return current
        }
        task?.cancel()
    }

    func takeTask() -> Task<Success, Error>? {
        state.withLock { s in
            let current = s.task
            s.task = nil
            return current
        }
    }
}

// MARK: - Apple Speech Recognition Engine

/// Production macOS `SFSpeechRecognizer` engine preferring on-device recognition.
/// Supports both legacy file-based recognition and zero-temp-file `SFSpeechAudioBufferRecognitionRequest` streaming.
public struct AppleSpeechRecognitionEngine: SpeechRecognitionEngine, StreamingSpeechRecognitionEngine, Sendable {
    public init() {}

    public func recognize(
        stream: @escaping @Sendable (@escaping @Sendable (AVAudioPCMBuffer) -> Void) async throws -> StreamingPCMDecodeResult,
        options: SpeechTranscriptionOptions,
        progress: (@Sendable (Double) -> Void)?
    ) async throws -> (output: SpeechRecognitionOutput, decodeResult: StreamingPCMDecodeResult) {
        try await recognize(
            stream: stream,
            options: options,
            estimatedDuration: 0,
            awaitStreamCompletionForEnvelope: false,
            progress: progress
        )
    }

    func recognize(
        stream: @escaping @Sendable (@escaping @Sendable (AVAudioPCMBuffer) -> Void) async throws -> StreamingPCMDecodeResult,
        options: SpeechTranscriptionOptions,
        estimatedDuration: TimeInterval,
        awaitStreamCompletionForEnvelope: Bool,
        progress: (@Sendable (Double) -> Void)?
    ) async throws -> (output: SpeechRecognitionOutput, decodeResult: StreamingPCMDecodeResult) {
        if Task.isCancelled {
            throw SpeechTranscriptionError.cancelled
        }

        guard SFSpeechRecognizer.authorizationStatus() == .authorized else {
            throw SpeechTranscriptionError.permissionDenied
        }

        let locale = Locale(identifier: options.localeIdentifier)
        guard let recognizer = SFSpeechRecognizer(locale: locale) else {
            throw SpeechTranscriptionError.unsupportedLocale(options.localeIdentifier)
        }

        if options.requireOnDevice && !recognizer.supportsOnDeviceRecognition {
            throw SpeechTranscriptionError.onDeviceRecognitionUnavailable(
                localeIdentifier: options.localeIdentifier
            )
        }

        guard recognizer.isAvailable else {
            throw SpeechTranscriptionError.recognizerUnavailable(localeIdentifier: options.localeIdentifier)
        }

        let request = SFSpeechAudioBufferRecognitionRequest()
        request.requiresOnDeviceRecognition = options.requireOnDevice
            ? true
            : recognizer.supportsOnDeviceRecognition
        request.addsPunctuation = options.addsPunctuation
        request.shouldReportPartialResults = (progress != nil)

        let audioRequest = SerializedAudioBufferRequest(request)
        return try await Self.runCoordinatedStreamRecognition(
            stream: stream,
            estimatedDuration: estimatedDuration,
            awaitStreamCompletionForEnvelope: awaitStreamCompletionForEnvelope,
            progress: progress,
            appendBuffer: { buffer in audioRequest.append(buffer) },
            endAudio: { audioRequest.endAudio() }
        ) { coordinator, durationBox, onFinal, onError in
            let recognitionTask = recognizer.recognitionTask(with: request) { result, error in
                if let result {
                    guard coordinator.isActive else { return }

                    let totalDuration = durationBox.withLock { $0 }
                    if let progress, totalDuration > 0, let lastSegment = result.bestTranscription.segments.last {
                        let ratio = min(0.99, max(0, (lastSegment.timestamp + lastSegment.duration) / totalDuration))
                        progress(ratio)
                    }

                    if result.isFinal {
                        let output = Self.extractOutput(from: result.bestTranscription)
                        onFinal(output)
                    }
                    return
                }

                if let error {
                    onError(SpeechTranscriptionError.recognitionFailed(error.localizedDescription))
                }
            }

            return {
                recognitionTask.cancel()
            }
        }
    }

    /// Coordinates a throwing streaming audio feeder task alongside a callback-driven recognition
    /// task. Preserves feeder errors independently via `Task<StreamingPCMDecodeResult, Error>` so
    /// an extraction failure after an early `isFinal` still propagates when `awaitStreamCompletionForEnvelope`
    /// is enabled.
    static func runCoordinatedStreamRecognition(
        stream: @escaping @Sendable (@escaping @Sendable (AVAudioPCMBuffer) -> Void) async throws -> StreamingPCMDecodeResult,
        estimatedDuration: TimeInterval,
        awaitStreamCompletionForEnvelope: Bool,
        progress: (@Sendable (Double) -> Void)? = nil,
        appendBuffer: @escaping @Sendable (AVAudioPCMBuffer) -> Void,
        endAudio: @escaping @Sendable () -> Void,
        startRecognition: (
            _ coordinator: SpeechRecognitionCancellationCoordinator<SpeechRecognitionOutput>,
            _ durationBox: OSAllocatedUnfairLock<TimeInterval>,
            _ onFinal: @escaping @Sendable (SpeechRecognitionOutput) -> Void,
            _ onError: @escaping @Sendable (Error) -> Void
        ) -> (@Sendable () -> Void)
    ) async throws -> (output: SpeechRecognitionOutput, decodeResult: StreamingPCMDecodeResult) {
        let initialDuration = (estimatedDuration.isFinite && estimatedDuration > 0) ? estimatedDuration : 0.0
        let durationBox = OSAllocatedUnfairLock(initialState: initialDuration)
        let decodeBox = OSAllocatedUnfairLock<StreamingPCMDecodeResult?>(initialState: nil)
        let feederState = StreamingFeederState<StreamingPCMDecodeResult>()
        defer {
            feederState.terminateAndCancel()
        }

        let output = try await SpeechRecognitionCancellationCoordinator<SpeechRecognitionOutput>.run { coordinator in
            let onFinal: @Sendable (SpeechRecognitionOutput) -> Void = { output in
                coordinator.finish(returning: output) {
                    // Stop appending further PCM buffers to the finished request atomically.
                    endAudio()
                    // When capturing the acoustic RMS envelope, let feederTask finish draining
                    // the AVAssetReader so the full envelope is preserved; otherwise cancel now.
                    if !awaitStreamCompletionForEnvelope {
                        feederState.terminateAndCancel()
                    }
                    progress?(1.0)
                }
            }
            let onError: @Sendable (Error) -> Void = { error in
                // Only tear down the feeder when this error actually wins termination;
                // a late onError after an early onFinal must never clear the pending feeder
                // task and bypass awaiting/propagating feeder completion or errors.
                _ = coordinator.finish(throwing: error) {
                    feederState.terminateAndCancel()
                    endAudio()
                }
            }

            let cancelRecognition = startRecognition(coordinator, durationBox, onFinal, onError)

            let feederTask = Task<StreamingPCMDecodeResult, Error> {
                do {
                    let result = try await stream { buffer in
                        appendBuffer(buffer)
                    }
                    decodeBox.withLock { $0 = result }
                    if result.totalDuration > 0 {
                        durationBox.withLock { $0 = result.totalDuration }
                    }
                    endAudio()
                    return result
                } catch {
                    // Deliver extraction errors (.noAudioTrack, .audioExtractionFailed) BEFORE
                    // calling endAudio() or cancelling recognitionTask so synchronous recognizer
                    // error callbacks triggered by endAudio()/cancel() never mask them.
                    coordinator.finish(throwing: error)
                    endAudio()
                    cancelRecognition()
                    throw error
                }
            }
            feederState.register(feederTask)

            return {
                feederState.terminateAndCancel()
                endAudio()
                cancelRecognition()
            }
        }

        var finalDecodeResult: StreamingPCMDecodeResult?
        if awaitStreamCompletionForEnvelope, let pendingFeeder = feederState.takeTask() {
            do {
                finalDecodeResult = try await withTaskCancellationHandler {
                    try await pendingFeeder.value
                } onCancel: {
                    pendingFeeder.cancel()
                }
            } catch is CancellationError {
                throw SpeechTranscriptionError.cancelled
            }
            if Task.isCancelled {
                throw SpeechTranscriptionError.cancelled
            }
        }

        let decodeResult = finalDecodeResult ?? decodeBox.withLock { $0 } ?? StreamingPCMDecodeResult(
            envelopeDBFS: [],
            frameDuration: 0.01,
            totalDuration: durationBox.withLock { $0 },
            totalSamplesRead: 0
        )
        return (output, decodeResult)
    }

    public func recognize(
        audioFileURL: URL,
        options: SpeechTranscriptionOptions,
        progress: (@Sendable (Double) -> Void)?
    ) async throws -> SpeechRecognitionOutput {
        if Task.isCancelled {
            throw SpeechTranscriptionError.cancelled
        }

        guard SFSpeechRecognizer.authorizationStatus() == .authorized else {
            throw SpeechTranscriptionError.permissionDenied
        }

        let locale = Locale(identifier: options.localeIdentifier)
        guard let recognizer = SFSpeechRecognizer(locale: locale) else {
            throw SpeechTranscriptionError.unsupportedLocale(options.localeIdentifier)
        }

        if options.requireOnDevice && !recognizer.supportsOnDeviceRecognition {
            throw SpeechTranscriptionError.onDeviceRecognitionUnavailable(
                localeIdentifier: options.localeIdentifier
            )
        }

        guard recognizer.isAvailable else {
            throw SpeechTranscriptionError.recognizerUnavailable(localeIdentifier: options.localeIdentifier)
        }

        let totalDuration: Double
        if progress != nil {
            let asset = AVURLAsset(url: audioFileURL)
            totalDuration = (try? await asset.load(.duration).seconds) ?? 0
        } else {
            totalDuration = 0
        }

        if Task.isCancelled {
            throw SpeechTranscriptionError.cancelled
        }

        let request = SFSpeechURLRecognitionRequest(url: audioFileURL)
        request.requiresOnDeviceRecognition = options.requireOnDevice
            ? true
            : recognizer.supportsOnDeviceRecognition
        request.addsPunctuation = options.addsPunctuation
        request.shouldReportPartialResults = (progress != nil)

        return try await SpeechRecognitionCancellationCoordinator<SpeechRecognitionOutput>.run { coordinator in
            let task = recognizer.recognitionTask(with: request) { result, error in
                if let result {
                    guard coordinator.isActive else { return }

                    if let progress, totalDuration > 0, let lastSegment = result.bestTranscription.segments.last {
                        let ratio = min(0.99, max(0, (lastSegment.timestamp + lastSegment.duration) / totalDuration))
                        progress(ratio)
                    }

                    if result.isFinal {
                        let output = Self.extractOutput(from: result.bestTranscription)
                        coordinator.finish(returning: output) {
                            progress?(1.0)
                        }
                    }
                    return
                }

                if let error {
                    coordinator.finish(
                        throwing: SpeechTranscriptionError.recognitionFailed(error.localizedDescription)
                    )
                }
            }

            return {
                task.cancel()
            }
        }
    }

    /// Maps `SFTranscription.segments` into `[TranscriptWord]` and preserves trailing punctuation
    /// that Apple's recognizer inserts in `formattedString` between segment ranges.
    static func extractOutput(from transcription: SFTranscription) -> SpeechRecognitionOutput {
        let formatted = transcription.formattedString
        let nsFormatted = formatted as NSString
        let segments = transcription.segments

        var words: [TranscriptWord] = []
        words.reserveCapacity(segments.count)

        for index in segments.indices {
            let segment = segments[index]
            var tokenText = segment.substring

            // Attach punctuation that appears in formattedString immediately after this segment
            // and before the next segment.
            let segEnd = NSMaxRange(segment.substringRange)
            if segEnd != NSNotFound, segEnd <= nsFormatted.length {
                let nextStart: Int
                if index + 1 < segments.count, segments[index + 1].substringRange.location != NSNotFound {
                    nextStart = min(nsFormatted.length, segments[index + 1].substringRange.location)
                } else {
                    nextStart = nsFormatted.length
                }

                if nextStart > segEnd {
                    let gap = nsFormatted.substring(with: NSRange(location: segEnd, length: nextStart - segEnd))
                    let trailingPunctuation = gap.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trailingPunctuation.isEmpty,
                       trailingPunctuation.unicodeScalars.allSatisfy(SubtitleCueSegmenter.isPunctuationScalar) {
                        tokenText += trailingPunctuation
                    }
                }
            }

            let start = max(0, segment.timestamp)
            let end = max(start, start + max(0, segment.duration))
            words.append(
                TranscriptWord(
                    text: tokenText,
                    startTime: start,
                    endTime: end,
                    confidence: segment.confidence
                )
            )
        }

        return SpeechRecognitionOutput(words: words, formattedText: formatted)
    }
}

// MARK: - Smart Cue Segmentation

/// Deterministic subtitle cue segmenter turning word-level timestamps into readable `[SubtitleCue]`.
public enum SubtitleCueSegmenter: Sendable {
    /// Segments word timestamps into `[SubtitleCue]` respecting punctuation boundaries,
    /// pause gaps, CJK vs Latin line lengths, and cue duration bounds.
    ///
    /// Maintains cue text and line-fill counts incrementally in O(1) per word rather than
    /// rebuilding and re-measuring the buffered cue string on every token.
    public static func segment(
        words: [TranscriptWord],
        options: CueSegmentationOptions = .default
    ) -> [SubtitleCue] {
        guard !words.isEmpty else { return [] }

        let invMaxCJK = 1.0 / Double(options.maxCJKCharacters)
        let invMaxLatin = 1.0 / Double(options.maxLatinCharacters)

        var cues: [SubtitleCue] = []
        cues.reserveCapacity(max(4, words.count / 6))

        var buffer: [TranscriptWord] = []
        buffer.reserveCapacity(16)
        var currentText = ""
        currentText.reserveCapacity(128)
        var currentCJKCount = 0
        var currentOtherCount = 0
        var currentLastScalar: UInt32 = 0 // 0 means empty

        // Pre-trim and measure each non-empty word ONCE using fast UTF-8 scanning.
        struct PreparedWord {
            let word: TranscriptWord
            let trimmed: Substring
            let cjkCount: Int
            let otherCount: Int
            let firstScalar: UInt32
            let lastScalar: UInt32
            let firstIsAllPunct: Bool
        }

        var prepared: [PreparedWord] = []
        prepared.reserveCapacity(words.count)
        for word in words {
            let trimmed = trimWhitespaceSlice(word.text)
            guard !trimmed.isEmpty else { continue }
            let m = measureTokenFast(trimmed)
            prepared.append(
                PreparedWord(
                    word: word,
                    trimmed: trimmed,
                    cjkCount: m.cjk,
                    otherCount: m.other,
                    firstScalar: m.firstScalar,
                    lastScalar: m.lastScalar,
                    firstIsAllPunct: m.firstIsAllPunct
                )
            )
        }
        guard !prepared.isEmpty else { return [] }

        @inline(__always)
        func flushBuffer(nextWordStart: TimeInterval?) {
            guard !buffer.isEmpty else { return }
            let start = buffer[0].startTime
            let rawEnd = max(start, buffer[buffer.count - 1].endTime)
            var end = max(rawEnd, start + options.minCueDuration)
            if let nextStart = nextWordStart, nextStart > start {
                end = min(end, nextStart)
                end = max(end, rawEnd)
            }
            cues.append(
                SubtitleCue(
                    startTime: start,
                    endTime: end,
                    primaryText: currentText,
                    secondaryText: nil,
                    words: buffer
                )
            )
            buffer.removeAll(keepingCapacity: true)
            currentText.removeAll(keepingCapacity: true)
            currentCJKCount = 0
            currentOtherCount = 0
            currentLastScalar = 0
        }

        let preparedCount = prepared.count
        for index in 0..<preparedCount {
            let item = prepared[index]
            let word = item.word

            var needsLeadingSpace = false
            if let previous = buffer.last {
                let pauseGap = word.startTime - previous.endTime
                let projectedDuration = word.endTime - buffer[0].startTime
                if pauseGap > options.pauseGapThreshold || projectedDuration > options.maxCueDuration {
                    flushBuffer(nextWordStart: word.startTime)
                } else {
                    if currentLastScalar != 0 && item.firstScalar != 0 {
                        needsLeadingSpace = needsSpaceScalars(
                            lastScalar: currentLastScalar,
                            firstScalar: item.firstScalar,
                            firstIsAllPunct: item.firstIsAllPunct
                        )
                    }
                    let projectedCJK = currentCJKCount &+ item.cjkCount
                    let projectedOther = currentOtherCount &+ item.otherCount &+ (needsLeadingSpace ? 1 : 0)
                    let projectedRatio = Double(projectedCJK) * invMaxCJK + Double(projectedOther) * invMaxLatin
                    if projectedRatio > 1.0 + 1e-9 {
                        flushBuffer(nextWordStart: word.startTime)
                        needsLeadingSpace = false
                    }
                }
            }

            if needsLeadingSpace {
                currentText.append(" ")
                currentOtherCount &+= 1
            }
            currentText.append(contentsOf: item.trimmed)
            currentCJKCount &+= item.cjkCount
            currentOtherCount &+= item.otherCount
            currentLastScalar = item.lastScalar
            buffer.append(word)

            let lastS = item.lastScalar
            if isStrongEndPunctuationScalar(lastS) {
                let nextStart = (index + 1 < preparedCount) ? prepared[index + 1].word.startTime : nil
                flushBuffer(nextWordStart: nextStart)
            } else if isClausePunctuationScalar(lastS) {
                let ratio = Double(currentCJKCount) * invMaxCJK + Double(currentOtherCount) * invMaxLatin
                if ratio >= 0.55 {
                    let nextStart = (index + 1 < preparedCount) ? prepared[index + 1].word.startTime : nil
                    flushBuffer(nextWordStart: nextStart)
                }
            }
        }

        flushBuffer(nextWordStart: nil)
        return cues
    }

    /// Joins transcript tokens with script-aware spacing (no spaces between CJK characters,
    /// single spaces between Latin words, and no spaces before trailing punctuation).
    public static func joinWords(_ words: [TranscriptWord]) -> String {
        guard !words.isEmpty else { return "" }
        var result = ""
        result.reserveCapacity(words.count * 8)
        var lastScalar: UInt32 = 0
        for word in words {
            let token = trimWhitespaceSlice(word.text)
            guard !token.isEmpty else { continue }
            let m = measureTokenFast(token)
            if lastScalar != 0 && m.firstScalar != 0 {
                if needsSpaceScalars(
                    lastScalar: lastScalar,
                    firstScalar: m.firstScalar,
                    firstIsAllPunct: m.firstIsAllPunct
                ) {
                    result.append(" ")
                }
            }
            result.append(contentsOf: token)
            lastScalar = m.lastScalar
        }
        return result
    }

    /// Returns whether `text` exceeds the configured line-length budget (18 CJK / 44 Latin).
    public static func exceedsLineCapacity(_ text: String, options: CueSegmentationOptions) -> Bool {
        lineFillRatio(text, options: options) > 1.0 + 1e-9
    }

    /// Computes normalized line fullness (`> 1.0` exceeds target line width), weighting CJK
    /// characters against `maxCJKCharacters` and non-CJK characters against `maxLatinCharacters`.
    public static func lineFillRatio(_ text: String, options: CueSegmentationOptions) -> Double {
        let m = measureTokenFast(text[...])
        return Double(m.cjk) / Double(options.maxCJKCharacters)
            + Double(m.other) / Double(options.maxLatinCharacters)
    }

    @inline(__always)
    private static func isStrongEndPunctuationScalar(_ v: UInt32) -> Bool {
        switch v {
        case 0x2E, 0x21, 0x3F, 0x3B, // . ! ? ;
             0x3002, 0xFF01, 0xFF1F, 0xFF1B, 0x2026: // 。 ！ ？ ； …
            return true
        default:
            return false
        }
    }

    @inline(__always)
    private static func isClausePunctuationScalar(_ v: UInt32) -> Bool {
        switch v {
        case 0x2C, 0x3A, // , :
             0xFF0C, 0x3001, 0xFF1A: // ， 、 ：
            return true
        default:
            return false
        }
    }

    @inline(__always)
    private static func isAttachingLeadingPunctuationScalar(_ v: UInt32) -> Bool {
        switch v {
        case 0x2E, 0x2C, 0x21, 0x3F, 0x3B, 0x3A, 0x29, 0x5D, 0x7D, 0x25, // . , ! ? ; : ) ] } %
             0x3002, 0xFF0C, 0xFF01, 0xFF1F, 0xFF1B, 0xFF1A, 0x3001, // 。 ， ！ ？ ； ： 、
             0xFF09, 0x3011, 0x300B, 0x201D, 0x2019: // ） 】 》 ” ’
            return true
        default:
            return false
        }
    }

    @inline(__always)
    private static func isCJKScalarValue(_ v: UInt32) -> Bool {
        switch v {
        case 0x3000...0x303F,
             0x3040...0x309F,
             0x30A0...0x30FF,
             0x3400...0x4DBF,
             0x4E00...0x9FFF,
             0xAC00...0xD7AF,
             0xF900...0xFAFF,
             0xFF00...0xFFEF:
            return true
        default:
            return false
        }
    }

    @inline(__always)
    private static func isASCIIPunctuationByte(_ b: UInt8) -> Bool {
        switch b {
        case 0x21, 0x22, 0x23, 0x25, 0x26, 0x27, 0x28, 0x29, 0x2A,
             0x2C, 0x2D, 0x2E, 0x2F, 0x3A, 0x3B, 0x3F, 0x40,
             0x5B, 0x5C, 0x5D, 0x5F, 0x7B, 0x7D:
            return true
        default:
            return false
        }
    }

    @inline(__always)
    private static func trimWhitespaceSlice(_ text: String) -> Substring {
        guard !text.isEmpty else { return text[...] }
        let utf8 = text.utf8
        var start = utf8.startIndex
        var end = utf8.endIndex
        while start < end {
            let b = utf8[start]
            if b == 0x20 || b == 0x09 || b == 0x0A || b == 0x0D || b == 0x0B || b == 0x0C {
                start = utf8.index(after: start)
            } else if b < 0x80 {
                break
            } else if text.unicodeScalars[start].properties.isWhitespace {
                start = text.unicodeScalars.index(after: start)
            } else {
                break
            }
        }
        while end > start {
            let prev = utf8.index(before: end)
            let b = utf8[prev]
            if b == 0x20 || b == 0x09 || b == 0x0A || b == 0x0D || b == 0x0B || b == 0x0C {
                end = prev
            } else if b < 0x80 {
                break
            } else {
                let sIdx = text.unicodeScalars.index(before: end)
                if text.unicodeScalars[sIdx].properties.isWhitespace {
                    end = sIdx
                } else {
                    break
                }
            }
        }
        return text[start..<end]
    }

    private struct TokenMetrics {
        let cjk: Int
        let other: Int
        let firstScalar: UInt32
        let lastScalar: UInt32
        let firstIsAllPunct: Bool
    }

    @inline(__always)
    private static func measureTokenFast(_ slice: Substring) -> TokenMetrics {
        // Fast UTF-8 pass handling pure ASCII and standard single-scalar BMP CJK (no combining marks/emoji).
        if let fast = slice.utf8.withContiguousStorageIfAvailable({ buf -> TokenMetrics? in
            guard let base = buf.baseAddress else {
                return TokenMetrics(cjk: 0, other: 0, firstScalar: 0, lastScalar: 0, firstIsAllPunct: false)
            }
            let n = buf.count
            guard n > 0 else {
                return TokenMetrics(cjk: 0, other: 0, firstScalar: 0, lastScalar: 0, firstIsAllPunct: false)
            }

            var cjk = 0
            var other = 0
            var firstScalar: UInt32 = 0
            var lastScalar: UInt32 = 0
            var i = 0
            while i < n {
                let b0 = base[i]
                if b0 < 0x80 {
                    if b0 == 0x0D { return nil } // CRLF grapheme pair -> slow path
                    let sv = UInt32(b0)
                    if firstScalar == 0 { firstScalar = sv }
                    lastScalar = sv
                    other &+= 1
                    i &+= 1
                } else if b0 >= 0xE3 && b0 <= 0xEF && i + 2 < n {
                    // 3-byte UTF-8 sequence covering CJK/Hiragana/Katakana/Hangul/Fullwidth (U+3000..U+FFFF).
                    let b1 = base[i &+ 1]
                    let b2 = base[i &+ 2]
                    let sv = (UInt32(b0 & 0x0F) << 12) | (UInt32(b1 & 0x3F) << 6) | UInt32(b2 & 0x3F)
                    // Exclude variation selectors (FE00..FE0F) and combining half marks (FE20..FE2F) -> slow path.
                    if (sv >= 0xFE00 && sv <= 0xFE2F) || sv == 0x3099 || sv == 0x309A {
                        return nil
                    }
                    if firstScalar == 0 { firstScalar = sv }
                    lastScalar = sv
                    if isCJKScalarValue(sv) {
                        cjk &+= 1
                    } else {
                        other &+= 1
                    }
                    i &+= 3
                } else {
                    // Combining marks, 2-byte/4-byte emoji/Latin-extended: fall back to Character iteration.
                    return nil
                }
            }
            let firstPunct: Bool
            if firstScalar < 0x80 {
                firstPunct = isASCIIPunctuationByte(UInt8(firstScalar))
            } else if let s = Unicode.Scalar(firstScalar) {
                firstPunct = isPunctuationScalar(s)
            } else {
                firstPunct = false
            }
            return TokenMetrics(
                cjk: cjk,
                other: other,
                firstScalar: firstScalar,
                lastScalar: lastScalar,
                firstIsAllPunct: firstPunct
            )
        }), let unwrapped = fast {
            return unwrapped
        }

        // General Unicode grapheme fallback (combining marks, emoji ZWJ sequences, etc.).
        var cjk = 0
        var other = 0
        var firstChar: Character?
        var lastChar: Character?
        for char in slice {
            if firstChar == nil { firstChar = char }
            lastChar = char
            if isCJKCharacter(char) {
                cjk &+= 1
            } else {
                other &+= 1
            }
        }
        let firstScalar = firstChar?.unicodeScalars.first?.value ?? 0
        let lastScalar = lastChar?.unicodeScalars.first?.value ?? 0
        let firstPunct = firstChar.map { $0.unicodeScalars.allSatisfy(isPunctuationScalar) } ?? false
        return TokenMetrics(
            cjk: cjk,
            other: other,
            firstScalar: firstScalar,
            lastScalar: lastScalar,
            firstIsAllPunct: firstPunct
        )
    }

    @inline(__always)
    static func isCJKCharacter(_ char: Character) -> Bool {
        char.unicodeScalars.contains(where: isCJKScalar)
    }

    @inline(__always)
    static func isCJKScalar(_ scalar: Unicode.Scalar) -> Bool {
        isCJKScalarValue(scalar.value)
    }

    @inline(__always)
    static func isPunctuationScalar(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.properties.generalCategory {
        case .connectorPunctuation,
             .dashPunctuation,
             .openPunctuation,
             .closePunctuation,
             .initialPunctuation,
             .finalPunctuation,
             .otherPunctuation:
            return true
        default:
            return false
        }
    }

    @inline(__always)
    private static func needsSpaceScalars(
        lastScalar: UInt32,
        firstScalar: UInt32,
        firstIsAllPunct: Bool
    ) -> Bool {
        if isAttachingLeadingPunctuationScalar(firstScalar) {
            return false
        }
        let lastIsCJK = isCJKScalarValue(lastScalar)
        if lastIsCJK && isCJKScalarValue(firstScalar) {
            return false
        }
        // Avoid space right after opening CJK or ASCII brackets/quotes: ( [ （ 【 “
        if lastScalar == 0x28 || lastScalar == 0x5B || lastScalar == 0xFF08
            || lastScalar == 0x3010 || lastScalar == 0x201C {
            return false
        }
        // Keep CJK + CJK punctuation tight, while adding a readable space around Latin tokens.
        if lastIsCJK && firstIsAllPunct {
            return false
        }
        return true
    }
}

// MARK: - LocalSpeechTranscriber

/// High-level on-device speech transcriber coordinating audio extraction, macOS `Speech`
/// recognition, and smart subtitle cue segmentation.
public final class LocalSpeechTranscriber: Sendable {
    private let extractor: any AudioTrackExtracting
    private let engine: any SpeechRecognitionEngine

    public init(
        extractor: any AudioTrackExtracting = AVAudioTrackExtractor(),
        engine: any SpeechRecognitionEngine = AppleSpeechRecognitionEngine()
    ) {
        self.extractor = extractor
        self.engine = engine
    }

    /// Curated BCP-47 speech locale option for language picker UIs.
    public struct LocaleOption: Identifiable, Sendable, Equatable, Hashable {
        public let id: String
        public let name: String

        public init(id: String, name: String) {
            self.id = id
            self.name = name
        }
    }

    public static let speechLocaleOptions: [LocaleOption] = [
        LocaleOption(id: "en-US", name: "English (US)"),
        LocaleOption(id: "en-GB", name: "English (UK)"),
        LocaleOption(id: "zh-Hans-CN", name: "Chinese (Simplified)"),
        LocaleOption(id: "zh-Hant-TW", name: "Chinese (Traditional)"),
        LocaleOption(id: "ja-JP", name: "Japanese"),
        LocaleOption(id: "ko-KR", name: "Korean"),
        LocaleOption(id: "es-ES", name: "Spanish"),
        LocaleOption(id: "fr-FR", name: "French"),
        LocaleOption(id: "de-DE", name: "German"),
    ]

    /// Normalizes a macOS locale identifier (e.g. `en_US`, `zh_CN`, `zh_Hans_CN@calendar=gregorian`)
    /// into a matching BCP-47 tag from `availableIDs` so language pickers match reliably on first open.
    public static func normalizedSpeechLocaleID(
        _ rawIdentifier: String,
        availableIDs: [String] = speechLocaleOptions.map(\.id)
    ) -> String {
        let stripped = rawIdentifier
            .split(separator: "@", maxSplits: 1)
            .first
            .map(String.init) ?? rawIdentifier
        let normalized = stripped
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "_", with: "-")

        if let exact = availableIDs.first(where: { $0.caseInsensitiveCompare(normalized) == .orderedSame }) {
            return exact
        }

        let lower = normalized.lowercased()
        if lower == "zh-cn" || lower == "zh-sg" || lower == "zh-hans" || lower.hasPrefix("zh-hans-") {
            if let match = availableIDs.first(where: { $0.lowercased().hasPrefix("zh-hans") }) {
                return match
            }
        }
        if lower == "zh-tw" || lower == "zh-hk" || lower == "zh-mo" || lower == "zh-hant" || lower.hasPrefix("zh-hant-") {
            if let match = availableIDs.first(where: { $0.lowercased().hasPrefix("zh-hant") }) {
                return match
            }
        }

        if let languageCode = lower.split(separator: "-").first, !languageCode.isEmpty {
            let prefix = "\(languageCode)-"
            if let match = availableIDs.first(where: {
                let candidate = $0.lowercased()
                return candidate == languageCode || candidate.hasPrefix(prefix)
            }) {
                return match
            }
        }

        return availableIDs.first ?? "en-US"
    }

    /// Transcribes `mediaURL` into word timestamps and segmented `[SubtitleCue]`.
    ///
    /// Automatically uses zero-disk-I/O `AVAudioPCMBuffer` streaming into `SFSpeechAudioBufferRecognitionRequest`
    /// when both the extractor and engine support streaming; falls back to temp `.wav` extraction for
    /// legacy `AudioTrackExtracting` / `SpeechRecognitionEngine` implementations.
    public func transcribe(
        mediaURL: URL,
        options: SpeechTranscriptionOptions = SpeechTranscriptionOptions(),
        progress: (@Sendable (Double) -> Void)? = nil
    ) async throws -> SpeechTranscriptionResult {
        if extractor is any StreamingAudioTrackExtracting,
           engine is any StreamingSpeechRecognitionEngine {
            let combined = try await transcribeWithEnvelope(
                mediaURL: mediaURL,
                options: options,
                captureEnvelope: false,
                envelopeFrameDuration: 0.01,
                progress: progress
            )
            return combined.transcription
        }

        try Task.checkCancellation()
        progress?(0.05)

        let extractedAudioURL = try await extractor.extractMono16kAudio(
            from: mediaURL,
            selection: options.trackSelection
        )
        defer {
            try? FileManager.default.removeItem(at: extractedAudioURL)
        }

        try Task.checkCancellation()
        progress?(0.2)

        let engineProgress: (@Sendable (Double) -> Void)?
        if let progress {
            engineProgress = { engineFraction in
                let clamped = min(1.0, max(0.0, engineFraction))
                progress(0.2 + clamped * 0.75)
            }
        } else {
            engineProgress = nil
        }

        let recognitionOutput = try await engine.recognize(
            audioFileURL: extractedAudioURL,
            options: options,
            progress: engineProgress
        )

        try Task.checkCancellation()

        let cues = SubtitleCueSegmenter.segment(
            words: recognitionOutput.words,
            options: options.segmentation
        )

        progress?(1.0)
        return SpeechTranscriptionResult(
            words: recognitionOutput.words,
            cues: cues,
            localeIdentifier: options.localeIdentifier,
            formattedText: recognitionOutput.formattedText
        )
    }

    /// Streams decoded 16 kHz mono `AVAudioPCMBuffer`s directly into `SFSpeechAudioBufferRecognitionRequest`
    /// (zero temp `.wav` file on disk) while simultaneously capturing the 10 ms `vDSP` RMS dBFS envelope
    /// in the same single `AVAssetReader` pass.
    public func transcribeWithEnvelope(
        mediaURL: URL,
        options: SpeechTranscriptionOptions = SpeechTranscriptionOptions(),
        captureEnvelope: Bool = true,
        envelopeFrameDuration: TimeInterval = 0.01,
        progress: (@Sendable (Double) -> Void)? = nil
    ) async throws -> SpeechTranscriptionWithEnvelopeResult {
        try Task.checkCancellation()
        progress?(0.05)

        if let streamingExtractor = extractor as? any StreamingAudioTrackExtracting,
           let streamingEngine = engine as? any StreamingSpeechRecognitionEngine {
            let engineProgress: (@Sendable (Double) -> Void)?
            if let progress {
                engineProgress = { engineFraction in
                    let clamped = min(1.0, max(0.0, engineFraction))
                    progress(0.15 + clamped * 0.80)
                }
            } else {
                engineProgress = nil
            }

            let recognitionOutput: SpeechRecognitionOutput
            let decodeResult: StreamingPCMDecodeResult
            if let appleEngine = streamingEngine as? AppleSpeechRecognitionEngine {
                let estimatedDuration: TimeInterval
                if progress != nil {
                    let loaded = (try? await AVURLAsset(url: mediaURL).load(.duration).seconds) ?? 0
                    estimatedDuration = (loaded.isFinite && loaded > 0) ? loaded : 0
                } else {
                    estimatedDuration = 0
                }
                (recognitionOutput, decodeResult) = try await appleEngine.recognize(
                    stream: { onBuffer in
                        try await streamingExtractor.streamMono16kAudio(
                            from: mediaURL,
                            selection: options.trackSelection,
                            captureEnvelope: captureEnvelope,
                            envelopeFrameDuration: envelopeFrameDuration,
                            onBuffer: onBuffer
                        )
                    },
                    options: options,
                    estimatedDuration: estimatedDuration,
                    awaitStreamCompletionForEnvelope: captureEnvelope,
                    progress: engineProgress
                )
            } else {
                (recognitionOutput, decodeResult) = try await streamingEngine.recognize(
                    stream: { onBuffer in
                        try await streamingExtractor.streamMono16kAudio(
                            from: mediaURL,
                            selection: options.trackSelection,
                            captureEnvelope: captureEnvelope,
                            envelopeFrameDuration: envelopeFrameDuration,
                            onBuffer: onBuffer
                        )
                    },
                    options: options,
                    progress: engineProgress
                )
            }

            try Task.checkCancellation()
            let cues = SubtitleCueSegmenter.segment(
                words: recognitionOutput.words,
                options: options.segmentation
            )
            progress?(1.0)
            let transcription = SpeechTranscriptionResult(
                words: recognitionOutput.words,
                cues: cues,
                localeIdentifier: options.localeIdentifier,
                formattedText: recognitionOutput.formattedText
            )
            return SpeechTranscriptionWithEnvelopeResult(
                transcription: transcription,
                envelopeDBFS: decodeResult.envelopeDBFS,
                envelopeFrameDuration: decodeResult.frameDuration,
                totalDuration: decodeResult.totalDuration
            )
        }

        // Legacy fallback when non-streaming test doubles are injected.
        let transcription = try await transcribe(mediaURL: mediaURL, options: options, progress: progress)
        return SpeechTranscriptionWithEnvelopeResult(
            transcription: transcription,
            envelopeDBFS: [],
            envelopeFrameDuration: envelopeFrameDuration,
            totalDuration: transcription.words.map(\.endTime).max() ?? 0
        )
    }

    /// Unified single-pass pipeline: transcribes speech via streaming `AVAudioPCMBuffer`s AND runs
    /// `AcousticEditAnalyzer` (silence pauses, filler words, repeated takes) using the 10 ms RMS
    /// envelope captured during the exact same `AVAssetReader` pass — zero temp `.wav` and zero
    /// second audio decode.
    public func transcribeAndAnalyzeAcoustics(
        mediaURL: URL,
        transcriptionOptions: SpeechTranscriptionOptions = SpeechTranscriptionOptions(),
        acousticConfig: AcousticAnalysisConfig = .default,
        analyzer: AcousticEditAnalyzer = AcousticEditAnalyzer(),
        progress: (@Sendable (Double) -> Void)? = nil
    ) async throws -> (transcription: SpeechTranscriptionResult, acousticAnalysis: AcousticAnalysisResult) {
        let canReuseTrackEnvelope = acousticConfig.detectSilencePauses
            && acousticConfig.trackSelection == transcriptionOptions.trackSelection
        let combined = try await transcribeWithEnvelope(
            mediaURL: mediaURL,
            options: transcriptionOptions,
            captureEnvelope: canReuseTrackEnvelope,
            envelopeFrameDuration: acousticConfig.frameDuration,
            progress: progress
        )
        let acousticResult: AcousticAnalysisResult
        if canReuseTrackEnvelope && !combined.envelopeDBFS.isEmpty {
            acousticResult = analyzer.analyze(
                envelopeDBFS: combined.envelopeDBFS,
                frameDuration: combined.envelopeFrameDuration,
                totalDuration: combined.totalDuration > 0 ? combined.totalDuration : nil,
                words: combined.transcription.words,
                config: acousticConfig
            )
        } else {
            acousticResult = try await analyzer.analyze(
                mediaURL: mediaURL,
                words: combined.transcription.words,
                config: acousticConfig
            )
        }
        return (combined.transcription, acousticResult)
    }
}
