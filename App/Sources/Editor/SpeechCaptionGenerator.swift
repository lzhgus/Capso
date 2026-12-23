@preconcurrency import AVFoundation
import EditorKit
import Foundation
import os
@preconcurrency import Speech
import SpeechKit

enum SpeechCaptionError: LocalizedError {
    case notAuthorized
    case unsupportedLanguage
    case unavailable
    case noAudio
    case noSpeech

    var errorDescription: String? {
        switch self {
        case .notAuthorized:
            String(localized: "Allow Capso to use Speech Recognition in System Settings to generate captions.")
        case .unsupportedLanguage:
            String(localized: "Speech recognition doesn't support your language.")
        case .unavailable:
            String(localized: "Speech recognition isn't available right now.")
        case .noAudio:
            String(localized: "There is no audio to generate captions from.")
        case .noSpeech:
            String(localized: "No speech found")
        }
    }
}

/// Makes captions from what is said in a recording, on this Mac wherever the language allows it.
enum SpeechCaptionGenerator {
    typealias Word = (text: String, start: TimeInterval, duration: TimeInterval)

    static func generate(from url: URL, audioTracks: [AudioTrackMix]) async throws -> [CaptionCue] {
        guard await requestAuthorization() == .authorized else { throw SpeechCaptionError.notAuthorized }
        guard let recognizer = SFSpeechRecognizer(), recognizer.supportsOnDeviceRecognition else {
            throw SpeechCaptionError.unsupportedLanguage
        }
        guard recognizer.isAvailable else { throw SpeechCaptionError.unavailable }

        let recognizedWords = try await recognizeStreaming(
            url: url,
            audioTracks: audioTracks,
            with: recognizer
        )
        let cues = buildCues(from: recognizedWords)
        guard !cues.isEmpty else { throw SpeechCaptionError.noSpeech }
        return cues
    }

    private static func requestAuthorization() async -> SFSpeechRecognizerAuthorizationStatus {
        let status = SFSpeechRecognizer.authorizationStatus()
        guard status == .notDetermined else { return status }
        return await withCheckedContinuation { continuation in
            SFSpeechRecognizer.requestAuthorization { @Sendable in continuation.resume(returning: $0) }
        }
    }

    // MARK: - Audio

    /// Writes the audible tracks to a file of their own. The recognizer would otherwise only
    /// listen to the first one, which is the system's audio rather than the microphone.
    static func mixdown(of url: URL, audioTracks: [AudioTrackMix]) async throws -> URL {
        let asset = AVURLAsset(url: url)
        // Tracks don't keep their asset alive.
        defer { withExtendedLifetime(asset) {} }
        let composition = AVMutableComposition()
        let mix = AVMutableAudioMix()
        for (index, track) in try await asset.loadTracks(withMediaType: .audio).enumerated() {
            let volume = audioTracks.first { $0.id == index }?.effectiveVolume ?? 1
            let range = try await track.load(.timeRange)
            guard volume > 0, range.duration > .zero, let copy = composition.addMutableTrack(
                withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid
            ) else { continue }
            try copy.insertTimeRange(range, of: track, at: range.start)
            let parameters = AVMutableAudioMixInputParameters(track: copy)
            parameters.setVolume(volume, at: .zero)
            mix.inputParameters.append(parameters)
        }
        guard !mix.inputParameters.isEmpty,
              let session = AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetAppleM4A)
        else { throw SpeechCaptionError.noAudio }
        session.audioMix = mix

        let destination = FileManager.default.temporaryDirectory
            .appendingPathComponent("capso-captions-\(UUID().uuidString).m4a")
        do {
            try await session.export(to: destination, as: .m4a)
        } catch {
            try? FileManager.default.removeItem(at: destination)
            throw error
        }
        return destination
    }

    // MARK: - Recognition

    private struct Recognition {
        var continuation: CheckedContinuation<[Word], Error>?
        var task: SFSpeechRecognitionTask?
        var feederTask: Task<Void, Never>?
        var words: [Word] = []
        var isCancelled = false
        var isFinished = false
    }

    /// Serializes `SFSpeechAudioBufferRecognitionRequest.append(_:)` and `endAudio()` so
    /// `endAudio()` is called at most once and never concurrently with buffer appends.
    private final class SerializedAudioBufferRequest: @unchecked Sendable {
        private let lock = NSLock()
        private let request: SFSpeechAudioBufferRecognitionRequest
        private var ended = false

        init(_ request: SFSpeechAudioBufferRecognitionRequest) {
            self.request = request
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

    /// Streams decoded 16 kHz mono PCM buffers directly from `AVAssetReader` into
    /// `SFSpeechAudioBufferRecognitionRequest`, eliminating the intermediate `.m4a` encode/decode
    /// and temporary file disk I/O.
    private static func recognizeStreaming(
        url: URL,
        audioTracks: [AudioTrackMix],
        with recognizer: SFSpeechRecognizer
    ) async throws -> [Word] {
        let request = SFSpeechAudioBufferRecognitionRequest()
        request.requiresOnDeviceRecognition = true
        request.addsPunctuation = true
        request.taskHint = .dictation
        recognizer.queue = OperationQueue()

        let audioRequest = SerializedAudioBufferRequest(request)
        let state = OSAllocatedUnfairLock(uncheckedState: Recognition())
        @Sendable func finish(_ result: Result<[Word], Error>) {
            let (continuation, feeder) = state.withLockUnchecked { state -> (CheckedContinuation<[Word], Error>?, Task<Void, Never>?) in
                state.isFinished = true
                defer {
                    state.continuation = nil
                    state.feederTask = nil
                }
                return (state.continuation, state.feederTask)
            }
            feeder?.cancel()
            audioRequest.endAudio()
            continuation?.resume(with: result)
        }

        let extractor = AVAudioTrackExtractor()

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let alreadyTerminated = state.withLockUnchecked { state -> Bool in
                    if state.isCancelled || state.isFinished {
                        state.isFinished = true
                        return true
                    }
                    state.continuation = continuation
                    return false
                }
                if alreadyTerminated {
                    continuation.resume(throwing: CancellationError())
                    return
                }

                let task = recognizer.recognitionTask(with: request) { @Sendable result, error in
                    // Partial results have no times yet. A long recording may come as several
                    // finished parts, the last of which doesn't repeat the others.
                    if let result, result.isFinal || result.speechRecognitionMetadata != nil {
                        let words = words(in: result.bestTranscription)
                        state.withLockUnchecked { state in
                            if let start = words.first?.start { state.words.removeAll { $0.start >= start } }
                            state.words += words
                        }
                    }
                    if let error {
                        finish(isNoSpeech(error) ? .success(state.withLockUnchecked { $0.words }) : .failure(error))
                    } else if result?.isFinal == true {
                        finish(.success(state.withLockUnchecked { $0.words }))
                    }
                }

                let feederTask = Task {
                    do {
                        _ = try await extractor.streamMono16kAudio(
                            from: url,
                            audioTracks: audioTracks,
                            captureEnvelope: false
                        ) { buffer in
                            audioRequest.append(buffer)
                        }
                        audioRequest.endAudio()
                    } catch SpeechTranscriptionError.noAudioTrack {
                        audioRequest.endAudio()
                        finish(.failure(SpeechCaptionError.noAudio))
                        task.cancel()
                    } catch SpeechTranscriptionError.cancelled {
                        audioRequest.endAudio()
                        finish(.failure(CancellationError()))
                        task.cancel()
                    } catch is CancellationError {
                        audioRequest.endAudio()
                        finish(.failure(CancellationError()))
                        task.cancel()
                    } catch {
                        audioRequest.endAudio()
                        finish(.failure(error))
                        task.cancel()
                    }
                }

                let shouldCancel = state.withLockUnchecked { state -> Bool in
                    if state.isCancelled || state.isFinished {
                        return true
                    }
                    state.task = task
                    state.feederTask = feederTask
                    return false
                }
                if shouldCancel {
                    feederTask.cancel()
                    audioRequest.endAudio()
                    task.cancel()
                }
            }
        } onCancel: {
            let (task, feeder) = state.withLockUnchecked { state -> (SFSpeechRecognitionTask?, Task<Void, Never>?) in
                state.isCancelled = true
                return (state.task, state.feederTask)
            }
            feeder?.cancel()
            audioRequest.endAudio()
            finish(.failure(CancellationError()))
            task?.cancel()
        }
    }

    /// Reported when the recording, or what is left of it, is silent.
    private static func isNoSpeech(_ error: Error) -> Bool {
        let error = error as NSError
        return error.domain == "kAFAssistantErrorDomain" && error.code == 1110
    }

    /// Each word with the punctuation that follows it, which segments themselves leave out.
    private static func words(in transcription: SFTranscription) -> [Word] {
        let text = transcription.formattedString as NSString
        let segments = transcription.segments
        return segments.enumerated().map { index, segment in
            let start = segment.substringRange.location
            let end = index + 1 < segments.count ? segments[index + 1].substringRange.location : text.length
            let isValid = start >= 0 && start < end && end <= text.length
            let word = isValid ? text.substring(with: NSRange(location: start, length: end - start)) : segment.substring
            return (word, segment.timestamp, segment.duration)
        }
    }

    // MARK: - Cues

    static let maximumCueLength = 42
    static let maximumCueDuration: TimeInterval = 3.5
    static let maximumPause: TimeInterval = 0.6

    /// Groups words into captions that are short enough to read at a glance.
    static func buildCues(from words: [(text: String, start: TimeInterval, duration: TimeInterval)]) -> [CaptionCue] {
        var cues: [CaptionCue] = []
        for word in words.sorted(by: { $0.start < $1.start }) {
            let text = word.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { continue }
            // Some words are reported without a length.
            let end = word.start + max(0.1, word.duration)
            if let cue = cues.last {
                let joined = cue.text + separator(between: cue.text, and: text) + text
                if word.start - cue.endTime <= maximumPause, joined.count <= maximumCueLength,
                   end - cue.startTime <= maximumCueDuration {
                    cues[cues.count - 1].text = joined
                    cues[cues.count - 1].endTime = max(cue.endTime, end)
                    continue
                }
            }
            cues.append(CaptionCue(startTime: word.start, endTime: end, text: text))
        }
        return cues
    }

    /// Chinese and Japanese are written without spaces.
    private static func separator(between left: String, and right: String) -> String {
        let isSpaceless = [left.unicodeScalars.last, right.unicodeScalars.first].contains { scalar in
            guard let value = scalar?.value else { return false }
            return (0x3000...0x30FF).contains(value) || (0x3400...0x9FFF).contains(value)
                || (0xFF00...0xFF65).contains(value)
        }
        return isSpaceless ? "" : " "
    }
}
