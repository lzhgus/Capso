import AVFoundation
import EditorKit
import Foundation
import NaturalLanguage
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
        let cues = buildCues(from: words, locale: locale)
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
        let words = try await transcribe(audio, recognizer)
        return try trimmingLeadingSilence(in: words, audio: audio)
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
        try await makeMix(of: url, audioTracks: audioTracks).url
    }

    static func makeMix(of url: URL, audioTracks: [AudioTrackMix]) async throws -> (url: URL, trackIDs: [Int]) {
        var trackIDs: [Int] = []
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
            trackIDs.append(index)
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
        return (destination, trackIDs)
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

    private static let levelWindow: TimeInterval = 0.02
    private static let maximumRead: TimeInterval = 8
    private static let minimumWindows = 8
    private static let noiseWindows = 5
    private static let absoluteThreshold = 0.001
    private static let noiseMultiplier: Double = pow(10, 8.0 / 20)
    private static let peakMultiplier: Double = pow(10, -12.0 / 20)
    private static let maximumTail: TimeInterval = 0.16
    private static let adjacentGap: TimeInterval = 0.07
    private static let minimumQuiet: TimeInterval = 0.4
    private static let onsetWindows = 2
    private static let quietLead: TimeInterval = 0.06
    private static let noisyLead: TimeInterval = 0.12

    static func speechOnset(
        in levels: [Double], previousGap: TimeInterval?
    ) -> (window: Int, lead: TimeInterval)? {
        guard levels.count >= minimumWindows, let peak = levels.max() else { return nil }
        // A quiet 100 ms stretch is more reliable than a single low window.
        var noiseFloor = peak
        for i in 0...(levels.count - noiseWindows) {
            let sum = levels[i..<(i + noiseWindows)].reduce(0, +)
            noiseFloor = min(noiseFloor, sum / Double(noiseWindows))
        }
        let threshold = max(absoluteThreshold, noiseFloor * noiseMultiplier)
        guard threshold <= peak * peakMultiplier else { return nil }

        // Speech may assign the previous word's tail and the entire pause to this word.
        let tail = levels.prefix { $0 >= threshold }.count
        if tail > 0 {
            guard Double(tail) * levelWindow <= maximumTail,
                  let previousGap, previousGap <= adjacentGap else { return nil }
        }
        var consecutive = 0
        for i in tail..<levels.count {
            consecutive = levels[i] >= threshold ? consecutive + 1 : 0
            guard consecutive == onsetWindows else { continue }
            let onset = i + 1 - onsetWindows
            guard Double(onset - tail) * levelWindow >= minimumQuiet else { return nil }
            // A higher threshold can hide the soft beginning of a word.
            return (onset, threshold > absoluteThreshold ? noisyLead : quietLead)
        }
        return nil
    }

    static func trimmingLeadingSilence(in words: [Word], audio: URL) throws -> [Word] {
        try Task.checkCancellation()
        guard words.contains(where: { $0.duration >= maximumPause }),
              let file = try? AVAudioFile(forReading: audio) else { return words }
        let format = file.processingFormat
        let rate = format.sampleRate
        let frames = AVAudioFrameCount(rate * levelWindow)
        let windowFrames = AVAudioFramePosition(frames)
        guard frames > 0, let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames),
              let samples = buffer.floatChannelData else { return words }
        let sorted = words.sorted { $0.start < $1.start }
        var adjusted = sorted
        var levels: [Double] = []
        wordLoop: for (index, word) in sorted.enumerated() {
            try Task.checkCancellation()
            let end = word.start + word.duration
            guard word.duration >= maximumPause, word.start >= 0, end <= Double(file.length) / rate else { continue }
            let first = AVAudioFramePosition(word.start * rate)
            let limit = first + AVAudioFramePosition((min(word.duration, maximumRead) * rate).rounded())
            file.framePosition = first
            levels.removeAll(keepingCapacity: true)
            while file.framePosition + windowFrames <= limit {
                try Task.checkCancellation()
                do {
                    try file.read(into: buffer)
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    try Task.checkCancellation()
                    continue wordLoop
                }
                try Task.checkCancellation()
                guard buffer.frameLength == frames else { continue wordLoop }
                var level = 0.0
                for channel in 0..<Int(format.channelCount) {
                    let data = UnsafeBufferPointer(start: samples[channel], count: Int(frames))
                    let energy = data.reduce(0.0) { $0 + Double($1) * Double($1) }
                    level = max(level, (energy / Double(frames)).squareRoot())
                }
                levels.append(level)
            }
            let previous = index == 0 ? nil : sorted[index - 1]
            let previousGap = previous.map { word.start - ($0.start + $0.duration) }
            guard let onset = speechOnset(in: levels, previousGap: previousGap) else { continue }
            let time = Double(first + AVAudioFramePosition(onset.window) * windowFrames) / rate
            let start = min(time - onset.lead, end - 0.1)
            adjusted[index] = (word.text, start, end - start)
        }
        return adjusted
    }

    static func buildCues(from words: [Word], locale: Locale? = nil) -> [CaptionCue] {
        var cues: [CaptionCue] = []
        var sentence: [Word] = []
        let tokenizer = wordTokenizer(for: locale)
        for word in words.sorted(by: { $0.start < $1.start }) {
            let text = word.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { continue }
            if let last = sentence.last, word.start > last.start,
               word.start - (last.start + last.duration) > maximumPause ||
                last.text.last.map({ ".!?。！？…".contains($0) }) == true {
                appendSentence(sentence, tokenizer: tokenizer, to: &cues)
                sentence.removeAll(keepingCapacity: true)
            }
            sentence.append((text, word.start, max(0.1, word.duration)))
        }
        appendSentence(sentence, tokenizer: tokenizer, to: &cues)
        // Short or overlapping time ranges can put one cue into the next.
        for index in cues.indices.dropFirst() {
            cues[index - 1].endTime = min(cues[index - 1].endTime, cues[index].startTime)
        }
        return cues
    }

    private static func wordTokenizer(for locale: Locale?) -> NLTokenizer? {
        guard let locale, let code = locale.language.languageCode?.identifier,
              code == "zh" || code == "ja" else { return nil }
        let tokenizer = NLTokenizer(unit: .word)
        tokenizer.setLanguage(code == "ja" ? .japanese :
            (locale.language.script?.identifier == "Hant" ? .traditionalChinese : .simplifiedChinese))
        return tokenizer
    }

    private static func appendSentence(_ words: [Word], tokenizer: NLTokenizer?, to cues: inout [CaptionCue]) {
        guard !words.isEmpty else { return }
        let parts = words.indices.map { i in
            let space = i == 0 ? "" : separator(between: words[i - 1].text, and: words[i].text)
            return space + words[i].text
        }
        // Speech can time Chinese and Japanese one character at a time. A break
        // needs both a timestamp and a boundary outside a system word token.
        var breaks = [0]
        var insideWord = Set<Int>()
        if let tokenizer {
            let text = parts.joined()
            tokenizer.string = text
            tokenizer.enumerateTokens(in: text.startIndex..<text.endIndex) { range, _ in
                let offsets = NSRange(range, in: text)
                insideWord.formUnion((offsets.location + 1)..<NSMaxRange(offsets))
                return true
            }
        }
        var offset = 0
        for i in words.indices.dropFirst() {
            offset += parts[i - 1].utf16.count
            if words[i - 1].start < words[i].start && !insideWord.contains(offset) {
                breaks.append(i)
            }
        }
        breaks.append(words.count)

        // Minimize cue count, then prefer clauses and pauses. Balancing the
        // remaining lines prevents stranding a single word at the end.
        let count = breaks.count - 1
        var best = Array(repeating: (lines: 0, cost: 0.0, next: count), count: count + 1)
        for i in (0..<count).reversed() {
            let first = breaks[i]
            var end = words[first].start
            var length = 0
            for j in (i + 1)...count {
                let after = breaks[j]
                for k in breaks[j - 1]..<after {
                    end = max(end, words[k].start + words[k].duration)
                    length += k == first ? words[k].text.count : parts[k].count
                }
                let duration = end - words[first].start
                if j > i + 1 && (length > maximumCueLength || duration > maximumCueDuration) { break }
                let lines = 1 + best[j].lines
                let size = Double(length) / Double(maximumCueLength)
                let time = duration / maximumCueDuration
                var cost = best[j].cost + size * size + time * time
                if j == i + 1 { cost += 2 }
                if j < count {
                    let comma = words[after - 1].text.last.map { ",，、;；:：".contains($0) } ?? false
                    if !comma && words[after].start - end < 0.25 { cost += 1 }
                }
                if best[i].lines == 0 || (lines, cost) < (best[i].lines, best[i].cost) {
                    best[i] = (lines, cost, j)
                }
            }
        }
        var i = 0
        while i < count {
            let first = breaks[i], after = breaks[best[i].next]
            let end = words[first..<after].reduce(words[first].start) { max($0, $1.start + $1.duration) }
            let line = parts[first..<after].joined().trimmingCharacters(in: .whitespaces)
            cues.append(CaptionCue(startTime: words[first].start, endTime: end, text: line, recognizedText: line))
            i = best[i].next
        }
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

@available(macOS 26, *)
extension SpeechCaptionGenerator {
    static func generateTranscript(
        from url: URL, audioTracks: [AudioTrackMix], locale: Locale, duration: Double, report: Report
    ) async throws -> Transcript {
        try Task.checkCancellation()
        let transcriber = try await CaptionTranscriber.prepare(locale: locale, report: report)
        await report(.generating)
        try Task.checkCancellation()
        let (audio, trackIDs) = try await makeMix(of: url, audioTracks: audioTracks)
        defer { try? FileManager.default.removeItem(at: audio) }
        let assembler = TranscriptAssembler(pauses: try detectPauses(in: audio))
        let words = try await CaptionTranscriber.recognize(
            audio, insertingAt: assembler.insertionSamples, with: transcriber
        )
        try Task.checkCancellation()
        guard !words.isEmpty else { throw SpeechCaptionError.noSpeech }
        guard let transcript = assembler.assemble(
            words: words, duration: duration, locale: locale.identifier(.bcp47), trackIDs: trackIDs,
            insideTokens: { insideTokens(in: $0, locale: locale) }
        ) else { throw SpeechCaptionError.recognitionFailed }
        try Task.checkCancellation()
        return transcript
    }

    static func detectPauses(in audio: URL) throws -> [TrimRegion.TimeRange] {
        let source = try TranscriptAudio(audio)
        var detector = PauseDetector()
        while let buffer = try source.read() {
            guard let samples = buffer.floatChannelData else { throw SpeechCaptionError.recognitionFailed }
            detector.append(.init(start: samples[0], count: Int(buffer.frameLength)))
        }
        return try detector.pauses()
    }

    static func insideTokens(in text: String, locale: Locale) -> IndexSet {
        let tokenizer: NLTokenizer
        if let configured = wordTokenizer(for: locale) {
            tokenizer = configured
        } else {
            tokenizer = NLTokenizer(unit: .word)
            if let code = locale.language.languageCode?.identifier {
                tokenizer.setLanguage(NLLanguage(rawValue: code))
            }
        }
        tokenizer.string = text
        var inside = IndexSet()
        tokenizer.enumerateTokens(in: text.startIndex..<text.endIndex) { range, _ in
            let offsets = NSRange(range, in: text)
            inside.insert(integersIn: (offsets.location + 1)..<NSMaxRange(offsets))
            return !Task.isCancelled
        }
        return inside
    }
}
