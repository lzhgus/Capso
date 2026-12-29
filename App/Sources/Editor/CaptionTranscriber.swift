import AVFoundation
import SharedKit
import Speech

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
