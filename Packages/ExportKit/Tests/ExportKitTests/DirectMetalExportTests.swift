// Packages/ExportKit/Tests/ExportKitTests/DirectMetalExportTests.swift

import AVFoundation
import CoreGraphics
import CoreImage
import CoreMedia
import EditorKit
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

    @Test("DirectMetalCompositedExporter selects direct path for single-segment tracks and falls back for rotated, spliced, or time-scaled tracks")
    func directPipelineEligibility() async throws {
        #expect(DirectMetalCompositedExporter.canUseDirectPipeline(preferredTransform: .identity) == true)
        let rotated90 = CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: 1080, ty: 0)
        #expect(DirectMetalCompositedExporter.canUseDirectPipeline(preferredTransform: rotated90) == false)
        let flipped = CGAffineTransform(scaleX: -1, y: 1)
        #expect(DirectMetalCompositedExporter.canUseDirectPipeline(preferredTransform: flipped) == false)

        let source = try await DualAudioFixture.make(audioTrackCount: 0, durationSeconds: 1.0, width: 160, height: 120)
        defer { try? FileManager.default.removeItem(at: source) }
        let asset = AVURLAsset(url: source)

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

        // Multi-segment middle cut (2 spliced segments) -> safe fallback to AVMutableVideoComposition.
        let middleCut = try await ExportCompositionBuilder.build(
            asset: asset,
            trimRegions: [TrimRegion(startTime: 0.3, endTime: 0.5)]
        )
        let splicedTrack = try #require(middleCut.videoTrack)
        #expect(DirectMetalCompositedExporter.canUseDirectPipeline(
            videoTrack: splicedTrack,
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

    @Test("Direct Metal trim + speed + dual-audio composited exports complete repeatedly without decoder pool deadlock", .timeLimit(.minutes(1)))
    func directMetalTrimSpeedDualAudioRepeatedStress() async throws {
        let source = try await DualAudioFixture.make(
            audioTrackCount: 2,
            durationSeconds: 1.5,
            width: 320,
            height: 180,
            color: { t in (t < 0.75 ? 1 : 0, 0.2, t >= 0.75 ? 1 : 0) },
            audio: { _, t in Float(0.2 * sin(2.0 * .pi * 440.0 * t)) }
        )
        defer { try? FileManager.default.removeItem(at: source) }

        var project = RecordingProject(
            sourceVideoURL: source,
            showsCursor: false,
            videoDuration: 1.5,
            videoSize: CGSize(width: 320, height: 180),
            recordingAreaSize: CGSize(width: 320, height: 180),
            trimRegions: [TrimRegion(startTime: 0.4, endTime: 0.6)],
            backgroundStyle: BackgroundStyle(enabled: true, padding: 12, cornerRadius: 6, shadowEnabled: true),
            speedSegments: [SpeedSegment(startTime: 0.8, endTime: 1.3, rate: 2.0, preservesPitch: true)]
        )
        project.audioMix = AudioMixSettings(systemVolume: 0.9, microphoneVolume: 0.8)

        // Run 4 concurrent + 4 sequential exports exercising NV12FrameSampler on scaleTimeRange compositions.
        try await withThrowingTaskGroup(of: Void.self) { group in
            for i in 0..<4 {
                let dest = tempURL("stress-par-\(i)", ext: "mp4")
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
            let dest = tempURL("stress-seq-\(i)", ext: "mp4")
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
}
