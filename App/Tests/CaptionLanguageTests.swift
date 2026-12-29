import AVFoundation
import SharedKit
import Speech
import XCTest
@testable import Capso

final class CaptionLanguageTests: XCTestCase {
    private let domain = "CaptionLanguageTests-" + UUID().uuidString
    private lazy var defaults = UserDefaults(suiteName: domain)!
    private let english = Locale(identifier: "en_US")
    private let british = Locale(identifier: "en_GB")
    private let simplified = Locale(identifier: "zh_CN")
    private let traditional = Locale(identifier: "zh_TW")
    private let french = Locale(identifier: "fr_FR")

    override func tearDown() {
        defaults.removePersistentDomain(forName: domain)
        super.tearDown()
    }

    private func options(_ preferences: [String], supported: [Locale]? = nil) -> CaptionLanguages {
        CaptionLanguages(supported: supported ?? [british, english, traditional, simplified, french],
                         preferences: preferences, defaults: defaults)
    }

    func testPreferredLanguagesMatchRegionThenScriptWithoutGuessing() {
        XCTAssertEqual(options(["en-CN"]).selected, english)
        XCTAssertEqual(options(["en-GB"]).selected, british)
        XCTAssertEqual(options(["zh-Hans-CN", "en"]).selected, simplified)
        XCTAssertEqual(options(["zh-Hant-HK"]).selected, traditional)
        XCTAssertEqual(options(["fr"]).selected, french)
        XCTAssertEqual(options(["ko", "fr", "en", "fr-FR"]).preferred, [french, english])
        XCTAssertEqual(options(["zh-Hans", "en"], supported: [traditional, english]).selected, english)
        XCTAssertNil(options(["zh-Hant"], supported: [simplified]).selected)
        XCTAssertNil(options(["ko", "de"]).selected)
        XCTAssertNil(options([]).selected)
    }

    func testLastExplicitChoiceMustStillBeSupported() {
        var languages = options(["fr"])
        languages.select(british, defaults: defaults)
        XCTAssertEqual(languages.selected, british)
        XCTAssertEqual(options(["fr"]).selected, british)
        XCTAssertEqual(options(["fr"], supported: [english, french]).selected, french)
        XCTAssertNil(options(["de"], supported: [english]).selected)
    }

    func testMenuUsesNativeNamesAndSeparatesPreferredLanguages() {
        let japanese = Locale(identifier: "ja_JP")
        let languages = options(["zh-Hans", "ja"], supported: [simplified, traditional, japanese, english, british])
        XCTAssertEqual(languages.preferred, [simplified, japanese])
        XCTAssertEqual(Set(languages.other), [english, british, traditional])
        XCTAssertEqual(languages.label(for: japanese), "日本語")
        XCTAssertEqual(languages.label(for: simplified), "简体中文")
        XCTAssertEqual(languages.label(for: traditional), "繁體中文")
        XCTAssertEqual(languages.label(for: english), "English (US)")
        XCTAssertEqual(languages.label(for: british), "English (GB)")
    }

    func testSpeechErrorMessages() throws {
        let language = CaptionLanguages.name(simplified)
        let missing = try XCTUnwrap(SpeechCaptionError.message(for: SpeechCaptionError.needsDictation(simplified)))
        let unsupported = try XCTUnwrap(SpeechCaptionError.message(for: SpeechCaptionError.unsupportedLanguage(simplified)))
        XCTAssertTrue(missing.contains(language))
        XCTAssertTrue(unsupported.contains(language))
        XCTAssertNotEqual(missing, unsupported)
        let messages = [SpeechCaptionError.downloadFailed, .noSpeech, .notAuthorized, .unavailable, .noAudio]
            .compactMap { SpeechCaptionError.message(for: $0) }
        XCTAssertEqual(Set(messages).count, 5)
        XCTAssertNil(SpeechCaptionError.message(for: CancellationError()))
        let failure = NSError(domain: "kAFAssistantErrorDomain", code: 1101)
        XCTAssertEqual(SpeechCaptionError.message(for: failure), SpeechCaptionError.recognitionFailed.errorDescription)
    }

    func testErrorMessagesUseTheExactMenuLabelIncludingRegion() throws {
        let languages = options(["zh", "en"])
        for locale in [simplified, traditional, english, british] {
            let errors: [SpeechCaptionError] = [
                .needsDictation(locale), .unsupportedLanguage(locale),
                .offline(locale, managed: false), .offline(locale, managed: true),
            ]
            for error in errors {
                let message = try XCTUnwrap(SpeechCaptionError.message(for: error, languages: languages))
                XCTAssertTrue(message.contains(languages.label(for: locale)), message)
            }
        }
    }

    func testCaptionMessagesAreTranslated() throws {
        let keys = [
            "Choose a language", "Downloading speech model for %@…", "Generating captions…",
            "Captions aren't available in %@ on this Mac.",
            "To generate captions in %@, turn on Dictation and add this language in System Settings → Keyboard.",
            "Couldn't download the speech model. Check your connection and free space, then try again.",
            "On-device speech recognition failed. Please try again.",
            "Offline Mode is on. Turn it off to download the speech model for %@.",
            "Offline Mode is managed by your organization, so the speech model for %@ can't be downloaded.",
        ]
        for code in ["de", "es", "fr", "it", "ja", "ko", "pt-BR", "ru", "tr", "zh-Hans", "zh-Hant"] {
            let url = try XCTUnwrap(Bundle.main.resourceURL).appendingPathComponent("\(code).lproj/Localizable.strings")
            let strings = try PropertyListDecoder().decode([String: String].self, from: Data(contentsOf: url))
            for key in keys {
                let value = try XCTUnwrap(strings[key], "\(code): \(key)")
                XCTAssertFalse(value.isEmpty)
                XCTAssertNotEqual(value, key)
                XCTAssertEqual(value.components(separatedBy: "%@").count, key.components(separatedBy: "%@").count)
            }
        }
    }

    func testTimedRunsIncludePunctuationAndPreserveTime() throws {
        guard #available(macOS 26, *) else { throw XCTSkip("Requires time-indexed Speech results") }
        func timed(_ text: String, _ start: Int64) -> AttributedString {
            var result = AttributedString(text)
            result.audioTimeRange = CMTimeRange(start: CMTime(value: start, timescale: 10),
                                                duration: CMTime(value: 2, timescale: 10))
            return result
        }
        var text = timed("往", 1) + timed("左走 ，", 3)
        text += timed("你好", 5)
        text += AttributedString(" 。")
        let words = CaptionTranscriber.words(in: text)
        XCTAssertEqual(words.map(\.text), ["往", "左走，", "你好。"])
        XCTAssertEqual(words.map(\.start), [0.1, 0.3, 0.5])
        XCTAssertEqual(words.map(\.duration), [0.2, 0.2, 0.2])
        XCTAssertEqual(SpeechCaptionGenerator.buildCues(from: words).map(\.text), ["往左走，你好。"])
        let sentence = timed("Hello", 2) + timed(",", 4) + timed(" world!", 5)
        XCTAssertEqual(CaptionTranscriber.words(in: sentence).map(\.text), ["Hello,", "world!"])
        XCTAssertTrue(CaptionTranscriber.words(in: AttributedString("")).isEmpty)
        XCTAssertTrue(CaptionTranscriber.words(in: timed(" ", 0)).isEmpty)
    }

    func testReservationLimitAndLeastRecentUse() throws {
        guard #available(macOS 26, *) else { throw XCTSkip("Requires Speech asset reservations") }
        let reserved = [simplified, traditional, french, british, english]
        let order = [english, simplified, traditional, french, british].map { $0.identifier(.bcp47) }
        let reuse = CaptionTranscriber.reservations(for: english, reserved: reserved, recent: order, maximum: 5)
        XCTAssertTrue(reuse.release.isEmpty)
        XCTAssertEqual(reuse.keep, Array(order.dropFirst()) + [order[0]])
        let japanese = Locale(identifier: "ja_JP")
        let sixth = CaptionTranscriber.reservations(for: japanese, reserved: reserved, recent: reuse.keep, maximum: 8)
        XCTAssertEqual(sixth.release, [simplified])
        XCTAssertEqual(sixth.keep.count, 5)
        XCTAssertEqual(sixth.keep.last, japanese.identifier(.bcp47))
        let lower = CaptionTranscriber.reservations(for: japanese, reserved: [english, french], recent: order, maximum: 2)
        XCTAssertEqual(lower.release, [english])
    }

    private struct Download: CaptionModelDownload {
        let progress = Progress(totalUnitCount: 1)
        var pause = false

        func downloadAndInstall() async throws {
            progress.completedUnitCount += 1
            if pause { try await Task.sleep(for: .seconds(60)) }
        }
    }

    func testOfflineModeNeverStartsADownloadAndAllowsExistingModels() async throws {
        guard #available(macOS 26, *) else { throw XCTSkip("Requires Speech asset installation") }
        for managed in [false, true] {
            let policy = NetworkPolicy(isOffline: true, isManaged: managed)
            let request = Download()
            try await CaptionTranscriber.installIfNeeded(nil, locale: french, policy: policy) { _ in XCTFail() }
            do {
                try await CaptionTranscriber.installIfNeeded(request, locale: french, policy: policy) { _ in XCTFail() }
                XCTFail("Missing model must not start downloading")
            } catch SpeechCaptionError.offline(let locale, let isManaged) {
                XCTAssertEqual(locale, french)
                XCTAssertEqual(isManaged, managed)
            }
            XCTAssertEqual(request.progress.completedUnitCount, 0)
        }
    }

    func testCancellationReachesTheModelDownload() async throws {
        guard #available(macOS 26, *) else { throw XCTSkip("Requires Speech asset installation") }
        let request = Download(pause: true)
        let task = Task { [french] in
            try await CaptionTranscriber.installIfNeeded(request, locale: french, policy: NetworkPolicy(isOffline: false)) { _ in }
        }
        let deadline = ContinuousClock.now + .seconds(2)
        while request.progress.completedUnitCount == 0 && ContinuousClock.now < deadline { await Task.yield() }
        task.cancel()
        do {
            try await task.value
            XCTFail("Cancelled installation should throw")
        } catch is CancellationError {}
        XCTAssertEqual(request.progress.completedUnitCount, 1)
        XCTAssertTrue(request.progress.isCancelled)
    }

    func testOnlyAnInstallationRequestStartsADownload() async throws {
        guard #available(macOS 26, *) else { throw XCTSkip("Requires Speech asset installation") }
        let policy = NetworkPolicy(isOffline: false)
        let request = Download()
        try await CaptionTranscriber.installIfNeeded(nil, locale: french, policy: policy) { _ in XCTFail() }
        try await CaptionTranscriber.installIfNeeded(request, locale: french, policy: policy) { phase in
            guard case .downloading(_, let progress) = phase else { return XCTFail() }
            XCTAssertTrue(progress === request.progress)
        }
        XCTAssertEqual(request.progress.completedUnitCount, 1)
    }
}
