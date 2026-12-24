import AVFoundation
import Foundation
import Testing
@testable import EditorKit

@Suite("Audio normalization and waveform")
struct AudioNormalizerTests {

    // MARK: - Limiter

    @Test("Samples below the knee are only scaled")
    func linearRegion() {
        for sample: Float in [-0.35, -0.1, 0, 0.001, 0.2, 0.35] {
            #expect(AudioGainLimiter.processSample(sample, gain: 2) == sample * 2)
        }
        #expect(AudioGainLimiter.processSample(AudioGainLimiter.kneeStartLinear, gain: 1) == AudioGainLimiter.kneeStartLinear)
    }

    @Test("Output stays finite and at or below -1 dBFS for any input")
    func ceiling() {
        for sample: Float in [0.9, 1, 1.5, 100, .greatestFiniteMagnitude, .nan, .infinity] {
            for gain: Float in [0.25, 1, 4] {
                for signed in [sample, -sample] {
                    let output = AudioGainLimiter.processSample(signed, gain: gain)
                    #expect(output.isFinite && abs(output) <= 0.8912509, "\(signed) × \(gain) = \(output)")
                }
            }
        }
        #expect(AudioGainLimiter.processSample(.nan, gain: 1) == 0)
        #expect(AudioGainLimiter.processSample(.infinity, gain: 1) == 0)
        #expect(AudioGainLimiter.processSample(100, gain: 1) == 0.8912509)
        #expect(AudioGainLimiter.processSample(-100, gain: 1) == -0.8912509)
    }

    @Test("The curve rises smoothly, without a step or kink at the knee")
    func smoothCurve() {
        let step: Float = 0.001
        let outputs = (0...2000).map { AudioGainLimiter.processSample(Float($0) * step, gain: 1) }
        let slopes = zip(outputs.dropFirst(), outputs).map { ($0 - $1) / step }
        #expect(slopes.allSatisfy { $0 >= 0 && $0 < 1.001 })
        #expect(zip(slopes.dropFirst(), slopes).allSatisfy { abs($0 - $1) < 0.02 })
        #expect(outputs[800] < 0.8 && outputs[800] > AudioGainLimiter.kneeStartLinear)
    }

    @Test("A buffer is processed in place")
    func buffer() {
        var samples: [Float] = [0.1, -0.2, 2, .nan]
        samples.withUnsafeMutableBufferPointer { AudioGainLimiter.processBuffer($0, gain: 2) }
        #expect(samples == [0.2, -0.4, AudioGainLimiter.processSample(2, gain: 2), 0])
    }

    // MARK: - Plan

    @Test("Loudness is brought to -16 dBFS, within ±12 dB", arguments: [
        (-26.0, 10.0), (-6.0, -10.0), (-16.0, 0.0), (-45.0, 12.0), (0.0, -12.0),
    ])
    func gain(level: Double, expected: Double) {
        let plan = AudioNormalizer.plan(windowDecibels: Array(repeating: level, count: 40), peakLinear: 0.1)
        #expect(abs(plan.activeRMSDecibels - level) < 0.001)
        #expect(abs(plan.gainDecibels - expected) < 0.05, "\(plan)")
        #expect(plan.isIdentity == (expected == 0))
    }

    @Test("Silence and background noise aren't amplified")
    func silence() {
        #expect(AudioNormalizer.plan(windowDecibels: [], peakLinear: 0) == .identity)
        #expect(AudioNormalizer.plan(windowDecibels: Array(repeating: -70, count: 40), peakLinear: 0.001) == .identity)
        #expect(AudioNormalizationPlan.identity.isIdentity)
        #expect(AudioNormalizationPlan.identity.gainDecibels == 0)
    }

    @Test("Long pauses don't count towards the loudness of speech")
    func pauses() {
        let windows = Array(repeating: -160.0, count: 900) + Array(repeating: -70, count: 900)
            + Array(repeating: -20, count: 10)
        let plan = AudioNormalizer.plan(windowDecibels: windows, peakLinear: 0.2)
        #expect(abs(plan.gainDecibels - 4) < 0.01)
    }

    @Test("Audio at the right loudness still needs limiting if it peaks too high")
    func peaksNeedLimiting() {
        #expect(!AudioNormalizer.plan(windowDecibels: [-16], peakLinear: 0.95).isIdentity)
    }

    // MARK: - Analyzing files

    private func mix(_ volumes: [Double]) -> [AudioTrackMix] {
        volumes.enumerated().map { AudioTrackMix(id: $0, label: "", volume: $1, isMuted: $1 == 0) }
    }

    @Test("Volume and mute change the measured loudness, in mono and stereo", arguments: [1, 2] as [AVAudioChannelCount])
    func analyzeMix(channels: AVAudioChannelCount) async throws {
        let movie = try await ToneMovie(
            tracks: [[0...1], [2...3]], duration: 4, amplitude: 0.1, channels: channels
        )
        // A sine's RMS is 3 dB below its peak.
        let full = try await AudioNormalizer.analyze(url: movie.url)
        #expect(abs(full.activeRMSDecibels + 23) < 0.2, "\(full)")
        #expect(abs(full.peakLinear - 0.1) < 0.005)

        let half = try await AudioNormalizer.analyze(url: movie.url, audioTracks: mix([0.5, 0]))
        #expect(abs(half.activeRMSDecibels + 29) < 0.2, "\(half)")
        #expect(abs(half.peakLinear - 0.05) < 0.005)

        #expect(try await AudioNormalizer.analyze(url: movie.url, audioTracks: mix([0, 0])) == .identity)
    }

    @Test("Only the kept parts and the time range are measured")
    func analyzeRanges() async throws {
        let movie = try await ToneMovie(tracks: [[0...1], [2...3]], duration: 4, amplitude: 0.1)
        let tracks = mix([1, 0.25])
        func analyze(_ ranges: [TrimRegion.TimeRange]) async throws -> AudioNormalizationPlan {
            try await AudioNormalizer.analyze(url: movie.url, audioTracks: tracks, keptRanges: ranges)
        }
        let loud = try await analyze([.init(start: 0, end: 1.5)])
        #expect(abs(loud.activeRMSDecibels + 23) < 0.2, "\(loud)")
        let quiet = try await analyze([.init(start: 1.5, end: 2.2), .init(start: 2.5, end: 9)])
        #expect(abs(quiet.activeRMSDecibels + 35) < 0.3, "\(quiet)")
        #expect(quiet.peakLinear < 0.03)
        #expect(try await analyze([.init(start: 1.2, end: 1.8)]) == .identity)
        #expect(try await analyze([]) == .identity)

        let ranged = try await AudioNormalizer.analyze(
            asset: AVURLAsset(url: movie.url), audioTracks: tracks,
            timeRange: CMTimeRange(start: CMTime(value: 3, timescale: 2), end: CMTime(value: 4, timescale: 1))
        )
        #expect(abs(ranged.activeRMSDecibels + 35) < 0.3, "\(ranged)")
    }

    @Test("Unreadable files throw and cancelled work stops")
    func failures() async throws {
        let missing = URL(fileURLWithPath: "/nonexistent.mov")
        await #expect(throws: (any Error).self) { try await AudioNormalizer.analyze(url: missing) }
        await #expect(throws: (any Error).self) {
            _ = try await UnifiedAudioAnalyzer.analyze(
                url: missing,
                options: UnifiedAudioAnalysisOptions(
                    includeWaveform: true,
                    includeNormalization: false,
                    includeSilence: false,
                    includeRMSEnvelope: false
                )
            )
        }

        let movie = try await ToneMovie(tracks: [[0...1]], duration: 1)
        let url = movie.url
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await AudioNormalizer.analyze(url: url)
        }
        await #expect(throws: (any Error).self) { try await task.value }
    }

    // MARK: - Waveform

    @Test("Each track's peaks are at the time of its sound", arguments: [1, 2] as [AVAudioChannelCount])
    func waveform(channels: AVAudioChannelCount) async throws {
        let movie = try await ToneMovie(
            tracks: [[0...1], [2...3]], duration: 4, amplitude: 0.2, channels: channels
        )
        let data = try await UnifiedAudioAnalyzer.analyze(
            url: movie.url,
            options: UnifiedAudioAnalysisOptions(
                waveformBucketCount: 40,
                includeWaveform: true,
                includeNormalization: false,
                includeSilence: false,
                includeRMSEnvelope: false
            )
        ).waveform
        #expect(data.bucketCount == 40 && data.trackPeaks.map(\.count) == [40, 40])
        #expect(abs(data.duration - 4) < 0.01)
        for (track, sound) in [0..<10, 20..<30].enumerated() {
            for bucket in 0..<40 where bucket != sound.lowerBound - 1 && bucket != sound.upperBound {
                let peak = data.trackPeaks[track][bucket]
                #expect(sound.contains(bucket) ? abs(peak - 0.2) < 0.02 : peak < 0.005, "\(track) \(bucket) \(peak)")
            }
        }

        let full = data.mixedAmplitudes(audioTracks: [])
        #expect(abs(full[5] - 0.2) < 0.02 && abs(full[25] - 0.2) < 0.02 && full[15] < 0.005)
        let changed = data.mixedAmplitudes(audioTracks: mix([0, 0.5]))
        #expect(changed[5] == 0 && abs(changed[25] - 0.1) < 0.01)
        let boosted = data.mixedAmplitudes(audioTracks: mix([1, 0.5]), gain: 4, applyLimiter: true)
        #expect(boosted[5] > AudioGainLimiter.kneeStartLinear && boosted[5] <= AudioGainLimiter.ceilingLinear)
        #expect(abs(boosted[25] - 0.4) < 0.04)
        #expect(data.mixedAmplitudes(audioTracks: [], gain: 10)[5] == 1)
    }

    @Test("No audio gives an empty waveform")
    func emptyWaveform() async throws {
        #expect(AudioWaveformData.empty.isEmpty)
        #expect(AudioWaveformData.empty.mixedAmplitudes(audioTracks: []).isEmpty)
        let movie = try await ToneMovie(tracks: [[0...1]], duration: 1)
        let empty = try await UnifiedAudioAnalyzer.analyze(
            url: movie.url,
            options: UnifiedAudioAnalysisOptions(
                waveformBucketCount: 0,
                includeWaveform: true,
                includeNormalization: false,
                includeSilence: false,
                includeRMSEnvelope: false
            )
        ).waveform
        #expect(empty == .empty)
    }

    @Test("Display height rises with the amplitude")
    func displayHeight() {
        #expect(AudioWaveformData.displayHeight(forAmplitude: 0.001) == 0)
        #expect(AudioWaveformData.displayHeight(forAmplitude: -1) == 0)
        #expect(AudioWaveformData.displayHeight(forAmplitude: 3) == 1)
        #expect(abs(AudioWaveformData.displayHeight(forAmplitude: 0.1) - 0.2512) < 0.001)
    }

    // MARK: - Project

    @Test("Cuts and muted speed segments aren't audible")
    func audibleRanges() {
        var project = RecordingProject(
            sourceVideoURL: URL(fileURLWithPath: "/tmp/a.mov"), videoDuration: 10,
            videoSize: CGSize(width: 100, height: 100), recordingAreaSize: CGSize(width: 100, height: 100),
            trimRegions: [TrimRegion(startTime: 0, endTime: 2)]
        )
        #expect(project.audibleRanges == [.init(start: 2, end: 10)])
        project.effectSegments = [RecordingEffectSegment(
            startTime: 4, endTime: 5, payload: .speed(SpeedEffectPayload(rate: 1, muteAudio: true))
        )]
        #expect(project.audibleRanges == [.init(start: 2, end: 4), .init(start: 5, end: 10)])
    }

    @Test("The setting round-trips and is off for older projects")
    func projectCoding() throws {
        let project = RecordingProject(
            sourceVideoURL: URL(fileURLWithPath: "/tmp/a.mov"), videoDuration: 10,
            videoSize: CGSize(width: 100, height: 100), recordingAreaSize: CGSize(width: 100, height: 100),
            normalizeAudio: true
        )
        let data = try JSONEncoder().encode(project)
        #expect(try JSONDecoder().decode(RecordingProject.self, from: data) == project)

        var json = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(json.removeValue(forKey: "normalizeAudio") as? Bool == true)
        let old = try JSONDecoder().decode(
            RecordingProject.self, from: JSONSerialization.data(withJSONObject: json)
        )
        #expect(!old.normalizeAudio && old != project)
    }
}
