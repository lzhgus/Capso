import AVFoundation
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
        _ source: URL, _ path: Path, normalize: Bool, mix: [AudioTrackMix] = [],
        trims: [TrimRegion] = [TrimRegion(startTime: 1.5, endTime: 2)], timeRange: CMTimeRange? = nil
    ) async throws -> URL {
        let destination = FileManager.default.temporaryDirectory
            .appendingPathComponent("capso-normalize-\(UUID().uuidString).mp4")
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

    private func samples(of url: URL) async throws -> [Float] {
        let asset = AVURLAsset(url: url)
        let track = try #require(try await asset.loadTracks(withMediaType: .audio).first)
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVNumberOfChannelsKey: 2,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsNonInterleaved: false,
            AVLinearPCMIsBigEndianKey: false,
        ])
        reader.add(output)
        #expect(reader.startReading())
        var samples: [Float] = []
        while let buffer = output.copyNextSampleBuffer() {
            guard let block = CMSampleBufferGetDataBuffer(buffer) else { continue }
            samples += try block.dataBytes().withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
        }
        #expect(reader.status == .completed)
        return samples
    }

    /// Between two times, in dBFS.
    private func level(_ samples: [Float], from start: Double, to end: Double) -> Double {
        let part = samples[Int(start * 48_000) * 2..<Int(end * 48_000) * 2]
        let energy = part.reduce(0.0) { $0 + Double($1) * Double($1) }
        return 10 * log10(energy / Double(part.count))
    }

    private func peakDecibels(_ samples: [Float]) -> Double {
        20 * log10(Double(samples.map(abs).max() ?? 0))
    }

    /// Compressed video samples, which only stay the same if the video was copied.
    private func videoBytes(of url: URL) async throws -> [Data] {
        let asset = AVURLAsset(url: url)
        let track = try #require(try await asset.loadTracks(withMediaType: .video).first)
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
        reader.add(output)
        #expect(reader.startReading())
        var frames: [Data] = []
        while let buffer = output.copyNextSampleBuffer() {
            if let block = CMSampleBufferGetDataBuffer(buffer) { frames.append(try block.dataBytes()) }
        }
        return frames
    }

    private static func sine(_ time: Double, level decibels: Double) -> Float {
        Float(pow(10, decibels / 20) * 2.0.squareRoot() * sin(2 * .pi * 440 * time))
    }

    @Test("Quiet audio gets louder on every path, and only when asked to", arguments: Path.allCases)
    func quietAudio(path: Path) async throws {
        let source = try await DualAudioFixture.make(
            audioTrackCount: 1, durationSeconds: 2, audio: { Self.sine($1, level: -30) }
        )
        defer { try? FileManager.default.removeItem(at: source) }
        let plain = try await export(source, path, normalize: false)
        defer { try? FileManager.default.removeItem(at: plain) }
        let normalized = try await export(source, path, normalize: true)
        defer { try? FileManager.default.removeItem(at: normalized) }

        let before = try await samples(of: plain)
        let after = try await samples(of: normalized)
        #expect(abs(level(before, from: 0.2, to: 1.2) + 30) < 0.5)
        #expect(abs(level(after, from: 0.2, to: 1.2) + 18) < 0.5, "\(level(after, from: 0.2, to: 1.2))")
        #expect(peakDecibels(after) <= -1)
        #expect(abs(before.count - after.count) <= 2048 * 2)

        if path == .passthrough {
            let original = try await videoBytes(of: source)
            #expect(!original.isEmpty)
            #expect(try await videoBytes(of: normalized) == original)
        }
    }

    @Test("Speech next to loud clicks gets louder without clipping", arguments: Path.allCases)
    func loudPeaks(path: Path) async throws {
        // 5 ms clicks at -2 dBFS over speech at -24 dBFS.
        let source = try await DualAudioFixture.make(audioTrackCount: 1, durationSeconds: 2, audio: { _, time in
            let isClick = time.truncatingRemainder(dividingBy: 0.5) < 0.005 && time > 0.1
            return isClick ? Float(pow(10, -2.0 / 20) * sin(2 * .pi * 1000 * time)) : Self.sine(time, level: -24)
        })
        defer { try? FileManager.default.removeItem(at: source) }
        let result = try await export(source, path, normalize: true)
        defer { try? FileManager.default.removeItem(at: result) }

        let output = try await samples(of: result)
        #expect(level(output, from: 0.1, to: 0.45) > -21, "\(level(output, from: 0.1, to: 0.45))")
        #expect(peakDecibels(output) <= -0.8, "\(peakDecibels(output))")
    }

    @Test("Loudness is measured on what is exported: the mix, the cut and the time range")
    func measuresTheOutput() async throws {
        // Loud for the first second, then quiet. The second track is always loud.
        let source = try await DualAudioFixture.make(durationSeconds: 2, audio: { track, time in
            Self.sine(time, level: track == 1 || time < 1 ? -10 : -26)
        })
        defer { try? FileManager.default.removeItem(at: source) }
        let mix = [AudioTrackMix(id: 0, label: ""), AudioTrackMix(id: 1, label: "", isMuted: true)]

        let cut = try await export(
            source, .cut, normalize: true, mix: mix, trims: [TrimRegion(startTime: 0, endTime: 1.1)]
        )
        defer { try? FileManager.default.removeItem(at: cut) }
        #expect(abs(level(try await samples(of: cut), from: 0.2, to: 0.7) + 16) < 0.5)

        let ranged = try await export(source, .passthrough, normalize: true, mix: mix, timeRange: CMTimeRange(
            start: CMTime(value: 11, timescale: 10), end: CMTime(value: 2, timescale: 1)
        ))
        defer { try? FileManager.default.removeItem(at: ranged) }
        #expect(abs(level(try await samples(of: ranged), from: 0.2, to: 0.7) + 16) < 0.5)
    }

    @Test("Recordings without audible sound still export", arguments: [0, 1])
    func noAudibleAudio(audioTracks: Int) async throws {
        let source = try await DualAudioFixture.make(audioTrackCount: audioTracks)
        defer { try? FileManager.default.removeItem(at: source) }
        let mix = [AudioTrackMix(id: 0, label: "", isMuted: true)]
        let result = try await export(source, .passthrough, normalize: true, mix: mix)
        defer { try? FileManager.default.removeItem(at: result) }
        let asset = AVURLAsset(url: result)
        #expect(try await asset.loadTracks(withMediaType: .audio).isEmpty)
        #expect(try await asset.loadTracks(withMediaType: .video).count == 1)
    }
}

extension AudioNormalizationExportTests {
    @Test("Both sides reach zero across a PCM buffer boundary, without fading speed-only changes")
    func fadeAcrossBuffers() {
        let fades = AudioSeamFade(timeline: CompositionTimeline(segments: [
            .init(compositionStart: 0, sourceStart: 0, duration: 0.5, speed: 2),
            .init(compositionStart: 0.5, sourceStart: 1, duration: 0.5),
            .init(compositionStart: 1, sourceStart: 2, duration: 1),
        ]))
        #expect(fades.joins == [48_000])
        var pcm: [Float] = []
        for start in [47_700, 48_000] {
            var samples = [Float](repeating: 1, count: 600)
            AudioSeamFade.apply(to: &samples, start: start, joins: fades.overlapping(start: start, count: 300))
            pcm += samples
        }
        #expect(pcm.count == 1200)
        #expect(pcm[598...601].allSatisfy { $0 == 0 })
        #expect(pcm[0...121].allSatisfy { $0 == 1 })
        #expect(pcm[1078...].allSatisfy { $0 == 1 })
        #expect(abs(pcm[360] - 0.5) < 0.01)
    }

    @Test("An AAC export smooths an opposite-phase splice without changing duration", arguments: [false, true])
    func seam(normalize: Bool) async throws {
        let source = try await DualAudioFixture.make(audioTrackCount: 1, durationSeconds: 2, audio: { _, time in
            Float(0.4 * cos(2 * .pi * 441 * time))
        })
        defer { try? FileManager.default.removeItem(at: source) }
        let output = try await export(source, .cut, normalize: normalize, trims: [.init(startTime: 1, endTime: 1.5)])
        defer { try? FileManager.default.removeItem(at: output) }
        let duration = try await AVURLAsset(url: output).load(.duration).seconds
        #expect(abs(duration - 1.5) < 0.002)
        let pcm = try await samples(of: output)
        let join = 48_000 * 2
        #expect(abs(pcm[join] - pcm[join - 2]) < 0.02)
        #expect(level(pcm, from: 0.9995, to: 1.0005) < level(pcm, from: 0.98, to: 0.99) - 15)
    }
}
