// Packages/EditorKit/Tests/EditorKitTests/TimelineMediaAnalyzerTests.swift

import AVFoundation
import CapsoTestSupport
import CoreGraphics
import CoreMedia
import Foundation
import os
import Testing
@testable import EditorKit

@Suite("TimelineMediaAnalyzer")
struct TimelineMediaAnalyzerTests {

    /// Writes a deterministic synthetic QuickTime movie containing:
    /// - 1 video track (`duration` seconds at 15 fps, 160x90, color gradient advancing over time)
    /// - Audio track 0 (mono 44.1 kHz): 440 Hz sine at 0.5 amplitude during `[0, duration/2)`, silence during `[duration/2, duration)`
    /// - Audio track 1 (mono 44.1 kHz): complete silence (verifies silent track normalization stays zero)
    private func makeSyntheticVideoURL(
        in dir: TemporaryTestDirectory,
        name: String = "synthetic.mov",
        duration: TimeInterval = 2.0
    ) async throws -> URL {
        try await makeVideoFile(
            url: dir.url(named: name),
            width: 160,
            height: 90,
            fps: 15,
            duration: duration,
            frameColor: { frameIndex, _ in
                TestRGBA(
                    r: UInt8(min(255, frameIndex * 8)),
                    g: 120,
                    b: UInt8(max(0, 255 - frameIndex * 8))
                )
            },
            audioConfig: VideoAudioConfig(tracks: [
                AudioTrackFixtureConfig(
                    sampleRate: 44_100,
                    channels: 1,
                    signal: .custom { t in
                        t < duration / 2.0 ? Float(0.5 * sin(2.0 * Double.pi * 440.0 * t)) : 0
                    }
                ),
                AudioTrackFixtureConfig(
                    sampleRate: 44_100,
                    channels: 1,
                    signal: .silence
                ),
            ])
        )
    }

    @Test("Extracts clamped thumbnails and multi-track normalized waveform peaks on synthetic fixture")
    func analyzesSyntheticMediaFixture() async throws {
        try await withTemporaryDirectory(prefix: "capso-analyzer-test") { dir in
            let url = try await makeSyntheticVideoURL(in: dir, duration: 2.0)

            let analyzer = TimelineMediaAnalyzer()
            let options = TimelineMediaAnalysisOptions(
                thumbnailCount: 16,
                thumbnailMaxSize: CGSize(width: 120, height: 68),
                waveformBucketCount: 240
            )

            let analysis = try await analyzer.analyze(url: url, options: options)

            #expect(abs(analysis.duration - 2.0) < 0.15)
            #expect(analysis.thumbnails.count == 16)

            for i in 0..<analysis.thumbnails.count {
                let thumb = analysis.thumbnails[i]
                #expect(thumb.image.width > 0 && thumb.image.width <= 120)
                #expect(thumb.image.height > 0 && thumb.image.height <= 68)
                if i > 0 {
                    #expect(thumb.time >= analysis.thumbnails[i - 1].time)
                }
            }

            // Two audio tracks extracted
            #expect(analysis.waveforms.count == 2)
            let toneTrack = analysis.waveforms[0]
            let silentTrack = analysis.waveforms[1]

            #expect(toneTrack.peaks.count == 240)
            #expect(toneTrack.rawPeaks.count == 240)
            #expect(toneTrack.rms.count == 240)
            #expect(silentTrack.peaks.count == 240)

            // All normalized peaks stay within [0, 1]
            #expect(toneTrack.peaks.allSatisfy { $0 >= 0 && $0 <= 1 })

            // First half (sine @ 0.5 amplitude) has high normalized peaks (~1.0) and RMS (~0.353)
            let firstHalfPeaks = toneTrack.peaks[10..<100]
            let secondHalfPeaks = toneTrack.peaks[140..<230]
            let firstHalfAvg = firstHalfPeaks.reduce(0, +) / Float(firstHalfPeaks.count)
            let secondHalfAvg = secondHalfPeaks.reduce(0, +) / Float(secondHalfPeaks.count)
            #expect(firstHalfAvg > 0.85)
            #expect(secondHalfAvg < 0.05)

            // Un-rescaled raw peak should be ~0.5 and RMS ~0.5/sqrt(2) = 0.3535
            let midFirstHalfRMS = toneTrack.rms[50]
            #expect(midFirstHalfRMS > 0.30 && midFirstHalfRMS < 0.40)

            // Silent track remains all zeros
            #expect(silentTrack.peaks.allSatisfy { $0 == 0 })
            #expect(silentTrack.rms.allSatisfy { $0 == 0 })

            // Pipeline integration: extracted track feeds directly into AudioDuckingPlanner
            var mixSettings = AudioMixSettings.default
            mixSettings.duckingEnabled = true
            let ducking = AudioDuckingPlanner.planDucking(microphoneTrack: toneTrack, settings: mixSettings)
            #expect(ducking.speechWindows.count == 1)
            #expect(ducking.speechWindows[0].startTime < 0.15)
            #expect(abs(ducking.speechWindows[0].endTime - 1.0) < 0.15)
            #expect(!ducking.volumeRamps.isEmpty)

            // Second call hits cache and returns matching data
            let cached = try await analyzer.analyze(url: url, options: options)
            #expect(cached.thumbnails.count == analysis.thumbnails.count)
            #expect(cached.waveforms == analysis.waveforms)

            analyzer.clearCache()
        }
    }

    @Test("Option bounds clamp thumbnail count to 12..30 and waveform buckets to 200..400")
    func optionBoundsClamping() {
        let low = TimelineMediaAnalysisOptions(thumbnailCount: 2, waveformBucketCount: 10)
        #expect(low.clampedThumbnailCount == 12)
        #expect(low.clampedWaveformBucketCount == 200)

        let high = TimelineMediaAnalysisOptions(thumbnailCount: 99, waveformBucketCount: 5000)
        #expect(high.clampedThumbnailCount == 30)
        #expect(high.clampedWaveformBucketCount == 400)

        #expect((12...30).contains(TimelineMediaAnalyzer.recommendedThumbnailCount(forDuration: 5.0)))
        #expect((12...30).contains(TimelineMediaAnalyzer.recommendedThumbnailCount(forDuration: 600.0)))
        #expect((200...400).contains(TimelineMediaAnalyzer.recommendedWaveformBucketCount(forDuration: 5.0)))
        #expect((200...400).contains(TimelineMediaAnalyzer.recommendedWaveformBucketCount(forDuration: 600.0)))
    }

    @Test("Cancelled analysis task throws CancellationError cleanly")
    func cancellationSafety() async throws {
        try await withTemporaryDirectory(prefix: "capso-analyzer-cancel") { dir in
            let url = try await makeSyntheticVideoURL(in: dir, duration: 1.0)

            let analyzer = TimelineMediaAnalyzer()
            let task = Task {
                try await analyzer.analyze(url: url)
            }
            task.cancel()

            var threwCancellation = false
            do {
                _ = try await task.value
            } catch is CancellationError {
                threwCancellation = true
            }
            #expect(threwCancellation)
        }
    }

    @Test("combineWaveformPeaks merges multiple tracks via element-wise max")
    func combineWaveformPeaks() {
        #expect(TimelineMediaAnalyzer.combineWaveformPeaks(from: []).isEmpty)

        let trackA = AudioWaveformTrack(trackID: 1, trackIndex: 0, duration: 2.0, peaks: [0.1, 0.8, 0.2])
        #expect(TimelineMediaAnalyzer.combineWaveformPeaks(from: [trackA]) == [0.1, 0.8, 0.2])

        let trackB = AudioWaveformTrack(trackID: 2, trackIndex: 1, duration: 2.0, peaks: [0.5, 0.3, 0.9, 0.4])
        #expect(TimelineMediaAnalyzer.combineWaveformPeaks(from: [trackA, trackB]) == [0.5, 0.8, 0.9, 0.4])
    }

    @Test("Truncated/corrupt audio media throws instead of caching empty or partial waveforms")
    func corruptAudioReadThrowsAndNeverCaches() async throws {
        // Build a fast-start (moov-first) QuickTime movie so asset.load(.duration) and
        // loadTracks(withMediaType: .audio) succeed from the intact header, while truncating
        // the trailing mdat sample data forces AVAssetReader to fail during waveform decoding.
        try await withTemporaryDirectory(prefix: "capso-corrupt-analyzer") { dir in
            let url = dir.url(named: "corrupt.mov")
            let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
            writer.shouldOptimizeForNetworkUse = true

            let sampleRate: Double = 44_100
            let aacSettings: [String: Any] = [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: sampleRate,
                AVNumberOfChannelsKey: 1,
                AVEncoderBitRateKey: 128_000,
            ]
            let audioInput = AVAssetWriterInput(mediaType: .audio, outputSettings: aacSettings)
            audioInput.expectsMediaDataInRealTime = false
            writer.add(audioInput)
            #expect(writer.startWriting())
            writer.startSession(atSourceTime: .zero)

            let totalSamples = Int(sampleRate * 3.0)
            let chunkFrames = 4096

            final class CorruptAudioPump: @unchecked Sendable {
                private let queue = DispatchQueue(label: "capso.test.corrupt-audio-pump")
                private let writer: AVAssetWriter
                private let input: AVAssetWriterInput
                private let sampleRate: Double
                private let totalSamples: Int
                private let chunkFrames: Int
                private var cursor = 0
                private var didResume = false
                private var pendingError: (any Error)?
                private var continuation: CheckedContinuation<Void, any Error>?
                private var statusObservation: NSKeyValueObservation?

                init(
                    writer: AVAssetWriter,
                    input: AVAssetWriterInput,
                    sampleRate: Double,
                    totalSamples: Int,
                    chunkFrames: Int
                ) {
                    self.writer = writer
                    self.input = input
                    self.sampleRate = sampleRate
                    self.totalSamples = totalSamples
                    self.chunkFrames = chunkFrames
                }

                func run() async throws {
                    if Task.isCancelled {
                        if writer.status == .writing {
                            writer.cancelWriting()
                        }
                        throw CancellationError()
                    }
                    try await withTaskCancellationHandler {
                        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, any Error>) in
                            queue.async {
                                if self.didResume {
                                    cont.resume(throwing: self.pendingError ?? CancellationError())
                                    return
                                }
                                self.continuation = cont
                                if Task.isCancelled {
                                    self.fail(CancellationError(), cancelWriter: true)
                                    return
                                }
                                self.statusObservation = self.writer.observe(\.status, options: [.initial, .new]) { [weak self] _, _ in
                                    guard let self else { return }
                                    self.queue.async {
                                        if self.writer.status == .failed || self.writer.status == .cancelled {
                                            self.fail(CapsoTestSupportError.assetWriterFailed(self.writer.error), cancelWriter: false)
                                        }
                                    }
                                }
                                if self.writer.status == .failed || self.writer.status == .cancelled {
                                    self.fail(CapsoTestSupportError.assetWriterFailed(self.writer.error), cancelWriter: false)
                                    return
                                }
                                self.input.requestMediaDataWhenReady(on: self.queue) { [self] in
                                    self.drain()
                                }
                                if self.writer.status == .failed || self.writer.status == .cancelled {
                                    self.fail(CapsoTestSupportError.assetWriterFailed(self.writer.error), cancelWriter: false)
                                }
                            }
                        }
                    } onCancel: {
                        queue.async {
                            self.fail(CancellationError(), cancelWriter: true)
                        }
                    }
                }

                private func drain() {
                    guard !didResume else { return }
                    if writer.status == .failed || writer.status == .cancelled {
                        fail(CapsoTestSupportError.assetWriterFailed(writer.error), cancelWriter: false)
                        return
                    }
                    while input.isReadyForMoreMediaData {
                        if cursor >= totalSamples {
                            finishSuccess()
                            return
                        }
                        let start = cursor
                        let count = min(chunkFrames, totalSamples - start)
                        cursor += count
                        do {
                            let pts = CMTime(value: CMTimeValue(start), timescale: CMTimeScale(sampleRate))
                            let buf = try makeAudioSampleBuffer(
                                sampleRate: sampleRate,
                                channels: 1,
                                frameCount: count,
                                pts: pts,
                                value: { frame, _ in
                                    Float(0.5 * sin(2.0 * Double.pi * 440.0 * Double(start + frame) / sampleRate))
                                }
                            )
                            guard input.append(buf) else {
                                fail(CapsoTestSupportError.assetWriterFailed(writer.error), cancelWriter: true)
                                return
                            }
                        } catch {
                            fail(error, cancelWriter: true)
                            return
                        }
                    }
                }

                private func finishSuccess() {
                    guard !didResume else { return }
                    didResume = true
                    statusObservation?.invalidate()
                    statusObservation = nil
                    input.markAsFinished()
                    let cont = continuation
                    continuation = nil
                    cont?.resume()
                }

                private func fail(_ error: any Error, cancelWriter: Bool) {
                    guard !didResume else { return }
                    didResume = true
                    statusObservation?.invalidate()
                    statusObservation = nil
                    input.markAsFinished()
                    if cancelWriter, writer.status == .writing {
                        writer.cancelWriting()
                    }
                    if let cont = continuation {
                        continuation = nil
                        cont.resume(throwing: error)
                    } else {
                        pendingError = error
                    }
                }
            }

            let pump = CorruptAudioPump(
                writer: writer,
                input: audioInput,
                sampleRate: sampleRate,
                totalSamples: totalSamples,
                chunkFrames: chunkFrames
            )
            try await pump.run()
            await writer.finishWriting()
            #expect(writer.status == .completed)

            // Truncate the second half of the file (inside mdat) while keeping the front moov atom intact.
            let fullData = try Data(contentsOf: url)
            #expect(fullData.count > 4096)
            let truncated = fullData.prefix(fullData.count / 2)
            try truncated.write(to: url, options: .atomic)

            let analyzer = TimelineMediaAnalyzer()
            let options = TimelineMediaAnalysisOptions(
                extractThumbnails: false,
                extractWaveforms: true
            )

            // First call must throw on reader failure.
            await #expect(throws: (any Error).self) {
                _ = try await analyzer.analyze(url: url, options: options)
            }

            // Second call must STILL throw (proving no partial/empty result was stored in the cache).
            await #expect(throws: (any Error).self) {
                _ = try await analyzer.analyze(url: url, options: options)
            }

            await #expect(throws: (any Error).self) {
                _ = try await analyzer.extractWaveforms(url: url, bucketCount: 200)
            }
        }
    }

    @Test("canAdd(output) failure throws instead of fabricating or caching silent waveforms")
    func readerCanAddFailureThrowsAndNeverCachesSilentWaveforms() async throws {
        try await withTemporaryDirectory(prefix: "capso-canadd-analyzer") { dir in
            let url = try await makeSyntheticVideoURL(in: dir, name: "primary.mov", duration: 1.5)
            let otherURL = try await makeSyntheticVideoURL(in: dir, name: "foreign.mov", duration: 1.0)

            // 1. Real AVAssetReader.canAdd(output) == false (track belonging to a different AVAsset) throws.
            let asset = AVURLAsset(url: url)
            let foreignAsset = AVURLAsset(url: otherURL)
            let foreignTracks = try await foreignAsset.loadTracks(withMediaType: .audio)
            let foreignTrack = try #require(foreignTracks.first)
            #expect(throws: (any Error).self) {
                _ = try TimelineMediaAnalyzer.extractMultiTrackWaveformsForTesting(
                    asset: asset,
                    tracks: [foreignTrack],
                    duration: 1.5,
                    bucketCount: 200
                )
            }

            // 2. End-to-end analyze(url:) throws when canAdd(output) rejects a track and does NOT poison cache
            //    with silent waveforms; once canAdd succeeds, real non-zero waveform peaks are extracted.
            let shouldReject = OSAllocatedUnfairLock(initialState: true)
            let analyzer = TimelineMediaAnalyzer(
                maxCacheEntries: 8,
                canAddOutput: { reader, output in
                    if shouldReject.withLock({ $0 }) {
                        return false
                    }
                    return reader.canAdd(output)
                }
            )
            let options = TimelineMediaAnalysisOptions(extractThumbnails: false, extractWaveforms: true)

            await #expect(throws: (any Error).self) {
                _ = try await analyzer.analyze(url: url, options: options)
            }

            shouldReject.withLock { $0 = false }
            let recovered = try await analyzer.analyze(url: url, options: options)
            #expect(recovered.waveforms.count == 2)
            #expect(recovered.waveforms[0].peaks.contains { $0 > 0.5 })
        }
    }

    @Test("ASTRA3-8: repointing a symlink to a different video target invalidates TimelineMediaAnalyzer cache")
    func symlinkTargetReplacementInvalidatesCache() async throws {
        try await withTemporaryDirectory(prefix: "capso-symlink-analyzer") { dir in
            let targetA = try await makeSyntheticVideoURL(in: dir, name: "targetA.mov", duration: 1.0)
            let targetB = try await makeSyntheticVideoURL(in: dir, name: "targetB.mov", duration: 2.5)

            let symlinkURL = dir.url(named: "active-source.mov")
            try FileManager.default.createSymbolicLink(at: symlinkURL, withDestinationURL: targetA)

            let analyzer = TimelineMediaAnalyzer()
            let options = TimelineMediaAnalysisOptions(
                extractThumbnails: false,
                extractWaveforms: true
            )

            let first = try await analyzer.analyze(url: symlinkURL, options: options)
            #expect(abs(first.duration - 1.0) < 0.15)
            #expect(first.waveforms.count == 2)

            // Atomically repoint symlink from targetA (1.0s) to targetB (2.5s) at the exact same URL.
            try FileManager.default.removeItem(at: symlinkURL)
            try FileManager.default.createSymbolicLink(at: symlinkURL, withDestinationURL: targetB)

            let second = try await analyzer.analyze(url: symlinkURL, options: options)
            #expect(abs(second.duration - 2.5) < 0.15,
                    "Expected cache miss returning targetB duration (~2.5s), got \(second.duration)s")
            #expect(second.waveforms.count == 2)
        }
    }
}
