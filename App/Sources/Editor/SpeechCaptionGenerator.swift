import AVFoundation
import EditorKit
import Foundation
import os
@preconcurrency import Speech

enum SpeechCaptionError: LocalizedError {
    case notAuthorized
    case unsupportedLanguage(Locale)
    case needsDictation(Locale)
    case offline(Locale, managed: Bool)
    case downloadFailed
    case recognitionFailed
    case unavailable
    case noAudio
    case noSpeech

    var errorDescription: String? { description(in: nil) }

    private func description(in languages: CaptionLanguages?) -> String {
        func label(_ locale: Locale) -> String {
            languages?.label(for: locale) ?? CaptionLanguages.name(locale)
        }
        return switch self {
        case .notAuthorized:
            String(localized: "Allow Capso to use Speech Recognition in System Settings to generate captions.")
        case .unsupportedLanguage(let locale):
            String(localized: "Captions aren't available in \(label(locale)) on this Mac.")
        case .needsDictation(let locale):
            String(localized: "To generate captions in \(label(locale)), turn on Dictation and add this language in System Settings → Keyboard.")
        case .offline(let locale, true):
            String(localized: "Offline Mode is managed by your organization, so the speech model for \(label(locale)) can't be downloaded.")
        case .offline(let locale, false):
            String(localized: "Offline Mode is on. Turn it off to download the speech model for \(label(locale)).")
        case .downloadFailed:
            String(localized: "Couldn't download the speech model. Check your connection and free space, then try again.")
        case .recognitionFailed:
            String(localized: "On-device speech recognition failed. Please try again.")
        case .unavailable:
            String(localized: "Speech recognition isn't available right now.")
        case .noAudio:
            String(localized: "There is no audio to generate captions from.")
        case .noSpeech:
            String(localized: "No speech found")
        }
    }

    static func message(for error: Error, languages: CaptionLanguages? = nil) -> String? {
        if error is CancellationError { return nil }
        if let speech = error as? Self { return speech.description(in: languages) }
        let failure = error as NSError
        if failure.domain == "kAFAssistantErrorDomain" && failure.code == 1101 {
            return Self.recognitionFailed.errorDescription
        }
        return String(localized: "Couldn't generate captions.")
    }
}

/// Only language models may be downloaded. Recognition always runs on this Mac.
enum SpeechCaptionGenerator {
    typealias Word = (text: String, start: TimeInterval, duration: TimeInterval)

    enum Phase: Sendable {
        case downloading(Locale, Progress)
        case generating
    }

    typealias Report = @MainActor @Sendable (Phase) -> Void

    static func generate(
        from url: URL, audioTracks: [AudioTrackMix], locale: Locale, engine: CaptionLanguages.Engine, report: Report
    ) async throws -> [CaptionCue] {
        try Task.checkCancellation()
        let words: [Word]
        if #available(macOS 26, *), engine == .transcriber {
            words = try await transcribeMix(of: url, audioTracks: audioTracks, prepare: {
                let transcriber = try await CaptionTranscriber.prepare(locale: locale, report: report)
                await report(.generating)
                return transcriber
            }, transcribe: CaptionTranscriber.recognize)
        } else {
            words = try await transcribeMix(of: url, audioTracks: audioTracks, prepare: {
                try await legacyRecognizer(for: locale)
            }, transcribe: recognize)
        }
        try Task.checkCancellation()
        let cues = buildCues(from: words)
        guard !cues.isEmpty else { throw SpeechCaptionError.noSpeech }
        return cues
    }

    static func transcribeMix<Recognizer>(
        of url: URL, audioTracks: [AudioTrackMix],
        prepare: () async throws -> Recognizer, transcribe: (URL, Recognizer) async throws -> [Word]
    ) async throws -> [Word] {
        // Resolve model availability or authorization before exporting a potentially long recording.
        let recognizer = try await prepare()
        try Task.checkCancellation()
        let audio = try await mixdown(of: url, audioTracks: audioTracks)
        defer { try? FileManager.default.removeItem(at: audio) }
        try Task.checkCancellation()
        return try await transcribe(audio, recognizer)
    }

    private static func legacyRecognizer(for locale: Locale) async throws -> SFSpeechRecognizer {
        guard await requestAuthorization() == .authorized else { throw SpeechCaptionError.notAuthorized }
        try Task.checkCancellation()
        // An unsupported locale can silently fall back to the keyboard's dictation language.
        guard let recognizer = SFSpeechRecognizer(locale: locale),
              recognizer.locale.language.isEquivalent(to: locale.language)
        else { throw SpeechCaptionError.unsupportedLanguage(locale) }
        guard recognizer.supportsOnDeviceRecognition else { throw SpeechCaptionError.needsDictation(locale) }
        guard recognizer.isAvailable else { throw SpeechCaptionError.unavailable }
        return recognizer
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
        var words: [Word] = []
        var isCancelled = false
    }

    private static func recognize(_ audio: URL, with recognizer: SFSpeechRecognizer) async throws -> [Word] {
        let request = SFSpeechURLRecognitionRequest(url: audio)
        request.requiresOnDeviceRecognition = true
        request.addsPunctuation = true
        request.taskHint = .dictation
        recognizer.queue = OperationQueue()

        let state = OSAllocatedUnfairLock(uncheckedState: Recognition())
        @Sendable func finish(_ result: Result<[Word], Error>) {
            let continuation = state.withLockUnchecked { state in
                defer { state.continuation = nil }
                return state.continuation
            }
            continuation?.resume(with: result)
        }

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                state.withLockUnchecked { $0.continuation = continuation }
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
                let isCancelled = state.withLockUnchecked { state in
                    state.task = task
                    return state.isCancelled
                }
                if isCancelled { task.cancel() }
            }
        } onCancel: {
            state.withLockUnchecked { state in
                state.isCancelled = true
                return state.task
            }?.cancel()
            finish(.failure(CancellationError()))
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
