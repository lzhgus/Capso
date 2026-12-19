import AVFoundation
import EditorKit
import XCTest
@testable import Capso

@MainActor
final class EditorAudioNormalizationTests: XCTestCase {
    private var directory: URL!
    private var video: URL!

    /// Quiet (-29 dBFS) for the first second, louder (-9 dBFS) after it.
    override func setUp() async throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("capso-normalize-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let fixture = try await DualAudioFixture.make(audioTrackCount: 1, durationSeconds: 2, audio: { @Sendable _, time in
            let phase: Double = 2 * .pi * 440 * time
            return Float((time < 1 ? 0.05 : 0.5) * sin(phase))
        })
        video = directory.appendingPathComponent("rec.mov")
        try FileManager.default.moveItem(at: fixture, to: video)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: directory)
    }

    /// Only the quiet second is kept.
    private func makeCoordinator(
        normalizeAudio: Bool = false, trims: [TrimRegion] = [TrimRegion(startTime: 1, endTime: 2)]
    ) -> EditorCoordinator {
        EditorCoordinator(
            project: RecordingProject(
                sourceVideoURL: video,
                showsCursor: false,
                videoDuration: 2,
                videoSize: CGSize(width: 160, height: 120),
                recordingAreaSize: CGSize(width: 160, height: 120),
                trimRegions: trims,
                backgroundStyle: BackgroundStyle(enabled: false),
                audioTracks: [AudioTrackMix(id: 0, label: "Audio")],
                normalizeAudio: normalizeAudio,
                createdAt: Date(timeIntervalSince1970: 1_700_000_000)
            ),
            outputFormat: .mp4
        )
    }

    private func waitUntil(_ condition: () -> Bool) async throws {
        for _ in 0..<3000 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTFail("Timed out")
    }

    private func waitForAnalysis(_ coordinator: EditorCoordinator) async throws {
        try await waitUntil { !coordinator.isAnalyzingNormalization && !coordinator.waveformData.isEmpty }
    }

    func testTogglingIsUndoable() async throws {
        let coordinator = makeCoordinator()
        XCTAssertFalse(coordinator.project.normalizeAudio)
        coordinator.setNormalizeAudio(true)
        XCTAssertTrue(coordinator.project.normalizeAudio)
        XCTAssertTrue(coordinator.isAnalyzingNormalization)

        coordinator.undo()
        XCTAssertFalse(coordinator.project.normalizeAudio)
        XCTAssertFalse(coordinator.isAnalyzingNormalization)
        XCTAssertFalse(coordinator.canUndo)
        coordinator.redo()
        XCTAssertTrue(coordinator.project.normalizeAudio)
        try await waitForAnalysis(coordinator)
        XCTAssertEqual(coordinator.normalizationPlan.gainDecibels, 12, accuracy: 0.1)
    }

    func testWaveformFollowsTheSettingAndTheMix() async throws {
        let coordinator = makeCoordinator()
        try await waitForAnalysis(coordinator)
        let original = coordinator.displayedWaveformAmplitudes
        XCTAssertEqual(original.count, 240)
        XCTAssertEqual(original[60], 0.05, accuracy: 0.01)
        XCTAssertNil(coordinator.playerItem.audioMix)

        coordinator.setNormalizeAudio(true)
        try await waitForAnalysis(coordinator)
        XCTAssertEqual(coordinator.displayedWaveformAmplitudes[60], 0.2, accuracy: 0.03)
        XCTAssertLessThanOrEqual(try XCTUnwrap(coordinator.displayedWaveformAmplitudes.max()), AudioGainLimiter.ceilingLinear)

        coordinator.setNormalizeAudio(false)
        XCTAssertEqual(coordinator.displayedWaveformAmplitudes, original)
        XCTAssertEqual(coordinator.normalizationPlan, .identity)
        XCTAssertNil(coordinator.playerItem.audioMix)

        coordinator.setAudioTrackMuted(id: 0, isMuted: true)
        XCTAssertTrue(coordinator.displayedWaveformAmplitudes.allSatisfy { $0 == 0 })
    }

    func testOnlyAudibleAudioIsMeasured() async throws {
        let coordinator = makeCoordinator(normalizeAudio: true)
        try await waitForAnalysis(coordinator)
        XCTAssertEqual(coordinator.normalizationPlan.activeRMSDecibels, -29, accuracy: 0.5)

        coordinator.removeTrimRegion(id: coordinator.project.trimRegions[0].id)
        XCTAssertTrue(coordinator.isAnalyzingNormalization)
        try await waitForAnalysis(coordinator)
        XCTAssertEqual(coordinator.normalizationPlan.activeRMSDecibels, -12, accuracy: 0.5)

        coordinator.setAudioTrackVolume(id: 0, volume: 0.5)
        try await waitForAnalysis(coordinator)
        XCTAssertEqual(coordinator.normalizationPlan.activeRMSDecibels, -18, accuracy: 0.5)
    }

    /// Verifies the coordinator attaches a gain tap and that the tap applies gain and limiting.
    func testPlayerMixAppliesTheGainAndLimit() async throws {
        let coordinator = makeCoordinator(normalizeAudio: true)
        defer { coordinator.closeEditor() }
        try await waitForAnalysis(coordinator)
        let playerMix = try XCTUnwrap(coordinator.playerItem.audioMix)
        XCTAssertNotNil(playerMix.inputParameters.first?.audioTapProcessor)

        // Use a dedicated asset and tap for AVAssetReader so it never shares an
        // MTAudioProcessingTap concurrently with AVPlayer's audio pipeline.
        let asset = AVURLAsset(url: video)
        let reader = try AVAssetReader(asset: asset)
        let tracks = try await asset.loadTracks(withMediaType: .audio)
        let track = try XCTUnwrap(tracks.first)
        let tap = try XCTUnwrap(AudioGainTap.makeTap(gain: coordinator.normalizationPlan.linearGain))
        let parameters = AVMutableAudioMixInputParameters(track: track)
        parameters.setVolume(1, at: .zero)
        parameters.audioTapProcessor = tap
        let readerMix = AVMutableAudioMix()
        readerMix.inputParameters = [parameters]

        let output = AVAssetReaderAudioMixOutput(audioTracks: tracks, audioSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsNonInterleaved: false,
            AVLinearPCMIsBigEndianKey: false,
        ])
        output.audioMix = readerMix
        reader.add(output)
        XCTAssertTrue(reader.startReading())
        defer { reader.cancelReading() }
        var quietPeak: Float = 0
        var loudPeak: Float = 0
        while let buffer = output.copyNextSampleBuffer() {
            let time = CMSampleBufferGetPresentationTimeStamp(buffer).seconds
            guard let data = CMSampleBufferGetDataBuffer(buffer) else { continue }
            let samples = try data.dataBytes().withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
            let peak = samples.map(abs).max() ?? 0
            if (0.2..<0.7).contains(time) { quietPeak = max(quietPeak, peak) }
            if time > 1.2 { loudPeak = max(loudPeak, peak) }
        }
        XCTAssertEqual(quietPeak, 0.2, accuracy: 0.02)
        XCTAssertGreaterThan(loudPeak, 0.85)
        XCTAssertLessThanOrEqual(loudPeak, AudioGainLimiter.ceilingLinear + 0.001)
    }

    func testSettingIsKeptInProjectBundles() async throws {
        let coordinator = makeCoordinator()
        coordinator.setNormalizeAudio(true)
        let bundle = directory.appendingPathComponent("Loud.capso")
        try coordinator.saveProjectBundle(to: bundle)

        let loaded = try CapsoProjectBundle.loadBundle(at: bundle)
        XCTAssertTrue(loaded.project.normalizeAudio)
        let reopened = EditorCoordinator(
            project: loaded.project, outputFormat: .mp4, persistenceTarget: .projectBundle(bundle)
        )
        try await waitForAnalysis(reopened)
        XCTAssertEqual(reopened.normalizationPlan.gainDecibels, 12, accuracy: 0.1)

        reopened.setNormalizeAudio(false)
        XCTAssertTrue(reopened.saveCurrentProjectInPlace())
        XCTAssertFalse(try CapsoProjectBundle.loadBundle(at: bundle).project.normalizeAudio)
    }
}
