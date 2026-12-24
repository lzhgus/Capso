import AVFoundation
import Foundation
import Testing
@testable import EditorKit

@Suite("UnifiedAudioAnalyzer", .serialized)
struct UnifiedAudioAnalyzerTests {

    private func mix(_ volumes: [Double]) -> [AudioTrackMix] {
        volumes.enumerated().map { AudioTrackMix(id: $0, label: "", volume: $1, isMuted: $1 == 0) }
    }

    private func expectRegions(
        _ regions: [TrimRegion],
        _ expected: [TrimRegion],
        tolerance: Double = 0.05,
        sourceLocation: SourceLocation = #_sourceLocation
    ) {
        #expect(regions.count == expected.count, "Expected \(expected), got \(regions)", sourceLocation: sourceLocation)
        for (a, b) in zip(regions, expected) {
            #expect(abs(a.startTime - b.startTime) <= tolerance, "\(a) vs \(b)", sourceLocation: sourceLocation)
            #expect(abs(a.endTime - b.endTime) <= tolerance, "\(a) vs \(b)", sourceLocation: sourceLocation)
        }
    }

    private func expectWaveformParity(
        _ actual: AudioWaveformData,
        _ expected: AudioWaveformData,
        tolerance: Float = 0.005,
        sourceLocation: SourceLocation = #_sourceLocation
    ) {
        #expect(actual.bucketCount == expected.bucketCount, sourceLocation: sourceLocation)
        #expect(abs(actual.duration - expected.duration) < 1e-6, sourceLocation: sourceLocation)
        #expect(actual.trackPeaks.count == expected.trackPeaks.count, sourceLocation: sourceLocation)
        for (tIdx, (aTrack, bTrack)) in zip(actual.trackPeaks, expected.trackPeaks).enumerated() {
            #expect(aTrack.count == bTrack.count, sourceLocation: sourceLocation)
            for (bIdx, (a, b)) in zip(aTrack, bTrack).enumerated() {
                #expect(abs(a - b) <= tolerance, "track \(tIdx) bucket \(bIdx): \(a) vs \(b)", sourceLocation: sourceLocation)
            }
        }
    }

    // MARK: - Parity Tests

    @Test("Single-track parity: waveform, normalization, silence, and 10ms RMS envelope", arguments: [1, 2] as [AVAudioChannelCount])
    func singleTrackParity(channels: AVAudioChannelCount) async throws {
        let movie = try await ToneMovie(
            tracks: [[0...1.5, 3.5...5.0]],
            duration: 5.0,
            amplitude: 0.1,
            channels: channels
        )

        let expectedWaveform = try await UnifiedAudioAnalyzer.analyze(
            url: movie.url,
            options: UnifiedAudioAnalysisOptions(
                waveformBucketCount: 50,
                includeWaveform: true,
                includeNormalization: false,
                includeSilence: false,
                includeRMSEnvelope: false
            )
        ).waveform
        let expectedPlan = try await AudioNormalizer.analyze(url: movie.url)
        let expectedSilences = try await SilenceDetector.detectSilences(in: movie.url)

        let unified = try await UnifiedAudioAnalyzer.analyze(
            url: movie.url,
            options: UnifiedAudioAnalysisOptions(waveformBucketCount: 50)
        )

        // 1. Duration & waveform parity
        #expect(abs(unified.duration - 5.0) < 0.02)
        expectWaveformParity(unified.waveform, expectedWaveform)

        // 2. Normalization plan parity
        #expect(abs(unified.normalizationPlan.activeRMSDecibels - expectedPlan.activeRMSDecibels) < 0.05)
        #expect(abs(unified.normalizationPlan.peakLinear - expectedPlan.peakLinear) < 0.002)
        #expect(abs(unified.normalizationPlan.linearGain - expectedPlan.linearGain) < 0.02)

        // 3. Silence regions & silenceRanges parity
        expectRegions(unified.silenceRegions, expectedSilences, tolerance: 0.05)
        #expect(unified.silenceRanges.count == unified.silenceRegions.count)
        if let first = unified.silenceRegions.first, let firstRange = unified.silenceRanges.first {
            #expect(firstRange.start == first.startTime && firstRange.end == first.endTime)
        }

        // 4. 10ms RMS envelope parity (~500 frames for 5s; speech ~-23 dBFS, silence ~-120 dBFS)
        #expect(unified.rmsEnvelopeDBFS.count >= 495 && unified.rmsEnvelopeDBFS.count <= 505)
        let activeSlice = unified.rmsEnvelopeDBFS[20..<130]
        let silentSlice = unified.rmsEnvelopeDBFS[180..<320]
        let avgActive = activeSlice.reduce(0, +) / Float(activeSlice.count)
        let avgSilent = silentSlice.reduce(0, +) / Float(silentSlice.count)
        #expect(abs(avgActive - (-23.0)) < 0.5, "Expected ~-23 dBFS active tone, got \(avgActive)")
        #expect(avgSilent < -100.0, "Expected silence floor <-100 dBFS, got \(avgSilent)")
    }

    @Test("Multi-track parity: mix volumes, mutes, keptRanges, and timeRange")
    func multiTrackParity() async throws {
        let movie = try await ToneMovie(
            tracks: [[0...1.5, 4.0...5.5], [0...5.5]],
            duration: 5.5,
            amplitude: 0.1,
            channels: 1
        )

        // Mute track 1 -> track 0 has silence in [1.5, 4.0]
        let trackMix = mix([1.0, 0.0])
        let expectedWaveform = try await UnifiedAudioAnalyzer.analyze(
            url: movie.url,
            options: UnifiedAudioAnalysisOptions(
                waveformBucketCount: 55,
                includeWaveform: true,
                includeNormalization: false,
                includeSilence: false,
                includeRMSEnvelope: false
            )
        ).waveform
        let expectedPlan = try await AudioNormalizer.analyze(url: movie.url, audioTracks: trackMix)
        let expectedSilences = try await SilenceDetector.detectSilences(in: movie.url, audioTracks: trackMix)

        let unified = try await UnifiedAudioAnalyzer.analyze(
            url: movie.url,
            options: UnifiedAudioAnalysisOptions(
                audioTracks: trackMix,
                waveformBucketCount: 55
            )
        )

        // Waveform keeps BOTH un-mixed tracks even though track 1 is muted
        #expect(unified.waveform.trackPeaks.count == 2)
        expectWaveformParity(unified.waveform, expectedWaveform)
        #expect(unified.waveform.trackPeaks[1][25] > 0.08)

        // Normalization & silence reflect muted track 1
        #expect(abs(unified.normalizationPlan.activeRMSDecibels - expectedPlan.activeRMSDecibels) < 0.1)
        #expect(abs(unified.normalizationPlan.peakLinear - expectedPlan.peakLinear) < 0.005)
        expectRegions(unified.silenceRegions, expectedSilences, tolerance: 0.05)

        // Unmuted track 1 fills the silence gap
        let bothActive = try await UnifiedAudioAnalyzer.analyze(
            url: movie.url,
            options: UnifiedAudioAnalysisOptions(audioTracks: mix([1.0, 0.5]), waveformBucketCount: 55)
        )
        #expect(bothActive.silenceRegions.isEmpty)

        // Custom keptRanges & timeRange parity
        let tracksScaled = mix([1.0, 0.25])
        let kept = [TrimRegion.TimeRange(start: 2.0, end: 3.5)]
        let expectedKeptPlan = try await AudioNormalizer.analyze(
            url: movie.url, audioTracks: tracksScaled, keptRanges: kept
        )
        let unifiedKept = try await UnifiedAudioAnalyzer.analyze(
            url: movie.url,
            options: UnifiedAudioAnalysisOptions(
                audioTracks: tracksScaled,
                keptRanges: kept,
                includeWaveform: false,
                includeNormalization: true,
                includeSilence: false,
                includeRMSEnvelope: false
            )
        )
        #expect(abs(unifiedKept.normalizationPlan.activeRMSDecibels - expectedKeptPlan.activeRMSDecibels) < 0.2)
        #expect(unifiedKept.waveform.isEmpty)
        #expect(unifiedKept.rmsEnvelopeDBFS.isEmpty)

        // All muted -> identity norm, no silences, waveform still populated
        let allMuted = try await UnifiedAudioAnalyzer.analyze(
            url: movie.url,
            options: UnifiedAudioAnalysisOptions(audioTracks: mix([0, 0]), waveformBucketCount: 55)
        )
        #expect(allMuted.normalizationPlan == .identity)
        #expect(allMuted.silenceRegions.isEmpty)
        #expect(allMuted.rmsEnvelopeDBFS.isEmpty)
        expectWaveformParity(allMuted.waveform, expectedWaveform)
    }

    @Test("Custom non-25ms silence window does not share normalization buffers incorrectly")
    func customSilenceWindow() async throws {
        let movie = try await ToneMovie(tracks: [[0...1.5, 3.5...5.0]], duration: 5.0, amplitude: 0.2)
        var silenceConfig = SilenceDetectionConfig()
        silenceConfig.windowDuration = 0.05

        let expected = try await SilenceDetector.detectSilences(in: movie.url, config: silenceConfig)
        let unified = try await UnifiedAudioAnalyzer.analyze(
            url: movie.url,
            options: UnifiedAudioAnalysisOptions(silenceConfig: silenceConfig)
        )
        expectRegions(unified.silenceRegions, expected, tolerance: 0.06)

        // Zero silence windowDuration with includeSilence == false must never divide by zero.
        var zeroSilenceConfig = SilenceDetectionConfig()
        zeroSilenceConfig.windowDuration = 0
        let normOnly = try await UnifiedAudioAnalyzer.analyze(
            url: movie.url,
            options: UnifiedAudioAnalysisOptions(
                silenceConfig: zeroSilenceConfig,
                includeWaveform: false,
                includeNormalization: true,
                includeSilence: false,
                includeRMSEnvelope: false
            )
        )
        #expect(normOnly.silenceRegions.isEmpty)
        #expect(normOnly.normalizationPlan.peakLinear > 0.1)
    }

    @Test("timeRange scopes silence detection and RMS envelope strictly to subrange without false outside cuts")
    func timeRangeParity() async throws {
        // 5.0s asset: loud in [0.0, 1.5], silent in [1.5, 3.5], loud in [3.5, 5.0].
        let movie = try await ToneMovie(
            tracks: [[0...1.5, 3.5...5.0]],
            duration: 5.0,
            amplitude: 0.1,
            channels: 2
        )

        // 1. Subrange covering ONLY the leading loud section [0.0, 1.5]:
        //    Unread [1.5, 5.0] must NOT be classified as -160 dBFS silence cuts, and envelope covers ~1.5s.
        let leadingRange = CMTimeRange(
            start: CMTime(seconds: 0.0, preferredTimescale: 600),
            duration: CMTime(seconds: 1.5, preferredTimescale: 600)
        )
        let leading = try await UnifiedAudioAnalyzer.analyze(
            url: movie.url,
            options: UnifiedAudioAnalysisOptions(timeRange: leadingRange)
        )
        #expect(leading.silenceRegions.isEmpty, "Unread audio outside timeRange must not produce silence cuts: \(leading.silenceRegions)")
        #expect(leading.rmsEnvelopeDBFS.count >= 148 && leading.rmsEnvelopeDBFS.count <= 152)
        let leadingMid = leading.rmsEnvelopeDBFS[20..<130]
        let leadingAvg = leadingMid.reduce(0, +) / Float(leadingMid.count)
        #expect(abs(leadingAvg - (-23.0)) < 0.8, "Expected ~-23 dBFS inside loud subrange, got \(leadingAvg)")

        // 2. Subrange covering ONLY the trailing loud section [3.5, 5.0]:
        //    Unread [0.0, 3.5] must NOT produce silence cuts, and envelope covers ~1.5s of loud audio.
        let trailingRange = CMTimeRange(
            start: CMTime(seconds: 3.5, preferredTimescale: 600),
            duration: CMTime(seconds: 1.5, preferredTimescale: 600)
        )
        let trailing = try await UnifiedAudioAnalyzer.analyze(
            url: movie.url,
            options: UnifiedAudioAnalysisOptions(timeRange: trailingRange)
        )
        #expect(trailing.silenceRegions.isEmpty, "Unread audio before timeRange must not produce silence cuts: \(trailing.silenceRegions)")
        #expect(trailing.rmsEnvelopeDBFS.count >= 148 && trailing.rmsEnvelopeDBFS.count <= 152)
        let trailingMid = trailing.rmsEnvelopeDBFS[20..<130]
        let trailingAvg = trailingMid.reduce(0, +) / Float(trailingMid.count)
        #expect(abs(trailingAvg - (-23.0)) < 0.8, "Expected ~-23 dBFS inside trailing loud subrange, got \(trailingAvg)")

        // 3. Subrange straddling the silence gap [1.0, 4.0]:
        //    Must detect the exact same silence region [1.65, 3.35] as full-file SilenceDetector
        //    and ZERO bogus cuts outside [1.0, 4.0], with ~300 envelope frames.
        let straddleRange = CMTimeRange(
            start: CMTime(seconds: 1.0, preferredTimescale: 600),
            duration: CMTime(seconds: 3.0, preferredTimescale: 600)
        )
        let fullSilences = try await SilenceDetector.detectSilences(in: movie.url)
        let straddle = try await UnifiedAudioAnalyzer.analyze(
            url: movie.url,
            options: UnifiedAudioAnalysisOptions(timeRange: straddleRange)
        )
        expectRegions(straddle.silenceRegions, fullSilences, tolerance: 0.05)
        #expect(straddle.rmsEnvelopeDBFS.count >= 298 && straddle.rmsEnvelopeDBFS.count <= 302)
        // Envelope index 20 (t=1.2s) is loud; index 150 (t=2.5s) is silent; index 275 (t=3.75s) is loud.
        #expect(straddle.rmsEnvelopeDBFS[20] > -30.0)
        #expect(straddle.rmsEnvelopeDBFS[150] < -100.0)
        #expect(straddle.rmsEnvelopeDBFS[275] > -30.0)

        // 4. Negative-start range [-2.0, 2.0) (start = -2s, duration = 4s) intersects with [0, 5.0) -> [0.0, 2.0):
        //    Must produce ~200 envelope frames (NOT 400!) and NO silence cuts (the silent tail [1.5, 2.0] is 0.5s < default 0.8s minDuration).
        let negativeStartRange = CMTimeRange(
            start: CMTime(seconds: -2.0, preferredTimescale: 600),
            duration: CMTime(seconds: 4.0, preferredTimescale: 600)
        )
        let negativeStart = try await UnifiedAudioAnalyzer.analyze(
            url: movie.url,
            options: UnifiedAudioAnalysisOptions(timeRange: negativeStartRange)
        )
        #expect(negativeStart.silenceRegions.isEmpty, "Intersected [0, 2) must not extend into [2, 4) silence: \(negativeStart.silenceRegions)")
        #expect(negativeStart.rmsEnvelopeDBFS.count >= 198 && negativeStart.rmsEnvelopeDBFS.count <= 202)
        #expect(negativeStart.rmsEnvelopeDBFS[50] > -30.0)
        #expect(negativeStart.rmsEnvelopeDBFS[175] < -100.0)

        // 5. Open-ended range [2.0, .indefinite) intersects with [0, 5.0) -> [2.0, 5.0):
        //    Must scope silence detection and envelope strictly to [2.0, 5.0) (~300 frames, silence starts >= 2.0, NOT at 0.0).
        let openEndedRange = CMTimeRange(
            start: CMTime(seconds: 2.0, preferredTimescale: 600),
            duration: .indefinite
        )
        let openEnded = try await UnifiedAudioAnalyzer.analyze(
            url: movie.url,
            options: UnifiedAudioAnalysisOptions(timeRange: openEndedRange)
        )
        #expect(openEnded.rmsEnvelopeDBFS.count >= 298 && openEnded.rmsEnvelopeDBFS.count <= 302)
        #expect(openEnded.rmsEnvelopeDBFS[50] < -100.0)  // t = 2.5s (silent)
        #expect(openEnded.rmsEnvelopeDBFS[200] > -30.0)  // t = 4.0s (loud)
        #expect(openEnded.silenceRegions.count == 1)
        if let region = openEnded.silenceRegions.first {
            #expect(region.startTime >= 1.99 && region.startTime <= 2.25)
            #expect(abs(region.endTime - 3.35) <= 0.08)
        }

        // Open-ended range covering ONLY trailing loud audio [3.5, .indefinite) -> [3.5, 5.0): ZERO silences.
        let openEndedTrailingRange = CMTimeRange(
            start: CMTime(seconds: 3.5, preferredTimescale: 600),
            duration: .indefinite
        )
        let openEndedTrailing = try await UnifiedAudioAnalyzer.analyze(
            url: movie.url,
            options: UnifiedAudioAnalysisOptions(timeRange: openEndedTrailingRange)
        )
        #expect(openEndedTrailing.silenceRegions.isEmpty, "Open-ended [3.5, .indefinite) must not mark [0, 3.5) as silence: \(openEndedTrailing.silenceRegions)")
        #expect(openEndedTrailing.rmsEnvelopeDBFS.count >= 148 && openEndedTrailing.rmsEnvelopeDBFS.count <= 152)

        // 6. ASTRA3-1 / NEON3-2: CMTime.zero has timescale 1; fractional durations (0.25s and 1.60s)
        //    must preserve rational precision and NEVER quantize to 0s or 2s!
        let shortQuarterSecond = CMTimeRange(
            start: .zero,
            duration: CMTime(seconds: 0.25, preferredTimescale: 600)
        )
        let quarterResult = try await UnifiedAudioAnalyzer.analyze(
            url: movie.url,
            options: UnifiedAudioAnalysisOptions(timeRange: shortQuarterSecond)
        )
        #expect(quarterResult.rmsEnvelopeDBFS.count >= 23 && quarterResult.rmsEnvelopeDBFS.count <= 27,
                "0.25s range from CMTime.zero must decode ~25 envelope frames, got \(quarterResult.rmsEnvelopeDBFS.count)")
        #expect(quarterResult.rmsEnvelopeDBFS[10] > -30.0)
        #expect(quarterResult.normalizationPlan.peakLinear > 0.05)
        #expect(quarterResult.normalizationPlan.activeRMSDecibels > -30.0)

        let onePointSixRange = CMTimeRange(
            start: .zero,
            duration: CMTime(seconds: 1.60, preferredTimescale: 600)
        )
        let onePointSixResult = try await UnifiedAudioAnalyzer.analyze(
            url: movie.url,
            options: UnifiedAudioAnalysisOptions(timeRange: onePointSixRange)
        )
        #expect(onePointSixResult.rmsEnvelopeDBFS.count >= 158 && onePointSixResult.rmsEnvelopeDBFS.count <= 162,
                "1.60s range from CMTime.zero must decode ~160 envelope frames (not quantized to 200), got \(onePointSixResult.rmsEnvelopeDBFS.count)")
        #expect(onePointSixResult.rmsEnvelopeDBFS[50] > -30.0)
        #expect(onePointSixResult.silenceRegions.isEmpty)

        // 7. Multi-track reader also receives resolvedRange?.cmRange (preserving fractional 0.25s / 1.60s
        //    and clamped negative start without drift).
        let multiTrackMovie = try await ToneMovie(tracks: [[0...1.5, 3.5...5.0], [0...1.0]], duration: 5.0)
        let multiQuarter = try await UnifiedAudioAnalyzer.analyze(
            url: multiTrackMovie.url,
            options: UnifiedAudioAnalysisOptions(timeRange: shortQuarterSecond)
        )
        #expect(multiQuarter.rmsEnvelopeDBFS.count >= 23 && multiQuarter.rmsEnvelopeDBFS.count <= 27)
        #expect(multiQuarter.rmsEnvelopeDBFS[10] > -30.0)

        let multiOnePointSix = try await UnifiedAudioAnalyzer.analyze(
            url: multiTrackMovie.url,
            options: UnifiedAudioAnalysisOptions(timeRange: onePointSixRange)
        )
        #expect(multiOnePointSix.rmsEnvelopeDBFS.count >= 158 && multiOnePointSix.rmsEnvelopeDBFS.count <= 162)
        #expect(multiOnePointSix.rmsEnvelopeDBFS[50] > -30.0)

        let multiNegStart = try await UnifiedAudioAnalyzer.analyze(
            url: multiTrackMovie.url,
            options: UnifiedAudioAnalysisOptions(timeRange: negativeStartRange)
        )
        #expect(multiNegStart.rmsEnvelopeDBFS.count >= 198 && multiNegStart.rmsEnvelopeDBFS.count <= 202)
        #expect(multiNegStart.rmsEnvelopeDBFS[50] > -30.0)
        #expect(multiNegStart.rmsEnvelopeDBFS[175] < -100.0)
    }

    @Test("Silence detection downmixes stereo via (L + R) * 0.5 before squaring")
    func silenceMonoDownmixEnergyParity() async throws {
        // Construct a stereo WAV/MOV with a signal ONLY on the left channel (R = 0) at amplitude 0.02:
        // - Dual-channel stereo RMS = sqrt((0.02^2/2 + 0) / 2) = 0.01 -> -40.0 dBFS
        // - Mono downmix (L + R) * 0.5 RMS = 0.5 * 0.02 / sqrt(2) = 0.00707 -> -43.01 dBFS
        // With threshold = -41.5 dBFS, mono downmix classifies [1.5, 3.5] as silent whereas stereo would not!
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("capso-mono-downmix-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let wavURL = dir.appendingPathComponent("left-only.wav")
        let sampleRate = 48_000.0
        let duration = 5.0
        let totalFrames = AVAudioFrameCount(duration * sampleRate)
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 2))
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: totalFrames))
        buffer.frameLength = totalFrames
        let ch = try #require(buffer.floatChannelData)
        for i in 0..<Int(totalFrames) {
            let t = Double(i) / sampleRate
            let s = Float(sin(2.0 * .pi * 440.0 * t))
            if t < 1.5 || t >= 3.5 {
                // Loud dual-mono anchors at both ends (~-23 dBFS)
                ch[0][i] = 0.1 * s
                ch[1][i] = 0.1 * s
            } else {
                // Left-only signal in [1.5, 3.5]: stereo RMS = -40.0 dBFS, (L+R)*0.5 RMS = -43.01 dBFS
                ch[0][i] = 0.02 * s
                ch[1][i] = 0.0
            }
        }
        try AVAudioFile(forWriting: wavURL, settings: format.settings).write(from: buffer)

        var config = SilenceDetectionConfig()
        config.thresholdDecibels = -41.5
        let result = try await UnifiedAudioAnalyzer.analyze(
            url: wavURL,
            options: UnifiedAudioAnalysisOptions(silenceConfig: config)
        )
        expectRegions(result.silenceRegions, [TrimRegion(startTime: 1.65, endTime: 3.35)], tolerance: 0.06)
    }

    @Test("Error handling and task cancellation")
    func errorsAndCancellation() async throws {
        let missing = URL(fileURLWithPath: "/nonexistent-unified.mov")
        await #expect(throws: (any Error).self) {
            _ = try await UnifiedAudioAnalyzer.analyze(url: missing)
        }

        let movie = try await ToneMovie(tracks: [[0...1.0]], duration: 1.0)
        let url = movie.url
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await UnifiedAudioAnalyzer.analyze(url: url)
        }
        await #expect(throws: (any Error).self) {
            _ = try await task.value
        }
    }

    // MARK: - Helper for AAC Benchmark Fixture

    /// Creates a 2-track AAC-compressed `.mov` (matching real Capso system + mic recordings).
    private static func makeDualTrackAACMovie(duration: Double) async throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("capso-unified-bench-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("recording.mov")

        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        let sampleRate: Double = 48_000
        let aacSettings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: sampleRate,
            AVNumberOfChannelsKey: 2,
            AVEncoderBitRateKey: 128_000,
        ]
        let sysInput = AVAssetWriterInput(mediaType: .audio, outputSettings: aacSettings)
        let micInput = AVAssetWriterInput(mediaType: .audio, outputSettings: aacSettings)
        sysInput.expectsMediaDataInRealTime = false
        micInput.expectsMediaDataInRealTime = false
        writer.add(sysInput)
        writer.add(micInput)
        #expect(writer.startWriting())
        writer.startSession(atSourceTime: .zero)

        let totalFrames = Int((duration * sampleRate).rounded())
        let chunkFrames = 4096
        let channels = 2

        var asbd = AudioStreamBasicDescription(
            mSampleRate: sampleRate,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            mBytesPerPacket: UInt32(channels * MemoryLayout<Float>.size),
            mFramesPerPacket: 1,
            mBytesPerFrame: UInt32(channels * MemoryLayout<Float>.size),
            mChannelsPerFrame: UInt32(channels),
            mBitsPerChannel: 32,
            mReserved: 0
        )
        var formatDesc: CMAudioFormatDescription?
        #expect(CMAudioFormatDescriptionCreate(
            allocator: kCFAllocatorDefault, asbd: &asbd,
            layoutSize: 0, layout: nil, magicCookieSize: 0, magicCookie: nil,
            extensions: nil, formatDescriptionOut: &formatDesc
        ) == noErr)
        let formatDescription = try #require(formatDesc)

        func makeBuffer(startFrame: Int, frameCount: Int, activeCycleOffset: Int) throws -> CMSampleBuffer {
            var samples = [Float](repeating: 0, count: frameCount * channels)
            for i in 0..<frameCount {
                let globalFrame = startFrame + i
                let sec = Double(globalFrame) / sampleRate
                let cycle = Int(sec) + activeCycleOffset
                let val: Float = (cycle % 4 == 2) ? 0 : (0.25 * Float(sin(2.0 * .pi * 440.0 * sec)))
                samples[i * 2] = val
                samples[i * 2 + 1] = val
            }
            let byteCount = samples.count * MemoryLayout<Float>.size
            var blockBuf: CMBlockBuffer?
            _ = CMBlockBufferCreateWithMemoryBlock(
                allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: byteCount,
                blockAllocator: kCFAllocatorDefault, customBlockSource: nil,
                offsetToData: 0, dataLength: byteCount, flags: 0, blockBufferOut: &blockBuf
            )
            let blockBuffer = try #require(blockBuf)
            _ = samples.withUnsafeBytes { raw in
                CMBlockBufferReplaceDataBytes(with: raw.baseAddress!, blockBuffer: blockBuffer, offsetIntoDestination: 0, dataLength: byteCount)
            }
            var sampleBuf: CMSampleBuffer?
            _ = CMAudioSampleBufferCreateReadyWithPacketDescriptions(
                allocator: kCFAllocatorDefault, dataBuffer: blockBuffer, formatDescription: formatDescription,
                sampleCount: frameCount,
                presentationTimeStamp: CMTime(value: CMTimeValue(startFrame), timescale: CMTimeScale(sampleRate)),
                packetDescriptions: nil, sampleBufferOut: &sampleBuf
            )
            return try #require(sampleBuf)
        }

        var sysCursor = 0
        var micCursor = 0
        while sysCursor < totalFrames || micCursor < totalFrames {
            var progressed = false
            if sysCursor < totalFrames, sysInput.isReadyForMoreMediaData {
                let count = min(chunkFrames, totalFrames - sysCursor)
                #expect(sysInput.append(try makeBuffer(startFrame: sysCursor, frameCount: count, activeCycleOffset: 0)))
                sysCursor += count
                if sysCursor >= totalFrames { sysInput.markAsFinished() }
                progressed = true
            }
            if micCursor < totalFrames, micInput.isReadyForMoreMediaData {
                let count = min(chunkFrames, totalFrames - micCursor)
                #expect(micInput.append(try makeBuffer(startFrame: micCursor, frameCount: count, activeCycleOffset: 0)))
                micCursor += count
                if micCursor >= totalFrames { micInput.markAsFinished() }
                progressed = true
            }
            if !progressed {
                try await Task.sleep(for: .milliseconds(1))
            }
        }
        await writer.finishWriting()
        #expect(writer.status == .completed)
        return url
    }

    // MARK: - BEFORE vs AFTER Benchmark

    @Test("Benchmark BEFORE (multi-pass: waveform + norm + silence + envelope) vs AFTER (UnifiedAudioAnalyzer 1-pass) on 30s dual-track AAC")
    func benchmarkMultiPassVsUnifiedSinglePass() async throws {
        let url = try await Self.makeDualTrackAACMovie(duration: 30.0)
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }

        // Warmup
        _ = try await UnifiedAudioAnalyzer.analyze(url: url)

        let iterations = 3
        let clock = ContinuousClock()

        // BEFORE: 4 separate asset passes (waveform + normalization + silence + standalone 10ms envelope)
        let beforeStart = clock.now
        var beforeChecksum: Double = 0
        for _ in 0..<iterations {
            let wf = try await UnifiedAudioAnalyzer.analyze(
                url: url,
                options: UnifiedAudioAnalysisOptions(
                    waveformBucketCount: 240,
                    includeWaveform: true,
                    includeNormalization: false,
                    includeSilence: false,
                    includeRMSEnvelope: false
                )
            ).waveform
            let norm = try await AudioNormalizer.analyze(url: url)
            let sil = try await SilenceDetector.detectSilences(in: url)
            let env = try await UnifiedAudioAnalyzer.analyze(
                url: url,
                options: UnifiedAudioAnalysisOptions(
                    includeWaveform: false,
                    includeNormalization: false,
                    includeSilence: false,
                    includeRMSEnvelope: true
                )
            )
            beforeChecksum += Double(wf.bucketCount) + norm.activeRMSDecibels + Double(sil.count) + Double(env.rmsEnvelopeDBFS.count)
        }
        let beforeElapsed = clock.now - beforeStart
        let beforeMs = (Double(beforeElapsed.components.seconds) * 1000.0 + Double(beforeElapsed.components.attoseconds) / 1e15) / Double(iterations)

        // AFTER: 1 unified single-pass AVAssetReader decode producing all 4 outputs simultaneously
        let afterStart = clock.now
        var afterChecksum: Double = 0
        for _ in 0..<iterations {
            let res = try await UnifiedAudioAnalyzer.analyze(
                url: url,
                options: UnifiedAudioAnalysisOptions(waveformBucketCount: 240)
            )
            afterChecksum += Double(res.waveform.bucketCount) + res.normalizationPlan.activeRMSDecibels + Double(res.silenceRegions.count) + Double(res.rmsEnvelopeDBFS.count)
        }
        let afterElapsed = clock.now - afterStart
        let afterMs = (Double(afterElapsed.components.seconds) * 1000.0 + Double(afterElapsed.components.attoseconds) / 1e15) / Double(iterations)

        let speedup = beforeMs / max(afterMs, 0.001)
        print(String(format: "[BENCH][EditorKit][UnifiedAudio] 30s dual-track AAC (4 outputs): BEFORE(4-pass)=%.2f ms vs AFTER(1-pass)=%.2f ms (%.2fx speedup)", beforeMs, afterMs, speedup))
        #expect(abs(beforeChecksum - afterChecksum) < 10.0)
        #expect(afterMs < beforeMs)
    }
}
