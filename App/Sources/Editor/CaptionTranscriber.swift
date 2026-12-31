import AVFoundation
import SharedKit
import Speech
import EditorKit

protocol CaptionModelDownload: Sendable {
    var progress: Progress { get }
    func downloadAndInstall() async throws
}

@available(macOS 26, *)
extension AssetInstallationRequest: CaptionModelDownload {}

@available(macOS 26, *)
enum CaptionTranscriber {
    private static let recencyKey = "captionModelRecency"

    /// Oldest first. Reservations made before we started tracking usage go first.
    static func reservations(
        for locale: Locale, reserved: [Locale], recent: [String], maximum: Int
    ) -> (release: [Locale], keep: [String]) {
        let target = locale.identifier(.bcp47)
        let others = reserved.filter { $0.identifier(.bcp47) != target }.sorted {
            (recent.firstIndex(of: $0.identifier(.bcp47)) ?? -1) < (recent.firstIndex(of: $1.identifier(.bcp47)) ?? -1)
        }
        let excess = max(0, others.count + 1 - min(5, maximum))
        return (Array(others.prefix(excess)), others.dropFirst(excess).map { $0.identifier(.bcp47) } + [target])
    }

    static func installIfNeeded(
        _ request: (any CaptionModelDownload)?, locale: Locale, policy: NetworkPolicy,
        report: SpeechCaptionGenerator.Report
    ) async throws {
        guard let request else { return }
        try Task.checkCancellation()
        guard !policy.isOffline else { throw SpeechCaptionError.offline(locale, managed: policy.isManaged) }
        await report(.downloading(locale, request.progress))
        try await withTaskCancellationHandler {
            try Task.checkCancellation()
            try await request.downloadAndInstall()
        } onCancel: {
            request.progress.cancel()
        }
    }

    static func prepare(locale: Locale, report: SpeechCaptionGenerator.Report) async throws -> SpeechTranscriber {
        let transcriber = SpeechTranscriber(
            locale: locale, transcriptionOptions: [], reportingOptions: [], attributeOptions: [.audioTimeRange]
        )
        let defaults = UserDefaults.standard
        let policy = NetworkPolicy.process
        let reserved = await AssetInventory.reservedLocales
        let plan = reservations(
            for: locale, reserved: reserved,
            recent: defaults.stringArray(forKey: recencyKey) ?? [], maximum: AssetInventory.maximumReservedLocales
        )
        do {
            // Do not evict a working model to make room for a blocked download.
            if !policy.isOffline {
                for old in plan.release {
                    try Task.checkCancellation()
                    await AssetInventory.release(reservedLocale: old)
                }
                try Task.checkCancellation()
                try await AssetInventory.reserve(locale: locale)
            }
            try Task.checkCancellation()
            // Creating the request checks local availability. Only downloadAndInstall starts a download.
            let request = try await AssetInventory.assetInstallationRequest(supporting: [transcriber])
            try await installIfNeeded(request, locale: locale, policy: policy, report: report)
            try Task.checkCancellation()
            defaults.set(plan.keep, forKey: recencyKey)
            return transcriber
        } catch {
            if Task.isCancelled || error is CancellationError { throw CancellationError() }
            if policy.isOffline { throw SpeechCaptionError.offline(locale, managed: policy.isManaged) }
            throw SpeechCaptionError.downloadFailed
        }
    }

    static func recognize(
        _ audio: URL, with transcriber: SpeechTranscriber
    ) async throws -> [SpeechCaptionGenerator.Word] {
        let analyzer = SpeechAnalyzer(modules: [transcriber])
        let results = transcriber.results
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            // Finish even on an empty file, where analyzeSequence can return no end time.
            try await analyzer.start(inputAudioFile: AVAudioFile(forReading: audio), finishAfterFile: true)
            var words: [SpeechCaptionGenerator.Word] = []
            for try await result in results where result.isFinal {
                try Task.checkCancellation()
                words += Self.words(in: result.text)
            }
            try Task.checkCancellation()
            return words
        } onCancel: {
            Task { await analyzer.cancelAndFinishNow() }
        }
    }

    /// Pull only as much audio as the analyzer consumes. Results must be
    /// drained concurrently so neither side has to queue the whole recording.
    static func recognize(
        _ audio: URL, insertingAt offsets: [Int], with transcriber: SpeechTranscriber
    ) async throws -> [SpeechCaptionGenerator.Word] {
        try Task.checkCancellation()
        guard let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [transcriber])
        else { throw SpeechCaptionError.unavailable }
        let source = try TranscriptAudio(audio, insertingAt: offsets)
        let converter = try AudioConversion(from: source.format, to: format, read: source.read)
        let input = AsyncThrowingStream<AnalyzerInput, Error>(unfolding: {
            try converter.read(8192).map { AnalyzerInput(buffer: $0) }
        })
        let analyzer = SpeechAnalyzer(modules: [transcriber])
        let results = transcriber.results
        return try await withTaskCancellationHandler {
            async let feed: Void = {
                do {
                    _ = try await analyzer.analyzeSequence(input)
                    try await analyzer.finalizeAndFinishThroughEndOfInput()
                } catch {
                    await analyzer.cancelAndFinishNow()
                    throw error
                }
            }()
            var words: [SpeechCaptionGenerator.Word] = []
            for try await result in results where result.isFinal {
                try Task.checkCancellation()
                words += Self.words(in: result.text)
            }
            try await feed
            try Task.checkCancellation()
            return words
        } onCancel: {
            Task { await analyzer.cancelAndFinishNow() }
        }
    }

    private static func clean(_ text: String) -> String {
        guard text.contains(where: \.isWhitespace) else { return text }
        var output = ""
        for character in text {
            if "，。！？、；：…）”」』》".contains(character) {
                while output.last?.isWhitespace == true { output.removeLast() }
            }
            output.append(character)
        }
        return output
    }

    static func words(in text: AttributedString) -> [SpeechCaptionGenerator.Word] {
        var words: [SpeechCaptionGenerator.Word] = []
        var prefix = ""
        for run in text.runs {
            let part = clean(String(text[run.range].characters))
            let trimmed = part.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            // Punctuation may have its own run, sometimes without a timestamp.
            if !words.isEmpty, trimmed.allSatisfy(\.isPunctuation) {
                words[words.count - 1].text += trimmed
            } else if let time = run.audioTimeRange, time.start.seconds.isFinite, time.duration.seconds.isFinite {
                words.append((prefix + trimmed, time.start.seconds, time.duration.seconds))
                prefix = ""
            } else {
                prefix += part
            }
        }
        if !words.isEmpty { words[words.count - 1].text += prefix }
        return words
    }
}

/// One cursor per pass. The detector and recognizer see exactly the same
/// resampled mono frames. Only the latter requests extra silence.
/// The single consumer calls read serially, including converter callbacks.
final class TranscriptAudio: @unchecked Sendable {
    let format: AVAudioFormat
    private let file: AVAudioFile
    private let resampler: AudioConversion?
    private var offsets: ArraySlice<Int>
    private var position = 0
    private var padding = 0

    init(_ url: URL, insertingAt offsets: [Int] = []) throws {
        let file = try AVAudioFile(forReading: url)
        self.file = file
        self.offsets = offsets[...]
        let rate = Double(PauseDetector.sampleRate)
        guard let mono = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1),
              let target = AVAudioFormat(standardFormatWithSampleRate: rate, channels: file.processingFormat.channelCount)
        else { throw SpeechCaptionError.recognitionFailed }
        format = mono
        resampler = file.processingFormat.sampleRate == rate ? nil : try AudioConversion(
            from: file.processingFormat, to: target, read: { try Self.read(file, count: $0) }
        )
    }

    private static func read(_ file: AVAudioFile, count: AVAudioFrameCount) throws -> AVAudioPCMBuffer? {
        guard file.framePosition < file.length else { return nil }
        guard let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: count)
        else { throw SpeechCaptionError.recognitionFailed }
        try file.read(into: buffer, frameCount: count)
        return buffer.frameLength == 0 ? nil : buffer
    }

    func read(_ count: AVAudioFrameCount = 32768) throws -> AVAudioPCMBuffer? {
        try Task.checkCancellation()
        if offsets.first == position {
            offsets.removeFirst()
            padding = TranscriptAssembler.paddingSamples
        }
        if padding > 0 {
            let n = min(Int(count), padding)
            guard let zeros = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(n)),
                  let samples = zeros.floatChannelData else { throw SpeechCaptionError.recognitionFailed }
            zeros.frameLength = AVAudioFrameCount(n)
            samples[0].update(repeating: 0, count: n)
            padding -= n
            return zeros
        }
        let limit = offsets.first.map { min(Int(count), $0 - position) } ?? Int(count)
        let n = AVAudioFrameCount(limit)
        let input = if let resampler { try resampler.read(n) } else { try Self.read(file, count: n) }
        guard let input else { return nil }
        position += Int(input.frameLength)
        let channels = Int(input.format.channelCount)
        if channels == 1 { return input }
        guard let mono = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: input.frameLength),
              let src = input.floatChannelData, let dst = mono.floatChannelData else {
            throw SpeechCaptionError.recognitionFailed
        }
        mono.frameLength = input.frameLength
        for i in 0..<Int(input.frameLength) {
            var sum: Float = 0
            for channel in 0..<channels { sum += src[channel][i] }
            dst[0][i] = sum / Float(channels)
        }
        return mono
    }
}

/// A continuous converter preserves filter state across input chunks and
/// flushes once at EOF. Its input block runs synchronously on the reader.
private final class AudioConversion: @unchecked Sendable {
    private let converter: AVAudioConverter
    private let input: (AVAudioFrameCount) throws -> AVAudioPCMBuffer?
    private var failure: Error?

    init(from: AVAudioFormat, to: AVAudioFormat,
         read: @escaping (AVAudioFrameCount) throws -> AVAudioPCMBuffer?) throws {
        guard let converter = AVAudioConverter(from: from, to: to) else { throw SpeechCaptionError.recognitionFailed }
        self.converter = converter
        input = read
    }

    func read(_ count: AVAudioFrameCount) throws -> AVAudioPCMBuffer? {
        try Task.checkCancellation()
        guard let buffer = AVAudioPCMBuffer(pcmFormat: converter.outputFormat, frameCapacity: count)
        else { throw SpeechCaptionError.recognitionFailed }
        var error: NSError?
        let status = converter.convert(to: buffer, error: &error) { [self] requested, status in
            do {
                let frames = try input(requested)
                status.pointee = frames == nil ? .endOfStream : .haveData
                return frames
            } catch {
                failure = error
                status.pointee = .endOfStream
                return nil
            }
        }
        if let failure { throw failure }
        if let error { throw error }
        guard status != .error else { throw SpeechCaptionError.recognitionFailed }
        return buffer.frameLength == 0 ? nil : buffer
    }
}
