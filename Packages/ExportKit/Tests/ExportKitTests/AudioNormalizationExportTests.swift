import AVFoundation
import CapsoTestSupport
import EditorKit
import Foundation
import SharedKit
import Testing
@testable import ExportKit

@Suite("Audio normalization export", .serialized)
struct AudioNormalizationExportTests {
    enum Path: CaseIterable {
        case passthrough, cut, composited
    }

    private func export(
        _ source: URL, _ path: Path, normalize: Bool, destination: URL, mix: [AudioTrackMix] = [],
        trims: [TrimRegion] = [TrimRegion(startTime: 1.5, endTime: 2)], timeRange: CMTimeRange? = nil
    ) async throws -> URL {
        switch path {
        case .passthrough:
            return try await VideoExporter.export(source: source, options: ExportOptions(
                format: .mp4, quality: .maximum, destination: destination, timeRange: timeRange,
                audioMix: mix, normalizeAudio: normalize
            ))
        case .cut:
            return try await CutExporter.exportMP4(
                source: source, trimRegions: trims, quality: .maximum, audioMix: mix,
                normalizeAudio: normalize, destination: destination
            )
        case .composited:
            let size = CGSize(width: 160, height: 120)
            return try await CompositorExporter.export(
                source: source,
                project: RecordingProject(
                    sourceVideoURL: source, showsCursor: false, videoDuration: 2,
                    videoSize: size, recordingAreaSize: size, backgroundStyle: BackgroundStyle(enabled: true)
                ),
                cursorTimeline: nil, zoomInterpolator: nil, destination: destination, quality: .maximum,
                audioMix: mix, normalizeAudio: normalize
            )
        }
    }

    private static func sine(_ time: Double, level decibels: Double) -> Float {
        Float(pow(10, decibels / 20) * 2.0.squareRoot() * sin(2 * .pi * 440 * time))
    }

    @Test("Quiet audio gets louder on every path, and only when asked to", arguments: Path.allCases)
    func quietAudio(path: Path) async throws {
        try await withTemporaryDirectory(prefix: "capso-norm-quiet") { dir in
            let source = try await makeVideoFile(
                url: dir.url(named: "source.mov"),
                duration: 2,
                audioConfig: VideoAudioConfig(tracks: [
                    AudioTrackFixtureConfig(signal: .custom { Self.sine($0, level: -30) }),
                ])
            )
            let plain = try await export(source, path, normalize: false, destination: dir.url(named: "plain.mp4"))
            let normalized = try await export(source, path, normalize: true, destination: dir.url(named: "norm.mp4"))

            let before = try await readAudioPCMSamples(of: plain)
            let after = try await readAudioPCMSamples(of: normalized)
            #expect(abs(audioLevelDBFS(before, from: 0.2, to: 1.2) + 30) < 0.5)
            #expect(abs(audioLevelDBFS(after, from: 0.2, to: 1.2) + 18) < 0.5, "\(audioLevelDBFS(after, from: 0.2, to: 1.2))")
            #expect(audioPeakDBFS(after) <= -1)
            #expect(abs(before.count - after.count) <= 2048 * 2)

            if path == .passthrough {
                let original = try await readCompressedVideoPackets(of: source)
                #expect(!original.isEmpty)
                #expect(try await readCompressedVideoPackets(of: normalized) == original)
            }
        }
    }

    @Test("Speech next to loud clicks gets louder without clipping", arguments: Path.allCases)
    func loudPeaks(path: Path) async throws {
        try await withTemporaryDirectory(prefix: "capso-norm-peaks") { dir in
            // 5 ms clicks at -2 dBFS over speech at -24 dBFS.
            let source = try await makeVideoFile(
                url: dir.url(named: "source.mov"),
                duration: 2,
                audioConfig: VideoAudioConfig(tracks: [
                    AudioTrackFixtureConfig(signal: .custom { time in
                        let isClick = time.truncatingRemainder(dividingBy: 0.5) < 0.005 && time > 0.1
                        return isClick ? Float(pow(10, -2.0 / 20) * sin(2 * .pi * 1000 * time)) : Self.sine(time, level: -24)
                    }),
                ])
            )
            let result = try await export(source, path, normalize: true, destination: dir.url(named: "norm.mp4"))

            let output = try await readAudioPCMSamples(of: result)
            #expect(audioLevelDBFS(output, from: 0.1, to: 0.45) > -21, "\(audioLevelDBFS(output, from: 0.1, to: 0.45))")
            #expect(audioPeakDBFS(output) <= -0.8, "\(audioPeakDBFS(output))")
        }
    }

    @Test("Loudness is measured on what is exported: the mix, the cut and the time range")
    func measuresTheOutput() async throws {
        try await withTemporaryDirectory(prefix: "capso-norm-output") { dir in
            // Loud for the first second, then quiet. The second track is always loud.
            let source = try await makeVideoFile(
                url: dir.url(named: "source.mov"),
                duration: 2,
                audioConfig: VideoAudioConfig(tracks: [
                    AudioTrackFixtureConfig(signal: .custom { time in Self.sine(time, level: time < 1 ? -10 : -26) }),
                    AudioTrackFixtureConfig(signal: .custom { time in Self.sine(time, level: -10) }),
                ])
            )
            let mix = [AudioTrackMix(id: 0, label: ""), AudioTrackMix(id: 1, label: "", isMuted: true)]

            let cut = try await export(
                source, .cut, normalize: true, destination: dir.url(named: "cut.mp4"),
                mix: mix, trims: [TrimRegion(startTime: 0, endTime: 1.1)]
            )
            #expect(abs(audioLevelDBFS(try await readAudioPCMSamples(of: cut), from: 0.2, to: 0.7) + 16) < 0.5)

            let ranged = try await export(
                source, .passthrough, normalize: true, destination: dir.url(named: "ranged.mp4"),
                mix: mix, timeRange: CMTimeRange(
                    start: CMTime(value: 11, timescale: 10), end: CMTime(value: 2, timescale: 1)
                )
            )
            #expect(abs(audioLevelDBFS(try await readAudioPCMSamples(of: ranged), from: 0.2, to: 0.7) + 16) < 0.5)
        }
    }

    @Test("Recordings without audible sound still export", arguments: [0, 1])
    func noAudibleAudio(audioTracks: Int) async throws {
        try await withTemporaryDirectory(prefix: "capso-norm-silent") { dir in
            let source = try await makeVideoFile(
                url: dir.url(named: "source.mov"),
                duration: 1,
                audioConfig: audioTracks == 0 ? .none : .silent(tracks: audioTracks)
            )
            let mix = [AudioTrackMix(id: 0, label: "", isMuted: true)]
            let result = try await export(
                source, .passthrough, normalize: true, destination: dir.url(named: "out.mp4"), mix: mix
            )
            let info = try await videoTrackInfo(url: result)
            #expect(info.audioTrackCount == 0)
            #expect(info.videoTrackCount == 1)
        }
    }

    @Test("Fork export pipeline preserves per-track audio mix and Normalize Audio")
    func forkPipelinePreservesPerTrackMixAndNormalization() async throws {
        try await withTemporaryDirectory(prefix: "capso-fork-mix") { dir in
            // Track 0 is quiet (-28 dBFS); track 1 is loud (-8 dBFS).
            let source = try await makeVideoFile(
                url: dir.url(named: "source.mov"),
                duration: 2,
                audioConfig: VideoAudioConfig(tracks: [
                    AudioTrackFixtureConfig(signal: .custom { Self.sine($0, level: -28) }),
                    AudioTrackFixtureConfig(signal: .custom { Self.sine($0, level: -8) }),
                ])
            )

            var project = RecordingProject(
                sourceVideoURL: source,
                showsCursor: false,
                videoDuration: 2,
                videoSize: CGSize(width: 160, height: 120),
                recordingAreaSize: CGSize(width: 160, height: 120),
                backgroundStyle: BackgroundStyle(enabled: false)
            )
            // Force the fork export pipeline via cropRect.
            project.cropRect = NormalizedRect(x: 0.05, y: 0.05, width: 0.9, height: 0.9)

            let mix = [
                AudioTrackMix(id: 0, label: "System Audio", volume: 1.0, isMuted: false),
                AudioTrackMix(id: 1, label: "Microphone", volume: 1.0, isMuted: true),
            ]

            let mutedDest = dir.url(named: "fork-mix.mp4")
            _ = try await CompositorExporter.export(
                source: source,
                project: project,
                cursorTimeline: nil,
                zoomInterpolator: nil,
                destination: mutedDest,
                quality: .maximum,
                audioMix: mix,
                normalizeAudio: false
            )
            let mutedLevel = audioLevelDBFS(try await readAudioPCMSamples(of: mutedDest), from: 0.2, to: 1.6)
            #expect(abs(mutedLevel + 28) < 1.5, "Track 1 mute must apply in fork export; got \(mutedLevel) dBFS")

            let normalizedDest = dir.url(named: "fork-norm.mp4")
            _ = try await CompositorExporter.export(
                source: source,
                project: project,
                cursorTimeline: nil,
                zoomInterpolator: nil,
                destination: normalizedDest,
                quality: .maximum,
                audioMix: mix,
                normalizeAudio: true
            )
            let normalizedLevel = audioLevelDBFS(try await readAudioPCMSamples(of: normalizedDest), from: 0.2, to: 1.6)
            #expect(abs(normalizedLevel + 16) < 1.5, "Normalize Audio must boost muted mix to -16 dBFS; got \(normalizedLevel) dBFS")
        }
    }

    @Test("Fork export pipeline preserves speed-segment audio muting")
    func forkPipelinePreservesSpeedSegmentMuting() async throws {
        try await withTemporaryDirectory(prefix: "capso-fork-speed-mute") { dir in
            let source = try await makeVideoFile(
                url: dir.url(named: "source.mov"),
                duration: 3,
                audioConfig: VideoAudioConfig(tracks: [
                    AudioTrackFixtureConfig(signal: .custom { Self.sine($0, level: -16) }),
                ])
            )

            var project = RecordingProject(
                sourceVideoURL: source,
                showsCursor: false,
                videoDuration: 3,
                videoSize: CGSize(width: 160, height: 120),
                recordingAreaSize: CGSize(width: 160, height: 120),
                backgroundStyle: BackgroundStyle(enabled: false)
            )
            project.cropRect = NormalizedRect(x: 0.05, y: 0.05, width: 0.9, height: 0.9)
            project.effectSegments = [
                RecordingEffectSegment(
                    startTime: 1.0,
                    endTime: 2.0,
                    payload: .speed(SpeedEffectPayload(rate: 2.0, muteAudio: true))
                ),
            ]

            let dest = dir.url(named: "fork-speed-mute.mp4")
            _ = try await CompositorExporter.export(
                source: source,
                project: project,
                cursorTimeline: nil,
                zoomInterpolator: nil,
                destination: dest,
                quality: .maximum
            )

            let output = try await readAudioPCMSamples(of: dest)
            let before = audioLevelDBFS(output, from: 0.2, to: 0.8)
            let during = audioLevelDBFS(output, from: 1.1, to: 1.4)
            let after = audioLevelDBFS(output, from: 1.7, to: 2.3)
            #expect(before > -20, "Audio before muted speed segment must stay audible, got \(before)")
            #expect(during < -55, "Audio inside muted speed segment must be silent, got \(during)")
            #expect(after > -20, "Audio after muted speed segment must stay audible, got \(after)")
        }
    }

    @Test("Legacy CutExporter preserves per-track audio mix and Normalize Audio")
    func legacyCutExporterPreservesPerTrackMixAndNormalization() async throws {
        try await withTemporaryDirectory(prefix: "capso-legacy-cut-mix") { dir in
            let source = try await makeVideoFile(
                url: dir.url(named: "source.mov"),
                duration: 2,
                audioConfig: VideoAudioConfig(tracks: [
                    AudioTrackFixtureConfig(signal: .custom { Self.sine($0, level: -28) }),
                    AudioTrackFixtureConfig(signal: .custom { Self.sine($0, level: -8) }),
                ])
            )

            let mix = [
                AudioTrackMix(id: 0, label: "System Audio", volume: 1.0, isMuted: false),
                AudioTrackMix(id: 1, label: "Microphone", volume: 1.0, isMuted: true),
            ]
            let dest = dir.url(named: "legacy-cut-mix.mp4")

            _ = try await CutExporter.exportMP4(
                source: source,
                trimRegions: [],
                quality: .maximum,
                destination: dest,
                codec: .h264,
                speedSegments: [],
                freezeFrameSegments: [],
                audioMix: AudioMixSettings(systemVolume: 1.0, systemMuted: false, microphoneVolume: 0.9, microphoneMuted: false),
                trackMix: mix,
                normalizeAudio: true
            )

            let levelAfter = audioLevelDBFS(try await readAudioPCMSamples(of: dest), from: 0.2, to: 1.6)
            #expect(abs(levelAfter + 16) < 1.5, "Expected -16 dBFS normalized output with track 1 muted; got \(levelAfter) dBFS")
        }
    }

    @Test("Merged fork speed segments preserve both legacy and effect speed intervals with legacy precedence")
    func mergedForkSpeedSegmentsCombineBothRepresentations() {
        var project = RecordingProject(
            sourceVideoURL: URL(fileURLWithPath: "/tmp/nonexistent.mov"),
            videoDuration: 10,
            videoSize: CGSize(width: 160, height: 120),
            recordingAreaSize: CGSize(width: 160, height: 120)
        )
        project.speedSegments = [
            SpeedSegment(startTime: 1.0, endTime: 3.0, rate: 2.0, preservesPitch: false),
        ]
        project.effectSegments = [
            // Partially overlaps legacy [1, 3] -> only [3, 4] should remain from this effect.
            RecordingEffectSegment(startTime: 2.0, endTime: 4.0, payload: .speed(SpeedEffectPayload(rate: 4.0))),
            // Disjoint interval [6, 8] -> fully preserved.
            RecordingEffectSegment(startTime: 6.0, endTime: 8.0, payload: .speed(SpeedEffectPayload(rate: 1.5))),
        ]

        let merged = CompositorExporter.mergedForkSpeedSegments(for: project)
        #expect(merged.count == 3)
        #expect(merged[0].startTime == 1.0 && merged[0].endTime == 3.0 && merged[0].rate == 2.0 && !merged[0].preservesPitch)
        #expect(merged[1].startTime == 3.0 && merged[1].endTime == 4.0 && merged[1].rate == 4.0 && merged[1].preservesPitch)
        #expect(merged[2].startTime == 6.0 && merged[2].endTime == 8.0 && merged[2].rate == 1.5 && merged[2].preservesPitch)
    }

    @Test("ExportCompositionBuilder splits merged uniform-rate slices at mute boundaries")
    func exportCompositionSplitsAudioSlicesAtMuteBoundaries() async throws {
        try await withTemporaryDirectory(prefix: "capso-1x-mute-split") { dir in
            let source = try await makeVideoFile(
                url: dir.url(named: "source.mov"),
                duration: 3,
                audioConfig: VideoAudioConfig(tracks: [
                    AudioTrackFixtureConfig(signal: .custom { Self.sine($0, level: -16) }),
                ])
            )

            var project = RecordingProject(
                sourceVideoURL: source,
                showsCursor: false,
                videoDuration: 3,
                videoSize: CGSize(width: 160, height: 120),
                recordingAreaSize: CGSize(width: 160, height: 120),
                backgroundStyle: BackgroundStyle(enabled: false)
            )
            // Cropping forces the fork pipeline; a 1x muted speed effect over [1, 2] stays merged
            // into a single 0..3s video slice in TimelineMap, so audio insertion must split at [1, 2].
            project.cropRect = NormalizedRect(x: 0.05, y: 0.05, width: 0.9, height: 0.9)
            project.effectSegments = [
                RecordingEffectSegment(
                    startTime: 1.0,
                    endTime: 2.0,
                    payload: .speed(SpeedEffectPayload(rate: 1.0, muteAudio: true))
                ),
            ]

            let dest = dir.url(named: "1x-mute-split.mp4")
            _ = try await CompositorExporter.export(
                source: source,
                project: project,
                cursorTimeline: nil,
                zoomInterpolator: nil,
                destination: dest,
                quality: .maximum
            )

            let output = try await readAudioPCMSamples(of: dest)
            let before = audioLevelDBFS(output, from: 0.2, to: 0.8)
            let during = audioLevelDBFS(output, from: 1.2, to: 1.8)
            let after = audioLevelDBFS(output, from: 2.2, to: 2.8)
            #expect(before > -20, "Audio before 1x muted interval must stay audible, got \(before)")
            #expect(during < -55, "Audio inside 1x muted interval must be silent, got \(during)")
            #expect(after > -20, "Audio after 1x muted interval must stay audible, got \(after)")
        }
    }

    @Test("M4AExporter preserves per-track mix, Normalize Audio, speed segments, and mute intervals")
    func m4aExporterPreservesPerTrackMixNormalizationSpeedAndMuting() async throws {
        try await withTemporaryDirectory(prefix: "capso-m4a-mix-mute") { dir in
            let source = try await makeVideoFile(
                url: dir.url(named: "source.mov"),
                duration: 3,
                audioConfig: VideoAudioConfig(tracks: [
                    AudioTrackFixtureConfig(signal: .custom { Self.sine($0, level: -28) }),
                    AudioTrackFixtureConfig(signal: .custom { Self.sine($0, level: -8) }),
                ])
            )

            let mix = [
                AudioTrackMix(id: 0, label: "System Audio", volume: 1.0, isMuted: false),
                AudioTrackMix(id: 1, label: "Microphone", volume: 1.0, isMuted: true),
            ]
            let dest = dir.url(named: "m4a-mix-mute.m4a")

            _ = try await M4AExporter.export(
                source: source,
                quality: .maximum,
                destination: dest,
                speedSegments: [SpeedSegment(startTime: 1.0, endTime: 2.0, rate: 2.0, preservesPitch: true)],
                trackMix: mix,
                normalizeAudio: true,
                mutedSourceRanges: [1.0...2.0]
            )

            let duration = try await videoTrackInfo(url: dest).duration
            #expect(abs(duration - 2.5) < 0.2, "Expected 2.5s M4A with 2x speed on [1, 2], got \(duration)s")

            let output = try await readAudioPCMSamples(of: dest)
            let before = audioLevelDBFS(output, from: 0.2, to: 0.8)
            let during = audioLevelDBFS(output, from: 1.1, to: 1.4)
            let after = audioLevelDBFS(output, from: 1.7, to: 2.3)
            #expect(abs(before + 16) < 2.0, "Expected normalized -16 dBFS before mute with track 1 muted; got \(before)")
            #expect(during < -55, "Expected muted interval inside M4A; got \(during)")
            #expect(abs(after + 16) < 2.0, "Expected normalized -16 dBFS after mute with track 1 muted; got \(after)")
        }
    }

    @Test("Fallback MP4 and M4A exports apply AudioGainLimiter soft ceiling when Normalize Audio boosts loud peaks")
    func fallbackExportsApplyNormalizationSoftLimiter() async throws {
        try await withTemporaryDirectory(prefix: "capso-fallback-limiter") { dir in
            // 5 ms clicks at -2 dBFS over speech at -24 dBFS (same transient profile as loudPeaks).
            let source = try await makeVideoFile(
                url: dir.url(named: "source.mov"),
                duration: 2,
                audioConfig: VideoAudioConfig(tracks: [
                    AudioTrackFixtureConfig(signal: .custom { time in
                        let isClick = time.truncatingRemainder(dividingBy: 0.5) < 0.005 && time > 0.1
                        return isClick ? Float(pow(10, -2.0 / 20) * sin(2 * .pi * 1000 * time)) : Self.sine(time, level: -24)
                    }),
                ])
            )

            // 1. Fork Compositor MP4 export (forced via cropRect).
            var project = RecordingProject(
                sourceVideoURL: source,
                showsCursor: false,
                videoDuration: 2,
                videoSize: CGSize(width: 160, height: 120),
                recordingAreaSize: CGSize(width: 160, height: 120),
                backgroundStyle: BackgroundStyle(enabled: false),
                normalizeAudio: true
            )
            project.cropRect = NormalizedRect(x: 0.05, y: 0.05, width: 0.9, height: 0.9)
            let mp4Dest = dir.url(named: "fallback-limiter.mp4")
            _ = try await CompositorExporter.export(
                source: source,
                project: project,
                cursorTimeline: nil,
                zoomInterpolator: nil,
                destination: mp4Dest,
                quality: .maximum,
                normalizeAudio: true
            )

            // 2. M4A export with normalizeAudio: true.
            let m4aDest = dir.url(named: "m4a-limiter.m4a")
            _ = try await M4AExporter.export(
                source: source,
                quality: .maximum,
                destination: m4aDest,
                normalizeAudio: true
            )

            for dest in [mp4Dest, m4aDest] {
                let output = try await readAudioPCMSamples(of: dest)
                let speechLevel = audioLevelDBFS(output, from: 0.1, to: 0.45)
                let peakDB = audioPeakDBFS(output)
                #expect(speechLevel > -21, "Expected boosted speech in \(dest.lastPathComponent), got \(speechLevel) dBFS")
                #expect(peakDB <= -0.8, "Expected AudioGainLimiter -1 dBFS soft ceiling in \(dest.lastPathComponent), got \(peakDB) dBFS")
            }
        }
    }
}
