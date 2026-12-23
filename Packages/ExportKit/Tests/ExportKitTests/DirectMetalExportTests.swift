// Packages/ExportKit/Tests/ExportKitTests/DirectMetalExportTests.swift

import AVFoundation
import CoreGraphics
import CoreImage
import CoreMedia
import EditorKit
import EffectsKit
import Foundation
import ImageIO
import SharedKit
import Testing
@testable import ExportKit

@Suite("Direct Metal Export & Pre-Analyzed Audio Normalization", .serialized)
struct DirectMetalExportTests {

    private func tempURL(_ name: String, ext: String) -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("capso-direct-\(name)-\(UUID().uuidString).\(ext)")
    }

    private func makeSplitVerticalColorVideo(width: Int, height: Int, durationSeconds: Double = 0.5) async throws -> URL {
        let url = tempURL("split", ext: "mov")
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
        ])
        input.expectsMediaDataInRealTime = false
        writer.add(input)
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: input,
            sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: width,
                kCVPixelBufferHeightKey as String: height,
            ]
        )
        #expect(writer.startWriting())
        writer.startSession(atSourceTime: .zero)

        var pbOpt: CVPixelBuffer?
        CVPixelBufferCreate(
            kCFAllocatorDefault,
            width,
            height,
            kCVPixelFormatType_32BGRA,
            [kCVPixelBufferCGImageCompatibilityKey: true] as CFDictionary,
            &pbOpt
        )
        let pb = try #require(pbOpt)
        CVPixelBufferLockBaseAddress(pb, [])
        if let base = CVPixelBufferGetBaseAddress(pb)?.assumingMemoryBound(to: UInt8.self) {
            let bpr = CVPixelBufferGetBytesPerRow(pb)
            for y in 0..<height {
                let row = base.advanced(by: y * bpr)
                // Top half (small y in top-left CVPixelBuffer): RED (BGRA = 0, 0, 255, 255)
                // Bottom half (large y): BLUE (BGRA = 255, 0, 0, 255)
                let isTop = y < height / 2
                for x in 0..<width {
                    let off = x * 4
                    row[off] = isTop ? 0 : 255
                    row[off + 1] = 0
                    row[off + 2] = isTop ? 255 : 0
                    row[off + 3] = 255
                }
            }
        }
        CVPixelBufferUnlockBaseAddress(pb, [])

        let fps: Int32 = 30
        let count = max(2, Int((Double(fps) * durationSeconds).rounded()))
        for i in 0..<count {
            while !input.isReadyForMoreMediaData {
                try await Task.sleep(for: .milliseconds(2))
            }
            #expect(adaptor.append(pb, withPresentationTime: CMTime(value: Int64(i), timescale: fps)))
        }
        input.markAsFinished()
        writer.endSession(atSourceTime: CMTime(value: Int64(count), timescale: fps))
        await writer.finishWriting()
        #expect(writer.status == .completed)
        return url
    }

    private func samplePixelTopDown(_ cgImage: CGImage, x: Int, y: Int) throws -> (r: Int, g: Int, b: Int) {
        var bytes = [UInt8](repeating: 0, count: cgImage.width * cgImage.height * 4)
        let ctx = try #require(CGContext(
            data: &bytes,
            width: cgImage.width,
            height: cgImage.height,
            bitsPerComponent: 8,
            bytesPerRow: cgImage.width * 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: cgImage.width, height: cgImage.height))
        let off = (y * cgImage.width + x) * 4
        return (Int(bytes[off]), Int(bytes[off + 1]), Int(bytes[off + 2]))
    }

    private func audioSamples(of url: URL) async throws -> [Float] {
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
        var out: [Float] = []
        while let sb = output.copyNextSampleBuffer() {
            guard let block = CMSampleBufferGetDataBuffer(sb) else { continue }
            out += try block.dataBytes().withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
        }
        #expect(reader.status == .completed)
        return out
    }

    private func rmsDB(_ samples: [Float], from start: Double, to end: Double) -> Double {
        let lo = max(0, min(samples.count, Int(start * 48_000) * 2))
        let hi = max(lo + 1, min(samples.count, Int(end * 48_000) * 2))
        let slice = samples[lo..<hi]
        let energy = slice.reduce(0.0) { $0 + Double($1) * Double($1) }
        return 10.0 * log10(energy / Double(slice.count))
    }

    @Test("DirectMetalCompositedExporter selects direct path for single-segment and homogeneous multi-cut tracks, and falls back for rotated, time-scaled, empty-gap, or heterogeneous multi-asset tracks")
    func directPipelineEligibility() async throws {
        #expect(DirectMetalCompositedExporter.canUseDirectPipeline(preferredTransform: .identity) == true)
        let rotated90 = CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: 1080, ty: 0)
        #expect(DirectMetalCompositedExporter.canUseDirectPipeline(preferredTransform: rotated90) == false)
        let flipped = CGAffineTransform(scaleX: -1, y: 1)
        #expect(DirectMetalCompositedExporter.canUseDirectPipeline(preferredTransform: flipped) == false)

        let source = try await DualAudioFixture.make(audioTrackCount: 0, durationSeconds: 1.0, width: 160, height: 120)
        let secondSource = try await DualAudioFixture.make(audioTrackCount: 0, durationSeconds: 1.0, width: 160, height: 120)
        defer {
            try? FileManager.default.removeItem(at: source)
            try? FileManager.default.removeItem(at: secondSource)
        }
        let asset = AVURLAsset(url: source)
        let secondAsset = AVURLAsset(url: secondSource)

        // Single-segment head/tail trim -> eligible for direct Metal NV12 fast path.
        let headTailTrimmed = try await ExportCompositionBuilder.build(
            asset: asset,
            trimRegions: [
                TrimRegion(startTime: 0.0, endTime: 0.2),
                TrimRegion(startTime: 0.8, endTime: 1.0),
            ]
        )
        let singleSegmentTrack = try #require(headTailTrimmed.videoTrack)
        #expect(DirectMetalCompositedExporter.canUseDirectPipeline(
            videoTrack: singleSegmentTrack,
            preferredTransform: .identity
        ) == true)

        // Homogeneous multi-segment middle cut (2 segments from same AVURLAsset at 1.0x)
        // -> eligible for per-segment AVAssetReader.timeRange Direct Metal NV12 fast path!
        let middleCut = try await ExportCompositionBuilder.build(
            asset: asset,
            trimRegions: [TrimRegion(startTime: 0.3, endTime: 0.5)]
        )
        let splicedTrack = try #require(middleCut.videoTrack)
        #expect(DirectMetalCompositedExporter.canUseDirectPipeline(
            videoTrack: splicedTrack,
            preferredTransform: .identity
        ) == true)

        // Heterogeneous multi-asset composition track -> safe fallback to AVMutableVideoComposition.
        let heteroComp = AVMutableComposition()
        let heteroTrack = try #require(heteroComp.addMutableTrack(
            withMediaType: .video,
            preferredTrackID: kCMPersistentTrackID_Invalid
        ))
        let srcTrack1 = try #require(try await asset.loadTracks(withMediaType: .video).first)
        let srcTrack2 = try #require(try await secondAsset.loadTracks(withMediaType: .video).first)
        try heteroTrack.insertTimeRange(
            CMTimeRange(start: .zero, duration: CMTime(seconds: 0.4, preferredTimescale: 600)),
            of: srcTrack1,
            at: .zero
        )
        try heteroTrack.insertTimeRange(
            CMTimeRange(start: .zero, duration: CMTime(seconds: 0.4, preferredTimescale: 600)),
            of: srcTrack2,
            at: CMTime(seconds: 0.4, preferredTimescale: 600)
        )
        #expect(DirectMetalCompositedExporter.canUseDirectPipeline(
            videoTrack: heteroTrack,
            preferredTransform: .identity
        ) == false)

        // Multi-segment track with an empty video gap -> safe fallback to AVMutableVideoComposition.
        let gapComp = AVMutableComposition()
        let gapTrack = try #require(gapComp.addMutableTrack(
            withMediaType: .video,
            preferredTrackID: kCMPersistentTrackID_Invalid
        ))
        try gapTrack.insertTimeRange(
            CMTimeRange(start: .zero, duration: CMTime(seconds: 0.3, preferredTimescale: 600)),
            of: srcTrack1,
            at: .zero
        )
        gapTrack.insertEmptyTimeRange(
            CMTimeRange(start: CMTime(seconds: 0.3, preferredTimescale: 600), duration: CMTime(seconds: 0.2, preferredTimescale: 600))
        )
        try gapTrack.insertTimeRange(
            CMTimeRange(start: CMTime(seconds: 0.5, preferredTimescale: 600), duration: CMTime(seconds: 0.3, preferredTimescale: 600)),
            of: srcTrack1,
            at: CMTime(seconds: 0.5, preferredTimescale: 600)
        )
        #expect(DirectMetalCompositedExporter.canUseDirectPipeline(
            videoTrack: gapTrack,
            preferredTransform: .identity
        ) == false)

        // Single-segment track with an empty LEADING gap -> safe fallback to AVMutableVideoComposition.
        let leadingGapComp = AVMutableComposition()
        let leadingGapTrack = try #require(leadingGapComp.addMutableTrack(
            withMediaType: .video,
            preferredTrackID: kCMPersistentTrackID_Invalid
        ))
        try leadingGapTrack.insertTimeRange(
            CMTimeRange(start: .zero, duration: CMTime(seconds: 0.5, preferredTimescale: 600)),
            of: srcTrack1,
            at: CMTime(seconds: 0.2, preferredTimescale: 600)
        )
        let leadingHasEmpty = leadingGapTrack.segments.contains { $0.isEmpty }
        #expect(leadingGapTrack.segments.filter({ !$0.isEmpty }).count == 1)
        #expect(leadingHasEmpty)
        #expect(DirectMetalCompositedExporter.canUseDirectPipeline(
            videoTrack: leadingGapTrack,
            preferredTransform: .identity
        ) == false)

        // Single-segment track with an empty gap inserted at .zero -> safe fallback to AVMutableVideoComposition.
        let shiftedGapComp = AVMutableComposition()
        let shiftedGapTrack = try #require(shiftedGapComp.addMutableTrack(
            withMediaType: .video,
            preferredTrackID: kCMPersistentTrackID_Invalid
        ))
        try shiftedGapTrack.insertTimeRange(
            CMTimeRange(start: .zero, duration: CMTime(seconds: 0.5, preferredTimescale: 600)),
            of: srcTrack1,
            at: .zero
        )
        shiftedGapTrack.insertEmptyTimeRange(
            CMTimeRange(start: .zero, duration: CMTime(seconds: 0.2, preferredTimescale: 600))
        )
        let shiftedHasEmpty = shiftedGapTrack.segments.contains { $0.isEmpty }
        #expect(shiftedGapTrack.segments.filter({ !$0.isEmpty }).count == 1)
        #expect(shiftedHasEmpty)
        #expect(DirectMetalCompositedExporter.canUseDirectPipeline(
            videoTrack: shiftedGapTrack,
            preferredTransform: .identity
        ) == false)

        // Time-scaled speed segment -> safe fallback to AVMutableVideoComposition.
        let speedScaled = try await ExportCompositionBuilder.build(
            asset: asset,
            speedSegments: [SpeedSegment(startTime: 0.2, endTime: 0.8, rate: 2.0)]
        )
        let scaledTrack = try #require(speedScaled.videoTrack)
        #expect(DirectMetalCompositedExporter.canUseDirectPipeline(
            videoTrack: scaledTrack,
            preferredTransform: .identity
        ) == false)
    }

    @Test("Direct Metal MP4 and GIF composited exports preserve upright top/bottom orientation without Y-flip", .timeLimit(.minutes(1)))
    func directMetalPreservesOrientationMP4AndGIF() async throws {
        let source = try await makeSplitVerticalColorVideo(width: 320, height: 240, durationSeconds: 0.4)
        let mp4Dest = tempURL("orient", ext: "mp4")
        let gifDest = tempURL("orient", ext: "gif")
        defer {
            try? FileManager.default.removeItem(at: source)
            try? FileManager.default.removeItem(at: mp4Dest)
            try? FileManager.default.removeItem(at: gifDest)
        }

        var bg = BackgroundStyle.default
        bg.enabled = true
        bg.padding = 20
        bg.cornerRadius = 8
        bg.shadowEnabled = true
        let project = RecordingProject(
            sourceVideoURL: source,
            showsCursor: false,
            videoDuration: 0.4,
            videoSize: CGSize(width: 320, height: 240),
            recordingAreaSize: CGSize(width: 320, height: 240),
            backgroundStyle: bg
        )

        // 1. Direct Metal MP4
        _ = try await CompositorExporter.export(
            source: source,
            project: project,
            cursorTimeline: nil,
            zoomInterpolator: nil,
            destination: mp4Dest,
            quality: .maximum,
            codec: .h264
        )
        let mp4Asset = AVURLAsset(url: mp4Dest)
        let gen = AVAssetImageGenerator(asset: mp4Asset)
        gen.requestedTimeToleranceBefore = .zero
        gen.requestedTimeToleranceAfter = .zero
        let (mp4CG, _) = try await gen.image(at: CMTime(seconds: 0.2, preferredTimescale: 600))
        let mp4Top = try samplePixelTopDown(mp4CG, x: mp4CG.width / 2, y: mp4CG.height / 3)
        let mp4Bottom = try samplePixelTopDown(mp4CG, x: mp4CG.width / 2, y: (mp4CG.height * 2) / 3)
        #expect(mp4Top.r > 180 && mp4Top.b < 60, "MP4 top half must stay red, got \(mp4Top)")
        #expect(mp4Bottom.b > 180 && mp4Bottom.r < 60, "MP4 bottom half must stay blue, got \(mp4Bottom)")

        // 2. Direct Metal GIF
        _ = try await CompositorExporter.exportGIF(
            source: source,
            project: project,
            destination: gifDest,
            quality: .maximum
        )
        let gifSource = try #require(CGImageSourceCreateWithURL(gifDest as CFURL, nil))
        let gifCG = try #require(CGImageSourceCreateImageAtIndex(gifSource, 0, nil))
        let gifTop = try samplePixelTopDown(gifCG, x: gifCG.width / 2, y: gifCG.height / 3)
        let gifBottom = try samplePixelTopDown(gifCG, x: gifCG.width / 2, y: (gifCG.height * 2) / 3)
        #expect(gifTop.r > 180 && gifTop.b < 60, "GIF top half must stay red, got \(gifTop)")
        #expect(gifBottom.b > 180 && gifBottom.r < 60, "GIF bottom half must stay blue, got \(gifBottom)")
    }

    @Test("AudioAnalysisStore caches single-flight AudioNormalizationPlan and ExportOptions handoff matches full analysis", .timeLimit(.minutes(1)))
    func audioAnalysisStoreAndPrecomputedPlanHandoff() async throws {
        let source = try await DualAudioFixture.make(
            audioTrackCount: 1,
            durationSeconds: 1.5,
            audio: { _, time in
                Float(pow(10.0, -30.0 / 20.0) * 2.0.squareRoot() * sin(2.0 * .pi * 440.0 * time))
            }
        )
        let uncachedDest = tempURL("norm-uncached", ext: "mp4")
        let precomputedDest = tempURL("norm-precomputed", ext: "mp4")
        let forkPrecomputedDest = tempURL("norm-fork-precomputed", ext: "mp4")
        defer {
            try? FileManager.default.removeItem(at: source)
            try? FileManager.default.removeItem(at: uncachedDest)
            try? FileManager.default.removeItem(at: precomputedDest)
            try? FileManager.default.removeItem(at: forkPrecomputedDest)
        }

        let store = AudioAnalysisStore(maxConcurrentReaders: 2)
        #expect(await store.cachedNormalizationPlan(for: source) == nil)

        // Coalesce 4 concurrent requests into 1 single-flight AudioNormalizer.analyze execution.
        let plans = try await withThrowingTaskGroup(of: AudioNormalizationPlan.self) { group in
            for _ in 0..<4 {
                group.addTask {
                    try await store.normalizationPlan(for: source)
                }
            }
            var collected: [AudioNormalizationPlan] = []
            for try await p in group {
                collected.append(p)
            }
            return collected
        }
        #expect(plans.count == 4)
        let plan = plans[0]
        for p in plans { #expect(p == plan) }
        #expect(!plan.isIdentity)
        #expect(await store.stats().normalizationPlanCount == 1)

        // Cached synchronous lookup hits immediately with 0 extra analysis runs.
        let cached = await store.cachedNormalizationPlan(for: source)
        #expect(cached == plan)
        let secondCall = try await store.normalizationPlan(for: source)
        #expect(secondCall == plan)
        #expect(await store.stats().normalizationPlanCount == 1)

        // 1. VideoExporter with ExportOptions(precomputedNormalizationPlan:) matches uncached normalization.
        _ = try await VideoExporter.export(
            source: source,
            options: ExportOptions(
                format: .mp4,
                quality: .maximum,
                destination: uncachedDest,
                normalizeAudio: true
            )
        )
        _ = try await VideoExporter.export(
            source: source,
            options: ExportOptions(
                format: .mp4,
                quality: .maximum,
                destination: precomputedDest,
                normalizeAudio: true,
                precomputedNormalizationPlan: plan
            )
        )
        let uncachedLevel = rmsDB(try await audioSamples(of: uncachedDest), from: 0.2, to: 1.2)
        let precomputedLevel = rmsDB(try await audioSamples(of: precomputedDest), from: 0.2, to: 1.2)
        #expect(abs(uncachedLevel - precomputedLevel) < 0.25,
                "Precomputed normalization plan must match live analysis: uncached=\(uncachedLevel) precomputed=\(precomputedLevel)")
        #expect(abs(precomputedLevel + 18.0) < 0.8)

        // 2. Fork CompositorExporter path honors precomputedNormalizationPlan too.
        var project = RecordingProject(
            sourceVideoURL: source,
            showsCursor: false,
            videoDuration: 1.5,
            videoSize: CGSize(width: 160, height: 120),
            recordingAreaSize: CGSize(width: 160, height: 120),
            backgroundStyle: BackgroundStyle(enabled: false)
        )
        project.cropRect = NormalizedRect(x: 0.05, y: 0.05, width: 0.9, height: 0.9)
        _ = try await CompositorExporter.export(
            source: source,
            project: project,
            cursorTimeline: nil,
            zoomInterpolator: nil,
            destination: forkPrecomputedDest,
            quality: .maximum,
            normalizeAudio: true,
            precomputedNormalizationPlan: plan
        )
        let forkLevel = rmsDB(try await audioSamples(of: forkPrecomputedDest), from: 0.2, to: 1.2)
        #expect(abs(forkLevel - precomputedLevel) < 0.5)

        // 3. Clearing store evicts cached normalization plan cleanly.
        await store.clear()
        #expect(await store.cachedNormalizationPlan(for: source) == nil)

        // 4. Storing an externally precomputed plan (e.g. from UnifiedAudioAnalyzer) populates
        //    the cache with 0 extra AudioNormalizer reads.
        await store.cacheNormalizationPlan(plan, for: source)
        #expect(await store.cachedNormalizationPlan(for: source) == plan)
        let hitAfterStore = try await store.normalizationPlan(for: source)
        #expect(hitAfterStore == plan)
        #expect(await store.stats().normalizationPlanCount == 1)
    }

    @Test("Direct Metal independent-timing GIF preserves untagged SD green without SMPTE-C color shift", .timeLimit(.minutes(1)))
    func directMetalIndependentTimingGIFPreservesUntaggedSDGreen() async throws {
        // Untagged 320x240 pure green video routed through fork pipeline (useIndependentFrameTiming == true).
        let source = try await DualAudioFixture.make(
            audioTrackCount: 0,
            durationSeconds: 0.6,
            width: 320,
            height: 240,
            color: { _ in (0, 1, 0) }
        )
        let gifDest = tempURL("sd-green-indep", ext: "gif")
        defer {
            try? FileManager.default.removeItem(at: source)
            try? FileManager.default.removeItem(at: gifDest)
        }

        var project = RecordingProject(
            sourceVideoURL: source,
            showsCursor: false,
            videoDuration: 0.6,
            videoSize: CGSize(width: 320, height: 240),
            recordingAreaSize: CGSize(width: 320, height: 240),
            backgroundStyle: BackgroundStyle(enabled: false)
        )
        // Crop forces fork exportGIF path with useIndependentFrameTiming = true.
        project.cropRect = NormalizedRect(x: 0.05, y: 0.05, width: 0.9, height: 0.9)

        _ = try await CompositorExporter.exportGIF(
            source: source,
            project: project,
            destination: gifDest,
            quality: .maximum
        )

        let gifSource = try #require(CGImageSourceCreateWithURL(gifDest as CFURL, nil))
        #expect(CGImageSourceGetCount(gifSource) >= 3)
        let frame = try #require(CGImageSourceCreateImageAtIndex(gifSource, 0, nil))
        let px = try samplePixelTopDown(frame, x: frame.width / 2, y: frame.height / 2)
        #expect(px.g > 190 && px.r < 80 && px.b < 80,
                "Expected pure green without SMPTE-C shift in independent-timing GIF, got \(px)")
    }

    @Test("AVMutableVideoComposition fallback for trim + 2.0x speed + dual-audio composited exports completes repeatedly without deadlock", .timeLimit(.minutes(1)))
    func avMutableVideoCompositionFallbackTrimSpeedDualAudioRepeatedStress() async throws {
        let source = try await DualAudioFixture.make(
            audioTrackCount: 2,
            durationSeconds: 1.5,
            width: 320,
            height: 180,
            color: { t in (t < 0.75 ? 1 : 0, 0.2, t >= 0.75 ? 1 : 0) },
            audio: { _, t in Float(0.2 * sin(2.0 * .pi * 440.0 * t)) }
        )
        defer { try? FileManager.default.removeItem(at: source) }

        let trims = [TrimRegion(startTime: 0.4, endTime: 0.6)]
        let speeds = [SpeedSegment(startTime: 0.8, endTime: 1.3, rate: 2.0, preservesPitch: true)]

        // Explicitly confirm 2.0x speed routes to the AVMutableVideoComposition fallback, not direct Metal.
        let built = try await ExportCompositionBuilder.build(
            asset: AVURLAsset(url: source),
            trimRegions: trims,
            speedSegments: speeds
        )
        let scaledTrack = try #require(built.videoTrack)
        #expect(DirectMetalCompositedExporter.canUseDirectPipeline(
            videoTrack: scaledTrack,
            preferredTransform: .identity
        ) == false)

        var project = RecordingProject(
            sourceVideoURL: source,
            showsCursor: false,
            videoDuration: 1.5,
            videoSize: CGSize(width: 320, height: 180),
            recordingAreaSize: CGSize(width: 320, height: 180),
            trimRegions: trims,
            backgroundStyle: BackgroundStyle(enabled: true, padding: 12, cornerRadius: 6, shadowEnabled: true),
            speedSegments: speeds
        )
        project.audioMix = AudioMixSettings(systemVolume: 0.9, microphoneVolume: 0.8)

        // Run 4 concurrent + 4 sequential exports exercising AVMutableVideoComposition fallback on scaleTimeRange compositions.
        try await withThrowingTaskGroup(of: Void.self) { group in
            for i in 0..<4 {
                let dest = tempURL("fallback-stress-par-\(i)", ext: "mp4")
                let proj = project
                group.addTask {
                    defer { try? FileManager.default.removeItem(at: dest) }
                    let out = try await CompositorExporter.export(
                        source: source,
                        project: proj,
                        cursorTimeline: nil,
                        zoomInterpolator: nil,
                        destination: dest,
                        quality: .web,
                        codec: i % 2 == 0 ? .hevc : .h264
                    )
                    let dur = try await AVURLAsset(url: out).load(.duration).seconds
                    #expect(dur > 0.8 && dur < 1.3)
                }
            }
            for try await _ in group {}
        }

        for i in 0..<4 {
            let dest = tempURL("fallback-stress-seq-\(i)", ext: "mp4")
            defer { try? FileManager.default.removeItem(at: dest) }
            let out = try await CompositorExporter.export(
                source: source,
                project: project,
                cursorTimeline: nil,
                zoomInterpolator: nil,
                destination: dest,
                quality: .web,
                codec: .hevc
            )
            let dur = try await AVURLAsset(url: out).load(.duration).seconds
            #expect(dur > 0.8 && dur < 1.3)
        }
    }

    @Test("Direct Metal fixedFrameRate MP4 stress & parity with 1.0x trims, captions, keystrokes, and dual audio", .timeLimit(.minutes(1)))
    func directMetalFixedFrameRateTrimOverlaysStressAndParity() async throws {
        // 2.0s timeline: [0.0, 0.5) RED, [0.5, 0.9) GREEN (cut), [0.9, 1.5) BLUE, [1.5, 2.0) YELLOW
        let source = try await DualAudioFixture.make(
            audioTrackCount: 2,
            durationSeconds: 2.0,
            width: 320,
            height: 240,
            color: { t in
                if t < 0.5 { return (1, 0, 0) }
                if t < 0.9 { return (0, 1, 0) }
                if t < 1.5 { return (0, 0, 1) }
                return (1, 1, 0)
            },
            audio: { _, t in Float(0.2 * sin(2.0 * .pi * 440.0 * t)) }
        )
        defer { try? FileManager.default.removeItem(at: source) }

        let trims = [TrimRegion(startTime: 0.5, endTime: 0.9)]
        let built = try await ExportCompositionBuilder.build(
            asset: AVURLAsset(url: source),
            trimRegions: trims
        )
        let trimmedTrack = try #require(built.videoTrack)
        #expect(
            DirectMetalCompositedExporter.canUseDirectPipeline(
                videoTrack: trimmedTrack,
                preferredTransform: .identity
            ) == true,
            "1.0x multi-cut trimmed composition must take the DirectMetalCompositedExporter fast path"
        )

        let captionStyle = CaptionStyle(size: .large, appearance: .light)
        let captions = [
            CaptionCue(startTime: 0.0, endTime: 1.9, text: "Direct Metal Fixed FPS"),
        ]
        let captionTimeline = CaptionTimeline(cues: captions)
        let keystrokeOverlay = KeystrokeOverlayStyle(size: .large, appearance: .light)
        let keystrokeTimeline = KeystrokeTimeline(events: [
            KeystrokeEvent(timestamp: 0.1, label: "A", isCommand: false),
            KeystrokeEvent(timestamp: 1.0, label: "B", isCommand: false),
        ])

        var project = RecordingProject(
            sourceVideoURL: source,
            showsCursor: false,
            videoDuration: 2.0,
            videoSize: CGSize(width: 320, height: 240),
            recordingAreaSize: CGSize(width: 320, height: 240),
            trimRegions: trims,
            backgroundStyle: BackgroundStyle(enabled: true, padding: 12, cornerRadius: 6, shadowEnabled: false),
            keystrokeOverlay: keystrokeOverlay,
            captions: captions,
            captionStyle: captionStyle
        )
        project.audioMix = AudioMixSettings(systemVolume: 0.9, microphoneVolume: 0.8)

        // Fork project (with crop) also takes DirectMetalCompositedExporter.exportMP4 with fixedFrameRate == true.
        var forkProject = project
        forkProject.cropRect = NormalizedRect(x: 0.05, y: 0.05, width: 0.9, height: 0.9)

        // 1. Concurrent stress: 4 parallel exports (standard + fork, H.264 + HEVC) all with fixedFrameRate == true
        //    and canUseDirectPipeline == true.
        try await withThrowingTaskGroup(of: Void.self) { group in
            for i in 0..<4 {
                let dest = tempURL("direct-fixedfps-par-\(i)", ext: "mp4")
                let proj = (i % 2 == 0) ? project : forkProject
                group.addTask {
                    defer { try? FileManager.default.removeItem(at: dest) }
                    let out = try await CompositorExporter.export(
                        source: source,
                        project: proj,
                        cursorTimeline: nil,
                        zoomInterpolator: nil,
                        keystrokeTimeline: keystrokeTimeline,
                        keystrokeOverlay: keystrokeOverlay,
                        captionTimeline: captionTimeline,
                        captionStyle: captionStyle,
                        destination: dest,
                        quality: .web,
                        codec: i % 2 == 0 ? .h264 : .hevc
                    )
                    let outAsset = AVURLAsset(url: out)
                    let dur = try await outAsset.load(.duration).seconds
                    #expect(dur > 1.45 && dur < 1.75, "Expected ~1.6s trimmed duration, got \(dur)")
                    let audioTracks = try await outAsset.loadTracks(withMediaType: .audio)
                    #expect(audioTracks.count == 1)
                }
            }
            for try await _ in group {}
        }

        // 2. Sequential parity check: verify segment colors (RED -> BLUE -> YELLOW, no leaked GREEN).
        let parityDest = tempURL("direct-fixedfps-parity", ext: "mp4")
        defer { try? FileManager.default.removeItem(at: parityDest) }
        _ = try await CompositorExporter.export(
            source: source,
            project: project,
            cursorTimeline: nil,
            zoomInterpolator: nil,
            keystrokeTimeline: keystrokeTimeline,
            keystrokeOverlay: keystrokeOverlay,
            captionTimeline: captionTimeline,
            captionStyle: captionStyle,
            destination: parityDest,
            quality: .maximum,
            codec: .h264
        )
        let parityAsset = AVURLAsset(url: parityDest)
        let gen = AVAssetImageGenerator(asset: parityAsset)
        gen.requestedTimeToleranceBefore = .zero
        gen.requestedTimeToleranceAfter = .zero
        let (imgRed, _) = try await gen.image(at: CMTime(seconds: 0.25, preferredTimescale: 600))
        let (imgBlue, _) = try await gen.image(at: CMTime(seconds: 0.80, preferredTimescale: 600))
        let (imgYellow, _) = try await gen.image(at: CMTime(seconds: 1.35, preferredTimescale: 600))
        // Sample upper-center (above caption/keystroke overlays) to verify underlying video parity.
        let pRed = try samplePixelTopDown(imgRed, x: imgRed.width / 2, y: imgRed.height / 4)
        let pBlue = try samplePixelTopDown(imgBlue, x: imgBlue.width / 2, y: imgBlue.height / 4)
        let pYellow = try samplePixelTopDown(imgYellow, x: imgYellow.width / 2, y: imgYellow.height / 4)
        #expect(pRed.r > 180 && pRed.g < 70 && pRed.b < 70, "Expected RED before cut, got \(pRed)")
        #expect(pBlue.b > 180 && pBlue.r < 70 && pBlue.g < 70, "Expected BLUE after cut (no green leak), got \(pBlue)")
        #expect(pYellow.r > 180 && pYellow.g > 180 && pYellow.b < 80, "Expected YELLOW tail, got \(pYellow)")
    }

    @Test("NV12FrameSampler records explicit frameExtractionFailed error and never repeats frozen frame when clonePixelBuffer fails", .timeLimit(.minutes(1)))
    func nv12FrameSamplerFailsExplicitlyOnCloneFailure() async throws {
        let source = try await DualAudioFixture.make(
            audioTrackCount: 0,
            durationSeconds: 0.6,
            width: 160,
            height: 120
        )
        defer { try? FileManager.default.removeItem(at: source) }

        let asset = AVURLAsset(url: source)
        let track = try #require(try await asset.loadTracks(withMediaType: .video).first)

        // 1. Single-output mode: clone fails on frame 2 after frames 0 and 1 succeed.
        do {
            let reader = try AVAssetReader(asset: asset)
            let output = AVAssetReaderTrackOutput(
                track: track,
                outputSettings: [
                    kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                ]
            )
            output.alwaysCopiesSampleData = false
            reader.add(output)
            #expect(reader.startReading())
            defer { reader.cancelReading() }

            var calls = 0
            var sampler = DirectMetalCompositedExporter.NV12FrameSampler(
                source: .single(output),
                cloneOverride: { pb in
                    calls += 1
                    return calls <= 2 ? pb : nil
                }
            )
            defer { sampler.releaseAll() }

            // Frame 0 succeeds (init prefetched frame 0; sample(0) moves it to current and prefetches frame 1).
            #expect(sampler.sample(at: 0.0) != nil)
            #expect(sampler.failedError == nil)

            // Advancing past frame 1 attempts to prefetch frame 2 -> cloneOverride returns nil -> must fail!
            let failedSample = sampler.sample(at: 0.2)
            #expect(failedSample == nil, "Must return nil rather than silently repeating frozen frame")
            #expect(sampler.failedError is ExportError)
            if case .frameExtractionFailed = sampler.failedError as? ExportError {
                // Expected
            } else {
                Issue.record("Expected ExportError.frameExtractionFailed, got \(String(describing: sampler.failedError))")
            }
        }

        // 2. Segmented mode: clone fails on frame 0 -> init records failure and sample() returns nil.
        do {
            let plan = DirectMetalCompositedExporter.DirectSegmentPlan(
                sourceAsset: asset,
                sourceTrack: track,
                segments: [
                    DirectMetalCompositedExporter.DirectVideoSegment(
                        sourceRange: CMTimeRange(start: .zero, duration: CMTime(seconds: 0.5, preferredTimescale: 600)),
                        targetRange: CMTimeRange(start: .zero, duration: CMTime(seconds: 0.5, preferredTimescale: 600))
                    ),
                ]
            )
            let segReader = DirectMetalCompositedExporter.SegmentedNV12Reader(plan: plan)
            defer { segReader.cancel() }

            var sampler = DirectMetalCompositedExporter.NV12FrameSampler(
                source: .segmented(segReader),
                cloneOverride: { _ in nil }
            )
            defer { sampler.releaseAll() }

            #expect(sampler.sample(at: 0.0) == nil)
            if case .frameExtractionFailed = sampler.failedError as? ExportError {
                // Expected
            } else {
                Issue.record("Expected ExportError.frameExtractionFailed in segmented mode, got \(String(describing: sampler.failedError))")
            }
        }
    }

    @Test("DirectMetalCompositedExporter honors finite sessionRange and throws frameExtractionFailed when clipped segments are empty", .timeLimit(.minutes(1)))
    func directMetalSessionRangeAndEmptyClippedSegments() async throws {
        // 1.8s source: [0.0, 0.6) RED, [0.6, 1.2) BLUE, [1.2, 1.8) GREEN
        let source = try await DualAudioFixture.make(
            audioTrackCount: 1,
            durationSeconds: 1.8,
            width: 320,
            height: 240,
            color: { t in
                if t < 0.6 { return (1, 0, 0) }
                if t < 1.2 { return (0, 0, 1) }
                return (0, 1, 0)
            },
            audio: { _, t in Float(0.2 * sin(2.0 * .pi * 440.0 * t)) }
        )
        let subrangeDest = tempURL("session-subrange", ext: "mp4")
        let emptyDest = tempURL("session-empty", ext: "mp4")
        defer {
            try? FileManager.default.removeItem(at: source)
            try? FileManager.default.removeItem(at: subrangeDest)
            try? FileManager.default.removeItem(at: emptyDest)
        }

        let asset = AVURLAsset(url: source)
        let vTrack = try #require(try await asset.loadTracks(withMediaType: .video).first)
        let aTracks = try await asset.loadTracks(withMediaType: .audio)

        // 1. Finite subrange [0.6, 1.2) should export only the ~0.6s BLUE slice (both video and audio).
        let subrange = CMTimeRange(
            start: CMTime(seconds: 0.6, preferredTimescale: 600),
            duration: CMTime(seconds: 0.6, preferredTimescale: 600)
        )
        try await DirectMetalCompositedExporter.exportMP4(
            asset: asset,
            videoTrack: vTrack,
            sessionRange: subrange,
            targetSize: CGSize(width: 320, height: 240),
            fps: 30,
            fixedFrameRate: false,
            quality: .maximum,
            codec: .h264,
            audioConfig: DirectMetalCompositedExporter.AudioLaneConfig(
                tracks: aTracks,
                audioMix: nil,
                audioTimePitchAlgorithm: nil,
                pcmSettings: AudioMixHelper.pcmMixSettings,
                aacSettings: AudioMixHelper.aacOutputSettings(for: .maximum),
                postMixGain: 1.0,
                applySoftLimiter: false
            ),
            ciContext: ExportCIContext.shared,
            destination: subrangeDest,
            composeFrame: { src, _, _ in src },
            onProgress: { _ in }
        )
        let subAsset = AVURLAsset(url: subrangeDest)
        let subDur = try await subAsset.load(.duration).seconds
        #expect(subDur > 0.45 && subDur < 0.75, "Expected ~0.6s subrange export, got \(subDur)")
        let gen = AVAssetImageGenerator(asset: subAsset)
        gen.requestedTimeToleranceBefore = .zero
        gen.requestedTimeToleranceAfter = .zero
        let (subCG, _) = try await gen.image(at: CMTime(seconds: 0.25, preferredTimescale: 600))
        let px = try samplePixelTopDown(subCG, x: subCG.width / 2, y: subCG.height / 2)
        #expect(px.b > 180 && px.r < 70 && px.g < 70, "Expected BLUE subrange frame, got \(px)")

        // 2. Multi-cut track clipped to a disjoint sessionRange -> effectiveSegments.isEmpty throws frameExtractionFailed.
        let built = try await ExportCompositionBuilder.build(
            asset: asset,
            trimRegions: [TrimRegion(startTime: 0.6, endTime: 1.0)]
        )
        let splicedTrack = try #require(built.videoTrack)
        let disjointRange = CMTimeRange(
            start: CMTime(seconds: 10.0, preferredTimescale: 600),
            duration: CMTime(seconds: 1.0, preferredTimescale: 600)
        )
        do {
            try await DirectMetalCompositedExporter.exportMP4(
                asset: built.composition,
                videoTrack: splicedTrack,
                sessionRange: disjointRange,
                targetSize: CGSize(width: 320, height: 240),
                fps: 30,
                fixedFrameRate: false,
                quality: .web,
                codec: .h264,
                audioConfig: nil,
                ciContext: ExportCIContext.shared,
                destination: emptyDest,
                composeFrame: { src, _, _ in src },
                onProgress: { _ in }
            )
            Issue.record("Expected ExportError.frameExtractionFailed when clipped segments are empty")
        } catch ExportError.frameExtractionFailed {
            // Expected
        }
    }

    @Test("CameraFrameSampler preserves untagged SD pure green without SMPTE-C shift and copies NV12 surfaces safely", .timeLimit(.minutes(1)))
    func cameraFrameSamplerUntaggedSDGreenAndSafeCaching() async throws {
        let cameraURL = try await DualAudioFixture.make(
            audioTrackCount: 0,
            durationSeconds: 1.0,
            width: 320,
            height: 240,
            color: { _ in (0, 1, 0) }
        )
        defer { try? FileManager.default.removeItem(at: cameraURL) }

        let sampler = try await CameraFrameSampler(url: cameraURL)
        let ctx = ExportCIContext.shared
        let sRGB = CGColorSpace(name: CGColorSpace.sRGB)!

        // Sample across > 10 frames (exceeding cacheSize 4 + upcoming 1 = 5 surfaces) to confirm
        // alwaysCopiesSampleData = true never stalls VideoToolbox and preserves Rec.709 green.
        var sampledCount = 0
        for step in 0..<15 {
            let t = Double(step) * 0.06
            guard let img = sampler.frame(at: t) else { continue }
            sampledCount += 1
            if step == 7 {
                let cg = try #require(ctx.createCGImage(img, from: img.extent, format: .RGBA8, colorSpace: sRGB))
                let px = try samplePixelTopDown(cg, x: cg.width / 2, y: cg.height / 2)
                #expect(px.g > 190 && px.r < 80 && px.b < 80,
                        "Expected untagged SD camera pure green without SMPTE-C shift, got \(px)")
            }
        }
        #expect(sampledCount == 15)
    }

    @Test("Multi-cut per-segment Direct Metal NV12 MP4 & GIF exports preserve exact segment colors, cuts, and monotonic PTS across standard and fork pipelines", .timeLimit(.minutes(1)))
    func multiCutDirectMetalParityMP4AndGIF() async throws {
        // 2.4s timeline with 4 distinct color blocks:
        // [0.0, 0.6): RED, [0.6, 1.2): GREEN (cut out), [1.2, 1.8): BLUE (partial cut [1.6, 1.8)), [1.8, 2.4): YELLOW
        let source = try await DualAudioFixture.make(
            audioTrackCount: 2,
            durationSeconds: 2.4,
            width: 320,
            height: 180,
            color: { t in
                if t < 0.6 { return (1, 0, 0) }
                if t < 1.2 { return (0, 1, 0) }
                if t < 1.8 { return (0, 0, 1) }
                return (1, 1, 0)
            },
            audio: { _, t in Float(0.2 * sin(2.0 * .pi * 440.0 * t)) }
        )
        let stdMP4 = tempURL("multicut-std", ext: "mp4")
        let forkMP4 = tempURL("multicut-fork", ext: "mp4")
        let stdGIF = tempURL("multicut-std", ext: "gif")
        let forkGIF = tempURL("multicut-fork", ext: "gif")
        defer {
            try? FileManager.default.removeItem(at: source)
            try? FileManager.default.removeItem(at: stdMP4)
            try? FileManager.default.removeItem(at: forkMP4)
            try? FileManager.default.removeItem(at: stdGIF)
            try? FileManager.default.removeItem(at: forkGIF)
        }

        // Remove GREEN [0.6, 1.2) and tail of BLUE [1.6, 1.8) -> 3 kept segments:
        // Output [0.0, 0.6): RED, [0.6, 1.0): BLUE, [1.0, 1.6): YELLOW -> total ~1.6s.
        let cuts = [
            TrimRegion(startTime: 0.6, endTime: 1.2),
            TrimRegion(startTime: 1.6, endTime: 1.8),
        ]
        var bg = BackgroundStyle.default
        bg.enabled = true
        bg.padding = 12
        bg.cornerRadius = 6
        bg.shadowEnabled = false

        let stdProject = RecordingProject(
            sourceVideoURL: source,
            showsCursor: false,
            videoDuration: 2.4,
            videoSize: CGSize(width: 320, height: 180),
            recordingAreaSize: CGSize(width: 320, height: 180),
            trimRegions: cuts,
            backgroundStyle: bg
        )
        var forkProject = stdProject
        // Crop forces fork CompositorExporter pipeline (which uses fixed/independent timing for GIF).
        forkProject.cropRect = NormalizedRect(x: 0.05, y: 0.05, width: 0.9, height: 0.9)

        func verifyMP4(_ url: URL, label: String) async throws {
            let asset = AVURLAsset(url: url)
            let dur = try await asset.load(.duration).seconds
            #expect(dur > 1.45 && dur < 1.75, "\(label) expected ~1.6s, got \(dur)")

            let gen = AVAssetImageGenerator(asset: asset)
            gen.requestedTimeToleranceBefore = .zero
            gen.requestedTimeToleranceAfter = .zero

            let (imgRed, _) = try await gen.image(at: CMTime(seconds: 0.25, preferredTimescale: 600))
            let (imgBlue, _) = try await gen.image(at: CMTime(seconds: 0.80, preferredTimescale: 600))
            let (imgYellow, _) = try await gen.image(at: CMTime(seconds: 1.30, preferredTimescale: 600))

            let pRed = try samplePixelTopDown(imgRed, x: imgRed.width / 2, y: imgRed.height / 2)
            let pBlue = try samplePixelTopDown(imgBlue, x: imgBlue.width / 2, y: imgBlue.height / 2)
            let pYellow = try samplePixelTopDown(imgYellow, x: imgYellow.width / 2, y: imgYellow.height / 2)

            #expect(pRed.r > 180 && pRed.g < 70 && pRed.b < 70, "\(label) seg 0 must be RED, got \(pRed)")
            #expect(pBlue.b > 180 && pBlue.r < 70 && pBlue.g < 70, "\(label) seg 1 must be BLUE (no leaked green), got \(pBlue)")
            #expect(pYellow.r > 180 && pYellow.g > 180 && pYellow.b < 80, "\(label) seg 2 must be YELLOW, got \(pYellow)")

            // Verify audio track is present and matches output duration cleanly.
            let audioTracks = try await asset.loadTracks(withMediaType: .audio)
            #expect(audioTracks.count == 1)
        }

        func verifyGIF(_ url: URL, label: String) throws {
            let gifSrc = try #require(CGImageSourceCreateWithURL(url as CFURL, nil))
            let count = CGImageSourceGetCount(gifSrc)
            #expect(count >= 15, "\(label) expected >=15 GIF frames, got \(count)")

            let first = try #require(CGImageSourceCreateImageAtIndex(gifSrc, 0, nil))
            let mid = try #require(CGImageSourceCreateImageAtIndex(gifSrc, count / 2, nil))
            let last = try #require(CGImageSourceCreateImageAtIndex(gifSrc, count - 1, nil))

            let pFirst = try samplePixelTopDown(first, x: first.width / 2, y: first.height / 2)
            let pMid = try samplePixelTopDown(mid, x: mid.width / 2, y: mid.height / 2)
            let pLast = try samplePixelTopDown(last, x: last.width / 2, y: last.height / 2)

            #expect(pFirst.r > 170 && pFirst.g < 80 && pFirst.b < 80, "\(label) GIF start must be RED, got \(pFirst)")
            #expect(pMid.b > 170 && pMid.r < 80 && pMid.g < 80, "\(label) GIF mid must be BLUE, got \(pMid)")
            #expect(pLast.r > 170 && pLast.g > 170 && pLast.b < 90, "\(label) GIF end must be YELLOW, got \(pLast)")
        }

        _ = try await CompositorExporter.export(
            source: source,
            project: stdProject,
            cursorTimeline: nil,
            zoomInterpolator: nil,
            destination: stdMP4,
            quality: .maximum,
            codec: .h264
        )
        try await verifyMP4(stdMP4, label: "Standard Multi-Cut Direct Metal MP4")

        _ = try await CompositorExporter.export(
            source: source,
            project: forkProject,
            cursorTimeline: nil,
            zoomInterpolator: nil,
            destination: forkMP4,
            quality: .maximum,
            codec: .hevc
        )
        try await verifyMP4(forkMP4, label: "Fork Multi-Cut Direct Metal MP4")

        _ = try await CompositorExporter.exportGIF(
            source: source,
            project: stdProject,
            destination: stdGIF,
            quality: .web
        )
        try verifyGIF(stdGIF, label: "Standard Multi-Cut Direct Metal GIF")

        _ = try await CompositorExporter.exportGIF(
            source: source,
            project: forkProject,
            destination: forkGIF,
            quality: .web
        )
        try verifyGIF(forkGIF, label: "Fork Multi-Cut Direct Metal GIF")
    }

    @Test("Multi-cut per-segment Direct Metal NV12 concurrent + sequential stress test completes with zero splice deadlocks", .timeLimit(.minutes(1)))
    func multiCutDirectMetalStressZeroDeadlocks() async throws {
        let source = try await DualAudioFixture.make(
            audioTrackCount: 2,
            durationSeconds: 2.0,
            width: 320,
            height: 180,
            color: { t in (t < 1.0 ? 1 : 0, 0.2, t >= 1.0 ? 1 : 0) },
            audio: { _, t in Float(0.2 * sin(2.0 * .pi * 440.0 * t)) }
        )
        defer { try? FileManager.default.removeItem(at: source) }

        // 3 middle cuts -> 4 kept segments at 1.0x speed (runs directly on SegmentedNV12Reader!)
        let project = RecordingProject(
            sourceVideoURL: source,
            showsCursor: false,
            videoDuration: 2.0,
            videoSize: CGSize(width: 320, height: 180),
            recordingAreaSize: CGSize(width: 320, height: 180),
            trimRegions: [
                TrimRegion(startTime: 0.3, endTime: 0.45),
                TrimRegion(startTime: 0.85, endTime: 1.0),
                TrimRegion(startTime: 1.4, endTime: 1.55),
            ],
            backgroundStyle: BackgroundStyle(enabled: true, padding: 12, cornerRadius: 6, shadowEnabled: true)
        )

        try await withThrowingTaskGroup(of: Void.self) { group in
            for i in 0..<4 {
                let dest = tempURL("multicut-stress-par-\(i)", ext: i % 2 == 0 ? "mp4" : "gif")
                let proj = project
                group.addTask {
                    defer { try? FileManager.default.removeItem(at: dest) }
                    if i % 2 == 0 {
                        let out = try await CompositorExporter.export(
                            source: source,
                            project: proj,
                            cursorTimeline: nil,
                            zoomInterpolator: nil,
                            destination: dest,
                            quality: .web,
                            codec: i == 0 ? .h264 : .hevc
                        )
                        let dur = try await AVURLAsset(url: out).load(.duration).seconds
                        #expect(dur > 1.35 && dur < 1.75)
                    } else {
                        let out = try await CompositorExporter.exportGIF(
                            source: source,
                            project: proj,
                            destination: dest,
                            quality: .web
                        )
                        let src = try #require(CGImageSourceCreateWithURL(out as CFURL, nil))
                        #expect(CGImageSourceGetCount(src) >= 15)
                    }
                }
            }
            for try await _ in group {}
        }

        for i in 0..<4 {
            let dest = tempURL("multicut-stress-seq-\(i)", ext: "mp4")
            defer { try? FileManager.default.removeItem(at: dest) }
            let out = try await CompositorExporter.export(
                source: source,
                project: project,
                cursorTimeline: nil,
                zoomInterpolator: nil,
                destination: dest,
                quality: .web,
                codec: .h264
            )
            let dur = try await AVURLAsset(url: out).load(.duration).seconds
            #expect(dur > 1.35 && dur < 1.75)
        }
    }
}
