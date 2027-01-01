import AppKit
import AVFoundation
import EditorKit
import XCTest
@testable import Capso

@MainActor
final class EditorCaptionTests: XCTestCase {
    private var dir: URL!
    private var video: URL!

    private static let srt = """
    1
    00:00:01,000 --> 00:00:02,000
    Hello

    2
    00:00:03,000 --> 00:00:05,000
    Second
    第二行

    """

    override func setUp() async throws {
        dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("capso-caption-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        video = dir.appendingPathComponent("rec.mov")
        try Data("video".utf8).write(to: video)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: dir)
    }

    private func makeCoordinator(captions: [CaptionCue] = []) -> EditorCoordinator {
        let coordinator = EditorCoordinator(
            project: RecordingProject(
                sourceVideoURL: video,
                showsCursor: false,
                videoDuration: 10,
                videoSize: CGSize(width: 160, height: 120),
                recordingAreaSize: CGSize(width: 160, height: 120),
                backgroundStyle: BackgroundStyle(enabled: false),
                audioTracks: [AudioTrackMix(id: 0, label: "Audio")],
                captions: captions,
                createdAt: Date(timeIntervalSince1970: 1_700_000_000)
            ),
            outputFormat: .mp4
        )
        coordinator.captionLanguages = CaptionLanguages(
            supported: [Locale(identifier: "en_US")], preferences: ["en"]
        )
        return coordinator
    }

    private let cues = [
        CaptionCue(startTime: 1, endTime: 2, text: "One"),
        CaptionCue(startTime: 3, endTime: 5, text: "Two"),
    ]

    private func write(_ text: String, as name: String, encoding: String.Encoding = .utf8) throws -> URL {
        let url = dir.appendingPathComponent(name)
        try XCTUnwrap(text.data(using: encoding)).write(to: url)
        return url
    }

    // MARK: - Building cues

    /// Words of 0.2 s each, `interval` seconds apart.
    private func words(_ text: String, from start: Double = 0, interval: Double = 0.25) -> [SpeechCaptionGenerator.Word] {
        text.split(separator: " ").enumerated().map { (String($1), start + Double($0) * interval, 0.2) }
    }

    func testLongSpeechIsSplitByLength() {
        let text = "this is a rather long sentence that nobody could possibly read as one single caption line"
        let cues = SpeechCaptionGenerator.buildCues(from: words(text, interval: 0.2))
        XCTAssertGreaterThan(cues.count, 2)
        XCTAssertTrue(cues.allSatisfy { $0.text.count <= 42 && $0.duration <= 3.5 })
        XCTAssertEqual(cues.map(\.text).joined(separator: " "), text)
        for (cue, next) in zip(cues, cues.dropFirst()) {
            XCTAssertLessThanOrEqual(cue.endTime, next.startTime + 0.0001)
            XCTAssertGreaterThan(cue.text.count + 1 + next.text.count, 42)
            XCTAssertGreaterThan(next.text.split(separator: " ").count, 1)
        }
    }

    func testSentenceBreaksAndBalancedEnglishTails() {
        let text = "This is minute one of the recording. The morning train leaves from the central station. Let's meet again at the same time tomorrow."
        let cues = SpeechCaptionGenerator.buildCues(from: words(text))
        XCTAssertEqual(cues.first?.text, "This is minute one of the recording.")
        XCTAssertEqual(cues.map(\.text).joined(separator: " "), text)
        XCTAssertTrue(cues.allSatisfy { $0.text.count <= 42 && $0.duration <= 3.5 })
        XCTAssertTrue(cues.allSatisfy { $0.text.split(separator: " ").count > 1 })
        XCTAssertTrue(cues.contains { $0.text.hasSuffix("station.") })
    }

    func testClauseAndPauseArePreferredWhenSplittingLongSentences() {
        let text = "Please turn left, then follow the yellow signs."
        XCTAssertEqual(SpeechCaptionGenerator.buildCues(from: words(text)).map(\.text),
                       ["Please turn left,", "then follow the yellow signs."])
        let spoken = words("Please turn left") + words("then follow the yellow signs.", from: 1.1)
        XCTAssertEqual(SpeechCaptionGenerator.buildCues(from: spoken).map(\.text),
                       ["Please turn left", "then follow the yellow signs."])
    }

    func testTimedCharactersRespectChineseAndJapaneseWordBoundaries() {
        func lines(_ text: String, _ language: String, interval: Double) -> [String] {
            let characters: [SpeechCaptionGenerator.Word] = text.enumerated().map {
                (String($1), Double($0) * interval, interval)
            }
            return SpeechCaptionGenerator.buildCues(from: characters, locale: Locale(identifier: language)).map(\.text)
        }
        let chinese = "蓝色的行李箱就在窗户旁边，"
        let split = lines(chinese, "zh_CN", interval: 0.38)
        XCTAssertEqual(split.count, 2)
        XCTAssertEqual(split.joined(), chinese)
        XCTAssertTrue(split.contains { $0.contains("窗户") })
        XCTAssertTrue(split.contains { $0.contains("行李箱") })
        XCTAssertTrue(split.allSatisfy { $0.count >= 4 })
        let japanese = "左に曲がって黄色い線に沿ってある。いてください。午後の電車の切符を買いました。"
        let result = lines(japanese, "ja_JP", interval: 0.16)
        XCTAssertEqual(result, ["左に曲がって黄色い線に沿ってある。", "いてください。", "午後の電車の切符を買いました。"])
        let forced = lines("最終バスは図書館の近くに泊まります。", "ja_JP", interval: 0.34)
        XCTAssertGreaterThan(forced.count, 1)
        XCTAssertTrue(forced.contains { $0.contains("近く") })
    }

    func testShortWordCannotOverlapFollowingCueByFortyMilliseconds() {
        // The final 60 ms word is rounded up to 100 ms for display.
        let spoken: [SpeechCaptionGenerator.Word] = [
            ("Let's meet again at the same", 663, 1.38), ("time", 664.38, 0.06),
            ("tomorrow.", 664.44, 0.36),
        ]
        let cues = SpeechCaptionGenerator.buildCues(from: spoken)
        XCTAssertEqual(cues.count, 2)
        XCTAssertEqual(cues.map(\.text).joined(separator: " "), "Let's meet again at the same time tomorrow.")
        for (cue, next) in zip(cues, cues.dropFirst()) {
            XCTAssertLessThanOrEqual(cue.endTime, next.startTime)
        }
        let overlap = SpeechCaptionGenerator.buildCues(from: [("time.", 664.38, 0.06), ("Tomorrow.", 664.44, 0.36)])
        XCTAssertEqual(overlap.count, 2)
        XCTAssertEqual(overlap.first?.endTime, 664.44)
        XCTAssertEqual(overlap.last?.startTime, 664.44)
    }

    // MARK: - Speech onset

    private func onset(
        tail: Int, quiet: Int, speech: Int = 9, gap: Double? = 0,
        noiseLevel: Double = 0, speechLevel: Double = 0.2
    ) -> (window: Int, lead: TimeInterval)? {
        let levels = Array(repeating: speechLevel, count: tail)
            + Array(repeating: noiseLevel, count: quiet)
            + Array(repeating: speechLevel, count: speech)
        return SpeechCaptionGenerator.speechOnset(in: levels, previousGap: gap)
    }

    func testBlueStartsAfterThePreviousSyllableAndPause() throws {
        let result = try XCTUnwrap(onset(tail: 2, quiet: 73))
        XCTAssertEqual(result.window, 75)
        XCTAssertEqual(result.lead, 0.06)
    }

    func testPleaseStartsAfterA120MillisecondTail() {
        XCTAssertEqual(onset(tail: 6, quiet: 37)?.window, 43)
    }

    func testTailLimitIncludes160ButNot180Milliseconds() {
        XCTAssertEqual(onset(tail: 8, quiet: 20)?.window, 28)
        XCTAssertNil(onset(tail: 9, quiet: 20))
    }

    func testTailMustBeAdjacentToThePreviousWord() {
        XCTAssertEqual(onset(tail: 2, quiet: 73, gap: 0.06)?.window, 75)
        XCTAssertEqual(onset(tail: 2, quiet: 73, gap: 0.07)?.window, 75)
        XCTAssertNil(onset(tail: 2, quiet: 73, gap: 0.08))
    }

    func testFirstWordCannotStartWithAnotherWordsTail() {
        XCTAssertNil(onset(tail: 2, quiet: 73, gap: nil))
    }

    func testShortPauseInsideASyllableDoesNotMoveTheStart() {
        XCTAssertNil(onset(tail: 10, quiet: 14, speech: 12))
        XCTAssertNil(onset(tail: 2, quiet: 19))
    }

    func testSpokenNotIsNotMistakenForATail() {
        XCTAssertNil(onset(tail: 13, quiet: 26, speech: 9))
    }

    func testSpokenAndIsNotMistakenForATail() {
        XCTAssertNil(onset(tail: 9, quiet: 20, speech: 1))
    }

    func testQuietStartDoesNotRequireAnAdjacentWord() {
        XCTAssertEqual(onset(tail: 0, quiet: 25, gap: 1)?.window, 25)
    }

    func testIsolatedSoundDoesNotConfirmSpeech() {
        let levels = Array(repeating: 0.0, count: 25) + [0.2, 0, 0]
        XCTAssertNil(SpeechCaptionGenerator.speechOnset(in: levels, previousGap: nil))
        XCTAssertEqual(SpeechCaptionGenerator.speechOnset(in: levels + [0.2, 0.2], previousGap: nil)?.window, 28)
    }

    func testRaisedNoiseThresholdLeavesMoreLeadTime() throws {
        let result = try XCTUnwrap(onset(tail: 0, quiet: 25, noiseLevel: pow(10, -45.0 / 20),
                                        speechLevel: pow(10, -15.0 / 20)))
        XCTAssertEqual(result.window, 25)
        XCTAssertEqual(result.lead, 0.12)
    }

    func testLowContrastCannotEstablishAnOnset() {
        for peak in [-30.0, -17.0] {
            XCTAssertNil(onset(tail: 0, quiet: 25, noiseLevel: pow(10, -35.0 / 20),
                               speechLevel: pow(10, peak / 20)))
        }
    }

    func testContinuousSpeechIsNotTrimmed() {
        XCTAssertNil(onset(tail: 30, quiet: 0))
    }

    private func trimmedStart(noiseDB: Double? = nil, fadeIn: Bool = false) async throws -> Double {
        let noiseRMS = noiseDB.map { pow(10.0, $0 / 20) } ?? 0
        let onset = 1.63
        let source = try await DualAudioFixture.make(
            audioTrackCount: 1, durationSeconds: 2.2, frameTimes: [0, 2.16],
            audio: { @Sendable _, time in
                // Keep the noise reproducible across AAC encodes.
                let seed = UInt32(time * 48_000) &* 747796405 &+ 2891336453
                let bits = ((seed >> ((seed >> 28) + 4)) ^ seed) &* 277803737
                let noise = (Double(bits) / Double(UInt32.max) * 2 - 1) * sqrt(3.0) * noiseRMS
                guard time < 0.23 || time >= onset else { return Float(noise) }
                let ramp = fadeIn && time >= onset ? min(1, (time - onset) / 0.15) : 1
                let rms = pow(10.0, (-40 + 25 * ramp) / 20)
                return Float(noise + sqrt(2.0) * rms * sin(2 * .pi * 440 * time))
            }
        )
        defer { try? FileManager.default.removeItem(at: source) }
        let audio = try await SpeechCaptionGenerator.mixdown(of: source, audioTracks: [])
        defer { try? FileManager.default.removeItem(at: audio) }
        // Reverse the input to exercise chronological adjacency.
        let input: [SpeechCaptionGenerator.Word] = [("蓝", 0.2, 1.9), ("了", 0, 0.2)]
        let result = try SpeechCaptionGenerator.trimmingLeadingSilence(in: input, audio: audio)
        let blue = try XCTUnwrap(result.first { $0.text == "蓝" })
        XCTAssertEqual(blue.start + blue.duration, 2.1, accuracy: 0.001)
        return blue.start
    }

    func testAACMixSkipsThirtyMillisecondsOfTailBeforeDigitalSilence() async throws {
        let start = try await trimmedStart()
        XCTAssertEqual(start, 1.63 - 0.06, accuracy: 0.04)
    }

    func testAACMixFindsSpeechAboveDifferentNoiseFloors() async throws {
        for db in [-55.0, -45.0, -35.0] {
            let start = try await trimmedStart(noiseDB: db)
            XCTAssertEqual(start, 1.63 - 0.12, accuracy: 0.06, "\(db) dBFS")
            XCTAssertLessThanOrEqual(start, 1.63, "\(db) dBFS")
        }
    }

    func testAACMixDoesNotCutOffASoftOnsetInNoise() async throws {
        let start = try await trimmedStart(noiseDB: -45, fadeIn: true)
        XCTAssertGreaterThan(start, 1.45)
        XCTAssertLessThanOrEqual(start, 1.63)
    }

    func testLastWordAtAACFileEndPreservesEarlierCorrection() async throws {
        let source = try await DualAudioFixture.make(
            audioTrackCount: 1, durationSeconds: 3, frameTimes: [0, 2.96],
            audio: { @Sendable _, time in time < 1 ? 0 : Float(sin(2 * .pi * 440 * time)) * 0.3 }
        )
        defer { try? FileManager.default.removeItem(at: source) }
        let audio = try await SpeechCaptionGenerator.mixdown(of: source, audioTracks: [])
        defer { try? FileManager.default.removeItem(at: audio) }
        let file = try AVAudioFile(forReading: audio)
        let end = Double(file.length) / file.processingFormat.sampleRate
        let input: [SpeechCaptionGenerator.Word] = [("蓝", 0, 1.5), ("色", end - 1, 1)]
        let result = try SpeechCaptionGenerator.trimmingLeadingSilence(in: input, audio: audio)
        let blue = try XCTUnwrap(result.first)
        XCTAssertEqual(blue.start, 0.94, accuracy: 0.06)
        XCTAssertEqual(blue.start + blue.duration, 1.5, accuracy: 0.001)
        XCTAssertEqual(result.last?.start, end - 1)
    }

    func testLeadingSilenceIsTrimmedButASustainedWordIsNotDelayed() async throws {
        // Recreate the 25.140–26.603 gap, shifted by 25 s to keep the audio fixture small.
        let source = try await DualAudioFixture.make(
            audioTrackCount: 1, durationSeconds: 4, frameTimes: [0, 3.96],
            audio: { @Sendable _, time in time < 1.603 ? 0 : Float(sin(2 * .pi * 440 * time)) * 0.3 }
        )
        defer { try? FileManager.default.removeItem(at: source) }
        let audio = try await SpeechCaptionGenerator.mixdown(of: source, audioTracks: [])
        defer { try? FileManager.default.removeItem(at: audio) }
        let input: [SpeechCaptionGenerator.Word] = [("蓝", 0.14, 1.7), ("色", 1.84, 1.65)]
        let result = try SpeechCaptionGenerator.trimmingLeadingSilence(in: input, audio: audio)
        XCTAssertEqual(result[0].start, 1.603, accuracy: 0.12)
        XCTAssertLessThanOrEqual(result[0].start, 1.603)
        XCTAssertEqual(result[0].start + result[0].duration, 1.84, accuracy: 0.001)
        XCTAssertEqual(result[1].start, 1.84)
        XCTAssertEqual(result[1].duration, 1.65)
    }

    // MARK: - Sentence breaks after trimming

    func testMissingPunctuationBeforeBlueStillSeparatesTheSentences() throws {
        let result = try XCTUnwrap(onset(tail: 2, quiet: 73))
        let start = 25.02 + Double(result.window) * 0.02 - result.lead
        let cues = SpeechCaptionGenerator.buildCues(from: [
            ("你把地图放在哪里", 23.04, 1.74), ("了", 24.78, 0.24),
            ("蓝", start, 26.70 - start), ("色的", 26.70, 0.42), ("行李箱就在窗户旁边，", 27.12, 2.04),
        ], locale: Locale(identifier: "zh_CN"))
        XCTAssertEqual(cues.map(\.text), ["你把地图放在哪里了", "蓝色的行李箱就在窗户旁边，"])
        XCTAssertEqual(try XCTUnwrap(cues.last).startTime, 26.46, accuracy: 0.001)
    }

    func testPleaseDoesNotStickToThePrecedingQuestion() throws {
        let result = try XCTUnwrap(onset(tail: 6, quiet: 37, speech: 14))
        let start = 53.04 + Double(result.window) * 0.02 - result.lead
        let cues = SpeechCaptionGenerator.buildCues(from: [
            ("这趟列车什么时候", 50.52, 2.16), ("开", 52.68, 0.36),
            ("请", start, 54.18 - start), ("大家站在安全线后面。", 54.18, 2.16),
        ], locale: Locale(identifier: "zh_CN"))
        XCTAssertEqual(cues.map(\.text), ["这趟列车什么时候开", "请大家站在安全线后面。"])
        XCTAssertEqual(try XCTUnwrap(cues.last).startTime, 53.84, accuracy: 0.001)
    }

    func testHalfSecondGapDoesNotForceAShortPhraseApart() {
        let cues = SpeechCaptionGenerator.buildCues(from: [
            ("放大点", 0, 0.8), ("你看我", 1.3, 0.7),
        ], locale: Locale(identifier: "zh_CN"))
        XCTAssertEqual(cues.map(\.text), ["放大点你看我"])
    }

    func testSlowSpeechIsSplitByDuration() {
        let cues = SpeechCaptionGenerator.buildCues(from: words("a b c d e f g h i j", interval: 0.7))
        XCTAssertEqual(cues.map(\.text), ["a b c d e", "f g h i j"])
        XCTAssertTrue(cues.allSatisfy { $0.duration <= 3.5 })
        XCTAssertEqual(cues[1].startTime, 3.5, accuracy: 0.0001)
    }

    func testPausesStartANewCue() {
        let cues = SpeechCaptionGenerator.buildCues(from: words("Hello there") + words("Next part", from: 1.2))
        XCTAssertEqual(cues.map(\.text), ["Hello there", "Next part"])
        XCTAssertEqual(cues[0].endTime, 0.45, accuracy: 0.0001)
        XCTAssertEqual(cues[1].startTime, 1.2, accuracy: 0.0001)
        // 0.55 s isn't a pause yet.
        XCTAssertEqual(SpeechCaptionGenerator.buildCues(from: words("a b") + words("c", from: 1)).count, 1)
    }

    func testUnusualWords() {
        XCTAssertTrue(SpeechCaptionGenerator.buildCues(from: []).isEmpty)
        let cues = SpeechCaptionGenerator.buildCues(from: [("世界。", 0.3, 0.2), (" ", 0.2, 0.1), ("你好", 0, 0.3), ("OK", 5, 0)])
        XCTAssertEqual(cues.map(\.text), ["你好世界。", "OK"])
        XCTAssertGreaterThan(cues[1].duration, 0)
    }

    /// The level of a file's only audio track around `time`.
    private func level(of url: URL, at time: Double) async throws -> Float {
        let data = try await AudioWaveformExtractor.extract(from: url, bucketCount: 40)
        let duration = try await AVURLAsset(url: url).load(.duration).seconds
        let amplitudes = data.mixedAmplitudes(audioTracks: [], gain: 1, applyLimiter: false)
        return amplitudes[min(39, Int(time / duration * 40))]
    }

    func testOnlyAudibleTracksAreRecognized() async throws {
        // The system's audio throughout, and the microphone from the first second on.
        let source = try await DualAudioFixture.make(
            durationSeconds: 2, audioRanges: [0...2, 1...2],
            audio: { @Sendable _, time in Float(sin(2 * .pi * 440 * time)) * 0.5 }
        )
        defer { try? FileManager.default.removeItem(at: source) }
        func tracks(muted: Set<Int>) -> [AudioTrackMix] {
            (0...1).map { AudioTrackMix(id: $0, label: "", isMuted: muted.contains($0)) }
        }

        let microphone = try await SpeechCaptionGenerator.mixdown(of: source, audioTracks: tracks(muted: [0]))
        defer { try? FileManager.default.removeItem(at: microphone) }
        let before = try await level(of: microphone, at: 0.5)
        let after = try await level(of: microphone, at: 1.5)
        XCTAssertLessThan(before, 0.02)
        XCTAssertGreaterThan(after, 0.1)

        do {
            _ = try await SpeechCaptionGenerator.mixdown(of: source, audioTracks: tracks(muted: [0, 1]))
            XCTFail("Nothing is audible")
        } catch SpeechCaptionError.noAudio {}
    }

    // MARK: - Generating

    func testLanguageListAndGenerationUseTheSameEngine() async throws {
        let legacy = Locale(identifier: "ja_JP")
        let modern = Locale(identifier: "fr_FR")
        let cases: [([Locale]?, Locale, CaptionLanguages.Engine)] = [
            (nil, legacy, .legacy), ([], legacy, .legacy), ([modern], modern, .transcriber),
        ]
        let domain = "CaptionEngineTests-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        for (locales, expected, engine) in cases {
            var languages = try CaptionLanguages.available(transcriberLocales: locales) {
                XCTAssertEqual(engine, .legacy)
                return [legacy]
            }
            XCTAssertEqual(languages.preferred + languages.other, [expected])
            languages.select(expected, defaults: defaults)
            let coordinator = makeCoordinator()
            coordinator.captionLanguages = languages
            coordinator.captionGenerator = { [cues] _, _, locale, actualEngine, _ in
                XCTAssertEqual(locale, expected)
                XCTAssertEqual(actualEngine, engine)
                return cues
            }
            await coordinator.generateCaptions()
            XCTAssertEqual(coordinator.project.captions, cues)
        }
    }

    func testModelFailurePrecedesMixdown() async throws {
        // The fixture has no audio. Mixing it first would mask the model error.
        do {
            _ = try await SpeechCaptionGenerator.transcribeMix(of: video, audioTracks: [], prepare: { @Sendable () -> Void in
                throw SpeechCaptionError.downloadFailed
            }, transcribe: { @Sendable _, _ in
                XCTFail("Recognition requires a model")
                return []
            })
            XCTFail("Expected the model error")
        } catch SpeechCaptionError.downloadFailed {}
    }

    func testGeneratedCaptionsFollowMuteWithoutTranscribing() async throws {
        let editor = makeCoordinator()
        let speed = RecordingEffectSegment(startTime: 0, endTime: 3, payload: .speed(.init(rate: 2, muteAudio: true)))
        editor.mutateProject { $0.effectSegments = [speed] }
        let original = SpeechCaptionGenerator.buildCues(from: [("Hello", 0, 1), ("there", 1, 1)])
        editor.captionGenerator = { _, _, _, _, _ in original }
        await editor.generateCaptions()
        XCTAssertNil(editor.project.transcript)
        XCTAssertEqual(editor.project.captions.first?.recognizedText, "Hello there")
        XCTAssertTrue(editor.captionTimeline.isEmpty)
        editor.updateSpeedMuteAudio(id: speed.id, muteAudio: false)
        XCTAssertEqual(editor.captionTimeline.cues.map(\.text), ["Hello there"])
        editor.updateSpeedMuteAudio(id: speed.id, muteAudio: true)
        let id = try XCTUnwrap(editor.project.captions.first?.id)
        editor.updateCaptionText(id: id, text: "Hello their")
        XCTAssertTrue(editor.captionTimeline.isEmpty)
        editor.updateCaptionText(id: id, text: "New instructions")
        XCTAssertEqual(editor.project.captions.first?.recognizedText, "Hello there")
        XCTAssertEqual(editor.captionTimeline.cues.map(\.text), ["New instructions"])
        XCTAssertTrue(editor.captionVisibility.changes.isEmpty)
        let next = SpeechCaptionGenerator.buildCues(from: [("Second", 0, 1)])
        editor.captionGenerator = { _, _, _, _, _ in next }
        await editor.generateCaptions()
        XCTAssertEqual(editor.project.captions, next)
        XCTAssertEqual(editor.project.captions.first?.recognizedText, "Second")
        XCTAssertTrue(editor.captionTimeline.isEmpty)
        let imported = dir.appendingPathComponent("captions.srt")
        try Self.srt.write(to: imported, atomically: true, encoding: .utf8)
        _ = try editor.importSubtitles(from: imported)
        XCTAssertTrue(editor.project.captions.allSatisfy { $0.recognizedText == nil })
        XCTAssertEqual(editor.captionTimeline.activeCue(at: 1.5)?.text, "Hello")
    }

    func testGeneratingIsOneUndoStep() async {
        let coordinator = makeCoordinator()
        coordinator.setCaptionsEnabled(false)
        coordinator.captionGenerator = { [cues] _, tracks, locale, _, _ in
            XCTAssertEqual(locale.identifier, "en_US")
            XCTAssertEqual(tracks.map(\.id), [0])
            return cues
        }
        await coordinator.generateCaptions()
        XCTAssertEqual(coordinator.project.captions, cues)
        XCTAssertTrue(coordinator.hasVisibleCaptions)
        XCTAssertFalse(coordinator.isGeneratingCaptions)
        XCTAssertNil(coordinator.captionStatusMessage)

        coordinator.undo()
        XCTAssertTrue(coordinator.project.captions.isEmpty)
        XCTAssertFalse(coordinator.project.captionStyle.enabled)
    }

    func testFailedGenerationKeepsTheCaptions() async {
        let coordinator = makeCoordinator(captions: cues)
        let failures: [(any Error)?] = [SpeechCaptionError.notAuthorized, CocoaError(.fileReadUnknown), nil]
        for failure in failures {
            coordinator.captionGenerator = { _, _, _, _, _ in
                if let failure { throw failure }
                return []
            }
            await coordinator.generateCaptions()
            XCTAssertNotNil(coordinator.captionStatusMessage)
            XCTAssertEqual(coordinator.project.captions, cues)
            XCTAssertFalse(coordinator.isGeneratingCaptions)
            XCTAssertFalse(coordinator.canUndo)
        }
    }

    func testClosingTheEditorStopsGenerating() async throws {
        let coordinator = makeCoordinator()
        coordinator.captionGenerator = { _, _, _, _, _ in
            try await Task.sleep(for: .seconds(60))
            return []
        }
        let generation = Task { await coordinator.generateCaptions() }
        while !coordinator.isGeneratingCaptions { await Task.yield() }
        XCTAssertFalse(coordinator.canGenerateCaptions)
        coordinator.closeEditor()
        await generation.value
        XCTAssertFalse(coordinator.isGeneratingCaptions)
        XCTAssertNil(coordinator.captionStatusMessage)
    }

    func testNoLanguageOrExportPreventsGeneration() async {
        let coordinator = makeCoordinator()
        coordinator.captionGenerator = { _, _, _, _, _ in
            XCTFail("Recognition should not start")
            return []
        }
        coordinator.isExporting = true
        XCTAssertFalse(coordinator.canGenerateCaptions)
        await coordinator.generateCaptions()
        coordinator.isExporting = false
        coordinator.captionLanguages = CaptionLanguages(supported: [], preferences: ["en"])
        XCTAssertFalse(coordinator.canGenerateCaptions)
        await coordinator.generateCaptions()
    }

    func testCancelDuringModelDownloadPreservesCaptionsAndClearsFeedback() async {
        let coordinator = makeCoordinator(captions: cues)
        let progress = Progress(totalUnitCount: 100)
        coordinator.captionGenerator = { _, _, locale, _, report in
            await report(.downloading(locale, progress))
            try await Task.sleep(for: .seconds(60))
            return []
        }
        let generation = Task { await coordinator.generateCaptions() }
        defer { generation.cancel(); coordinator.cancelCaptionGeneration() }
        let deadline = ContinuousClock.now + .seconds(2)
        while ContinuousClock.now < deadline {
            if case .downloading = coordinator.captionPhase { break }
            await Task.yield()
        }
        guard case .downloading(_, let observed) = coordinator.captionPhase else {
            return XCTFail("Missing download progress")
        }
        XCTAssertTrue(observed === progress)
        XCTAssertFalse(coordinator.canGenerateCaptions)
        coordinator.cancelCaptionGeneration()
        await generation.value
        XCTAssertNil(coordinator.captionPhase)
        XCTAssertNil(coordinator.captionStatusMessage)
        XCTAssertEqual(coordinator.project.captions, cues)
        XCTAssertTrue(coordinator.canGenerateCaptions)
    }

    func testCancelImmediatelyAllowsRestartAndIgnoresLateProgressResultsAndErrors() async {
        for fail in [false, true] {
            let coordinator = makeCoordinator(captions: cues)
            let old = AsyncStream<Void>.makeStream()
            let new = AsyncStream<Void>.makeStream()
            let fresh = [CaptionCue(startTime: 0, endTime: 1, text: "New")]
            coordinator.captionGenerator = { _, _, locale, _, report in
                await report(.downloading(locale, Progress(totalUnitCount: 100)))
                // Simulate a system operation that ignores cancellation until explicitly released.
                await Task.detached { for await _ in old.stream {} }.value
                await report(.downloading(locale, Progress(totalUnitCount: 100)))
                if fail { throw SpeechCaptionError.downloadFailed }
                return [CaptionCue(startTime: 1, endTime: 2, text: "Stale")]
            }
            let first = Task { await coordinator.generateCaptions() }
            defer { old.continuation.finish(); new.continuation.finish() }
            let deadline = ContinuousClock.now + .seconds(2)
            while ContinuousClock.now < deadline {
                if case .downloading = coordinator.captionPhase { break }
                await Task.yield()
            }
            guard case .downloading = coordinator.captionPhase else { return XCTFail("Download did not start") }
            coordinator.cancelCaptionGeneration()
            XCTAssertNil(coordinator.captionPhase)
            guard coordinator.canGenerateCaptions else { return XCTFail("Cancel must release the controls immediately") }
            coordinator.captionGenerator = { _, _, _, _, _ in
                for await _ in new.stream {}
                return fresh
            }
            let second = Task { await coordinator.generateCaptions() }
            while !coordinator.isGeneratingCaptions && ContinuousClock.now < deadline { await Task.yield() }
            old.continuation.finish()
            await first.value
            guard case .generating = coordinator.captionPhase else { return XCTFail("Old task changed the new phase") }
            XCTAssertEqual(coordinator.project.captions, cues)
            XCTAssertNil(coordinator.captionStatusMessage)
            new.continuation.finish()
            await second.value
            XCTAssertEqual(coordinator.project.captions, fresh)
            XCTAssertNil(coordinator.captionPhase)
        }
    }

    func testMutedRecordingsHaveNothingToGenerateFrom() {
        let coordinator = makeCoordinator()
        XCTAssertTrue(coordinator.canGenerateCaptions)
        coordinator.setAudioTrackMuted(id: 0, isMuted: true)
        XCTAssertFalse(coordinator.canGenerateCaptions)
    }

    // MARK: - Editing

    func testImportReplacesCaptionsInOneUndoStep() throws {
        let coordinator = makeCoordinator(captions: cues)
        coordinator.setCaptionsEnabled(false)
        let before = coordinator.project

        XCTAssertEqual(try coordinator.importSubtitles(from: write(Self.srt, as: "a.srt")), 2)
        XCTAssertEqual(coordinator.project.captions.map(\.text), ["Hello", "Second\n第二行"])
        XCTAssertTrue(coordinator.project.captionStyle.enabled)
        XCTAssertTrue(coordinator.hasCompositingEffects)
        let imported = coordinator.project

        coordinator.undo()
        XCTAssertEqual(coordinator.project, before)
        coordinator.redo()
        XCTAssertEqual(coordinator.project, imported)
    }

    func testImportReadsOtherEncodings() throws {
        let coordinator = makeCoordinator()
        XCTAssertEqual(try coordinator.importSubtitles(from: write(Self.srt, as: "b.srt", encoding: .utf16)), 2)
        XCTAssertEqual(coordinator.project.captions.last?.text, "Second\n第二行")
    }

    func testUnusableFilesChangeNothing() throws {
        let coordinator = makeCoordinator(captions: cues)
        for url in [try write("Not subtitles", as: "c.srt"), dir.appendingPathComponent("missing.srt")] {
            XCTAssertThrowsError(try coordinator.importSubtitles(from: url))
            XCTAssertNotNil(coordinator.captionStatusMessage)
            XCTAssertEqual(coordinator.project.captions, cues)
        }
        XCTAssertFalse(coordinator.canUndo)
        try coordinator.importSubtitles(from: write(Self.srt, as: "d.srt"))
        XCTAssertNil(coordinator.captionStatusMessage)
    }

    func testEveryEditIsItsOwnUndoStep() {
        let coordinator = makeCoordinator(captions: cues)
        let edits: [(EditorCoordinator) -> Void] = [
            { $0.setCaptionPosition(.top) },
            { $0.setCaptionSize(.large) },
            { $0.setCaptionAppearance(.outline) },
            { [cues] in $0.updateCaptionText(id: cues[0].id, text: "Uno") },
            { [cues] in $0.updateCaptionText(id: cues[0].id, text: "Eins") },
            { [cues] in $0.deleteCaption(id: cues[1].id) },
            { $0.setCaptionsEnabled(false) },
            { $0.clearCaptions() },
        ]
        var states = [coordinator.project]
        for edit in edits {
            edit(coordinator)
            XCTAssertNotEqual(coordinator.project, states.last)
            states.append(coordinator.project)
        }
        XCTAssertEqual(states[5].captions.map(\.text), ["Eins", "Two"])
        XCTAssertEqual(states[6].captions.map(\.text), ["Eins"])
        XCTAssertTrue(coordinator.project.captions.isEmpty)
        XCTAssertFalse(coordinator.hasCompositingEffects)

        for state in states.dropLast().reversed() {
            coordinator.undo()
            XCTAssertEqual(coordinator.project, state)
        }
        XCTAssertFalse(coordinator.canUndo)
        for state in states.dropFirst() {
            coordinator.redo()
            XCTAssertEqual(coordinator.project, state)
        }
        XCTAssertFalse(coordinator.canRedo)
    }

    func testTypingInOneCaptionIsASingleUndoStep() {
        let coordinator = makeCoordinator(captions: cues)
        func type(_ text: String, in cue: CaptionCue) {
            coordinator.beginEditTransaction(for: .captionText(cue.id))
            coordinator.updateCaptionText(id: cue.id, text: text)
        }
        for text in ["One!", "One!!", "One!!!"] { type(text, in: cues[0]) }
        for text in ["Two?", "Two??"] { type(text, in: cues[1]) }
        coordinator.endEditTransaction()

        coordinator.undo()
        XCTAssertEqual(coordinator.project.captions.map(\.text), ["One!!!", "Two"])
        coordinator.undo()
        XCTAssertEqual(coordinator.project.captions, cues)
        XCTAssertFalse(coordinator.canUndo)
    }

    /// Space plays and pauses, which mustn't happen while it is typed in a caption.
    func testSpaceCanBeTypedInACaption() throws {
        let coordinator = makeCoordinator(captions: cues)
        let window = RecordingEditorWindow(coordinator: coordinator)
        defer { window.close() }
        let space = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
            context: nil, characters: " ", charactersIgnoringModifiers: " ", isARepeat: false, keyCode: 49
        ))
        window.showCentered()
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
        XCTAssertFalse(window.firstResponder is NSTextView, "Opening the editor must not start typing in a caption")
        XCTAssertTrue(window.performKeyEquivalent(with: space))

        let text = NSTextView(frame: NSRect(x: 0, y: 0, width: 50, height: 20))
        window.contentView?.addSubview(text)
        XCTAssertTrue(window.makeFirstResponder(text))
        XCTAssertFalse(window.performKeyEquivalent(with: space))
    }

    // MARK: - Saving

    func testExportedTimesFollowCutsAndSpeed() throws {
        let coordinator = makeCoordinator(captions: [
            CaptionCue(startTime: 1, endTime: 1.5, text: "Before"),
            CaptionCue(startTime: 2.2, endTime: 2.8, text: "Cut out"),
            CaptionCue(startTime: 1.5, endTime: 3.5, text: "Across"),
            CaptionCue(startTime: 4, endTime: 8, text: "Fast"),
        ])
        coordinator.addTrimRegion(start: 2, end: 3)
        coordinator.addSpeedSegment(at: 5)
        let speed = try XCTUnwrap(coordinator.selectedEffectSegment)
        XCTAssertEqual([speed.startTime, speed.endTime], [5, 8])
        coordinator.updateSpeedRate(id: speed.id, rate: 2)

        let url = dir.appendingPathComponent("out.srt")
        try coordinator.exportSubtitles(to: url, format: .srt)
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), """
        1
        00:00:01,000 --> 00:00:01,500
        Before

        2
        00:00:01,500 --> 00:00:02,500
        Across

        3
        00:00:03,000 --> 00:00:05,500
        Fast


        """)
        // The project itself keeps the source's times.
        XCTAssertEqual(coordinator.project.captions.count, 4)
    }

    func testBundlesKeepCaptionsAndTheirStyle() throws {
        let coordinator = makeCoordinator(captions: cues)
        let style = CaptionStyle(enabled: false, position: .top, size: .small, appearance: .light)
        coordinator.setCaptionPosition(.top)
        coordinator.setCaptionSize(.small)
        coordinator.setCaptionAppearance(.light)
        let bundle = dir.appendingPathComponent("Captions.capso")
        try coordinator.saveProjectBundle(to: bundle)
        coordinator.setCaptionsEnabled(false)
        coordinator.updateCaptionText(id: cues[0].id, text: "One\n一")
        XCTAssertTrue(coordinator.saveCurrentProjectInPlace())

        let reopened = try CapsoProjectBundle.loadBundle(at: bundle).project
        XCTAssertEqual(reopened.captions, coordinator.project.captions)
        XCTAssertEqual(reopened.captions.map(\.text), ["One\n一", "Two"])
        XCTAssertEqual(reopened.captionStyle, style)
    }

    func testEditorReturnsToTheFrontAfterExporting() throws {
        let coordinator = makeCoordinator(captions: cues)
        var restored = 0
        coordinator.onRestoreFocus = { restored += 1 }
        let url = dir.appendingPathComponent("panel.srt")
        for choice in [nil, url] {
            coordinator.presentExportSubtitlesPanel(using: SavePanelPresentation(
                schedule: { $0() }, chooseURL: { _ in choice }
            ))
        }
        XCTAssertEqual(restored, 2)
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
    }
}
