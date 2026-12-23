// Packages/EditorKit/Tests/EditorKitTests/TimelineMediaAnalyzerTests.swift

import AVFoundation
import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import os
import Testing
@testable import EditorKit

@Suite("TimelineMediaAnalyzer")
struct TimelineMediaAnalyzerTests {

    /// Writes a deterministic synthetic QuickTime movie containing:
    /// - 1 video track (`duration` seconds at 15 fps, 160x90, color gradient advancing over time)
    /// - Audio track 0 (mono 44.1 kHz PCM): 440 Hz sine at 0.5 amplitude during `[0, duration/2)`, silence during `[duration/2, duration)`
    /// - Audio track 1 (mono 44.1 kHz PCM): complete silence (verifies silent track normalization stays zero)
    private func makeSyntheticVideoURL(duration: TimeInterval = 2.0) async throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("capso-analyzer-test-\(UUID().uuidString).mov")

        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)

        let width = 160
        let height = 90
        let fps = 15
        let videoSettings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
        ]
        let videoInput = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
        videoInput.expectsMediaDataInRealTime = false
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: videoInput,
            sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: width,
                kCVPixelBufferHeightKey as String: height,
            ]
        )

        let sampleRate: Double = 44_100
        let audioSettings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: sampleRate,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
        ]
        let audioInputTone = AVAssetWriterInput(mediaType: .audio, outputSettings: audioSettings)
        audioInputTone.expectsMediaDataInRealTime = false
        let audioInputSilent = AVAssetWriterInput(mediaType: .audio, outputSettings: audioSettings)
        audioInputSilent.expectsMediaDataInRealTime = false

        writer.add(videoInput)
        writer.add(audioInputTone)
        writer.add(audioInputSilent)

        #expect(writer.startWriting())
        writer.startSession(atSourceTime: .zero)

        // Feed each AVAssetWriterInput whenever it is ready so multi-track interleaving
        // never deadlocks on backpressure.
        let totalFrames = Int((duration * Double(fps)).rounded())
        let totalSamples = Int((duration * sampleRate).rounded())
        let halfSamples = totalSamples / 2
        let chunkFrames = 2048

        var frameIndex = 0
        var toneCursor = 0
        var silentCursor = 0

        while frameIndex < totalFrames || toneCursor < totalSamples || silentCursor < totalSamples {
            var progressed = false

            if frameIndex < totalFrames, videoInput.isReadyForMoreMediaData {
                let pixelBuffer = try makeColorPixelBuffer(
                    width: width,
                    height: height,
                    red: UInt8(min(255, frameIndex * 8)),
                    green: 120,
                    blue: UInt8(max(0, 255 - frameIndex * 8))
                )
                let pts = CMTime(value: CMTimeValue(frameIndex), timescale: CMTimeScale(fps))
                #expect(adaptor.append(pixelBuffer, withPresentationTime: pts))
                frameIndex += 1
                if frameIndex == totalFrames {
                    videoInput.markAsFinished()
                }
                progressed = true
            }

            if toneCursor < totalSamples, audioInputTone.isReadyForMoreMediaData {
                let count = min(chunkFrames, totalSamples - toneCursor)
                var toneSamples = [Float](repeating: 0, count: count)
                for i in 0..<count {
                    let globalSample = toneCursor + i
                    if globalSample < halfSamples {
                        let phase = 2.0 * Double.pi * 440.0 * Double(globalSample) / sampleRate
                        toneSamples[i] = Float(0.5 * sin(phase))
                    }
                }
                let pts = CMTime(value: CMTimeValue(toneCursor), timescale: CMTimeScale(sampleRate))
                let toneBuffer = try makePCMSampleBuffer(samples: toneSamples, sampleRate: sampleRate, pts: pts)
                #expect(audioInputTone.append(toneBuffer))
                toneCursor += count
                if toneCursor == totalSamples {
                    audioInputTone.markAsFinished()
                }
                progressed = true
            }

            if silentCursor < totalSamples, audioInputSilent.isReadyForMoreMediaData {
                let count = min(chunkFrames, totalSamples - silentCursor)
                let silentSamples = [Float](repeating: 0, count: count)
                let pts = CMTime(value: CMTimeValue(silentCursor), timescale: CMTimeScale(sampleRate))
                let silentBuffer = try makePCMSampleBuffer(samples: silentSamples, sampleRate: sampleRate, pts: pts)
                #expect(audioInputSilent.append(silentBuffer))
                silentCursor += count
                if silentCursor == totalSamples {
                    audioInputSilent.markAsFinished()
                }
                progressed = true
            }

            if !progressed {
                try await Task.sleep(nanoseconds: 1_000_000)
            }
        }

        await writer.finishWriting()
        #expect(writer.status == .completed, "AVAssetWriter failed: \(String(describing: writer.error))")
        return url
    }

    private func makeColorPixelBuffer(
        width: Int,
        height: Int,
        red: UInt8,
        green: UInt8,
        blue: UInt8
    ) throws -> CVPixelBuffer {
        var pixelBuffer: CVPixelBuffer?
        let status = CVPixelBufferCreate(
            kCFAllocatorDefault,
            width,
            height,
            kCVPixelFormatType_32BGRA,
            nil,
            &pixelBuffer
        )
        #expect(status == kCVReturnSuccess)
        let buffer = try #require(pixelBuffer)

        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }

        let baseAddress = try #require(CVPixelBufferGetBaseAddress(buffer))
        let bytesPerRow = CVPixelBufferGetBytesPerRow(buffer)
        for y in 0..<height {
            let row = baseAddress.advanced(by: y * bytesPerRow).assumingMemoryBound(to: UInt8.self)
            for x in 0..<width {
                let offset = x * 4
                row[offset] = blue
                row[offset + 1] = green
                row[offset + 2] = red
                row[offset + 3] = 255
            }
        }
        return buffer
    }

    private func makePCMSampleBuffer(
        samples: [Float],
        sampleRate: Double,
        pts: CMTime
    ) throws -> CMSampleBuffer {
        var asbd = AudioStreamBasicDescription(
            mSampleRate: sampleRate,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 4,
            mFramesPerPacket: 1,
            mBytesPerFrame: 4,
            mChannelsPerFrame: 1,
            mBitsPerChannel: 32,
            mReserved: 0
        )

        var formatDesc: CMAudioFormatDescription?
        let fmtStatus = CMAudioFormatDescriptionCreate(
            allocator: kCFAllocatorDefault,
            asbd: &asbd,
            layoutSize: 0,
            layout: nil,
            magicCookieSize: 0,
            magicCookie: nil,
            extensions: nil,
            formatDescriptionOut: &formatDesc
        )
        #expect(fmtStatus == noErr)
        let formatDescription = try #require(formatDesc)

        let byteCount = samples.count * MemoryLayout<Float>.size
        var blockBuf: CMBlockBuffer?
        let blockStatus = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: nil,
            blockLength: byteCount,
            blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: byteCount,
            flags: 0,
            blockBufferOut: &blockBuf
        )
        #expect(blockStatus == kCMBlockBufferNoErr)
        let blockBuffer = try #require(blockBuf)

        let replaceStatus = samples.withUnsafeBytes { rawBytes in
            CMBlockBufferReplaceDataBytes(
                with: rawBytes.baseAddress!,
                blockBuffer: blockBuffer,
                offsetIntoDestination: 0,
                dataLength: byteCount
            )
        }
        #expect(replaceStatus == kCMBlockBufferNoErr)

        var sampleBuf: CMSampleBuffer?
        let sampleStatus = CMAudioSampleBufferCreateReadyWithPacketDescriptions(
            allocator: kCFAllocatorDefault,
            dataBuffer: blockBuffer,
            formatDescription: formatDescription,
            sampleCount: samples.count,
            presentationTimeStamp: pts,
            packetDescriptions: nil,
            sampleBufferOut: &sampleBuf
        )
        #expect(sampleStatus == noErr)
        return try #require(sampleBuf)
    }

    @Test("Extracts clamped thumbnails and multi-track normalized waveform peaks on synthetic fixture")
    func analyzesSyntheticMediaFixture() async throws {
        let url = try await makeSyntheticVideoURL(duration: 2.0)
        defer { try? FileManager.default.removeItem(at: url) }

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
        let url = try await makeSyntheticVideoURL(duration: 1.0)
        defer { try? FileManager.default.removeItem(at: url) }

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
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("capso-corrupt-analyzer-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let url = dir.appendingPathComponent("corrupt.mov")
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
        var cursor = 0
        while cursor < totalSamples {
            if audioInput.isReadyForMoreMediaData {
                let count = min(chunkFrames, totalSamples - cursor)
                let samples = (0..<count).map { i in
                    Float(0.5 * sin(2.0 * Double.pi * 440.0 * Double(cursor + i) / sampleRate))
                }
                let pts = CMTime(value: CMTimeValue(cursor), timescale: CMTimeScale(sampleRate))
                let buf = try makePCMSampleBuffer(samples: samples, sampleRate: sampleRate, pts: pts)
                #expect(audioInput.append(buf))
                cursor += count
            } else {
                try await Task.sleep(nanoseconds: 1_000_000)
            }
        }
        audioInput.markAsFinished()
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

    @Test("canAdd(output) failure throws instead of fabricating or caching silent waveforms")
    func readerCanAddFailureThrowsAndNeverCachesSilentWaveforms() async throws {
        let url = try await makeSyntheticVideoURL(duration: 1.5)
        defer { try? FileManager.default.removeItem(at: url) }

        // 1. Real AVAssetReader.canAdd(output) == false (track belonging to a different AVAsset) throws.
        let otherURL = try await makeSyntheticVideoURL(duration: 1.0)
        defer { try? FileManager.default.removeItem(at: otherURL) }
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

    @Test("ASTRA3-8: repointing a symlink to a different video target invalidates TimelineMediaAnalyzer cache")
    func symlinkTargetReplacementInvalidatesCache() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("capso-symlink-analyzer-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let targetA = try await makeSyntheticVideoURL(duration: 1.0)
        let targetB = try await makeSyntheticVideoURL(duration: 2.5)
        defer {
            try? FileManager.default.removeItem(at: targetA)
            try? FileManager.default.removeItem(at: targetB)
        }

        let symlinkURL = dir.appendingPathComponent("active-source.mov")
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
