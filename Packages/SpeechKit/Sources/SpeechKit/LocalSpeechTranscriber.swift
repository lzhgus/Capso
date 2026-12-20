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

/// Metadata describing an Apple `SFSpeechRecognizer` locale and its on-device capability.
public struct SpeechLocaleInfo: Identifiable, Sendable, Equatable, Hashable {
    public var id: String { identifier }
    public let identifier: String
    public let displayName: String
    public let supportsOnDeviceRecognition: Bool
    public let isAvailable: Bool

    public init(
        identifier: String,
        displayName: String,
        supportsOnDeviceRecognition: Bool,
        isAvailable: Bool
    ) {
        self.identifier = identifier
        self.displayName = displayName
        self.supportsOnDeviceRecognition = supportsOnDeviceRecognition
        self.isAvailable = isAvailable
    }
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

/// Abstraction for extracting a temporary 16kHz mono PCM audio file from a video or audio URL.
public protocol AudioTrackExtracting: Sendable {
    /// Extracts the requested audio track(s) into a temporary 16kHz mono PCM audio file.
    /// The caller is responsible for deleting the returned temporary file when finished.
    func extractMono16kAudio(
        from mediaURL: URL,
        selection: AudioTrackSelection
    ) async throws -> URL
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

/// Extracts target audio track(s) from a video or audio URL into a temporary 16kHz mono 16-bit WAV file.
public struct AVAudioTrackExtractor: AudioTrackExtracting, Sendable {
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

        let context = SendableExtractionContext(asset: asset, selectedTracks: selectedTracks)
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

        let output = AVAssetReaderAudioMixOutput(
            audioTracks: context.selectedTracks,
            audioSettings: readerSettings
        )
        output.alwaysCopiesSampleData = false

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
    func finish(throwing error: Error) -> Bool {
        let (continuation, wasCancelled) = state.withLock { s -> (CheckedContinuation<Output, Error>?, Bool) in
            guard !s.isTerminated else { return (nil, s.isCancelled) }
            s.isTerminated = true
            s.cancelTask = nil
            let cont = s.continuation
            s.continuation = nil
            return (cont, s.isCancelled)
        }
        guard let continuation else { return false }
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

// MARK: - Apple Speech Recognition Engine

/// Production macOS `SFSpeechRecognizer` engine preferring on-device recognition.
public struct AppleSpeechRecognitionEngine: SpeechRecognitionEngine, Sendable {
    public init() {}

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
    private static let strongEndPunctuation: Set<Character> = [
        ".", "!", "?", ";", "。", "！", "？", "；", "…",
    ]
    private static let clausePunctuation: Set<Character> = [
        ",", ":", "，", "、", "：",
    ]
    private static let attachingLeadingPunctuation: Set<Character> = [
        ".", ",", "!", "?", ";", ":", ")", "]", "}", "%",
        "。", "，", "！", "？", "；", "：", "、", "）", "】", "》", "”", "’",
    ]

    /// Segments word timestamps into `[SubtitleCue]` respecting punctuation boundaries,
    /// pause gaps, CJK vs Latin line lengths, and cue duration bounds.
    public static func segment(
        words: [TranscriptWord],
        options: CueSegmentationOptions = .default
    ) -> [SubtitleCue] {
        let cleaned = words.filter { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        guard !cleaned.isEmpty else { return [] }

        var cues: [SubtitleCue] = []
        var buffer: [TranscriptWord] = []

        func flushBuffer(nextWordStart: TimeInterval?) {
            guard !buffer.isEmpty else { return }
            let start = buffer[0].startTime
            let rawEnd = max(start, buffer[buffer.count - 1].endTime)
            var end = max(rawEnd, start + options.minCueDuration)
            if let nextStart = nextWordStart, nextStart > start {
                end = min(end, nextStart)
                end = max(end, rawEnd)
            }
            let text = joinWords(buffer)
            cues.append(
                SubtitleCue(
                    startTime: start,
                    endTime: end,
                    primaryText: text,
                    secondaryText: nil,
                    words: buffer
                )
            )
            buffer.removeAll(keepingCapacity: true)
        }

        for index in cleaned.indices {
            let word = cleaned[index]

            if let previous = buffer.last {
                let pauseGap = word.startTime - previous.endTime
                let projectedDuration = word.endTime - buffer[0].startTime
                let projectedText = joinWords(buffer + [word])

                if pauseGap > options.pauseGapThreshold
                    || projectedDuration > options.maxCueDuration
                    || exceedsLineCapacity(projectedText, options: options) {
                    flushBuffer(nextWordStart: word.startTime)
                }
            }

            buffer.append(word)

            let nextStart = (index + 1 < cleaned.count) ? cleaned[index + 1].startTime : nil
            let trimmedToken = word.text.trimmingCharacters(in: .whitespacesAndNewlines)

            if let lastChar = trimmedToken.last {
                if strongEndPunctuation.contains(lastChar) {
                    flushBuffer(nextWordStart: nextStart)
                } else if clausePunctuation.contains(lastChar) {
                    let currentText = joinWords(buffer)
                    if lineFillRatio(currentText, options: options) >= 0.55 {
                        flushBuffer(nextWordStart: nextStart)
                    }
                }
            }
        }

        flushBuffer(nextWordStart: nil)
        return cues
    }

    /// Joins transcript tokens with script-aware spacing (no spaces between CJK characters,
    /// single spaces between Latin words, and no spaces before trailing punctuation).
    public static func joinWords(_ words: [TranscriptWord]) -> String {
        var result = ""
        for word in words {
            let token = word.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !token.isEmpty else { continue }
            if result.isEmpty {
                result = token
                continue
            }
            if needsSpace(between: result, and: token) {
                result.append(" ")
            }
            result.append(token)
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
        var cjkCount = 0
        var otherCount = 0
        for char in text {
            if isCJKCharacter(char) {
                cjkCount += 1
            } else {
                otherCount += 1
            }
        }
        return Double(cjkCount) / Double(options.maxCJKCharacters)
            + Double(otherCount) / Double(options.maxLatinCharacters)
    }

    static func isCJKCharacter(_ char: Character) -> Bool {
        char.unicodeScalars.contains(where: isCJKScalar)
    }

    static func isCJKScalar(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x3000...0x303F, // CJK Symbols and Punctuation
             0x3040...0x309F, // Hiragana
             0x30A0...0x30FF, // Katakana
             0x3400...0x4DBF, // CJK Unified Ideographs Extension A
             0x4E00...0x9FFF, // CJK Unified Ideographs
             0xAC00...0xD7AF, // Hangul Syllables
             0xF900...0xFAFF, // CJK Compatibility Ideographs
             0xFF00...0xFFEF: // Halfwidth and Fullwidth Forms
            return true
        default:
            return false
        }
    }

    static func isPunctuationScalar(_ scalar: Unicode.Scalar) -> Bool {
        CharacterSet.punctuationCharacters.contains(scalar)
    }

    private static func needsSpace(between lhs: String, and rhs: String) -> Bool {
        guard let lastChar = lhs.last, let firstChar = rhs.first else { return false }
        if attachingLeadingPunctuation.contains(firstChar) {
            return false
        }
        if isCJKCharacter(lastChar) && isCJKCharacter(firstChar) {
            return false
        }
        // Avoid space right after opening CJK or ASCII brackets/quotes.
        if lastChar == "(" || lastChar == "[" || lastChar == "（" || lastChar == "【" || lastChar == "“" {
            return false
        }
        // Keep CJK + CJK punctuation tight, while adding a readable space around Latin tokens.
        if isCJKCharacter(lastChar) && firstChar.unicodeScalars.allSatisfy(isPunctuationScalar) {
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

    /// Returns all speech recognition locales supported by macOS along with their
    /// `supportsOnDeviceRecognition` and `isAvailable` capabilities.
    public static func supportedLocales(displayLocale: Locale = .current) -> [SpeechLocaleInfo] {
        SFSpeechRecognizer.supportedLocales()
            .map { locale in
                let identifier = locale.identifier
                let recognizer = SFSpeechRecognizer(locale: locale)
                let displayName = displayLocale.localizedString(forIdentifier: identifier) ?? identifier
                return SpeechLocaleInfo(
                    identifier: identifier,
                    displayName: displayName,
                    supportsOnDeviceRecognition: recognizer?.supportsOnDeviceRecognition ?? false,
                    isAvailable: recognizer?.isAvailable ?? false
                )
            }
            .sorted { lhs, rhs in
                lhs.displayName.localizedCaseInsensitiveCompare(rhs.displayName) == .orderedAscending
            }
    }

    /// Transcribes `mediaURL` into word timestamps and segmented `[SubtitleCue]`.
    public func transcribe(
        mediaURL: URL,
        options: SpeechTranscriptionOptions = SpeechTranscriptionOptions(),
        progress: (@Sendable (Double) -> Void)? = nil
    ) async throws -> SpeechTranscriptionResult {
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
}
