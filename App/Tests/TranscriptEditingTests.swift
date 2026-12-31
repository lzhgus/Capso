import AVFoundation
import EditorKit
import Observation
import XCTest
@testable import Capso

@MainActor
final class TranscriptEditingTests: XCTestCase {
    @available(macOS 26, *)
    func testIndependentGenerationAndUndo() async throws {
        let project = RecordingProject(
            sourceVideoURL: URL(fileURLWithPath: "test.mov"), videoDuration: 4, videoSize: .zero, recordingAreaSize: .zero,
            audioTracks: [AudioTrackMix(id: 0, label: "Audio")]
        )
        let editor = EditorCoordinator(project: project, outputFormat: .mp4)
        editor.captionLanguages = CaptionLanguages(supported: [Locale(identifier: "en_US")],
                                                   preferences: ["en"], engine: .transcriber)
        let words = try XCTUnwrap(Transcript(locale: "en-US", trackIDs: [0], texts: ["one"], times: [0, 1]))
        editor.transcriptGenerator = { _, _, _, _, _ in words }
        editor.captionGenerator = { _, _, _, _, _ in [.init(startTime: 0, endTime: 1, text: "One.")] }
        await editor.generateCaptions()
        XCTAssertNil(editor.project.transcript)
        XCTAssertEqual(editor.project.captions.map(\.text), ["One."])
        editor.setCaptionsEnabled(false)
        let before = editor.project
        await editor.generateTranscript()
        XCTAssertEqual(editor.project.captions, before.captions)
        XCTAssertEqual(editor.project.captionStyle, before.captionStyle)
        XCTAssertEqual(editor.project.transcript, words)
        editor.undo()
        XCTAssertEqual(editor.project, before)
        await editor.generateTranscript()
        await editor.generateCaptions()
        XCTAssertEqual(editor.project.transcript, words)
        let both = editor.project
        editor.transcriptGenerator = { _, _, _, _, _ in throw SpeechCaptionError.noSpeech }
        await editor.generateTranscript()
        XCTAssertEqual(editor.project, both)
        XCTAssertNotNil(editor.captionStatusMessage)
        editor.transcriptGenerator = { _, _, _, _, _ in
            try await Task.sleep(for: .seconds(10))
            return words
        }
        let task = Task { await editor.generateTranscript() }
        for _ in 0..<100 where !editor.isGeneratingCaptions { await Task.yield() }
        XCTAssertTrue(editor.isGeneratingCaptions)
        editor.cancelCaptionGeneration()
        await task.value
        XCTAssertFalse(editor.isGeneratingCaptions)
        XCTAssertNil(editor.captionStatusMessage)
        XCTAssertEqual(editor.project, both)
    }

    @available(macOS 26, *)
    func testMixedTrackIDsAndUnchangedCaptionTiming() async throws {
        let source = try await DualAudioFixture.make(
            durationSeconds: 3, audio: { @Sendable track, time in
                track == 0 || time < 0.72 ? Float(sin(2 * .pi * 440 * time)) * 0.5 : 0
            }
        )
        defer { try? FileManager.default.removeItem(at: source) }
        let tracks = [AudioTrackMix(id: 0, label: "", isMuted: true)]
        let mix = try await SpeechCaptionGenerator.makeMix(of: source, audioTracks: tracks)
        defer { try? FileManager.default.removeItem(at: mix.url) }
        XCTAssertEqual(mix.trackIDs, [1])
        let pauses = try SpeechCaptionGenerator.detectPauses(in: mix.url)
        XCTAssertEqual(try XCTUnwrap(pauses.last).start, 0.72, accuracy: 0.08)
        let original: [SpeechCaptionGenerator.Word] = [("甲", 0, 0.2), ("乙。", 0.2, 0.4), ("丙", 2, 0.2)]
        let words = try await SpeechCaptionGenerator.transcribeMix(
            of: source, audioTracks: tracks, prepare: { @Sendable in () },
            transcribe: { @Sendable _, _ in original }
        )
        let locale = Locale(identifier: "zh_CN")
        let result = SpeechCaptionGenerator.buildCues(from: words, locale: locale)
        let legacy = SpeechCaptionGenerator.buildCues(from: original, locale: locale)
        XCTAssertEqual(result.map(\.text), legacy.map(\.text))
        XCTAssertEqual(result.map(\.startTime), legacy.map(\.startTime))
        XCTAssertEqual(result.map(\.endTime), legacy.map(\.endTime))
    }

    func testInvalidRecognitionTimingStillGeneratesCaptions() {
        let cues = SpeechCaptionGenerator.buildCues(from: [("Hello", 0.2, -0.01)], locale: Locale(identifier: "en"))
        XCTAssertEqual(cues.map(\.text), ["Hello"])
    }

    @available(macOS 26, *)
    func testNativeTokenBoundaries() {
        XCTAssertTrue(SpeechCaptionGenerator.insideTokens(in: "电脑", locale: Locale(identifier: "zh_CN")).contains(1))
        let english = SpeechCaptionGenerator.insideTokens(in: "one two", locale: Locale(identifier: "en_US"))
        XCTAssertEqual(english, [1, 2, 5, 6])
    }

    private func tone(rate: Int, hardEdge: Bool = false) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".caf")
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: Double(rate), channels: 2))
        let file = try AVAudioFile(forWriting: url, settings: format.settings)
        let frames = AVAudioFrameCount(rate * 3)
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames))
        buffer.frameLength = frames
        let channels = try XCTUnwrap(buffer.floatChannelData)
        // Offset the discontinuity from a frame boundary to isolate the
        // filter transient in the adjacent non-silent frame.
        let margin = hardEdge ? 0 : rate / 200
        let mute = (rate - margin)..<(2 * rate + margin)
        for i in 0..<Int(frames) {
            let sample = Float(sin(2 * .pi * 440 * Double(i) / Double(rate))) * 0.5
            channels[0][i] = sample
            channels[1][i] = mute.contains(i) ? -sample : sample
        }
        try file.write(from: buffer)
        return url
    }

    @available(macOS 26, *)
    func testResamplingAveragingAndPaddingAcrossChunks() throws {
        for rate in [44100, 48000] {
            let url = try tone(rate: rate)
            defer { try? FileManager.default.removeItem(at: url) }
            let pauses = try SpeechCaptionGenerator.detectPauses(in: url)
            XCTAssertEqual(pauses, [.init(start: 1, end: 2)])
            let hard = try tone(rate: rate, hardEdge: true)
            defer { try? FileManager.default.removeItem(at: hard) }
            let edge = try SpeechCaptionGenerator.detectPauses(in: hard)
            // A hard transition on the grid can affect one frame at each edge.
            XCTAssertEqual(edge.count, 1)
            XCTAssertLessThanOrEqual(abs(Int((try XCTUnwrap(edge.first).start * 100).rounded()) - 100), 1)
            XCTAssertLessThanOrEqual(abs(Int((try XCTUnwrap(edge.first).end * 100).rounded()) - 200), 1)
            func samples(_ offsets: [Int]) throws -> [Float] {
                let source = try TranscriptAudio(url, insertingAt: offsets)
                var result: [Float] = []
                while let buffer = try source.read(12000) {
                    let channels = try XCTUnwrap(buffer.floatChannelData)
                    result += UnsafeBufferPointer(start: channels[0], count: Int(buffer.frameLength))
                }
                return result
            }
            let plain = try samples([])
            let padded = try samples([12000, 98003])
            XCTAssertEqual(plain.count, 144000)
            var expected = plain
            for index in [98003, 12000] {
                expected.insert(contentsOf: repeatElement(0, count: 38400), at: index)
            }
            XCTAssertEqual(padded.count, 220800)
            XCTAssertTrue(padded.elementsEqual(expected))
        }
    }

    func testRandomCutsWithIndependentCaptionTiming() throws {
        let words = (0..<12).map { String(format: "w%02d", $0) }
        var captions = words
        captions[5] = "v05"
        let cues = stride(from: 0, to: 12, by: 4).map { i in
            CaptionCue(startTime: Double(i), endTime: Double(i + 4),
                       text: captions[i..<(i + 4)].joined(separator: " "))
        }
        let url = URL(fileURLWithPath: "test.mov")
        var seed: UInt64 = 493
        for delta in [-0.06, 0.06] {
            let times = words.indices.flatMap { i in [max(0, Double(i) + delta), Double(i) + 0.8 + delta] }
            var project = RecordingProject(
                sourceVideoURL: url, videoDuration: 12, videoSize: .zero, recordingAreaSize: .zero,
                transcript: Transcript(locale: "en", trackIDs: [0], texts: words, times: times), captions: cues
            )
            project.captionStyle.enabled = true
            for _ in 0..<50 {
                seed = seed &* 6364136223846793005 &+ 1
                let removed = words.indices.filter { seed >> ($0 + 24) & 1 == 1 }
                project.trimRegions = removed.map { TrimRegion(startTime: Double($0), endTime: Double($0 + 1)) }
                let visible = project.visibleCaptions
                let worker = CompositionWorker(project: project, visibleCaptions: visible, telemetry: nil,
                                               quality: "maximum", codec: "h264", destination: url, background: false)
                let srt = SubtitleFileCodec.serialize(
                    SubtitleFileCodec.remapForExport(visible, speedMap: project.speedMap), format: .srt
                )
                let expected = words.indices.filter { !removed.contains($0) }.map { captions[$0] }
                for output in [visible, worker.project.captions, SubtitleFileCodec.parse(srt)] {
                    XCTAssertEqual(output.flatMap { $0.text.components(separatedBy: " ") }, expected)
                }
            }
        }
    }

    func testBatchIsAtomicAndUndoesTogether() throws {
        let project = RecordingProject(
            sourceVideoURL: URL(fileURLWithPath: "test.mov"), videoDuration: 4, videoSize: .zero, recordingAreaSize: .zero,
            transcript: Transcript(locale: "en", trackIDs: [0], texts: ["one", "two"], times: [0, 1, 1, 2]),
            captions: [CaptionCue(startTime: 0, endTime: 2, text: "one two")]
        )
        let editor = EditorCoordinator(project: project, outputFormat: .mp4)
        let edit = TranscriptEdit.cut([.init(start: 0, end: 1)])
        XCTAssertThrowsError(try editor.applyTranscriptEdits([edit, .setText(2, "")]))
        XCTAssertFalse(editor.canUndo)
        try editor.applyTranscriptEdits([edit, .setText(1, "three")])
        XCTAssertEqual(editor.project.captions.first?.text, "one three")
        XCTAssertEqual(editor.currentTime, 1)
        editor.undo()
        XCTAssertEqual(editor.project, project)
        XCTAssertFalse(editor.canUndo)
        try editor.applyTranscriptEdits([edit])
        editor.undo()
        XCTAssertEqual(editor.project, project)
    }

    func testVisibilityCacheSubtitleAndWorkerPrivacy() throws {
        let project = RecordingProject(
            sourceVideoURL: URL(fileURLWithPath: "test.mov"), videoDuration: 5, videoSize: .zero, recordingAreaSize: .zero,
            transcript: Transcript(locale: "en", trackIDs: [0], texts: ["first", "private", "last"], times: [0, 1, 1, 4, 4, 5]),
            captions: [CaptionCue(startTime: 0, endTime: 5, text: "first private last")]
        )
        let editor = EditorCoordinator(project: project, outputFormat: .mp4)
        editor.addSpeedSegment(at: 1)
        let id = try XCTUnwrap(editor.selectedEffectSegmentID)
        editor.updateSpeedMuteAudio(id: id, muteAudio: true)
        let visible = editor.captionTimeline.cues
        XCTAssertEqual(visible.map(\.text), ["first last"])
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        try editor.exportSubtitles(to: url, format: .srt)
        XCTAssertEqual(SubtitleFileCodec.parse(try String(contentsOf: url, encoding: .utf8)).map(\.text), ["first last"])
        let worker = CompositionWorker(project: editor.project, visibleCaptions: visible, telemetry: nil,
                                       quality: "maximum", codec: "h264", destination: url, background: false)
        XCTAssertNil(worker.project.transcript)
        XCTAssertFalse(String(decoding: try JSONEncoder().encode(worker), as: UTF8.self).contains("private last"))
        XCTAssertEqual(worker.project.captions, visible)
        editor.undo()
        XCTAssertEqual(editor.captionTimeline.cues, project.captions)
        editor.addTrimRegion(start: 1, end: 4)
        XCTAssertEqual(editor.captionTimeline.cues, visible)
        editor.undo()
        XCTAssertEqual(editor.captionTimeline.cues, project.captions)
    }

    func testAuditionSkipsShortAndLongCutsAndStopsInEditedTime() async throws {
        if #available(macOS 26, *) { try await checkAudition(forceSource: false) }
        try await checkAudition(forceSource: true)
    }

    private func checkAudition(forceSource: Bool) async throws {
        let source = try await DualAudioFixture.make(
            audioTrackCount: 1, durationSeconds: 5, maxKeyFrameInterval: 60,
            audio: { @Sendable _, time in
                let removed = (1.4..<1.43).contains(time) || (2..<2.6).contains(time)
                return 0.1 * Float(sin(2 * .pi * (removed ? 3600 : 440) * time))
            }
        )
        defer { try? FileManager.default.removeItem(at: source) }
        let cut = TrimRegion(startTime: 2, endTime: 2.6)
        let size = CGSize(width: 160, height: 120)
        let editor = EditorCoordinator(project: RecordingProject(
            sourceVideoURL: source, videoDuration: 5, videoSize: size, recordingAreaSize: size, trimRegions: [cut]
        ), outputFormat: .mp4, forceSourcePlayback: forceSource)
        // Exercise a cut ending just above a representable player time.
        editor.addTrimRegion(start: 1.4, end: 1.43.nextUp)
        defer { editor.closeEditor() }
        try await waitForPlayback { editor.playerItem.status == .readyToPlay }
        editor.auditionSeam(cut)
        // resumePlayback sets source time before publishing isPlaying. Read it
        // synchronously at that transition, before a delayed poll can miss it.
        let started = expectation(description: "audition started")
        withObservationTracking {
            _ = editor.isPlaying
        } onChange: {
            MainActor.assumeIsolated {
                XCTAssertEqual(editor.currentTime, 0.47, accuracy: 0.08)
                started.fulfill()
            }
        }
        await fulfillment(of: [started], timeout: 20)
        var observed: [Double] = []
        try await waitForPlayback {
            if editor.isPlaying { observed.append(editor.currentTime) }
            return !editor.isPlaying
        }
        XCTAssertTrue(editor.playerItem.asset is AVURLAsset)
        XCTAssertTrue(observed.contains { (2.6..<3).contains($0) })
        XCTAssertFalse(observed.contains { (1.4..<1.43).contains($0) || (2..<2.6).contains($0) })
        XCTAssertFalse(editor.isPlaying)
        XCTAssertEqual(editor.currentTime, 4.1, accuracy: 0.01)
    }

    func testPreviewGateUsesSourceRangesAndLeavesInvalidTimesUntouched() {
        let cuts = [TrimRegion.TimeRange(start: 1, end: 1.03), .init(start: 1.03, end: 1.05)]
        func gated(_ start: Double, _ duration: Double, channels: Int = 1) -> [Float] {
            var samples = [Float](repeating: 1, count: 100 * channels)
            let source = CMTimeRange(start: CMTime(seconds: start, preferredTimescale: 48_000),
                                     duration: CMTime(seconds: duration, preferredTimescale: 48_000))
            cuts.withUnsafeBufferPointer { regions in
                samples.withUnsafeMutableBufferPointer {
                    AudioGainTap.silenceCuts(in: $0, channels: channels, frames: 100, source: source, cuts: regions)
                }
            }
            return samples
        }
        let stereo = gated(0.98, 0.1, channels: 2)
        XCTAssertTrue(stereo[40..<140].allSatisfy { $0 == 0 })
        XCTAssertEqual(stereo[34], 0.4, accuracy: 0.001)
        XCTAssertEqual(stereo[145], 0.4, accuracy: 0.001)
        XCTAssertTrue(gated(3, 0.1).allSatisfy { $0 == 1 })
        XCTAssertTrue(gated(0.98, 0.2)[10..<35].allSatisfy { $0 == 0 })
        XCTAssertTrue(gated(1, 0).allSatisfy { $0 == 1 })
        XCTAssertTrue(gated(.nan, 0.1).allSatisfy { $0 == 1 })
    }

    func testPlaybackReplacesCutSnapshotOnUndoAtDoubleSpeed() async throws {
        if #available(macOS 26, *) { try await checkUndo(forceSource: false) }
        try await checkUndo(forceSource: true)
    }

    private func checkUndo(forceSource: Bool) async throws {
        let source = try await DualAudioFixture.make(audioTrackCount: 1, durationSeconds: 6, audio: { @Sendable _, time in
            let removed = (1..<1.03).contains(time) || (2..<2.6).contains(time) || (5..<5.4).contains(time)
            let frequency = removed ? 3600.0 : ((4..<4.5).contains(time) ? 1700.0 : 440.0)
            return 0.1 * Float(sin(2 * .pi * frequency * time))
        })
        defer { try? FileManager.default.removeItem(at: source) }
        let size = CGSize(width: 160, height: 120)
        let editor = EditorCoordinator(project: RecordingProject(
            sourceVideoURL: source, videoDuration: 6, videoSize: size, recordingAreaSize: size,
            trimRegions: [.init(startTime: 1, endTime: 1.03), .init(startTime: 2, endTime: 2.2),
                          .init(startTime: 2.2, endTime: 2.6), .init(startTime: 5, endTime: 5.4)]
        ), outputFormat: .mp4, forceSourcePlayback: forceSource)
        editor.addSpeedSegment(at: 0)
        editor.addTrimRegion(start: 4, end: 4.5)
        for _ in 0..<500 where editor.playerItem.status != .readyToPlay || editor.project.audioTracks.isEmpty {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertNil(editor.playerItem.audioMix)
        editor.play()
        for _ in 0..<800 where editor.currentTime < 0.3 { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(editor.player.rate, 2)
        let previous = try XCTUnwrap(editor.playerItem.audioMix?.inputParameters.first)
        XCTAssertEqual(previous.audioTapProcessor != nil, forceSource)
        if !forceSource { XCTAssertEqual((editor.playerItem as? EditedPlayback)?.seams.count, 4) }
        editor.undo()
        XCTAssertTrue(editor.isPlaying)
        let replacement = try XCTUnwrap(editor.playerItem.audioMix?.inputParameters.first)
        XCTAssertFalse(previous === replacement)
        if forceSource {
            XCTAssertTrue(editor.playerItem.asset is AVURLAsset)
            XCTAssertNotNil(replacement.audioTapProcessor)
        } else {
            XCTAssertNil(replacement.audioTapProcessor)
            XCTAssertEqual((editor.playerItem as? EditedPlayback)?.seams.count, 3)
            assertRamp(replacement, at: 0.998, from: 1, to: 0, duration: 0.005)
        }
        for _ in 0..<1400 where editor.isPlaying { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(editor.currentTime, 6, accuracy: 0.04)
        XCTAssertNil(editor.playerItem.audioMix)
    }

    private func assertRamp(
        _ parameters: AVAudioMixInputParameters, at time: Double, from: Float, to: Float, duration: Double
    ) {
        var start: Float = -1, end: Float = -1
        var range = CMTimeRange.invalid
        XCTAssertTrue(parameters.getVolumeRamp(
            for: CMTime(seconds: time, preferredTimescale: 60_000),
            startVolume: &start, endVolume: &end, timeRange: &range
        ))
        XCTAssertEqual(start, from, accuracy: 0.0001)
        XCTAssertEqual(end, to, accuracy: 0.0001)
        XCTAssertEqual(range.duration.seconds, duration, accuracy: 0.00002)
    }

    func testSeamRampsRespectVolumeShortSegmentsAndNormalization() async throws {
        guard #available(macOS 26, *) else { throw XCTSkip("Requires composition playback") }
        let source = try await DualAudioFixture.make(audioTrackCount: 1, durationSeconds: 4, audio: { @Sendable _, time in
            Float(sin(time * .pi * 880)) * 0.08
        })
        defer { try? FileManager.default.removeItem(at: source) }
        let editor = makePlayer(source, cuts: [.init(startTime: 1, endTime: 1.5),
                                               .init(startTime: 1.506, endTime: 2)])
        defer { editor.closeEditor() }
        try await waitForPlayback { editor.playerItem is EditedPlayback && !editor.project.audioTracks.isEmpty }
        editor.setAudioTrackVolume(id: 0, volume: 0.5)
        let params = try XCTUnwrap(editor.playerItem.audioMix?.inputParameters.first)
        XCTAssertNil(params.audioTapProcessor)
        let item = try XCTUnwrap(editor.playerItem as? EditedPlayback)
        let first = try XCTUnwrap(item.seams.first).start
        let second = try XCTUnwrap(item.seams.last).start
        XCTAssertEqual(item.seams.count, 2)
        let half = (second - first) / 2
        assertRamp(params, at: first - 0.002, from: 0.5, to: 0, duration: 0.005)
        assertRamp(params, at: first + 0.001, from: 0, to: 0.5, duration: half)
        assertRamp(params, at: second - 0.001, from: 0.5, to: 0, duration: half)
        assertRamp(params, at: second + 0.002, from: 0, to: 0.5, duration: 0.005)

        editor.setNormalizeAudio(true)
        try await waitForPlayback { !editor.isAnalyzingNormalization }
        let normalized = try XCTUnwrap(editor.playerItem.audioMix?.inputParameters.first)
        XCTAssertNotNil(normalized.audioTapProcessor)
        var start: Float = -1, end: Float = -1
        var range = CMTimeRange.invalid
        _ = normalized.getVolumeRamp(for: CMTime(seconds: first, preferredTimescale: 60000),
                                     startVolume: &start, endVolume: &end, timeRange: &range)
        XCTAssertEqual(start, 1)
        XCTAssertEqual(end, 1)
    }

    func testIdlePreparationPreservesPositionAndYieldsToScrubbingAndTrimEdits() async throws {
        guard #available(macOS 26, *) else { throw XCTSkip("Requires composition playback") }
        let source = try await DualAudioFixture.make(durationSeconds: 4)
        defer { try? FileManager.default.removeItem(at: source) }
        let cut = TrimRegion(startTime: 0.5, endTime: 1)
        let editor = makePlayer(source)
        defer { editor.closeEditor() }
        let original = editor.playerItem
        editor.seek(to: 1.5)
        editor.mutateProject { $0.trimRegions.append(cut) }
        try await waitForPlayback {
            editor.playerItem is EditedPlayback && abs(editor.player.currentTime().seconds - 1) < 0.001
        }
        XCTAssertEqual(editor.currentTime, 1.5)
        XCTAssertFalse(editor.isPlaying)
        for time in [1.2, 0.25, 0.8, 2.5] {
            editor.seek(to: time)
            XCTAssertTrue(editor.playerItem === original)
            XCTAssertEqual(editor.currentTime, time == 0.8 ? 1 : time)
        }
        editor.beginEditTransaction()
        editor.endEditTransaction()
        try await assertStaysOnSource(editor, original, at: 2.5)
        editor.beginEditTransaction()
        editor.resizeCutRegion(id: cut.id, newEnd: 1.5)
        try await assertStaysOnSource(editor, original, at: 2.5)
        editor.endEditTransaction()
        try await waitForPlayback {
            editor.playerItem is EditedPlayback && abs(editor.player.currentTime().seconds - 1.5) < 0.001
        }
        editor.undo()
        XCTAssertTrue(editor.playerItem === original)
        try await waitForPlayback {
            editor.playerItem is EditedPlayback && abs(editor.player.currentTime().seconds - 2) < 0.001
        }
        let prepared = editor.playerItem
        try await waitForPlayback { prepared.status == .readyToPlay && !editor.player.isSwitchingItem }
        editor.play()
        try await waitForPlayback { editor.isPlaying && editor.currentTime > 2.55 }
        XCTAssertTrue(editor.playerItem === prepared)
        editor.pause()
        XCTAssertTrue(editor.playerItem === original)
        editor.removeTrimRegion(id: cut.id)
        try await assertStaysOnSource(editor, original)
        XCTAssertNil(original.audioMix)
    }

    private func makePlayer(_ source: URL, cuts: [TrimRegion] = []) -> EditorCoordinator {
        let size = CGSize(width: 160, height: 120)
        return EditorCoordinator(project: RecordingProject(
            sourceVideoURL: source, videoDuration: 4, videoSize: size, recordingAreaSize: size, trimRegions: cuts
        ), outputFormat: .mp4)
    }

    private func assertStaysOnSource(
        _ editor: EditorCoordinator, _ original: AVPlayerItem, at time: Double? = nil
    ) async throws {
        XCTAssertTrue(editor.playerItem === original)
        // Catch even a transient swap across the idle preparation debounce.
        // Seek completion is checked separately and has no subsecond deadline.
        let swap = expectation(description: "unexpected idle item swap")
        swap.isInverted = true
        let observation = editor.player.observe(\.currentItem) { _, _ in swap.fulfill() }
        defer { observation.invalidate() }
        try await waitForPlayback {
            guard !editor.player.isSwitchingItem else { return false }
            guard let time else { return true }
            return abs(editor.player.currentTime().seconds - time) < 0.001
        }
        await fulfillment(of: [swap], timeout: 0.5)
        if let time { XCTAssertEqual(editor.player.currentTime().seconds, time, accuracy: 0.001) }
        XCTAssertTrue(editor.playerItem === original)
    }

    private func waitForPlayback(
        file: StaticString = #filePath, line: UInt = #line, _ condition: () -> Bool
    ) async throws {
        let deadline = ContinuousClock.now + .seconds(20)
        while !condition() {
            guard ContinuousClock.now < deadline else {
                XCTFail("Playback did not reach the expected state", file: file, line: line)
                return
            }
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    func testSourceItemSurvivesEdgeTrimsAndInterruptedStart() async throws {
        let source = try await DualAudioFixture.make(durationSeconds: 4)
        defer { try? FileManager.default.removeItem(at: source) }
        let editor = makePlayer(source)
        let original = editor.playerItem
        for cutEdges in [false, true] {
            if cutEdges {
                editor.setHeadTrim(to: 0.1)
                editor.setTailTrim(to: 3.5)
            }
            editor.play()
            editor.seek(to: 1.2)
            try await waitForPlayback { editor.isPlaying && editor.currentTime >= 1.2 }
            XCTAssertTrue(editor.player.currentItem === original)
            XCTAssertTrue(original.asset is AVURLAsset)
            XCTAssertNil(original.audioMix)
            editor.pause()
            XCTAssertTrue(editor.player.currentItem === original)
        }
    }

    func testImmediatePlaybackSwapsOutputsAndPreservesSourceTimeAcrossCuts() async throws {
        guard #available(macOS 26, *) else { throw XCTSkip("Requires composition playback") }
        let source = try await DualAudioFixture.make(durationSeconds: 4)
        defer { try? FileManager.default.removeItem(at: source) }
        let editor = makePlayer(source, cuts: [.init(startTime: 0.2, endTime: 1)])
        let original = editor.playerItem
        let output = AVPlayerItemVideoOutput(pixelBufferAttributes: nil)
        original.add(output)
        editor.addSpeedSegment(at: 0)
        editor.play()
        editor.seek(to: 1.2)
        try await waitForPlayback { editor.isPlaying && editor.currentTime > 1.3 }
        let edited = try XCTUnwrap(editor.player.currentItem as? EditedPlayback)
        XCTAssertEqual(editor.player.rate, 2)
        XCTAssertTrue(original.outputs.isEmpty)
        XCTAssertTrue(edited.outputs.contains(output))
        XCTAssertEqual(editor.currentTime, editor.player.currentTime().seconds + 0.8, accuracy: 0.1)
        XCTAssertEqual(edited.audio.map(\.sourceIndex), [0, 1])
        XCTAssertEqual(edited.audioMix?.inputParameters.count, 2)
        editor.pause()
        XCTAssertTrue(editor.player.currentItem === original)
        XCTAssertTrue(original.outputs.contains(output))
        try await waitForPlayback { abs(editor.player.currentTime().seconds - editor.currentTime) < 0.01 }
        editor.play()
        try await waitForPlayback { editor.isPlaying }
        XCTAssertTrue(editor.player.currentItem === edited)
        editor.pause()
    }

    func testTailTrimDoesNotRestartSourcePlayback() async throws {
        let source = try await DualAudioFixture.make(durationSeconds: 4)
        defer { try? FileManager.default.removeItem(at: source) }
        let editor = makePlayer(source)
        defer { editor.closeEditor() }
        editor.play()
        try await waitForPlayback { editor.isPlaying && editor.currentTime > 0 }
        editor.beginEditTransaction()
        for step in 1...10 {
            editor.setTailTrim(to: 4 - Double(step) / 10)
            XCTAssertNil(editor.pendingPlay)
            XCTAssertEqual(editor.player.rate, 1)
        }
        editor.endEditTransaction()
        XCTAssertNil(editor.pendingPlay)
        XCTAssertEqual(editor.player.rate, 1)
    }

    func testDraggingFutureCutDefersReplacementUntilMouseUp() async throws {
        guard #available(macOS 26, *) else { throw XCTSkip("Requires composition playback") }
        let source = try await DualAudioFixture.make(durationSeconds: 4)
        defer { try? FileManager.default.removeItem(at: source) }
        let cut = TrimRegion(startTime: 2, endTime: 2.5)
        let editor = makePlayer(source, cuts: [cut])
        defer { editor.closeEditor() }
        editor.play()
        try await waitForPlayback { editor.isPlaying }
        let original = try XCTUnwrap(editor.playerItem as? EditedPlayback)
        editor.beginEditTransaction()
        for step in 1...5 {
            editor.moveCutRegion(id: cut.id, to: 2 + Double(step) / 10)
            editor.resizeCutRegion(id: cut.id, newEnd: 3 + Double(step) / 10)
            XCTAssertTrue(editor.playerItem === original)
            XCTAssertNil(editor.pendingPlay)
            XCTAssertEqual(editor.player.rate, 1)
        }
        editor.endEditTransaction()
        try await waitForPlayback { editor.playerItem !== original && editor.player.rate == 1 }
        XCTAssertEqual((editor.playerItem as? EditedPlayback)?.kept.last?.start, 3.5)
    }

    func testPlayAndAuditionUseLatestCutsAfterInterruptedDrag() async throws {
        let source = try await DualAudioFixture.make(durationSeconds: 4)
        defer { try? FileManager.default.removeItem(at: source) }
        let cut = TrimRegion(startTime: 1, endTime: 1.5)
        for audition in [false, true] {
            let editor = makePlayer(source, cuts: [cut])
            defer { editor.closeEditor() }
            editor.beginEditTransaction()
            editor.resizeCutRegion(id: cut.id, newEnd: 2)
            editor.resizeCutRegion(id: cut.id, newEnd: 2.5)
            // The system cancelled the drag without delivering onEnded.
            if audition {
                editor.auditionSeam(try XCTUnwrap(editor.project.trimRegions.first))
            } else {
                editor.play()
            }
            try await waitForPlayback { editor.isPlaying }
            XCTAssertFalse(editor.history.hasOpenTransaction)
            XCTAssertEqual(editor.skipTrimRegions(from: 2), 2.5)
            if #available(macOS 26, *) {
                XCTAssertEqual((editor.playerItem as? EditedPlayback)?.kept.last?.start, 2.5)
            }
            editor.pause()
            editor.undo()
            XCTAssertEqual(editor.project.trimRegions, [cut])
            XCTAssertFalse(editor.canUndo)
        }
    }

    func testPlaybackOnlyReplacesForChangesStillAhead() async throws {
        guard #available(macOS 26, *) else { throw XCTSkip("Requires composition playback") }
        let source = try await DualAudioFixture.make(durationSeconds: 4)
        defer { try? FileManager.default.removeItem(at: source) }
        let editor = makePlayer(source, cuts: [.init(startTime: 3, endTime: 3.5)])
        editor.addTrimRegion(start: 0.1, end: 0.5)
        editor.seek(to: 1)
        editor.play()
        try await waitForPlayback { editor.isPlaying }
        let item = try XCTUnwrap(editor.player.currentItem as? EditedPlayback)
        editor.undo()
        XCTAssertTrue(editor.player.currentItem === item)
        XCTAssertEqual(editor.player.rate, 1)
        editor.addTrimRegion(start: 2, end: 2.5)
        let next = try XCTUnwrap(editor.player.currentItem as? EditedPlayback)
        XCTAssertFalse(item === next)
        editor.undo()
        XCTAssertFalse(editor.player.currentItem === next)
        try await waitForPlayback { editor.player.rate == 1 }
        editor.pause()
    }

    func testFirstCutBehindPlaybackWaitsUntilRewind() async throws {
        guard #available(macOS 26, *) else { throw XCTSkip("Requires composition playback") }
        let source = try await DualAudioFixture.make(durationSeconds: 4)
        defer { try? FileManager.default.removeItem(at: source) }
        let editor = makePlayer(source)
        editor.seek(to: 1.5)
        editor.play()
        try await waitForPlayback { editor.isPlaying }
        let initial = editor.playerItem
        editor.addTrimRegion(start: 0.5, end: 1)
        XCTAssertTrue(editor.player.currentItem === initial)
        XCTAssertEqual(editor.player.rate, 1)
        editor.seek(to: 0)
        try await waitForPlayback { editor.playerItem is EditedPlayback && editor.player.rate == 1 }
        editor.pause()
    }

    func testForcedSourceNeverBuildsCompositionAndMutesFirstCutAfterRewind() async throws {
        let source = try await DualAudioFixture.make(durationSeconds: 4)
        defer { try? FileManager.default.removeItem(at: source) }
        let size = CGSize(width: 160, height: 120)
        let editor = EditorCoordinator(project: RecordingProject(
            sourceVideoURL: source, videoDuration: 4, videoSize: size, recordingAreaSize: size
        ), outputFormat: .mp4, forceSourcePlayback: true)
        defer { editor.closeEditor() }
        let original = editor.playerItem
        editor.buildPlayback = { _, _ in
            XCTFail("Source-only playback must bypass composition even while idle")
            throw CocoaError(.fileReadCorruptFile)
        }
        editor.seek(to: 1.5)
        editor.play()
        try await waitForPlayback { editor.isPlaying && !editor.project.audioTracks.isEmpty }
        editor.addTrimRegion(start: 0.2, end: 1)
        editor.seek(to: 0)
        try await waitForPlayback { editor.isPlaying && editor.currentTime < 0.2 }
        XCTAssertNotNil(editor.playerItem.audioMix?.inputParameters.first?.audioTapProcessor)
        try await waitForPlayback { editor.currentTime >= 1 }
        editor.pause()
        editor.addTrimRegion(start: 2, end: 2.5)
        try await assertStaysOnSource(editor, original)
        XCTAssertTrue(editor.playerItem.asset is AVURLAsset)
        XCTAssertNil(editor.playerItem.audioMix)
    }

    func testCompositionFailureFallsBackToSourceAndSkipsCut() async throws {
        let source = try await DualAudioFixture.make(durationSeconds: 4)
        defer { try? FileManager.default.removeItem(at: source) }
        let editor = makePlayer(source, cuts: [.init(startTime: 0.4, endTime: 2.5)])
        let original = editor.playerItem
        editor.buildPlayback = { _, _ in throw CocoaError(.fileReadCorruptFile) }
        editor.play()
        try await waitForPlayback { editor.isPlaying }
        XCTAssertTrue(editor.player.currentItem === original)
        XCTAssertNotNil(original.audioMix?.inputParameters.first?.audioTapProcessor)
        try await waitForPlayback { editor.currentTime >= 2.5 }
        XCTAssertTrue(editor.player.currentItem === original)
        editor.pause()
        XCTAssertNil(original.audioMix)
    }
}
