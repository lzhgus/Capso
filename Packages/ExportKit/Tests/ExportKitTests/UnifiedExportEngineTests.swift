import Accelerate
import AVFoundation
import CapsoTestSupport
import CoreGraphics
import CoreImage
import CoreMedia
import EditorKit
import Foundation
import ImageIO
import os
import SharedKit
import Testing
@testable import ExportKit

// MARK: - Test Helpers

/// Thin adapter delegating synthetic video/audio fixture creation to `CapsoTestSupport`
/// (and `makeTitledToneVideo` when `AVMetadataIdentifier.commonIdentifierTitle` tags are needed).
private enum ExportTestFixtures {
    static func makeToneVideo(
        width: Int = 160,
        height: Int = 120,
        durationSeconds: Double = 1.0,
        fps: Int32 = 30,
        bgra: (b: UInt8, g: UInt8, r: UInt8, a: UInt8) = (b: 40, g: 80, r: 200, a: 255),
        frameColor: (@Sendable (Int) -> (b: UInt8, g: UInt8, r: UInt8, a: UInt8))? = nil,
        trackAmplitudes: [Float] = [0.25, 0.25],
        trackFrequencies: [Float] = [440, 880],
        trackTitles: [String?] = []
    ) async throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("capso-w3-fixture-\(UUID().uuidString).mov")
        let solidColor = TestRGBA(r: bgra.r, g: bgra.g, b: bgra.b, a: bgra.a)
        if !trackTitles.isEmpty {
            return try await makeTitledToneVideo(
                url: url,
                width: width,
                height: height,
                durationSeconds: durationSeconds,
                fps: fps,
                color: solidColor,
                trackAmplitudes: trackAmplitudes,
                trackFrequencies: trackFrequencies.map(Double.init),
                trackTitles: trackTitles
            )
        }
        let audioTracks = trackAmplitudes.indices.map { idx -> AudioTrackFixtureConfig in
            let amp = trackAmplitudes[idx]
            let freq = idx < trackFrequencies.count ? Double(trackFrequencies[idx]) : 440.0
            return AudioTrackFixtureConfig(
                sampleRate: 48_000,
                channels: 2,
                signal: amp == 0 ? .silence : .sine(frequency: freq, amplitude: amp)
            )
        }
        let mappedFrameColor: (@Sendable (Int, Double) -> TestRGBA)?
        if let frameColor {
            mappedFrameColor = { index, _ in
                let c = frameColor(index)
                return TestRGBA(r: c.r, g: c.g, b: c.b, a: c.a)
            }
        } else {
            mappedFrameColor = nil
        }
        return try await makeVideoFile(
            url: url,
            width: width,
            height: height,
            fps: fps,
            duration: durationSeconds,
            color: solidColor,
            frameColor: mappedFrameColor,
            audioConfig: VideoAudioConfig(tracks: audioTracks)
        )
    }

    static func sampleFrameRGBA(url: URL, at seconds: Double) async throws -> (r: UInt8, g: UInt8, b: UInt8, a: UInt8) {
        let image = try await extractFrame(
            from: url,
            at: seconds,
            tolerance: CMTime(seconds: 0.1, preferredTimescale: 600)
        )
        return sampleCenterRGBA(image)
    }
}

/// Thread-safe progress recorder for verifying monotonic 0.0 -> 1.0 progress reporting.
private final class ProgressRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [Double] = []
    private var stages: [ExportStage] = []

    func recordProgress(_ value: Double) {
        lock.lock()
        values.append(value)
        lock.unlock()
    }

    func recordStatus(_ status: ExportStatus) {
        lock.lock()
        stages.append(status.stage)
        lock.unlock()
    }

    func snapshot() -> (values: [Double], stages: [ExportStage]) {
        lock.lock()
        defer { lock.unlock() }
        return (values, stages)
    }

    func assertMonotonic(minimumUpdates: Int = 2) {
        let (vals, _) = snapshot()
        #expect(vals.count >= minimumUpdates, "Expected at least \(minimumUpdates) progress updates, got \(vals.count)")
        for idx in 1..<vals.count {
            #expect(vals[idx] >= vals[idx - 1] - 1e-9, "Progress regressed: \(vals[idx - 1]) -> \(vals[idx])")
        }
        if let first = vals.first {
            #expect(first >= 0.0 && first <= 1.0)
        }
        if let last = vals.last {
            #expect(abs(last - 1.0) < 1e-6, "Final progress should reach 1.0, got \(last)")
        }
    }
}

/// Mock `HTMLFrameRasterizing` that records every invoked timestamp and returns a bright green overlay.
private final class MockHTMLRasterizer: HTMLFrameRasterizing, @unchecked Sendable {
    private let lock = NSLock()
    private var calls: [(templateID: String, localTime: TimeInterval, duration: TimeInterval, size: CGSize)] = []

    private func recordCall(templateID: String, localTime: TimeInterval, duration: TimeInterval, size: CGSize) {
        lock.withLock {
            calls.append((templateID, localTime, duration, size))
        }
    }

    func renderFrame(
        payload: HTMLOverlayPayload,
        localTime: TimeInterval,
        duration: TimeInterval,
        canvasSize: CGSize
    ) async throws -> CIImage {
        recordCall(templateID: payload.templateID, localTime: localTime, duration: duration, size: canvasSize)
        // Yield briefly to confirm async suspension works cleanly without blocking MainActor.
        await Task.yield()
        let rect = CGRect(origin: .zero, size: canvasSize)
        return CIImage(color: CIColor(red: 0, green: 1, blue: 0, alpha: 1)).cropped(to: rect)
    }

    func recordedCalls() -> [(templateID: String, localTime: TimeInterval, duration: TimeInterval, size: CGSize)] {
        lock.lock()
        defer { lock.unlock() }
        return calls
    }
}

// MARK: - Unified Export Engine Tests

@Suite("Unified Export Engine (W3)", .serialized)
struct UnifiedExportEngineTests {

    // MARK: 1. ExportCompositionBuilder (Trim + Speed + Freeze)

    @Test("Composition builder computes accurate slices and bidirectional time map for trim + speed + freeze")
    func compositionSlicesAndTimeMapping() {
        // Source: 10.0s
        // Trim out [1.0, 2.0] -> kept [0, 1] and [2, 10]
        // Speed 2.0x on [2.0, 6.0] -> 4.0s source becomes 2.0s output
        // Freeze frame at source 8.0s for 1.5s
        // Expected output duration:
        //   [0, 1] @ 1x = 1.0s  -> out [0.0, 1.0]
        //   [2, 6] @ 2x = 2.0s  -> out [1.0, 3.0]
        //   [6, 8] @ 1x = 2.0s  -> out [3.0, 5.0]
        //   freeze @ 8  = 1.5s  -> out [5.0, 6.5]
        //   [8, 10]@ 1x = 2.0s  -> out [6.5, 8.5]
        let timelineMap = ExportCompositionBuilder.buildTimelineMap(
            sourceDuration: 10.0,
            trimRegions: [TrimRegion(startTime: 1.0, endTime: 2.0)],
            speedSegments: [SpeedSegment(startTime: 2.0, endTime: 6.0, rate: 2.0)],
            freezeFrameSegments: [FreezeFrameSegment(sourceTime: 8.0, duration: 1.5)]
        )
        let slices = timelineMap.slices

        #expect(slices.count == 5)
        #expect(abs(timelineMap.outputDuration - 8.5) < 1e-4)

        // Check output -> source mapping across every region
        #expect(abs((timelineMap.sourceTime(forOutputTime: 0.5)?.sourceTime ?? -1) - 0.5) < 1e-4)
        #expect(abs((timelineMap.sourceTime(forOutputTime: 2.0)?.sourceTime ?? -1) - 4.0) < 1e-4) // mid of 2x segment
        #expect(abs((timelineMap.sourceTime(forOutputTime: 4.0)?.sourceTime ?? -1) - 7.0) < 1e-4)
        #expect(abs((timelineMap.sourceTime(forOutputTime: 5.75)?.sourceTime ?? -1) - 8.0) < 1e-4) // inside freeze frame
        #expect(abs((timelineMap.sourceTime(forOutputTime: 7.5)?.sourceTime ?? -1) - 9.0) < 1e-4)
    }

    @Test("Single-pass CutExporter applies trim + speed + freeze and mixes dual audio into 1 track", .timeLimit(.minutes(1)))
    func cutExporterDualAudioTrimSpeedFreeze() async throws {
        // 2.0s source with 2 audio tracks
        let source = try await ExportTestFixtures.makeToneVideo(
            durationSeconds: 2.0,
            trackAmplitudes: [0.25, 0.25]
        )
        defer { try? FileManager.default.removeItem(at: source) }

        let dest = FileManager.default.temporaryDirectory
            .appendingPathComponent("cut-dual-retime-\(UUID().uuidString).mp4")
        defer { try? FileManager.default.removeItem(at: dest) }

        // Trim [0.0, 0.4] (-0.4s) -> 1.6s left
        // Speed 2.0x on [0.4, 1.2] (0.8s -> 0.4s) -> 1.2s left
        // Freeze at 1.5s for 0.5s (+0.5s) -> expected output ~1.7s
        let progressRecorder = ProgressRecorder()
        let exported = try await CutExporter.exportMP4(
            source: source,
            trimRegions: [TrimRegion(startTime: 0.0, endTime: 0.4)],
            quality: .maximum,
            destination: dest,
            codec: .h264,
            speedSegments: [SpeedSegment(startTime: 0.4, endTime: 1.2, rate: 2.0)],
            freezeFrameSegments: [FreezeFrameSegment(sourceTime: 1.5, duration: 0.5)],
            progress: { progressRecorder.recordProgress($0) },
            status: { progressRecorder.recordStatus($0) }
        )

        let asset = AVURLAsset(url: exported)
        let audioTracks = try await asset.loadTracks(withMediaType: .audio)
        let videoTracks = try await asset.loadTracks(withMediaType: .video)
        let outDuration = try await asset.load(.duration).seconds

        #expect(videoTracks.count == 1)
        #expect(audioTracks.count == 1, "Dual audio tracks must mix into 1 stereo AAC track")
        #expect(abs(outDuration - 1.7) < 0.2, "Expected ~1.7s duration, got \(outDuration)")

        let rms = try await measureAudioRMS(url: exported)
        #expect(rms > 0.05, "Mixed audio should be audible (non-silent), got RMS \(rms)")

        progressRecorder.assertMonotonic(minimumUpdates: 3)
    }

    // MARK: 2. M4A Audio-Only Export

    @Test("M4A exporter mixes dual audio with trim and speed via VideoExporter and M4AExporter", .timeLimit(.minutes(1)))
    func m4aDualAudioTrimAndSpeed() async throws {
        let source = try await ExportTestFixtures.makeToneVideo(
            durationSeconds: 1.5,
            trackAmplitudes: [0.3, 0.3]
        )
        defer { try? FileManager.default.removeItem(at: source) }

        // Path 1: VideoExporter with ExportFormat.m4a and timeRange
        let dest1 = FileManager.default.temporaryDirectory
            .appendingPathComponent("export-m4a-range-\(UUID().uuidString).m4a")
        defer { try? FileManager.default.removeItem(at: dest1) }

        let range = CMTimeRange(
            start: CMTime(seconds: 0.25, preferredTimescale: 600),
            duration: CMTime(seconds: 0.75, preferredTimescale: 600)
        )
        let recorder1 = ProgressRecorder()
        let out1 = try await VideoExporter.export(
            source: source,
            options: ExportOptions(format: .m4a, quality: .social, destination: dest1, timeRange: range),
            progress: { recorder1.recordProgress($0) },
            status: { recorder1.recordStatus($0) }
        )

        let asset1 = AVURLAsset(url: out1)
        let audio1 = try await asset1.loadTracks(withMediaType: .audio)
        let video1 = try await asset1.loadTracks(withMediaType: .video)
        let dur1 = try await asset1.load(.duration).seconds
        #expect(audio1.count == 1)
        #expect(video1.isEmpty, "M4A output must be audio-only")
        #expect(abs(dur1 - 0.75) < 0.15, "Expected ~0.75s M4A duration, got \(dur1)")
        recorder1.assertMonotonic(minimumUpdates: 2)

        // Path 2: M4AExporter with trim + mute system track (mic-only should still be audible)
        let dest2 = FileManager.default.temporaryDirectory
            .appendingPathComponent("export-m4a-muted-\(UUID().uuidString).m4a")
        defer { try? FileManager.default.removeItem(at: dest2) }

        let mixSettings = AudioMixSettings(systemVolume: 1.0, systemMuted: true, microphoneVolume: 1.0, microphoneMuted: false)
        let out2 = try await M4AExporter.export(
            source: source,
            quality: .web,
            destination: dest2,
            trimRegions: [TrimRegion(startTime: 0.5, endTime: 1.0)],
            audioMix: mixSettings
        )
        let asset2 = AVURLAsset(url: out2)
        let dur2 = try await asset2.load(.duration).seconds
        #expect(abs(dur2 - 1.0) < 0.15, "Expected ~1.0s trimmed M4A duration, got \(dur2)")
        let rms2 = try await measureAudioRMS(url: out2)
        #expect(rms2 > 0.05, "Microphone track must remain audible when system track is muted")

        // Path 3: Both tracks muted -> near-silent output
        let dest3 = FileManager.default.temporaryDirectory
            .appendingPathComponent("export-m4a-allmuted-\(UUID().uuidString).m4a")
        defer { try? FileManager.default.removeItem(at: dest3) }

        let allMuted = AudioMixSettings(systemMuted: true, microphoneMuted: true)
        let out3 = try await M4AExporter.export(
            source: source,
            destination: dest3,
            audioMix: allMuted
        )
        let rms3 = try await measureAudioRMS(url: out3)
        #expect(rms3 < 0.005, "Both tracks muted must produce silence, got RMS \(rms3)")
    }

    // MARK: 3. AudioMixHelper Ducking & Loudness Gain

    @Test("AudioMixHelper applies ducking ramps to system track and maps ramps across trims and speed", .timeLimit(.minutes(1)))
    func audioMixDuckingAndLoudness() async throws {
        // Track 0 (system) loud 440Hz tone, Track 1 (mic) silent so ducking effect on track 0 is directly measurable.
        let source = try await ExportTestFixtures.makeToneVideo(
            durationSeconds: 1.5,
            trackAmplitudes: [0.5, 0.0]
        )
        defer { try? FileManager.default.removeItem(at: source) }

        let dest = FileManager.default.temporaryDirectory
            .appendingPathComponent("ducked-\(UUID().uuidString).m4a")
        defer { try? FileManager.default.removeItem(at: dest) }

        // Duck system track down to 0.15 during [0.5, 1.0]
        let ramps = [
            AudioVolumeRamp(startTime: 0.45, endTime: 0.50, startVolume: 1.0, endVolume: 0.15),
            AudioVolumeRamp(startTime: 0.50, endTime: 1.00, startVolume: 0.15, endVolume: 0.15),
            AudioVolumeRamp(startTime: 1.00, endTime: 1.05, startVolume: 0.15, endVolume: 1.0),
        ]
        let settings = AudioMixSettings(duckingEnabled: true)
        let out = try await M4AExporter.export(
            source: source,
            destination: dest,
            audioMix: settings,
            duckingRamps: ramps
        )

        let unduckedRMS = try await measureAudioRMS(
            url: out,
            timeRange: CMTimeRange(start: CMTime(seconds: 0.05, preferredTimescale: 600), duration: CMTime(seconds: 0.30, preferredTimescale: 600))
        )
        let duckedRMS = try await measureAudioRMS(
            url: out,
            timeRange: CMTimeRange(start: CMTime(seconds: 0.55, preferredTimescale: 600), duration: CMTime(seconds: 0.35, preferredTimescale: 600))
        )

        #expect(unduckedRMS > 0.15, "Unducked section should be loud, got \(unduckedRMS)")
        #expect(duckedRMS < unduckedRMS * 0.4, "Ducked section (\(duckedRMS)) should be significantly quieter than unducked (\(unduckedRMS))")

        // Verify source->output ramp mapping through a 2x speed slice preserves the complete envelope
        let slices = [
            CompositionTimelineSlice(kind: .video, sourceStart: 0.0, sourceEnd: 4.0, outputStart: 0.0, outputEnd: 2.0, rate: 2.0)
        ]
        let mapped = AudioMixHelper.mapRampsToOutputTime(
            [AudioVolumeRamp(startTime: 1.0, endTime: 3.0, startVolume: 1.0, endVolume: 0.2)],
            slices: slices
        )
        #expect(mapped.count == 3)
        #expect(abs(mapped[0].startTime - 0.0) < 1e-4)
        #expect(abs(mapped[0].endTime - 0.5) < 1e-4)
        #expect(abs(mapped[0].startVolume - 1.0) < 1e-4 && abs(mapped[0].endVolume - 1.0) < 1e-4)
        #expect(abs(mapped[1].startTime - 0.5) < 1e-4)
        #expect(abs(mapped[1].endTime - 1.5) < 1e-4)
        #expect(abs(mapped[1].startVolume - 1.0) < 1e-4 && abs(mapped[1].endVolume - 0.2) < 1e-4)
        #expect(abs(mapped[2].startTime - 1.5) < 1e-4)
        #expect(abs(mapped[2].endTime - 2.0) < 1e-4)
        #expect(abs(mapped[2].startVolume - 1.0) < 1e-4 && abs(mapped[2].endVolume - 1.0) < 1e-4)
    }

    // MARK: 4. HEVC Export + MP4Exporter timeRange & quality

    @Test("MP4Exporter honors HEVC codec, timeRange, quality, and merges dual audio", .timeLimit(.minutes(1)))
    func mp4ExporterHEVCAndTimeRange() async throws {
        let source = try await ExportTestFixtures.makeToneVideo(
            width: 320,
            height: 240,
            durationSeconds: 1.2,
            trackAmplitudes: [0.2, 0.2]
        )
        defer { try? FileManager.default.removeItem(at: source) }

        let dest = FileManager.default.temporaryDirectory
            .appendingPathComponent("hevc-export-\(UUID().uuidString).mp4")
        defer { try? FileManager.default.removeItem(at: dest) }

        let range = CMTimeRange(
            start: CMTime(seconds: 0.2, preferredTimescale: 600),
            duration: CMTime(seconds: 0.6, preferredTimescale: 600)
        )
        let recorder = ProgressRecorder()
        let exported = try await VideoExporter.export(
            source: source,
            options: ExportOptions(
                format: .mp4,
                quality: .social,
                destination: dest,
                timeRange: range,
                codec: .hevc
            ),
            progress: { recorder.recordProgress($0) },
            status: { recorder.recordStatus($0) }
        )

        let asset = AVURLAsset(url: exported)
        let videoTracks = try await asset.loadTracks(withMediaType: .video)
        let audioTracks = try await asset.loadTracks(withMediaType: .audio)
        let outDuration = try await asset.load(.duration).seconds

        #expect(videoTracks.count == 1)
        #expect(audioTracks.count == 1, "Dual audio must be merged into 1 stereo AAC track")
        #expect(abs(outDuration - 0.6) < 0.15, "timeRange must be honored, got \(outDuration)s")

        if VideoCodecSettings.isHEVCEncoderAvailable() {
            let descriptions = try await videoTracks[0].load(.formatDescriptions)
            let subType = try #require(descriptions.first).mediaSubType
            #expect(subType == .hevc, "Expected HEVC codec when supported, got \(subType)")
        }

        recorder.assertMonotonic(minimumUpdates: 2)
    }

    // MARK: 5. Single-Pass CompositorExporter (Trim + Speed + Dual Audio + HEVC + Async HTML Overlay)

    @Test("CompositorExporter runs single-pass trim + dual audio mix + HEVC", .timeLimit(.minutes(1)))
    func compositorSinglePassTrimAndDualAudio() async throws {
        let source = try await ExportTestFixtures.makeToneVideo(
            width: 160,
            height: 120,
            durationSeconds: 1.5,
            bgra: (b: 255, g: 0, r: 0, a: 255),
            trackAmplitudes: [0.25, 0.25]
        )
        defer { try? FileManager.default.removeItem(at: source) }

        var project = RecordingProject(
            sourceVideoURL: source,
            videoDuration: 1.5,
            videoSize: CGSize(width: 160, height: 120),
            recordingAreaSize: CGSize(width: 160, height: 120),
            trimRegions: [TrimRegion(startTime: 0.4, endTime: 0.9)], // middle cut of 0.5s -> 1.0s output
            backgroundStyle: BackgroundStyle(enabled: true, padding: 16)
        )
        project.speedSegments = [SpeedSegment(startTime: 0.9, endTime: 1.5, rate: 2.0)] // 0.6s -> 0.3s, total ~0.7s

        let dest = FileManager.default.temporaryDirectory
            .appendingPathComponent("compositor-singlepass-\(UUID().uuidString).mp4")
        defer { try? FileManager.default.removeItem(at: dest) }

        let recorder = ProgressRecorder()
        let exported = try await CompositorExporter.export(
            source: source,
            project: project,
            cursorTimeline: nil,
            zoomInterpolator: nil,
            applyTrimRegions: true,
            destination: dest,
            quality: .maximum,
            codec: .hevc,
            progress: { recorder.recordProgress($0) },
            status: { recorder.recordStatus($0) }
        )

        let asset = AVURLAsset(url: exported)
        let videoTracks = try await asset.loadTracks(withMediaType: .video)
        let audioTracks = try await asset.loadTracks(withMediaType: .audio)
        let duration = try await asset.load(.duration).seconds
        let naturalSize = try await videoTracks[0].load(.naturalSize)

        #expect(videoTracks.count == 1)
        #expect(audioTracks.count == 1, "CompositorExporter must mix dual audio into 1 AAC track")
        #expect(abs(duration - 0.7) < 0.2, "Expected ~0.7s single-pass trimmed+retimed duration, got \(duration)")
        #expect(naturalSize.width > 160, "Background padding should expand output canvas")
        recorder.assertMonotonic(minimumUpdates: 3)
    }

    @Test("CompositorExporter async HTML overlay pipeline invokes rasterizer ONLY inside overlay time range", .timeLimit(.minutes(1)))
    func compositorAsyncHTMLOverlaySelectiveRasterization() async throws {
        // Pure red background video, 1.0s at 20fps
        let source = try await ExportTestFixtures.makeToneVideo(
            width: 160,
            height: 120,
            durationSeconds: 1.0,
            fps: 20,
            bgra: (b: 0, g: 0, r: 255, a: 255),
            trackAmplitudes: [0.2, 0.2]
        )
        defer { try? FileManager.default.removeItem(at: source) }

        var project = RecordingProject(
            sourceVideoURL: source,
            videoDuration: 1.0,
            videoSize: CGSize(width: 160, height: 120),
            recordingAreaSize: CGSize(width: 160, height: 120),
            backgroundStyle: BackgroundStyle(enabled: false)
        )
        // HTML overlay active ONLY during [0.4, 0.7] covering full frame with bright green
        project.effectSegments = [
            RecordingEffectSegment(
                startTime: 0.4,
                endTime: 0.7,
                payload: .htmlOverlay(
                    HTMLOverlayPayload(
                        templateID: "title-card",
                        parameters: ["title": .string("Hello")],
                        rect: .fullFrame
                    )
                )
            )
        ]

        let rasterizer = MockHTMLRasterizer()
        let dest = FileManager.default.temporaryDirectory
            .appendingPathComponent("compositor-html-\(UUID().uuidString).mp4")
        defer { try? FileManager.default.removeItem(at: dest) }

        let recorder = ProgressRecorder()
        let exported = try await CompositorExporter.export(
            source: source,
            project: project,
            cursorTimeline: nil,
            zoomInterpolator: nil,
            applyTrimRegions: true,
            destination: dest,
            quality: .maximum,
            codec: .h264,
            htmlRasterizer: rasterizer,
            progress: { recorder.recordProgress($0) },
            status: { recorder.recordStatus($0) }
        )

        let calls = rasterizer.recordedCalls()
        #expect(!calls.isEmpty, "Rasterizer must be invoked during active HTML segment")
        // Total frames ~20; active window is 0.3s (~6-7 frames), never all 20 frames.
        #expect(calls.count < 14, "Rasterizer must ONLY run on timestamps inside [0.4, 0.7], got \(calls.count) calls")
        for call in calls {
            #expect(call.templateID == "title-card")
            #expect(call.localTime >= 0 && call.localTime <= 0.3001)
            #expect(abs(call.duration - 0.3) < 1e-4)
        }

        // Verify audio still merged into 1 track
        let asset = AVURLAsset(url: exported)
        let audioTracks = try await asset.loadTracks(withMediaType: .audio)
        #expect(audioTracks.count == 1)

        // Verify pixel color before overlay (t=0.1 -> red) vs during overlay (t=0.55 -> green)
        let beforePixel = try await ExportTestFixtures.sampleFrameRGBA(url: exported, at: 0.1)
        let duringPixel = try await ExportTestFixtures.sampleFrameRGBA(url: exported, at: 0.55)
        #expect(beforePixel.r > 180 && beforePixel.g < 80, "Before HTML overlay should be red, got \(beforePixel)")
        #expect(duringPixel.g > 180 && duringPixel.r < 80, "During HTML overlay should be green, got \(duringPixel)")

        recorder.assertMonotonic(minimumUpdates: 3)
    }

    // MARK: 6. Single-Pass GIF Export from Composition + VideoComposition

    @Test("GIFExporter exports directly from AVComposition and AVVideoComposition in a single pass", .timeLimit(.minutes(1)))
    func singlePassGIFFromComposition() async throws {
        // Pure blue source video, 1.0s
        let source = try await ExportTestFixtures.makeToneVideo(
            width: 160,
            height: 120,
            durationSeconds: 1.0,
            fps: 20,
            bgra: (b: 255, g: 0, r: 0, a: 255),
            trackAmplitudes: [0.2]
        )
        defer { try? FileManager.default.removeItem(at: source) }

        // Direct AVComposition + ExportCompositionBuilder -> GIFExporter.export(asset:videoComposition:)
        let built = try await ExportCompositionBuilder.build(
            asset: AVURLAsset(url: source),
            trimRegions: [TrimRegion(startTime: 0.0, endTime: 0.5)] // 0.5s remaining
        )
        let dest1 = FileManager.default.temporaryDirectory
            .appendingPathComponent("singlepass-comp-\(UUID().uuidString).gif")
        defer { try? FileManager.default.removeItem(at: dest1) }

        let recorder1 = ProgressRecorder()
        let gif1 = try await GIFExporter.export(
            asset: built.composition,
            videoComposition: nil,
            quality: .web,
            destination: dest1,
            progress: { recorder1.recordProgress($0) },
            status: { recorder1.recordStatus($0) }
        )

        let imgSrc1 = try #require(CGImageSourceCreateWithURL(gif1 as CFURL, nil))
        #expect(CGImageSourceGetCount(imgSrc1) >= 2)
        let first1 = try #require(CGImageSourceCreateImageAtIndex(imgSrc1, 0, nil))
        let px1 = sampleCenterRGBA(first1)
        #expect(px1.b > 200 && px1.r < 40)
        recorder1.assertMonotonic(minimumUpdates: 2)

        // Single-pass CompositorExporter.exportGIF (AVComposition + AVMutableVideoComposition, zero temp MP4s)
        let project = RecordingProject(
            sourceVideoURL: source,
            videoDuration: 1.0,
            videoSize: CGSize(width: 160, height: 120),
            recordingAreaSize: CGSize(width: 160, height: 120),
            trimRegions: [TrimRegion(startTime: 0.2, endTime: 0.6)],
            backgroundStyle: BackgroundStyle(enabled: true, padding: 12)
        )
        let dest2 = FileManager.default.temporaryDirectory
            .appendingPathComponent("singlepass-composited-\(UUID().uuidString).gif")
        defer { try? FileManager.default.removeItem(at: dest2) }

        let recorder2 = ProgressRecorder()
        let gif2 = try await CompositorExporter.exportGIF(
            source: source,
            project: project,
            applyTrimRegions: true,
            destination: dest2,
            quality: .web,
            progress: { recorder2.recordProgress($0) },
            status: { recorder2.recordStatus($0) }
        )

        let imgSrc2 = try #require(CGImageSourceCreateWithURL(gif2 as CFURL, nil))
        #expect(CGImageSourceGetCount(imgSrc2) >= 2)
        let first2 = try #require(CGImageSourceCreateImageAtIndex(imgSrc2, 0, nil))
        #expect(first2.width > 160, "Composited GIF should reflect background padding canvas size")
        recorder2.assertMonotonic(minimumUpdates: 2)
    }

    // MARK: 7. Loudness Normalization & Single-Pass HTML GIF & Progress Monotonicity

    @Test("AudioMixHelper loudness normalization boosts quiet audio without clipping", .timeLimit(.minutes(1)))
    func loudnessNormalizationBoostsQuietAudio() async throws {
        // Very quiet sine tone (~ -32 dBFS)
        let source = try await ExportTestFixtures.makeToneVideo(
            durationSeconds: 1.0,
            trackAmplitudes: [0.03]
        )
        defer { try? FileManager.default.removeItem(at: source) }

        let baselineDest = FileManager.default.temporaryDirectory
            .appendingPathComponent("loudness-base-\(UUID().uuidString).m4a")
        let normalizedDest = FileManager.default.temporaryDirectory
            .appendingPathComponent("loudness-norm-\(UUID().uuidString).m4a")
        defer {
            try? FileManager.default.removeItem(at: baselineDest)
            try? FileManager.default.removeItem(at: normalizedDest)
        }

        _ = try await M4AExporter.export(
            source: source,
            destination: baselineDest,
            audioMix: AudioMixSettings(normalizeLoudness: false)
        )
        _ = try await M4AExporter.export(
            source: source,
            destination: normalizedDest,
            audioMix: AudioMixSettings(normalizeLoudness: true, targetLoudnessDBFS: -16.0)
        )

        let baseRMS = try await measureAudioRMS(url: baselineDest)
        let normRMS = try await measureAudioRMS(url: normalizedDest)
        #expect(normRMS > baseRMS * 2.0, "Normalized audio (\(normRMS)) should be significantly louder than quiet baseline (\(baseRMS))")
        #expect(normRMS < 0.9, "Normalized audio should stay safely below full-scale clipping")
    }

    @Test("CompositorExporter.exportGIF with HTML rasterizer runs in a single pass and selectively rasterizes", .timeLimit(.minutes(1)))
    func singlePassGIFWithAsyncHTMLOverlay() async throws {
        let source = try await ExportTestFixtures.makeToneVideo(
            width: 160,
            height: 120,
            durationSeconds: 0.8,
            fps: 15,
            bgra: (b: 0, g: 0, r: 255, a: 255),
            trackAmplitudes: [0.1]
        )
        defer { try? FileManager.default.removeItem(at: source) }

        var project = RecordingProject(
            sourceVideoURL: source,
            videoDuration: 0.8,
            videoSize: CGSize(width: 160, height: 120),
            recordingAreaSize: CGSize(width: 160, height: 120),
            backgroundStyle: BackgroundStyle(enabled: false)
        )
        project.effectSegments = [
            RecordingEffectSegment(
                startTime: 0.3,
                endTime: 0.6,
                payload: .htmlOverlay(HTMLOverlayPayload(templateID: "callout-badge", rect: .fullFrame))
            )
        ]

        let rasterizer = MockHTMLRasterizer()
        let dest = FileManager.default.temporaryDirectory
            .appendingPathComponent("singlepass-html-\(UUID().uuidString).gif")
        defer { try? FileManager.default.removeItem(at: dest) }

        let recorder = ProgressRecorder()
        let out = try await CompositorExporter.exportGIF(
            source: source,
            project: project,
            applyTrimRegions: true,
            destination: dest,
            quality: .web,
            htmlRasterizer: rasterizer,
            progress: { recorder.recordProgress($0) },
            status: { recorder.recordStatus($0) }
        )

        let imgSrc = try #require(CGImageSourceCreateWithURL(out as CFURL, nil))
        #expect(CGImageSourceGetCount(imgSrc) >= 3)
        let calls = rasterizer.recordedCalls()
        #expect(!calls.isEmpty && calls.count < 10, "Selective GIF HTML rasterization expected 1..9 calls, got \(calls.count)")
        recorder.assertMonotonic(minimumUpdates: 2)
    }

    @Test("ExportProgressTracker enforces monotonic clamping between 0.0 and 1.0")
    func progressTrackerMonotonicity() {
        let recorder = ProgressRecorder()
        let tracker = ExportProgressTracker(
            progress: { recorder.recordProgress($0) },
            status: { recorder.recordStatus($0) }
        )

        tracker.report(stage: .preparing, fraction: -0.2, forceEmit: true)
        tracker.report(stage: .encoding, fraction: 0.35)
        tracker.report(stage: .encoding, fraction: 0.20) // out-of-order regression ignored
        tracker.reportPTS(0.5, totalDuration: 1.0, stage: .encoding, startFraction: 0.1, endFraction: 0.9)
        tracker.reportPTS(0.25, totalDuration: 1.0, stage: .encoding, startFraction: 0.1, endFraction: 0.9) // regression ignored
        tracker.finish()

        recorder.assertMonotonic(minimumUpdates: 3)
    }

    // MARK: 8. Regression Tests (HTML Canvas Sizing, Audio Track Role Metadata, Per-Segment Pitch, 60fps Freeze)

    @Test("CompositorExporter passes full canvasSize (not pre-scaled by overlay rect) to HTMLFrameRasterizing", .timeLimit(.minutes(1)))
    func compositorHTMLOverlayPassesFullCanvasSizeNotPreScaled() async throws {
        let canvasWidth = 200
        let canvasHeight = 120
        let source = try await ExportTestFixtures.makeToneVideo(
            width: canvasWidth,
            height: canvasHeight,
            durationSeconds: 0.6,
            fps: 15,
            bgra: (b: 40, g: 40, r: 40, a: 255),
            trackAmplitudes: [0.1]
        )
        defer { try? FileManager.default.removeItem(at: source) }

        var project = RecordingProject(
            sourceVideoURL: source,
            videoDuration: 0.6,
            videoSize: CGSize(width: canvasWidth, height: canvasHeight),
            recordingAreaSize: CGSize(width: canvasWidth, height: canvasHeight),
            backgroundStyle: BackgroundStyle(enabled: false)
        )
        let subRect = NormalizedRect(x: 0.1, y: 0.1, width: 0.42, height: 0.22)
        project.effectSegments = [
            RecordingEffectSegment(
                startTime: 0.1,
                endTime: 0.5,
                payload: .htmlOverlay(
                    HTMLOverlayPayload(
                        templateID: "lower-third",
                        parameters: ["title": .string("Sub-rect")],
                        rect: subRect
                    )
                )
            )
        ]

        // Verify MP4 pipeline
        let mp4Rasterizer = MockHTMLRasterizer()
        let mp4Dest = FileManager.default.temporaryDirectory
            .appendingPathComponent("html-canvas-size-\(UUID().uuidString).mp4")
        defer { try? FileManager.default.removeItem(at: mp4Dest) }

        _ = try await CompositorExporter.export(
            source: source,
            project: project,
            cursorTimeline: nil,
            zoomInterpolator: nil,
            applyTrimRegions: true,
            destination: mp4Dest,
            quality: .maximum,
            codec: .h264,
            htmlRasterizer: mp4Rasterizer
        )

        let mp4Calls = mp4Rasterizer.recordedCalls()
        #expect(!mp4Calls.isEmpty)
        for call in mp4Calls {
            #expect(abs(call.size.width - CGFloat(canvasWidth)) < 1e-3, "Expected full canvas width \(canvasWidth), got \(call.size.width)")
            #expect(abs(call.size.height - CGFloat(canvasHeight)) < 1e-3, "Expected full canvas height \(canvasHeight), got \(call.size.height)")
        }

        // Verify GIF pipeline too
        let gifRasterizer = MockHTMLRasterizer()
        let gifDest = FileManager.default.temporaryDirectory
            .appendingPathComponent("html-canvas-size-\(UUID().uuidString).gif")
        defer { try? FileManager.default.removeItem(at: gifDest) }

        _ = try await CompositorExporter.exportGIF(
            source: source,
            project: project,
            applyTrimRegions: true,
            destination: gifDest,
            quality: .maximum,
            htmlRasterizer: gifRasterizer
        )

        let gifCalls = gifRasterizer.recordedCalls()
        #expect(!gifCalls.isEmpty)
        for call in gifCalls {
            #expect(abs(call.size.width - CGFloat(canvasWidth)) < 1e-3, "Expected full canvas width \(canvasWidth) in GIF export, got \(call.size.width)")
            #expect(abs(call.size.height - CGFloat(canvasHeight)) < 1e-3, "Expected full canvas height \(canvasHeight) in GIF export, got \(call.size.height)")
        }
    }

    @Test("Single-track Microphone-tagged asset maps to microphoneMuted rather than systemMuted", .timeLimit(.minutes(1)))
    func singleTrackMicrophoneMetadataRoleMapping() async throws {
        // Single-track .mov tagged with commonIdentifierTitle = "Microphone" (e.g., mic-only / camera-only recording).
        let source = try await ExportTestFixtures.makeToneVideo(
            durationSeconds: 1.0,
            trackAmplitudes: [0.35],
            trackFrequencies: [660],
            trackTitles: ["Microphone"]
        )
        defer { try? FileManager.default.removeItem(at: source) }

        let asset = AVURLAsset(url: source)
        let tracks = try await asset.loadTracks(withMediaType: .audio)
        let roles = await AudioMixHelper.resolveTrackRoles(for: tracks)
        #expect(roles == [.microphone], "Track tagged 'Microphone' at index 0 must resolve to .microphone")

        // 1. M4AExporter: microphoneMuted = true -> silence; systemMuted = true -> audio preserved
        let m4aMicMuted = FileManager.default.temporaryDirectory
            .appendingPathComponent("mic-role-muted-\(UUID().uuidString).m4a")
        let m4aSysMuted = FileManager.default.temporaryDirectory
            .appendingPathComponent("mic-role-sysmuted-\(UUID().uuidString).m4a")
        defer {
            try? FileManager.default.removeItem(at: m4aMicMuted)
            try? FileManager.default.removeItem(at: m4aSysMuted)
        }

        _ = try await M4AExporter.export(
            source: source,
            destination: m4aMicMuted,
            audioMix: AudioMixSettings(systemMuted: false, microphoneMuted: true)
        )
        _ = try await M4AExporter.export(
            source: source,
            destination: m4aSysMuted,
            audioMix: AudioMixSettings(systemMuted: true, microphoneMuted: false)
        )

        let m4aMicMutedRMS = try await measureAudioRMS(url: m4aMicMuted)
        let m4aSysMutedRMS = try await measureAudioRMS(url: m4aSysMuted)
        #expect(m4aMicMutedRMS < 0.005, "Muting microphone must silence a Microphone-tagged track, got RMS \(m4aMicMutedRMS)")
        #expect(m4aSysMutedRMS > 0.05, "Muting system audio must preserve a Microphone-tagged track, got RMS \(m4aSysMutedRMS)")

        // 2. MP4Exporter (video passthrough + audio merge path): same metadata role semantics
        let mp4MicMuted = FileManager.default.temporaryDirectory
            .appendingPathComponent("mic-role-muted-\(UUID().uuidString).mp4")
        let mp4SysMuted = FileManager.default.temporaryDirectory
            .appendingPathComponent("mic-role-sysmuted-\(UUID().uuidString).mp4")
        defer {
            try? FileManager.default.removeItem(at: mp4MicMuted)
            try? FileManager.default.removeItem(at: mp4SysMuted)
        }

        _ = try await MP4Exporter.export(
            source: source,
            quality: .maximum,
            destination: mp4MicMuted,
            audioMix: AudioMixSettings(systemMuted: false, microphoneMuted: true)
        )
        _ = try await MP4Exporter.export(
            source: source,
            quality: .maximum,
            destination: mp4SysMuted,
            audioMix: AudioMixSettings(systemMuted: true, microphoneMuted: false)
        )

        let mp4MicMutedRMS = try await measureAudioRMS(url: mp4MicMuted)
        let mp4SysMutedRMS = try await measureAudioRMS(url: mp4SysMuted)
        #expect(mp4MicMutedRMS < 0.005, "MP4Exporter muting microphone must silence Microphone-tagged track, got RMS \(mp4MicMutedRMS)")
        #expect(mp4SysMutedRMS > 0.05, "MP4Exporter muting system audio must preserve Microphone-tagged track, got RMS \(mp4SysMutedRMS)")
    }

    @Test("ExportCompositionBuilder honors preservesPitch independently per speed segment on separate audio tracks", .timeLimit(.minutes(1)))
    func mixedPreservesPitchUsesSeparateCompositionTracks() async throws {
        // 4.0s single-audio-track source:
        //   [0.0, 2.0] @ 2x preservesPitch: true  -> output [0.0, 1.0]
        //   [2.0, 4.0] @ 2x preservesPitch: false -> output [1.0, 2.0]
        let source = try await ExportTestFixtures.makeToneVideo(
            durationSeconds: 4.0,
            trackAmplitudes: [0.3],
            trackFrequencies: [440]
        )
        defer { try? FileManager.default.removeItem(at: source) }

        let speedSegments = [
            SpeedSegment(startTime: 0.0, endTime: 2.0, rate: 2.0, preservesPitch: true),
            SpeedSegment(startTime: 2.0, endTime: 4.0, rate: 2.0, preservesPitch: false),
        ]

        let built = try await ExportCompositionBuilder.build(
            asset: AVURLAsset(url: source),
            speedSegments: speedSegments
        )

        #expect(built.audioTracks.count == 2, "Mixed preservesPitch speed segments must allocate 2 separate audio composition tracks")
        let audioMix = try #require(built.audioMix)
        #expect(audioMix.inputParameters.count == 2)

        let paramsByTrackID = Dictionary(uniqueKeysWithValues: audioMix.inputParameters.map { ($0.trackID, $0) })

        var pitchPreservedRanges: [CMTimeRange] = []
        var varispeedRanges: [CMTimeRange] = []

        for track in built.audioTracks {
            let params = try #require(paramsByTrackID[track.trackID])
            let nonEmptyTargets = track.segments.filter { !$0.isEmpty }.map(\.timeMapping.target)
            if params.audioTimePitchAlgorithm == .timeDomain || params.audioTimePitchAlgorithm == .spectral {
                pitchPreservedRanges.append(contentsOf: nonEmptyTargets)
            } else if params.audioTimePitchAlgorithm == .varispeed {
                varispeedRanges.append(contentsOf: nonEmptyTargets)
            }
        }

        #expect(pitchPreservedRanges.count == 1, "Expected 1 pitch-preserved audio segment")
        #expect(varispeedRanges.count == 1, "Expected 1 varispeed audio segment")

        if let preservedRange = pitchPreservedRanges.first {
            #expect(abs(preservedRange.start.seconds - 0.0) < 0.02, "Pitch-preserved track must start at 0.0s, got \(preservedRange.start.seconds)")
            #expect(abs(preservedRange.end.seconds - 1.0) < 0.02, "Pitch-preserved track must end at 1.0s, got \(preservedRange.end.seconds)")
        }
        if let varispeedRange = varispeedRanges.first {
            #expect(abs(varispeedRange.start.seconds - 1.0) < 0.02, "Varispeed track must start at 1.0s, got \(varispeedRange.start.seconds)")
            #expect(abs(varispeedRange.end.seconds - 2.0) < 0.02, "Varispeed track must end at 2.0s, got \(varispeedRange.end.seconds)")
        }

        // Also verify real M4A export mixes both tracks cleanly with audio in both halves.
        let dest = FileManager.default.temporaryDirectory
            .appendingPathComponent("mixed-pitch-\(UUID().uuidString).m4a")
        defer { try? FileManager.default.removeItem(at: dest) }

        _ = try await M4AExporter.export(
            source: source,
            destination: dest,
            speedSegments: speedSegments
        )

        let firstHalfRMS = try await measureAudioRMS(
            url: dest,
            timeRange: CMTimeRange(start: CMTime(seconds: 0.1, preferredTimescale: 600), duration: CMTime(seconds: 0.8, preferredTimescale: 600))
        )
        let secondHalfRMS = try await measureAudioRMS(
            url: dest,
            timeRange: CMTimeRange(start: CMTime(seconds: 1.1, preferredTimescale: 600), duration: CMTime(seconds: 0.8, preferredTimescale: 600))
        )
        #expect(firstHalfRMS > 0.05, "Pitch-preserved half must be audible, got RMS \(firstHalfRMS)")
        #expect(secondHalfRMS > 0.05, "Varispeed half must be audible, got RMS \(secondHalfRMS)")
    }

    @Test("60fps freeze frame holds a single exact frame across a 2.0s hold without jumping", .timeLimit(.minutes(1)))
    func freezeFrameAt60FPSHoldsSingleFrame() async throws {
        // 60fps fixture (1.0s = 60 frames) where every consecutive frame has a maximally distinct color.
        let palette: [(b: UInt8, g: UInt8, r: UInt8, a: UInt8)] = [
            (b: 0, g: 0, r: 255, a: 255),     // red
            (b: 0, g: 255, r: 0, a: 255),     // green
            (b: 255, g: 0, r: 0, a: 255),     // blue
            (b: 0, g: 255, r: 255, a: 255),   // yellow
        ]
        let source = try await ExportTestFixtures.makeToneVideo(
            width: 160,
            height: 120,
            durationSeconds: 1.0,
            fps: 60,
            frameColor: { index in palette[index % palette.count] },
            trackAmplitudes: [0.1]
        )
        defer { try? FileManager.default.removeItem(at: source) }

        let dest = FileManager.default.temporaryDirectory
            .appendingPathComponent("freeze-60fps-\(UUID().uuidString).mp4")
        defer { try? FileManager.default.removeItem(at: dest) }

        // Freeze at source 0.5s (frame 30: palette[30 % 4 == 2] = pure blue) for 2.0s -> output hold is [0.5, 2.5].
        let exported = try await CutExporter.exportMP4(
            source: source,
            trimRegions: [],
            quality: .maximum,
            destination: dest,
            codec: .h264,
            freezeFrameSegments: [FreezeFrameSegment(sourceTime: 0.5, duration: 2.0)]
        )

        func exactPixel(at seconds: Double) async throws -> (r: UInt8, g: UInt8, b: UInt8, a: UInt8) {
            sampleCenterRGBA(try await extractFrame(from: exported, at: seconds, tolerance: .zero))
        }

        let startPx = try await exactPixel(at: 0.60)
        let midPx = try await exactPixel(at: 1.50)
        let endPx = try await exactPixel(at: 2.40)

        // Frame 30 is pure blue (r ~ 0, g ~ 0, b ~ 255). Adjacent frame 31 is yellow (r ~ 255, g ~ 255, b ~ 0).
        func maxChannelDiff(
            _ a: (r: UInt8, g: UInt8, b: UInt8, a: UInt8),
            _ b: (r: UInt8, g: UInt8, b: UInt8, a: UInt8)
        ) -> Int {
            max(abs(Int(a.r) - Int(b.r)), max(abs(Int(a.g) - Int(b.g)), abs(Int(a.b) - Int(b.b))))
        }

        #expect(startPx.b > 180 && startPx.r < 60 && startPx.g < 60, "Start of hold should be frame 30 (blue), got \(startPx)")
        #expect(maxChannelDiff(startPx, midPx) <= 15, "Midpoint pixel \(midPx) must match start pixel \(startPx)")
        #expect(maxChannelDiff(startPx, endPx) <= 15, "End pixel \(endPx) must match start pixel \(startPx) without jumping to frame 31")
    }

    // MARK: - Codex Review Regression Tests

    @Test("Exporting in-place (destination == source) succeeds across MP4, Cut, Compositor, M4A, and GIF without deleting source", .timeLimit(.minutes(1)))
    func inPlaceExportOverwritesSourceSafely() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("capso-inplace-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        // 1. MP4Exporter passthrough path (destination == source)
        let passthroughSeed = try await ExportTestFixtures.makeToneVideo(
            durationSeconds: 0.6,
            trackAmplitudes: [0.25]
        )
        let passthroughURL = dir.appendingPathComponent("clip-passthrough.mp4")
        _ = try await MP4Exporter.export(source: passthroughSeed, quality: .maximum, destination: passthroughURL)
        try? FileManager.default.removeItem(at: passthroughSeed)

        let passthroughOut = try await MP4Exporter.export(
            source: passthroughURL,
            quality: .maximum,
            destination: passthroughURL
        )
        #expect(passthroughOut == passthroughURL)
        let passthroughAsset = AVURLAsset(url: passthroughURL)
        let passthroughDuration = try await passthroughAsset.load(.duration).seconds
        #expect(passthroughDuration > 0.3)

        // 2. MP4Exporter merged-audio / re-encode path (destination == source)
        let mergedSource = try await ExportTestFixtures.makeToneVideo(
            durationSeconds: 0.8,
            trackAmplitudes: [0.3, 0.3]
        )
        let mergedURL = dir.appendingPathComponent("clip-merged.mp4")
        try FileManager.default.moveItem(at: mergedSource, to: mergedURL)

        _ = try await MP4Exporter.export(
            source: mergedURL,
            quality: .maximum,
            destination: mergedURL,
            audioMix: AudioMixSettings(systemVolume: 1.0, microphoneMuted: true)
        )
        let mergedAsset = AVURLAsset(url: mergedURL)
        #expect(try await mergedAsset.loadTracks(withMediaType: .audio).count == 1)
        #expect(try await mergedAsset.load(.duration).seconds > 0.5)

        // 3. CutExporter with trim (destination == source)
        _ = try await CutExporter.exportMP4(
            source: mergedURL,
            trimRegions: [TrimRegion(startTime: 0.0, endTime: 0.3)],
            quality: .maximum,
            destination: mergedURL
        )
        let trimmedDuration = try await AVURLAsset(url: mergedURL).load(.duration).seconds
        #expect(trimmedDuration > 0.25 && trimmedDuration < 0.7)

        // 4. CompositorExporter (destination == source)
        let project = RecordingProject(
            sourceVideoURL: mergedURL,
            showsCursor: false,
            videoDuration: trimmedDuration,
            videoSize: CGSize(width: 160, height: 120),
            recordingAreaSize: CGSize(width: 160, height: 120)
        )
        _ = try await CompositorExporter.export(
            source: mergedURL,
            project: project,
            cursorTimeline: nil,
            zoomInterpolator: nil,
            destination: mergedURL,
            quality: .maximum
        )
        #expect(try await AVURLAsset(url: mergedURL).loadTracks(withMediaType: .video).count == 1)

        // 5. M4AExporter (destination == source on an existing .m4a file)
        let m4aURL = dir.appendingPathComponent("audio-inplace.m4a")
        _ = try await M4AExporter.export(source: mergedURL, destination: m4aURL)
        _ = try await M4AExporter.export(
            source: m4aURL,
            destination: m4aURL,
            audioMix: AudioMixSettings(systemVolume: 0.5)
        )
        #expect(try await AVURLAsset(url: m4aURL).loadTracks(withMediaType: .audio).count == 1)

        // 6. GIFExporter overwriting an existing destination file
        let gifURL = dir.appendingPathComponent("anim-overwrite.gif")
        try Data("preexisting-placeholder".utf8).write(to: gifURL)
        _ = try await GIFExporter.export(source: mergedURL, quality: .web, destination: gifURL)
        let gifData = try Data(contentsOf: gifURL)
        #expect(gifData.starts(with: Data("GIF8".utf8)))

        // Verify zero leftover hidden staging files remain in directory.
        let leftoverStaging = try FileManager.default.contentsOfDirectory(atPath: dir.path)
            .filter { $0.hasPrefix(".capso-export-") }
        #expect(leftoverStaging.isEmpty, "Found leftover staging files: \(leftoverStaging)")
    }

    @Test("Failing or cancelled export with destination == source preserves original bytes untouched", .timeLimit(.minutes(1)))
    func failingOrCancelledInPlaceExportPreservesSourceBytes() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("capso-inplace-fail-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let seed = try await ExportTestFixtures.makeToneVideo(
            durationSeconds: 0.8,
            trackAmplitudes: [0.3]
        )
        let sourceURL = dir.appendingPathComponent("source.mp4")
        _ = try await MP4Exporter.export(source: seed, quality: .maximum, destination: sourceURL)
        try? FileManager.default.removeItem(at: seed)

        let originalBytes = try Data(contentsOf: sourceURL)
        #expect(!originalBytes.isEmpty)

        // 1. Failing export (trim removes entire duration) leaves source intact.
        var threwTrimError = false
        do {
            _ = try await CutExporter.exportMP4(
                source: sourceURL,
                trimRegions: [TrimRegion(startTime: 0.0, endTime: 10.0)],
                quality: .maximum,
                destination: sourceURL
            )
        } catch {
            threwTrimError = true
        }
        #expect(threwTrimError)
        #expect(try Data(contentsOf: sourceURL) == originalBytes)

        // 2. Failing MP4 export (invalid zero/out-of-bounds timeRange) leaves source intact.
        var threwRangeError = false
        do {
            _ = try await MP4Exporter.export(
                source: sourceURL,
                quality: .web,
                destination: sourceURL,
                timeRange: CMTimeRange(
                    start: CMTime(seconds: 5.0, preferredTimescale: 600),
                    duration: CMTime(seconds: 1.0, preferredTimescale: 600)
                ),
                audioMix: AudioMixSettings(systemVolume: 0.8)
            )
        } catch {
            threwRangeError = true
        }
        #expect(threwRangeError)
        #expect(try Data(contentsOf: sourceURL) == originalBytes)

        // 3. Pre-cancelled task exporting in-place (both MP4 and GIF) leaves source intact.
        let cancelledTask = Task {
            try await MP4Exporter.export(
                source: sourceURL,
                quality: .maximum,
                destination: sourceURL,
                audioMix: AudioMixSettings(systemVolume: 0.9)
            )
        }
        cancelledTask.cancel()
        var threwCancel = false
        do {
            _ = try await cancelledTask.value
        } catch {
            threwCancel = true
        }
        #expect(threwCancel)
        #expect(try Data(contentsOf: sourceURL) == originalBytes)

        let leftoverStaging = try FileManager.default.contentsOfDirectory(atPath: dir.path)
            .filter { $0.hasPrefix(".capso-export-") }
        #expect(leftoverStaging.isEmpty, "No staging files should remain after failed/cancelled exports")
    }

    @Test("Downscaling a 90-degree rotated portrait video scales layer transform instead of cropping edges", .timeLimit(.minutes(1)))
    func downscalingRotatedPortraitVideoPreservesAllFourCorners() async throws {
        // Natural landscape buffer 1920x1440 with 90° clockwise preferredTransform -> 1440x1920 displayed portrait.
        // Exporting at .web quality (maxWidth = 1280) downscales 1440x1920 -> 1280x1706.
        // Paint 4 distinct bright corner blocks in raw coordinates (top-left Red, top-right Green,
        // bottom-left Blue, bottom-right Yellow) on a dark gray background.
        let naturalW = 1920
        let naturalH = 1440
        let markerSize = 240
        try await withTemporaryDirectory(prefix: "capso-rotated-portrait") { dir in
            let sourceURL = dir.url(named: "source.mov")
            let destURL = dir.url(named: "web.mp4")

            let pb = try makeBGRAPixelBuffer(width: naturalW, height: naturalH, fill: TestRGBA(r: 30, g: 30, b: 30))
            CVPixelBufferLockBaseAddress(pb, [])
            if let basePtr = CVPixelBufferGetBaseAddress(pb)?.assumingMemoryBound(to: UInt8.self) {
                let bpr = CVPixelBufferGetBytesPerRow(pb)
                for y in 0..<naturalH {
                    let row = basePtr.advanced(by: y * bpr)
                    let isTop = y < markerSize
                    let isBottom = y >= naturalH - markerSize
                    guard isTop || isBottom else { continue }
                    for x in 0..<naturalW {
                        let isLeft = x < markerSize
                        let isRight = x >= naturalW - markerSize
                        let off = x * 4
                        if isTop && isLeft {
                            row[off] = 0; row[off + 1] = 0; row[off + 2] = 255; row[off + 3] = 255
                        } else if isTop && isRight {
                            row[off] = 0; row[off + 1] = 255; row[off + 2] = 0; row[off + 3] = 255
                        } else if isBottom && isLeft {
                            row[off] = 255; row[off + 1] = 0; row[off + 2] = 0; row[off + 3] = 255
                        } else if isBottom && isRight {
                            row[off] = 0; row[off + 1] = 255; row[off + 2] = 255; row[off + 3] = 255
                        }
                    }
                }
            }
            CVPixelBufferUnlockBaseAddress(pb, [])

            // 90° clockwise portrait transform: (x, y) -> (naturalH - y, x)
            let transform = CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: CGFloat(naturalH), ty: 0)
            try await makeCustomPixelBufferVideo(
                url: sourceURL,
                width: naturalW,
                height: naturalH,
                fps: 10,
                frameCount: 4,
                transform: transform,
                pixelBuffer: pb
            )

            // Export with .web quality -> triggers downscaling from 1440x1920 to 1280x1706.
            let exported = try await MP4Exporter.export(
                source: sourceURL,
                quality: .web,
                destination: destURL,
                codec: .h264
            )

            let outInfo = try await videoTrackInfo(url: exported)
            let outOriented = VideoCodecSettings.orientedSize(
                naturalSize: outInfo.naturalSize,
                preferredTransform: outInfo.preferredTransform
            )

            #expect(abs(outOriented.width - 1280) < 2.0, "Expected downscaled portrait width 1280, got \(outOriented.width)")
            #expect(abs(outOriented.height - 1706) < 2.0, "Expected downscaled portrait height 1706, got \(outOriented.height)")
            #expect(outOriented.height > outOriented.width, "Exported video must remain portrait")

            let frame = try await extractFrame(
                from: exported,
                at: 0,
                tolerance: CMTime(seconds: 0.2, preferredTimescale: 600)
            )
            #expect(frame.width == 1280)
            #expect(frame.height == 1706)

            let inset = 60
            let topLeft = samplePixel(frame, x: inset, y: inset)
            let topRight = samplePixel(frame, x: frame.width - inset, y: inset)
            let bottomRight = samplePixel(frame, x: frame.width - inset, y: frame.height - inset)
            let bottomLeft = samplePixel(frame, x: inset, y: frame.height - inset)

            // Under 90° clockwise rotation:
            //   displayed top-left     = raw bottom-left  (Blue)
            //   displayed top-right    = raw top-left     (Red)
            //   displayed bottom-right = raw top-right    (Green)
            //   displayed bottom-left  = raw bottom-right (Yellow)
            #expect(topLeft.b > 170 && topLeft.r < 70 && topLeft.g < 70, "Top-left must be Blue, got \(topLeft)")
            #expect(topRight.r > 170 && topRight.g < 70 && topRight.b < 70, "Top-right must be Red (not cropped), got \(topRight)")
            #expect(bottomRight.g > 170 && bottomRight.r < 70 && bottomRight.b < 70, "Bottom-right must be Green (not cropped), got \(bottomRight)")
            #expect(bottomLeft.r > 170 && bottomLeft.g > 170 && bottomLeft.b < 70, "Bottom-left must be Yellow (not cropped), got \(bottomLeft)")
        }
    }

    @Test("AudioMixHelper attaches MTAudioProcessingTap for live preview when volume > 100% and amplifies/clamps Float32 buffers")
    func livePreviewPostMixGainTapAndBufferScaling() async throws {
        let source = try await ExportTestFixtures.makeToneVideo(
            durationSeconds: 0.5,
            trackAmplitudes: [0.25, 0.25]
        )
        defer { try? FileManager.default.removeItem(at: source) }

        let asset = AVURLAsset(url: source)
        let tracks = try await asset.loadTracks(withMediaType: .audio)
        #expect(tracks.count == 2)

        // 1. Boosted (> 100%) live preview mix attaches audioTapProcessor on every track.
        let boostedSettings = AudioMixSettings(systemVolume: 2.0, microphoneVolume: 1.0)
        let liveBoosted = try #require(
            AudioMixHelper.buildLivePreviewAudioMix(for: tracks, settings: boostedSettings)
        )
        #expect(liveBoosted.inputParameters.count == 2)
        for params in liveBoosted.inputParameters {
            #expect(params.audioTapProcessor != nil, "Live preview mix with volume > 100% must attach MTAudioProcessingTap")
        }

        // 2. Non-boosted (<= 100%) live preview mix leaves audioTapProcessor == nil.
        let unitySettings = AudioMixSettings(systemVolume: 1.0, microphoneVolume: 0.75)
        let liveUnity = try #require(
            AudioMixHelper.buildLivePreviewAudioMix(for: tracks, settings: unitySettings)
        )
        for params in liveUnity.inputParameters {
            #expect(params.audioTapProcessor == nil, "Live preview mix with volume <= 100% must not attach a tap")
        }

        // 3. Default export buildAudioMix (applyPostMixGainTap == false) leaves audioTapProcessor == nil.
        let exportBuilt = AudioMixHelper.buildAudioMix(for: tracks, settings: boostedSettings)
        #expect(abs(exportBuilt.postMixGain - 2.0) < 1e-4)
        for params in try #require(exportBuilt.audioMix).inputParameters {
            #expect(params.audioTapProcessor == nil)
        }

        // 4. Direct verification of Float32 gain + [-1, 1] clamp on non-interleaved stereo AudioBufferList.
        var leftChannel: [Float] = [0.25, -0.30, 0.70, -0.80]
        var rightChannel: [Float] = [0.10, 0.55, -0.50, -0.95]
        let nonInterleavedByteSize = UInt32(leftChannel.count * MemoryLayout<Float>.size)

        let rawListPtr = AudioBufferList.allocate(maximumBuffers: 2)
        defer { free(rawListPtr.unsafeMutablePointer) }

        leftChannel.withUnsafeMutableBytes { leftBytes in
            rightChannel.withUnsafeMutableBytes { rightBytes in
                rawListPtr[0] = AudioBuffer(
                    mNumberChannels: 1,
                    mDataByteSize: nonInterleavedByteSize,
                    mData: leftBytes.baseAddress
                )
                rawListPtr[1] = AudioBuffer(
                    mNumberChannels: 1,
                    mDataByteSize: nonInterleavedByteSize,
                    mData: rightBytes.baseAddress
                )
                AudioMixHelper.applyPostMixGain(2.0, to: rawListPtr.unsafeMutablePointer, frameCount: 4)
            }
        }

        let expectedLeft: [Float] = [0.50, -0.60, 1.00, -1.00]
        let expectedRight: [Float] = [0.20, 1.00, -1.00, -1.00]
        for i in 0..<4 {
            #expect(abs(leftChannel[i] - expectedLeft[i]) < 1e-5)
            #expect(abs(rightChannel[i] - expectedRight[i]) < 1e-5)
        }

        // 5. Direct verification of Float32 gain + [-1, 1] clamp on interleaved stereo AudioBufferList.
        var interleaved: [Float] = [0.20, 0.60, -0.40, -0.90, 0.50, -0.50]
        let interleavedByteSize = UInt32(interleaved.count * MemoryLayout<Float>.size)
        interleaved.withUnsafeMutableBytes { bytes in
            var singleBufferList = AudioBufferList(
                mNumberBuffers: 1,
                mBuffers: AudioBuffer(
                    mNumberChannels: 2,
                    mDataByteSize: interleavedByteSize,
                    mData: bytes.baseAddress
                )
            )
            AudioMixHelper.applyPostMixGain(2.0, to: &singleBufferList, frameCount: 3)
        }
        let expectedInterleaved: [Float] = [0.40, 1.00, -0.80, -1.00, 1.00, -1.00]
        for i in interleaved.indices {
            #expect(abs(interleaved[i] - expectedInterleaved[i]) < 1e-5)
        }
    }

    @Test("Loudness normalization accounts for postMixGain so 100% and 200% volume match without overshoot or clipping", .timeLimit(.minutes(1)))
    func loudnessNormalizationAccountsForPostMixGainAcrossM4AAndMergedMP4() async throws {
        func dbfs(_ linear: Float) -> Double {
            20.0 * log10(max(1e-7, Double(linear)))
        }

        // Part 1: Moderate tone -> hits -16 dBFS target at both 100% and 200% volume (no +6 dB overshoot).
        let moderateSource = try await ExportTestFixtures.makeToneVideo(
            width: 160,
            height: 120,
            durationSeconds: 1.0,
            trackAmplitudes: [0.15]
        )
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("capso-loudness-postmix-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.removeItem(at: moderateSource)
            try? FileManager.default.removeItem(at: dir)
        }

        let settings100 = AudioMixSettings(
            systemVolume: 1.0,
            normalizeLoudness: true,
            targetLoudnessDBFS: -16.0
        )
        let settings200 = AudioMixSettings(
            systemVolume: 2.0,
            normalizeLoudness: true,
            targetLoudnessDBFS: -16.0
        )

        // Direct API check: doubling preGain reduces measured gain by ~6.02 dB.
        let moderateAsset = AVURLAsset(url: moderateSource)
        let moderateTracks = try await moderateAsset.loadTracks(withMediaType: .audio)
        let gainAt1x = try await AudioMixHelper.measureLoudnessGainDBThrowing(
            asset: moderateAsset,
            audioTracks: moderateTracks,
            audioMix: nil,
            targetDBFS: -16.0,
            preGain: 1.0
        )
        let gainAt2x = try await AudioMixHelper.measureLoudnessGainDBThrowing(
            asset: moderateAsset,
            audioTracks: moderateTracks,
            audioMix: nil,
            targetDBFS: -16.0,
            preGain: 2.0
        )
        #expect(abs((gainAt1x - gainAt2x) - 6.0206) < 0.05, "Expected ~6.02 dB reduction for preGain 2.0, got \(gainAt1x) vs \(gainAt2x)")

        // Path A: ExportCompositionBuilder via M4AExporter
        let m4a100 = dir.appendingPathComponent("mod-100.m4a")
        let m4a200 = dir.appendingPathComponent("mod-200.m4a")
        _ = try await M4AExporter.export(source: moderateSource, destination: m4a100, audioMix: settings100)
        _ = try await M4AExporter.export(source: moderateSource, destination: m4a200, audioMix: settings200)

        let m4a100Stats = try await measureAudioRMSAndPeak(url: m4a100)
        let m4a200Stats = try await measureAudioRMSAndPeak(url: m4a200)
        let m4a100RMSDB = dbfs(m4a100Stats.rms)
        let m4a200RMSDB = dbfs(m4a200Stats.rms)
        let m4a100PeakDB = dbfs(m4a100Stats.peak)
        let m4a200PeakDB = dbfs(m4a200Stats.peak)

        #expect(abs(m4a100RMSDB - m4a200RMSDB) < 0.5, "M4A 100% (\(m4a100RMSDB) dB) and 200% (\(m4a200RMSDB) dB) RMS must match")
        #expect(abs(m4a100PeakDB - m4a200PeakDB) < 0.5, "M4A 100% (\(m4a100PeakDB) dB) and 200% (\(m4a200PeakDB) dB) peak must match")
        #expect(abs(m4a200RMSDB - (-16.0)) < 1.0, "M4A 200% RMS should hit ~-16 dBFS, got \(m4a200RMSDB) dBFS")
        #expect(m4a200PeakDB < -1.0, "M4A 200% peak must stay below -1 dBFS ceiling, got \(m4a200PeakDB) dBFS")

        // Path B: MP4Exporter.exportWithMergedAudio (matching H.264 160x120 video, .maximum, no timeRange)
        let mp4100 = dir.appendingPathComponent("mod-100.mp4")
        let mp4200 = dir.appendingPathComponent("mod-200.mp4")
        _ = try await MP4Exporter.export(
            source: moderateSource,
            quality: .maximum,
            destination: mp4100,
            codec: .h264,
            audioMix: settings100
        )
        _ = try await MP4Exporter.export(
            source: moderateSource,
            quality: .maximum,
            destination: mp4200,
            codec: .h264,
            audioMix: settings200
        )

        let mp4100Stats = try await measureAudioRMSAndPeak(url: mp4100)
        let mp4200Stats = try await measureAudioRMSAndPeak(url: mp4200)
        let mp4100RMSDB = dbfs(mp4100Stats.rms)
        let mp4200RMSDB = dbfs(mp4200Stats.rms)
        let mp4100PeakDB = dbfs(mp4100Stats.peak)
        let mp4200PeakDB = dbfs(mp4200Stats.peak)

        #expect(abs(mp4100RMSDB - mp4200RMSDB) < 0.5, "MP4 merged 100% (\(mp4100RMSDB) dB) and 200% (\(mp4200RMSDB) dB) RMS must match")
        #expect(abs(mp4100PeakDB - mp4200PeakDB) < 0.5, "MP4 merged 100% (\(mp4100PeakDB) dB) and 200% (\(mp4200PeakDB) dB) peak must match")
        #expect(abs(mp4200RMSDB - (-16.0)) < 1.0, "MP4 merged 200% RMS should hit ~-16 dBFS, got \(mp4200RMSDB) dBFS")
        #expect(mp4200PeakDB < -1.0, "MP4 merged 200% peak must stay below -1 dBFS ceiling, got \(mp4200PeakDB) dBFS")

        // Part 2: Peak-limited loud tone (amplitude 0.55, target -2.0 dBFS) -> -1.0 dBFS peak ceiling must engage
        // identically at 100% and 200% without clipping to 0 dBFS.
        let loudSource = try await ExportTestFixtures.makeToneVideo(
            width: 160,
            height: 120,
            durationSeconds: 1.0,
            trackAmplitudes: [0.55]
        )
        defer { try? FileManager.default.removeItem(at: loudSource) }

        let peakLimited100 = AudioMixSettings(
            systemVolume: 1.0,
            normalizeLoudness: true,
            targetLoudnessDBFS: -2.0
        )
        let peakLimited200 = AudioMixSettings(
            systemVolume: 2.0,
            normalizeLoudness: true,
            targetLoudnessDBFS: -2.0
        )

        let loudM4A100 = dir.appendingPathComponent("loud-100.m4a")
        let loudM4A200 = dir.appendingPathComponent("loud-200.m4a")
        let loudMP4100 = dir.appendingPathComponent("loud-100.mp4")
        let loudMP4200 = dir.appendingPathComponent("loud-200.mp4")

        _ = try await M4AExporter.export(source: loudSource, destination: loudM4A100, audioMix: peakLimited100)
        _ = try await M4AExporter.export(source: loudSource, destination: loudM4A200, audioMix: peakLimited200)
        _ = try await MP4Exporter.export(source: loudSource, quality: .maximum, destination: loudMP4100, codec: .h264, audioMix: peakLimited100)
        _ = try await MP4Exporter.export(source: loudSource, quality: .maximum, destination: loudMP4200, codec: .h264, audioMix: peakLimited200)

        let loudM4A100Stats = try await measureAudioRMSAndPeak(url: loudM4A100)
        let loudM4A200Stats = try await measureAudioRMSAndPeak(url: loudM4A200)
        let loudMP4100Stats = try await measureAudioRMSAndPeak(url: loudMP4100)
        let loudMP4200Stats = try await measureAudioRMSAndPeak(url: loudMP4200)

        #expect(abs(dbfs(loudM4A100Stats.rms) - dbfs(loudM4A200Stats.rms)) < 0.5)
        #expect(abs(dbfs(loudM4A100Stats.peak) - dbfs(loudM4A200Stats.peak)) < 0.5)
        #expect(dbfs(loudM4A200Stats.peak) < -0.5, "Peak-limited M4A 200% must stay below peak ceiling without clipping, got \(dbfs(loudM4A200Stats.peak)) dBFS")

        #expect(abs(dbfs(loudMP4100Stats.rms) - dbfs(loudMP4200Stats.rms)) < 0.5)
        #expect(abs(dbfs(loudMP4100Stats.peak) - dbfs(loudMP4200Stats.peak)) < 0.5)
        #expect(dbfs(loudMP4200Stats.peak) < -0.5, "Peak-limited MP4 merged 200% must stay below peak ceiling without clipping, got \(dbfs(loudMP4200Stats.peak)) dBFS")
    }

    @Test("AudioMixHelper.applyingAudioTimePitchAlgorithm updates every track while preserving volume ramps and MTAudioProcessingTap")
    func applyingAudioTimePitchAlgorithmPreservesRampsAndTap() async throws {
        let source = try await ExportTestFixtures.makeToneVideo(
            durationSeconds: 1.0,
            trackAmplitudes: [0.25, 0.25],
            trackTitles: ["System Audio", "Microphone"]
        )
        defer { try? FileManager.default.removeItem(at: source) }

        let asset = AVURLAsset(url: source)
        let tracks = try await asset.loadTracks(withMediaType: .audio)
        #expect(tracks.count == 2)

        let roles = await AudioMixHelper.resolveTrackRoles(for: tracks)
        let settings = AudioMixSettings(
            systemVolume: 2.0, // > 100% triggers MTAudioProcessingTap
            microphoneVolume: 0.75,
            duckingEnabled: true
        )
        let duckingRamps = [
            AudioVolumeRamp(startTime: 0.2, endTime: 0.5, startVolume: 1.0, endVolume: 0.25),
            AudioVolumeRamp(startTime: 0.5, endTime: 0.8, startVolume: 0.25, endVolume: 1.0),
        ]

        let originalMix = try #require(
            AudioMixHelper.buildLivePreviewAudioMix(
                for: tracks,
                trackRoles: roles,
                settings: settings,
                duckingRamps: duckingRamps,
                preservesPitch: true,
                totalDuration: 1.0
            )
        )
        #expect(originalMix.inputParameters.count == 2)
        for params in originalMix.inputParameters {
            #expect(params.audioTimePitchAlgorithm == .timeDomain)
            #expect(params.audioTapProcessor != nil)
        }

        // Switch to .varispeed and verify original mix is untouched while copy preserves trackID, ramps, and tap.
        let varispeedMix = AudioMixHelper.applyingAudioTimePitchAlgorithm(.varispeed, to: originalMix)
        #expect(varispeedMix.inputParameters.count == 2)
        for (originalParams, updatedParams) in zip(originalMix.inputParameters, varispeedMix.inputParameters) {
            #expect(originalParams.audioTimePitchAlgorithm == .timeDomain, "Original AVAudioMix must not be mutated")
            #expect(updatedParams.audioTimePitchAlgorithm == .varispeed)
            #expect(updatedParams.trackID == originalParams.trackID)
            #expect(updatedParams.audioTapProcessor != nil, "MTAudioProcessingTap must be preserved")
        }

        // Verify system track ducking ramp is preserved on the updated mix.
        let systemIndex = try #require(roles.firstIndex(of: .system))
        let micIndex = try #require(roles.firstIndex(of: .microphone))
        let systemParams = varispeedMix.inputParameters[systemIndex]
        let micParams = varispeedMix.inputParameters[micIndex]

        var rampStart: Float = 0
        var rampEnd: Float = 0
        var rampRange: CMTimeRange = .zero
        let hasRamp = systemParams.getVolumeRamp(
            for: CMTime(seconds: 0.35, preferredTimescale: 600),
            startVolume: &rampStart,
            endVolume: &rampEnd,
            timeRange: &rampRange
        )
        #expect(hasRamp)
        #expect(abs(rampStart - 1.0) < 1e-4)
        #expect(abs(rampEnd - 0.25) < 1e-4)
        #expect(abs(rampRange.start.seconds - 0.2) < 1e-2)
        #expect(abs(rampRange.duration.seconds - 0.3) < 1e-2)

        // Verify microphone normalized volume (0.75 / 2.0 = 0.375) is preserved.
        var micStart: Float = 0
        var micEnd: Float = 0
        let hasMicVol = micParams.getVolumeRamp(
            for: CMTime(seconds: 0.1, preferredTimescale: 600),
            startVolume: &micStart,
            endVolume: &micEnd,
            timeRange: nil
        )
        #expect(hasMicVol)
        #expect(abs(micStart - 0.375) < 1e-4)

        // Switch back to .timeDomain and verify ramps and taps remain intact.
        let restoredMix = AudioMixHelper.applyingAudioTimePitchAlgorithm(.timeDomain, to: varispeedMix)
        for params in restoredMix.inputParameters {
            #expect(params.audioTimePitchAlgorithm == .timeDomain)
            #expect(params.audioTapProcessor != nil)
        }
    }

    @Test("AudioMixHelper.mapRampsToOutputTime restores base volume immediately when a cut removes the release ramp")
    func mapRampsToOutputTimeRestoresBaseVolumeAfterCutRemovesReleaseRamp() {
        let sourceRamps = [
            AudioVolumeRamp(startTime: 1.0, endTime: 1.1, startVolume: 1.0, endVolume: 0.25),
            AudioVolumeRamp(startTime: 1.1, endTime: 2.0, startVolume: 0.25, endVolume: 0.25),
            AudioVolumeRamp(startTime: 2.0, endTime: 2.3, startVolume: 0.25, endVolume: 1.0),
        ]

        // 1. Cut [1.5, 3.0] starts mid-duck and removes the entire release ramp [2.0, 2.3].
        let cutMidDuckSlices = ExportCompositionBuilder.buildTimelineMap(
            sourceDuration: 5.0,
            trimRegions: [TrimRegion(startTime: 1.5, endTime: 3.0)]
        ).slices
        let mapped = AudioMixHelper.mapRampsToOutputTime(sourceRamps, slices: cutMidDuckSlices)

        #expect(mapped.count == 4, "Expected complete envelope [0..1, 1..1.1, 1.1..1.5, 1.5..3.5], got \(mapped)")
        if mapped.count == 4 {
            #expect(abs(mapped[0].startTime - 0.0) < 1e-4 && abs(mapped[0].endTime - 1.0) < 1e-4)
            #expect(abs(mapped[0].startVolume - 1.0) < 1e-4 && abs(mapped[0].endVolume - 1.0) < 1e-4)

            #expect(abs(mapped[1].startTime - 1.0) < 1e-4 && abs(mapped[1].endTime - 1.1) < 1e-4)
            #expect(abs(mapped[1].startVolume - 1.0) < 1e-4 && abs(mapped[1].endVolume - 0.25) < 1e-4)

            #expect(abs(mapped[2].startTime - 1.1) < 1e-4 && abs(mapped[2].endTime - 1.5) < 1e-4)
            #expect(abs(mapped[2].startVolume - 0.25) < 1e-4 && abs(mapped[2].endVolume - 0.25) < 1e-4)

            // Base volume restored immediately at the cut seam (1.5s) through output end (3.5s).
            #expect(abs(mapped[3].startTime - 1.5) < 1e-4 && abs(mapped[3].endTime - 3.5) < 1e-4)
            #expect(abs(mapped[3].startVolume - 1.0) < 1e-4 && abs(mapped[3].endVolume - 1.0) < 1e-4)
        }

        // 2. Cut [0.8, 2.5] removes the entire speech window [1.0, 2.3] -> returns empty envelope.
        let cutAllSpeechSlices = ExportCompositionBuilder.buildTimelineMap(
            sourceDuration: 5.0,
            trimRegions: [TrimRegion(startTime: 0.8, endTime: 2.5)]
        ).slices
        let emptyMapped = AudioMixHelper.mapRampsToOutputTime(sourceRamps, slices: cutAllSpeechSlices)
        #expect(emptyMapped.isEmpty, "When all attenuated intervals are trimmed away, mapRampsToOutputTime must return []")
    }

    @Test("End-to-end ducking export restores full system audio level after a cut removes the release ramp", .timeLimit(.minutes(1)))
    func duckingRestoresFullVolumeAfterCutRemovesReleaseRampEndToEnd() async throws {
        func dbfs(_ linear: Float) -> Double {
            20.0 * log10(max(1e-7, Double(linear)))
        }

        // 5.0s 2-track clip: constant 440Hz system tone + silent mic track so system level is directly measurable.
        let source = try await ExportTestFixtures.makeToneVideo(
            durationSeconds: 5.0,
            trackAmplitudes: [0.4, 0.0],
            trackFrequencies: [440, 880],
            trackTitles: ["System Audio", "Microphone"]
        )
        let dest = FileManager.default.temporaryDirectory
            .appendingPathComponent("duck-cut-restore-\(UUID().uuidString).m4a")
        let destMidStart = FileManager.default.temporaryDirectory
            .appendingPathComponent("duck-cut-midstart-\(UUID().uuidString).m4a")
        defer {
            try? FileManager.default.removeItem(at: source)
            try? FileManager.default.removeItem(at: dest)
            try? FileManager.default.removeItem(at: destMidStart)
        }

        let duckingRamps = [
            AudioVolumeRamp(startTime: 1.0, endTime: 1.1, startVolume: 1.0, endVolume: 0.25),
            AudioVolumeRamp(startTime: 1.1, endTime: 2.0, startVolume: 0.25, endVolume: 0.25),
            AudioVolumeRamp(startTime: 2.0, endTime: 2.3, startVolume: 0.25, endVolume: 1.0),
        ]
        let settings = AudioMixSettings(duckingEnabled: true)

        // Cut [1.5, 3.0] starts mid-duck and removes release [2.0, 2.3].
        // Output duration = 3.5s: [0..1.0] base, [1.1..1.5] ducked (-12 dB), [1.5..3.5] restored base.
        _ = try await M4AExporter.export(
            source: source,
            destination: dest,
            trimRegions: [TrimRegion(startTime: 1.5, endTime: 3.0)],
            audioMix: settings,
            duckingRamps: duckingRamps
        )

        let preSpeechRMS = try await measureAudioRMS(
            url: dest,
            timeRange: CMTimeRange(start: CMTime(seconds: 0.15, preferredTimescale: 600), duration: CMTime(seconds: 0.70, preferredTimescale: 600))
        )
        let duckedRMS = try await measureAudioRMS(
            url: dest,
            timeRange: CMTimeRange(start: CMTime(seconds: 1.15, preferredTimescale: 600), duration: CMTime(seconds: 0.30, preferredTimescale: 600))
        )
        let postCutEarlyRMS = try await measureAudioRMS(
            url: dest,
            timeRange: CMTimeRange(start: CMTime(seconds: 1.60, preferredTimescale: 600), duration: CMTime(seconds: 0.70, preferredTimescale: 600))
        )
        let postCutLateRMS = try await measureAudioRMS(
            url: dest,
            timeRange: CMTimeRange(start: CMTime(seconds: 2.50, preferredTimescale: 600), duration: CMTime(seconds: 0.80, preferredTimescale: 600))
        )

        let preDB = dbfs(preSpeechRMS)
        let duckedDB = dbfs(duckedRMS)
        let postEarlyDB = dbfs(postCutEarlyRMS)
        let postLateDB = dbfs(postCutLateRMS)

        #expect(preSpeechRMS > 0.15, "Pre-speech base audio must be full level, got RMS \(preSpeechRMS)")
        #expect(duckedDB < preDB - 9.0, "Ducked segment (\(duckedDB) dBFS) must be attenuated below base (\(preDB) dBFS)")
        #expect(abs(postEarlyDB - preDB) < 1.0, "Post-cut audio (\(postEarlyDB) dBFS) must restore to pre-speech base (\(preDB) dBFS) immediately after seam")
        #expect(abs(postLateDB - preDB) < 1.0, "Trailing post-cut audio (\(postLateDB) dBFS) must remain at base (\(preDB) dBFS)")

        // Also verify output starting mid-duck (trim [0.0, 1.2] + trim [1.5, 3.0] -> [0.0..0.3] ducked, [0.3..2.3] restored).
        _ = try await M4AExporter.export(
            source: source,
            destination: destMidStart,
            trimRegions: [
                TrimRegion(startTime: 0.0, endTime: 1.2),
                TrimRegion(startTime: 1.5, endTime: 3.0),
            ],
            audioMix: settings,
            duckingRamps: duckingRamps
        )
        let midStartDuckedRMS = try await measureAudioRMS(
            url: destMidStart,
            timeRange: CMTimeRange(start: CMTime(seconds: 0.05, preferredTimescale: 600), duration: CMTime(seconds: 0.20, preferredTimescale: 600))
        )
        let midStartRestoredRMS = try await measureAudioRMS(
            url: destMidStart,
            timeRange: CMTimeRange(start: CMTime(seconds: 0.50, preferredTimescale: 600), duration: CMTime(seconds: 1.40, preferredTimescale: 600))
        )
        let midStartDuckedDB = dbfs(midStartDuckedRMS)
        let midStartRestoredDB = dbfs(midStartRestoredRMS)
        #expect(midStartDuckedDB < preDB - 9.0, "Output starting mid-duck (\(midStartDuckedDB) dBFS) must be attenuated")
        #expect(abs(midStartRestoredDB - preDB) < 1.0, "Audio after cut seam (\(midStartRestoredDB) dBFS) must restore to base (\(preDB) dBFS)")
    }

    @Test("Plain GIFExporter applies preferredTransform for rotated 90-degree portrait videos (full and timeRange)", .timeLimit(.minutes(1)))
    func plainGIFExportAppliesPreferredTransformForRotatedPortraitVideo() async throws {
        // Stored landscape 160x90 with 90° CW preferredTransform -> upright portrait 90x160.
        let naturalW = 160
        let naturalH = 90
        try await withTemporaryDirectory(prefix: "capso-rotated-gif") { dir in
            let sourceURL = dir.url(named: "source.mov")
            let fullGIFURL = dir.url(named: "full.gif")
            let slicedGIFURL = dir.url(named: "sliced.gif")

            // Paint 4 distinct solid quadrants in raw 160x90 coordinates:
            //   raw top-left     (x < 80, y < 45)  -> Red
            //   raw top-right    (x >= 80, y < 45) -> Green
            //   raw bottom-left  (x < 80, y >= 45) -> Blue
            //   raw bottom-right (x >= 80, y >= 45)-> Yellow
            let pb = try makeBGRAPixelBuffer(width: naturalW, height: naturalH)
            CVPixelBufferLockBaseAddress(pb, [])
            if let basePtr = CVPixelBufferGetBaseAddress(pb)?.assumingMemoryBound(to: UInt8.self) {
                let bpr = CVPixelBufferGetBytesPerRow(pb)
                for y in 0..<naturalH {
                    let row = basePtr.advanced(by: y * bpr)
                    let isTop = y < naturalH / 2
                    for x in 0..<naturalW {
                        let isLeft = x < naturalW / 2
                        let off = x * 4
                        if isTop && isLeft {
                            row[off] = 0; row[off + 1] = 0; row[off + 2] = 255; row[off + 3] = 255
                        } else if isTop && !isLeft {
                            row[off] = 0; row[off + 1] = 255; row[off + 2] = 0; row[off + 3] = 255
                        } else if !isTop && isLeft {
                            row[off] = 255; row[off + 1] = 0; row[off + 2] = 0; row[off + 3] = 255
                        } else {
                            row[off] = 0; row[off + 1] = 255; row[off + 2] = 255; row[off + 3] = 255
                        }
                    }
                }
            }
            CVPixelBufferUnlockBaseAddress(pb, [])

            // 90° clockwise portrait transform: (x, y) -> (naturalH - y, x)
            let transform = CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: CGFloat(naturalH), ty: 0)
            try await makeCustomPixelBufferVideo(
                url: sourceURL,
                width: naturalW,
                height: naturalH,
                fps: 10,
                frameCount: 10,
                transform: transform,
                pixelBuffer: pb
            )

            func verifyUprightPortraitGIF(at gifURL: URL, label: String) throws {
                let imageSource = try #require(CGImageSourceCreateWithURL(gifURL as CFURL, nil))
                #expect(CGImageSourceGetCount(imageSource) >= 1, "\(label): GIF must contain at least 1 frame")
                let frame = try #require(CGImageSourceCreateImageAtIndex(imageSource, 0, nil))
                #expect(frame.width == naturalH, "\(label): expected upright width \(naturalH), got \(frame.width)")
                #expect(frame.height == naturalW, "\(label): expected upright height \(naturalW), got \(frame.height)")

                let inset = 15
                let topLeft = samplePixel(frame, x: inset, y: inset)
                let topRight = samplePixel(frame, x: frame.width - inset, y: inset)
                let bottomRight = samplePixel(frame, x: frame.width - inset, y: frame.height - inset)
                let bottomLeft = samplePixel(frame, x: inset, y: frame.height - inset)

                // Under 90° CW rotation:
                //   displayed top-left     = raw bottom-left  (Blue)
                //   displayed top-right    = raw top-left     (Red)
                //   displayed bottom-right = raw top-right    (Green)
                //   displayed bottom-left  = raw bottom-right (Yellow)
                #expect(topLeft.b > 170 && topLeft.r < 70 && topLeft.g < 70, "\(label): Top-left must be Blue, got \(topLeft)")
                #expect(topRight.r > 170 && topRight.g < 70 && topRight.b < 70, "\(label): Top-right must be Red, got \(topRight)")
                #expect(bottomRight.g > 170 && bottomRight.r < 70 && bottomRight.b < 70, "\(label): Bottom-right must be Green, got \(bottomRight)")
                #expect(bottomLeft.r > 170 && bottomLeft.g > 170 && bottomLeft.b < 70, "\(label): Bottom-left must be Yellow, got \(bottomLeft)")
            }

            // 1. Plain GIF export (no videoComposition, full clip)
            _ = try await GIFExporter.export(
                source: sourceURL,
                quality: .maximum,
                destination: fullGIFURL
            )
            try verifyUprightPortraitGIF(at: fullGIFURL, label: "Full rotated GIF")

            // 2. Plain GIF export with a timeRange slice
            let sliceRange = CMTimeRange(
                start: CMTime(seconds: 0.2, preferredTimescale: 600),
                duration: CMTime(seconds: 0.5, preferredTimescale: 600)
            )
            _ = try await GIFExporter.export(
                source: sourceURL,
                quality: .maximum,
                destination: slicedGIFURL,
                timeRange: sliceRange
            )
            try verifyUprightPortraitGIF(at: slicedGIFURL, label: "Sliced rotated GIF")
        }
    }

    @Test("Async HTML MP4 and GIF exports resample sparse unrotated videos independently of source timestamps", .timeLimit(.minutes(1)))
    func sparseUnrotatedVideoResamplesHTMLOverlayBetweenSourceFrames() async throws {
        final class RedSpyHTMLRasterizer: HTMLFrameRasterizing, @unchecked Sendable {
            private let lock = NSLock()
            private var localTimes: [TimeInterval] = []

            func renderFrame(
                payload: HTMLOverlayPayload,
                localTime: TimeInterval,
                duration: TimeInterval,
                canvasSize: CGSize
            ) async throws -> CIImage {
                lock.withLock { localTimes.append(localTime) }
                let rect = CGRect(origin: .zero, size: canvasSize)
                return CIImage(color: CIColor(red: 1, green: 0, blue: 0, alpha: 1)).cropped(to: rect)
            }

            func recordedLocalTimes() -> [TimeInterval] {
                lock.withLock { localTimes }
            }
        }

        let width = 160
        let height = 90
        try await withTemporaryDirectory(prefix: "capso-sparse-html") { dir in
            let sourceURL = dir.url(named: "source.mov")
            let mp4URL = dir.url(named: "out.mp4")
            let gifURL = dir.url(named: "out.gif")

            // Write a real sparse unrotated 2-frame video: black frames ONLY at t = 0.0s and t = 1.8s, total duration 2.0s.
            try await makeVideoFile(
                url: sourceURL,
                width: width,
                height: height,
                duration: 2.0,
                color: .black,
                frameTimestamps: [0.0, 1.8]
            )

            // Verify fixture actually has 2 sparse source samples spanning ~2.0s.
            let sourceDuration = try await videoTrackInfo(url: sourceURL).duration
            #expect(sourceDuration >= 1.9 && sourceDuration <= 2.1, "Expected ~2.0s sparse fixture, got \(sourceDuration)s")

            // HTML overlay active STRICTLY between the two source timestamps: [0.5, 1.2].
            let htmlOverlay = RecordingEffectSegment(
                startTime: 0.5,
                endTime: 1.2,
                payload: .htmlOverlay(HTMLOverlayPayload(
                    templateID: "sparse-test-red",
                    rect: .fullFrame
                ))
            )
            var project = RecordingProject(
                sourceVideoURL: sourceURL,
                showsCursor: false,
                videoDuration: sourceDuration,
                videoSize: CGSize(width: width, height: height),
                recordingAreaSize: CGSize(width: width, height: height),
                backgroundStyle: BackgroundStyle(enabled: false)
            )
            project.effectSegments = [htmlOverlay]

            // 1. MP4 export via async HTML pipeline
            let mp4Spy = RedSpyHTMLRasterizer()
            _ = try await CompositorExporter.export(
                source: sourceURL,
                project: project,
                cursorTimeline: nil,
                zoomInterpolator: nil,
                destination: mp4URL,
                quality: .maximum,
                codec: .h264,
                htmlRasterizer: mp4Spy
            )

            let mp4Times = mp4Spy.recordedLocalTimes()
            #expect(mp4Times.count >= 10, "MP4 export must resample inside [0.5, 1.2] even with sparse source frames; got \(mp4Times.count) calls")
            #expect(mp4Times.allSatisfy { $0 >= 0 && $0 <= 0.71 })

            let mp4OverlayPixel = try await ExportTestFixtures.sampleFrameRGBA(url: mp4URL, at: 0.85)
            let mp4PreOverlayPixel = try await ExportTestFixtures.sampleFrameRGBA(url: mp4URL, at: 0.2)
            #expect(mp4OverlayPixel.r > 180 && mp4OverlayPixel.g < 60 && mp4OverlayPixel.b < 60, "MP4 frame at 0.85s must show red HTML overlay, got \(mp4OverlayPixel)")
            #expect(mp4PreOverlayPixel.r < 40 && mp4PreOverlayPixel.g < 40 && mp4PreOverlayPixel.b < 40, "MP4 frame at 0.2s must remain black, got \(mp4PreOverlayPixel)")

            // 2. GIF export via async HTML pipeline
            let gifSpy = RedSpyHTMLRasterizer()
            _ = try await CompositorExporter.exportGIF(
                source: sourceURL,
                project: project,
                cursorTimeline: nil,
                zoomInterpolator: nil,
                destination: gifURL,
                quality: .web,
                htmlRasterizer: gifSpy
            )

            let gifTimes = gifSpy.recordedLocalTimes()
            #expect(gifTimes.count >= 5, "GIF export must resample inside [0.5, 1.2] even with sparse source frames; got \(gifTimes.count) calls")
            #expect(gifTimes.allSatisfy { $0 >= 0 && $0 <= 0.71 })

            let gifSource = try #require(CGImageSourceCreateWithURL(gifURL as CFURL, nil))
            let gifFrameCount = CGImageSourceGetCount(gifSource)
            #expect(gifFrameCount >= 10, "Expected resampled GIF frames across 2.0s, got \(gifFrameCount)")

            let firstGIFFrame = try #require(CGImageSourceCreateImageAtIndex(gifSource, 0, nil))
            let firstPixel = sampleCenterRGBA(firstGIFFrame)
            #expect(firstPixel.r < 40 && firstPixel.g < 40 && firstPixel.b < 40, "First GIF frame must be black, got \(firstPixel)")

            var foundRedMiddleFrame = false
            for idx in 1..<gifFrameCount {
                if let frame = CGImageSourceCreateImageAtIndex(gifSource, idx, nil) {
                    let px = sampleCenterRGBA(frame)
                    if px.r > 180 && px.g < 60 && px.b < 60 {
                        foundRedMiddleFrame = true
                        break
                    }
                }
            }
            #expect(foundRedMiddleFrame, "GIF export must contain red HTML overlay frames between sparse source timestamps")
        }
    }

    @Test("Downscaled .web MP4 and GIF exports pass logicalOutputSize (1.0x) to HTMLFrameRasterizing", .timeLimit(.minutes(1)))
    func downscaledWebExportPassesLogicalOutputSizeToHTMLRasterizer() async throws {
        let sourceWidth = 1920
        let sourceHeight = 1080
        let source = try await ExportTestFixtures.makeToneVideo(
            width: sourceWidth,
            height: sourceHeight,
            durationSeconds: 0.3,
            fps: 10,
            bgra: (b: 30, g: 30, r: 30, a: 255),
            trackAmplitudes: []
        )
        defer { try? FileManager.default.removeItem(at: source) }

        let paddedBackground = BackgroundStyle(
            enabled: true,
            colorType: .solid,
            solidColor: CodableColor(red: 0.08, green: 0.1, blue: 0.14, alpha: 1.0),
            padding: 40,
            cornerRadius: 16,
            shadowEnabled: false
        )
        var project = RecordingProject(
            sourceVideoURL: source,
            videoDuration: 0.3,
            videoSize: CGSize(width: sourceWidth, height: sourceHeight),
            recordingAreaSize: CGSize(width: sourceWidth, height: sourceHeight),
            backgroundStyle: paddedBackground
        )
        project.effectSegments = [
            RecordingEffectSegment(
                startTime: 0.0,
                endTime: 0.3,
                payload: .htmlOverlay(
                    HTMLOverlayPayload(
                        templateID: "lower-third",
                        parameters: ["title": .string("Web Export")],
                        rect: NormalizedRect(x: 0.08, y: 0.72, width: 0.44, height: 0.2)
                    )
                )
            )
        ]

        let expectedLogicalSize = FrameCompositor(
            sourceSize: project.videoSize,
            backgroundStyle: project.backgroundStyle,
            outputScale: 1.0,
            cropRect: project.cropRect,
            aspectRatio: project.aspectRatio,
            deviceFrame: project.deviceFrame
        ).outputSize
        let expectedWebTargetSize = VideoCodecSettings.targetSize(for: expectedLogicalSize, quality: .web)
        let webScale = expectedWebTargetSize.width / expectedLogicalSize.width
        let expectedDownscaledOutputSize = FrameCompositor(
            sourceSize: project.videoSize,
            backgroundStyle: project.backgroundStyle,
            outputScale: webScale,
            cropRect: project.cropRect,
            aspectRatio: project.aspectRatio,
            deviceFrame: project.deviceFrame
        ).outputSize
        #expect(expectedLogicalSize == CGSize(width: 2000, height: 1160))
        #expect(expectedDownscaledOutputSize.width < expectedLogicalSize.width)
        #expect(abs(expectedDownscaledOutputSize.width - 1280) <= 2)

        // 1. Downscaled .web MP4 export must still lay out HTML at 1.0x logicalOutputSize.
        let mp4Rasterizer = MockHTMLRasterizer()
        let mp4Dest = FileManager.default.temporaryDirectory
            .appendingPathComponent("html-logical-web-\(UUID().uuidString).mp4")
        defer { try? FileManager.default.removeItem(at: mp4Dest) }

        _ = try await CompositorExporter.export(
            source: source,
            project: project,
            cursorTimeline: nil,
            zoomInterpolator: nil,
            applyTrimRegions: true,
            destination: mp4Dest,
            quality: .web,
            codec: .h264,
            htmlRasterizer: mp4Rasterizer
        )

        let mp4Calls = mp4Rasterizer.recordedCalls()
        #expect(!mp4Calls.isEmpty)
        for call in mp4Calls {
            #expect(
                abs(call.size.width - expectedLogicalSize.width) < 1e-3 &&
                abs(call.size.height - expectedLogicalSize.height) < 1e-3,
                "Expected .web MP4 HTML canvasSize \(expectedLogicalSize), got \(call.size)"
            )
        }

        let mp4Asset = AVURLAsset(url: mp4Dest)
        let mp4Track = try #require(try await mp4Asset.loadTracks(withMediaType: .video).first)
        let mp4NaturalSize = try await mp4Track.load(.naturalSize)
        #expect(mp4NaturalSize == expectedDownscaledOutputSize)
        #expect(mp4NaturalSize.width < expectedLogicalSize.width)

        // 2. Downscaled .web GIF export must also lay out HTML at 1.0x logicalOutputSize.
        let gifRasterizer = MockHTMLRasterizer()
        let gifDest = FileManager.default.temporaryDirectory
            .appendingPathComponent("html-logical-web-\(UUID().uuidString).gif")
        defer { try? FileManager.default.removeItem(at: gifDest) }

        _ = try await CompositorExporter.exportGIF(
            source: source,
            project: project,
            applyTrimRegions: true,
            destination: gifDest,
            quality: .web,
            htmlRasterizer: gifRasterizer
        )

        let gifCalls = gifRasterizer.recordedCalls()
        #expect(!gifCalls.isEmpty)
        for call in gifCalls {
            #expect(
                abs(call.size.width - expectedLogicalSize.width) < 1e-3 &&
                abs(call.size.height - expectedLogicalSize.height) < 1e-3,
                "Expected .web GIF HTML canvasSize \(expectedLogicalSize), got \(call.size)"
            )
        }
    }
}
