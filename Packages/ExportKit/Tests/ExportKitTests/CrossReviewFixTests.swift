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

@Suite("ExportKit Cross-Review Fixes", .serialized)
struct CrossReviewFixTests {
    // MARK: - ARCH-1: HTML MP4 First-Error Non-Deadlock & Writer Concurrency Safety

    @Test("HTML MP4 export with long audio aborts promptly on first HTML error without deadlocking", .timeLimit(.minutes(1)))
    func htmlMP4FirstFrameErrorWithAudioDoesNotDeadlock() async throws {
        struct IntentionalHTMLRenderFailure: Error, Equatable {}

        final class FailingHTMLRasterizer: HTMLFrameRasterizing, @unchecked Sendable {
            let renderAttempts = OSAllocatedUnfairLock(initialState: 0)

            func renderFrame(
                payload: HTMLOverlayPayload,
                localTime: TimeInterval,
                duration: TimeInterval,
                canvasSize: CGSize
            ) async throws -> CIImage {
                let attempt = renderAttempts.withLock { count -> Int in
                    count += 1
                    return count
                }
                if attempt >= 1 {
                    throw IntentionalHTMLRenderFailure()
                }
                let rect = CGRect(origin: .zero, size: canvasSize)
                return CIImage(color: .red).cropped(to: rect)
            }
        }

        // Long dual-audio clip (6s) ensures audio interleaving would hit AVAssetWriter backpressure
        // if the video pipeline exited without immediately cancelling the audio drainer.
        let sourceURL = try await DualAudioFixture.make(audioTrackCount: 2, durationSeconds: 6.0)
        let mp4URL = FileManager.default.temporaryDirectory
            .appendingPathComponent("capso-html-err-\(UUID().uuidString).mp4")
        defer {
            try? FileManager.default.removeItem(at: sourceURL)
            try? FileManager.default.removeItem(at: mp4URL)
        }

        let sourceAsset = AVURLAsset(url: sourceURL)
        let sourceVideo = try #require(try await sourceAsset.loadTracks(withMediaType: .video).first)
        let naturalSize = try await sourceVideo.load(.naturalSize)

        var project = RecordingProject(
            sourceVideoURL: sourceURL,
            showsCursor: false,
            videoDuration: 6.0,
            videoSize: naturalSize,
            recordingAreaSize: naturalSize,
            backgroundStyle: BackgroundStyle(enabled: false)
        )
        project.effectSegments = [
            RecordingEffectSegment(
                startTime: 0.0,
                endTime: 6.0,
                payload: .htmlOverlay(HTMLOverlayPayload(templateID: "failing-overlay", rect: .fullFrame))
            )
        ]

        let clock = ContinuousClock()
        let start = clock.now
        do {
            _ = try await CompositorExporter.export(
                source: sourceURL,
                project: project,
                cursorTimeline: nil,
                zoomInterpolator: nil,
                destination: mp4URL,
                quality: .web,
                codec: .h264,
                htmlRasterizer: FailingHTMLRasterizer()
            )
            Issue.record("Expected IntentionalHTMLRenderFailure to be thrown")
        } catch is IntentionalHTMLRenderFailure {
            // Expected prompt propagation of first child error.
        }
        let elapsed = clock.now - start
        #expect(elapsed < .seconds(10), "HTML MP4 error path should abort immediately without hanging, took \(elapsed)")
        #expect(!FileManager.default.fileExists(atPath: mp4URL.path))
    }

    @Test("HTML MP4 export cancels cleanly mid-render without writer race or staging leak", .timeLimit(.minutes(1)))
    func htmlMP4ExternalCancellationDrainsCleanly() async throws {
        final class BlockingHTMLRasterizer: HTMLFrameRasterizing, @unchecked Sendable {
            let firstFrameSignal = AsyncSignal()
            let reached = OSAllocatedUnfairLock(initialState: false)

            func renderFrame(
                payload: HTMLOverlayPayload,
                localTime: TimeInterval,
                duration: TimeInterval,
                canvasSize: CGSize
            ) async throws -> CIImage {
                reached.withLock { $0 = true }
                firstFrameSignal.signal()
                try await Task.sleep(for: .seconds(30))
                let rect = CGRect(origin: .zero, size: canvasSize)
                return CIImage(color: .blue).cropped(to: rect)
            }
        }

        let sourceURL = try await DualAudioFixture.make(audioTrackCount: 2, durationSeconds: 3.0)
        let mp4URL = FileManager.default.temporaryDirectory
            .appendingPathComponent("capso-html-cancel-\(UUID().uuidString).mp4")
        defer {
            try? FileManager.default.removeItem(at: sourceURL)
            try? FileManager.default.removeItem(at: mp4URL)
        }

        let sourceAsset = AVURLAsset(url: sourceURL)
        let sourceVideo = try #require(try await sourceAsset.loadTracks(withMediaType: .video).first)
        let naturalSize = try await sourceVideo.load(.naturalSize)

        var project = RecordingProject(
            sourceVideoURL: sourceURL,
            showsCursor: false,
            videoDuration: 3.0,
            videoSize: naturalSize,
            recordingAreaSize: naturalSize,
            backgroundStyle: BackgroundStyle(enabled: false)
        )
        project.effectSegments = [
            RecordingEffectSegment(
                startTime: 0.0,
                endTime: 3.0,
                payload: .htmlOverlay(HTMLOverlayPayload(templateID: "blocking-overlay", rect: .fullFrame))
            )
        ]

        let rasterizer = BlockingHTMLRasterizer()
        let exportTask = Task {
            defer { rasterizer.firstFrameSignal.signal() }
            return try await CompositorExporter.export(
                source: sourceURL,
                project: project,
                cursorTimeline: nil,
                zoomInterpolator: nil,
                destination: mp4URL,
                quality: .web,
                codec: .h264,
                htmlRasterizer: rasterizer
            )
        }

        try await rasterizer.firstFrameSignal.wait()
        #expect(rasterizer.reached.withLock { $0 })
        exportTask.cancel()

        do {
            _ = try await exportTask.value
            Issue.record("Expected ExportError.cancelled")
        } catch let error as ExportError {
            if case .cancelled = error {
                // Expected
            } else {
                Issue.record("Expected ExportError.cancelled, got \(error)")
            }
        } catch is CancellationError {
            // Acceptable
        }
        #expect(!FileManager.default.fileExists(atPath: mp4URL.path))
    }

    @Test("AssetReaderWriterDrainer.drainAudioLane resumes reliably on external writer cancellation while suspended on backpressure", .timeLimit(.minutes(1)))
    func audioDrainerResumesOnExternalWriterCancellation() async throws {
        // 10s of audio guarantees AVAssetWriter interleaving backpressure suspends audioInput
        // while the video input stays un-fed (zero reliance on wall-clock sleeps).
        let sourceURL = try await DualAudioFixture.make(audioTrackCount: 2, durationSeconds: 10.0)
        let outURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("capso-drainer-kvo-\(UUID().uuidString).mp4")
        defer {
            try? FileManager.default.removeItem(at: sourceURL)
            try? FileManager.default.removeItem(at: outURL)
        }

        let asset = AVURLAsset(url: sourceURL)
        let audioTracks = try await asset.loadTracks(withMediaType: .audio)
        let reader = try AVAssetReader(asset: asset)
        let audioOutput = AVAssetReaderAudioMixOutput(
            audioTracks: audioTracks,
            audioSettings: AudioMixHelper.pcmMixSettings
        )
        reader.add(audioOutput)

        let writer = try AVAssetWriter(outputURL: outURL, fileType: .mp4)
        let audioInput = AVAssetWriterInput(
            mediaType: .audio,
            outputSettings: AudioMixHelper.aacOutputSettings(for: .web)
        )
        audioInput.expectsMediaDataInRealTime = false
        writer.add(audioInput)

        // Add an un-fed video input so the writer applies interleaving backpressure on audio.
        let videoInput = AVAssetWriterInput(
            mediaType: .video,
            outputSettings: [
                AVVideoCodecKey: AVVideoCodecType.h264,
                AVVideoWidthKey: 160,
                AVVideoHeightKey: 90,
            ]
        )
        videoInput.expectsMediaDataInRealTime = false
        writer.add(videoInput)
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: videoInput,
            sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: 160,
                kCVPixelBufferHeightKey as String: 90,
            ]
        )

        #expect(reader.startReading())
        #expect(writer.startWriting())
        writer.startSession(atSourceTime: .zero)

        let readerLock = NSLock()
        let videoFeeder = BoundedVideoWriterFeeder(
            writer: writer,
            input: videoInput,
            adaptor: adaptor,
            maxBufferedFrames: 2,
            queueLabel: "com.capso.exportkit.html.video.feeder"
        )
        videoFeeder.start()

        let backpressureSignal = AsyncSignal()
        let backpressureState = OSAllocatedUnfairLock<Bool?>(initialState: nil)
        @Sendable func recordBackpressure(_ reached: Bool) {
            backpressureState.withLock { if $0 == nil { $0 = reached } }
            backpressureSignal.signal()
        }

        let writerBox = UncheckedSendableBox(writer)
        let audioOutBox = UncheckedSendableBox(audioOutput)
        let audioInBox = UncheckedSendableBox(audioInput)

        let drainTask = Task {
            defer { recordBackpressure(false) }
            try await AssetReaderWriterDrainer.drainAudioLane(
                writer: writerBox.value,
                output: audioOutBox.value,
                input: audioInBox.value,
                readerLock: readerLock,
                postMixGain: 1.0,
                onWaitingForReady: { recordBackpressure(true) }
            )
        }

        // Wait deterministically until audioInput is suspended on interleaving backpressure
        // (and wake immediately if drainTask terminates early or the test task is cancelled).
        try await backpressureSignal.wait()
        let reachedBackpressure = backpressureState.withLock { $0 ?? false }
        #expect(reachedBackpressure, "Audio lane must suspend on video interleaving backpressure before cancellation")

        // Cancel the writer WHILE video backpressure is still held (never mark video finished first,
        // which would release interleaving backpressure and let audio complete normally).
        writer.cancelWriting()

        var observedCancelled = false
        do {
            try await drainTask.value
            Issue.record("Expected ExportError.cancelled after external writer cancellation while suspended")
        } catch ExportError.cancelled {
            observedCancelled = true
        } catch {
            Issue.record("Expected ExportError.cancelled, got \(error)")
        }
        #expect(observedCancelled)
        #expect(writer.status == .cancelled)

        // Safely drain the video feeder after writer cancellation has already been observed.
        await videoFeeder.cancelAndDrain()
        reader.cancelReading()
    }

    @Test("drainAudioLane and BoundedVideoWriterFeeder handle pre-cancelled/failed writers during KVO setup and post-finish enqueue", .timeLimit(.minutes(1)))
    func drainerAndFeederHandleNonWritingWriterOnStartupAndPostFinish() async throws {
        let sourceURL = try await DualAudioFixture.make(audioTrackCount: 1, durationSeconds: 1.0)
        let outURL1 = FileManager.default.temporaryDirectory
            .appendingPathComponent("capso-kvo-init-1-\(UUID().uuidString).mp4")
        let outURL2 = FileManager.default.temporaryDirectory
            .appendingPathComponent("capso-kvo-init-2-\(UUID().uuidString).mp4")
        let outURL3 = FileManager.default.temporaryDirectory
            .appendingPathComponent("capso-post-finish-3-\(UUID().uuidString).mp4")
        defer {
            try? FileManager.default.removeItem(at: sourceURL)
            try? FileManager.default.removeItem(at: outURL1)
            try? FileManager.default.removeItem(at: outURL2)
            try? FileManager.default.removeItem(at: outURL3)
        }

        // 1. Writer cancelled BEFORE drainAudioLane / BoundedVideoWriterFeeder start (initial KVO & recheck path).
        let asset = AVURLAsset(url: sourceURL)
        let audioTracks = try await asset.loadTracks(withMediaType: .audio)
        let reader = try AVAssetReader(asset: asset)
        let audioOutput = AVAssetReaderAudioMixOutput(
            audioTracks: audioTracks,
            audioSettings: AudioMixHelper.pcmMixSettings
        )
        reader.add(audioOutput)
        #expect(reader.startReading())

        let cancelledWriter = try AVAssetWriter(outputURL: outURL1, fileType: .mp4)
        let audioInput = AVAssetWriterInput(mediaType: .audio, outputSettings: AudioMixHelper.aacOutputSettings(for: .web))
        let videoInput = AVAssetWriterInput(
            mediaType: .video,
            outputSettings: [AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 160, AVVideoHeightKey: 90]
        )
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: videoInput,
            sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: 160,
                kCVPixelBufferHeightKey as String: 90,
            ]
        )
        cancelledWriter.add(audioInput)
        cancelledWriter.add(videoInput)
        #expect(cancelledWriter.startWriting())
        cancelledWriter.startSession(atSourceTime: .zero)
        cancelledWriter.cancelWriting()

        var audioFailedWithCancelled = false
        do {
            try await AssetReaderWriterDrainer.drainAudioLane(
                writer: cancelledWriter,
                output: audioOutput,
                input: audioInput,
                postMixGain: 1.0
            )
        } catch ExportError.cancelled {
            audioFailedWithCancelled = true
        }
        #expect(audioFailedWithCancelled)

        let feederOnCancelled = BoundedVideoWriterFeeder(
            writer: cancelledWriter,
            input: videoInput,
            adaptor: adaptor,
            maxBufferedFrames: 2
        )
        feederOnCancelled.start()
        var feederFailedWithCancelled = false
        do {
            try await feederOnCancelled.finish()
        } catch ExportError.cancelled {
            feederFailedWithCancelled = true
        }
        #expect(feederFailedWithCancelled)
        reader.cancelReading()

        // 2. BoundedVideoWriterFeeder preserves prior non-cancel failure across cancel().
        let writer2 = try AVAssetWriter(outputURL: outURL2, fileType: .mp4)
        let videoInput2 = AVAssetWriterInput(
            mediaType: .video,
            outputSettings: [AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 160, AVVideoHeightKey: 90]
        )
        let adaptor2 = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: videoInput2,
            sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: 160,
                kCVPixelBufferHeightKey as String: 90,
            ]
        )
        writer2.add(videoInput2)
        // Do NOT start writing: writer2.status == .unknown != .writing -> feeder records exportSessionFailed.
        let unstartedFeeder = BoundedVideoWriterFeeder(
            writer: writer2,
            input: videoInput2,
            adaptor: adaptor2,
            maxBufferedFrames: 1,
            failureContext: "Simulated startup failure"
        )
        unstartedFeeder.start()
        var preservedFailure = false
        do {
            try await unstartedFeeder.finish()
        } catch ExportError.exportSessionFailed {
            preservedFailure = true
        }
        #expect(preservedFailure)

        // Calling cancel() after a non-cancellation failure must NOT overwrite or mask the original failure.
        await unstartedFeeder.cancelAndDrain()
        var stillFailure = false
        do {
            try unstartedFeeder.throwIfFailed()
        } catch ExportError.exportSessionFailed {
            stillFailure = true
        }
        #expect(stillFailure)

        let pixelBuffer = try makeBGRAPixelBuffer(width: 160, height: 90)
        var enqueueAfterFailRejected = false
        do {
            try await unstartedFeeder.enqueue(SendablePixelBufferFrame(pixelBuffer: pixelBuffer, pts: .zero))
        } catch ExportError.exportSessionFailed {
            enqueueAfterFailRejected = true
        }
        #expect(enqueueAfterFailRejected)

        // 3. Successful finish() followed by enqueue(_:) must reject via the `finished` guard (not hang).
        let writer3 = try AVAssetWriter(outputURL: outURL3, fileType: .mp4)
        let videoInput3 = AVAssetWriterInput(
            mediaType: .video,
            outputSettings: [AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 160, AVVideoHeightKey: 90]
        )
        videoInput3.expectsMediaDataInRealTime = false
        let adaptor3 = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: videoInput3,
            sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: 160,
                kCVPixelBufferHeightKey as String: 90,
            ]
        )
        writer3.add(videoInput3)
        #expect(writer3.startWriting())
        writer3.startSession(atSourceTime: .zero)

        let cleanFeeder = BoundedVideoWriterFeeder(
            writer: writer3,
            input: videoInput3,
            adaptor: adaptor3,
            maxBufferedFrames: 2
        )
        cleanFeeder.start()
        try await cleanFeeder.enqueue(SendablePixelBufferFrame(pixelBuffer: pixelBuffer, pts: .zero))
        try await cleanFeeder.finish()
        try cleanFeeder.throwIfFailed()

        var enqueueAfterCleanFinishRejected = false
        do {
            try await cleanFeeder.enqueue(SendablePixelBufferFrame(pixelBuffer: pixelBuffer, pts: CMTime(value: 1, timescale: 30)))
        } catch ExportError.cancelled {
            enqueueAfterCleanFinishRejected = true
        }
        #expect(enqueueAfterCleanFinishRejected)
        await writer3.finishWriting()
    }

    // MARK: - SPEC-2 / SPEC-3 / SIMP-6: Single Rational Timebase, VFR Non-Truncation & ImageIO Readback

    @Test("GIFExportPlan uses a single rational timebase with zero cumulative drift across non-integer budget fps")
    func gifExportPlanSingleRationalTimebaseZeroDrift() {
        // 1920x1080, 30s, .maximum -> budget constrained to non-integer fps (~8.6 fps, 258 frames).
        let plan = GIFExportPlan.make(
            sourceSize: CGSize(width: 1920, height: 1080),
            quality: .maximum,
            totalSeconds: 30.0
        )
        #expect(plan.wasConstrainedByBudget)
        #expect(plan.frameDuration.isValid && plan.frameDuration.value > 0)
        #expect(abs(plan.frameDuration.seconds - (1.0 / plan.targetFps)) < 1e-12)

        let step = plan.frameDuration.seconds
        for index in 0..<plan.maxFrameCount {
            let expected = Double(index) * step
            let actual = plan.sampleTime(at: index)
            #expect(abs(actual - expected) < 1e-12, "Drift detected at frame \(index): \(actual) vs \(expected)")
        }
        #expect(plan.sampleTime(at: plan.maxFrameCount - 1) < plan.totalSeconds)
    }

    @Test("GIFExporter 10fps source to 15fps target preserves all 10 frames and accurate ImageIO delays", .timeLimit(.minutes(1)))
    func gifExport10fpsSourceTo15fpsTargetImageIOReadback() async throws {
        try await withTemporaryDirectory(prefix: "capso-10to15") { dir in
            // 1.0s @ 10fps (10 frames at 0.0, 0.1, ..., 0.9s) exported at .web (15fps target).
            let timestamps = (0..<10).map { Double($0) * 0.1 }
            let sourceURL = try await makeVideoFile(
                url: dir.url(named: "source.mov"),
                width: 160,
                height: 90,
                duration: 1.0,
                frameColor: { i, _ in TestRGBA(r: 80, g: UInt8(255 - i * 20), b: UInt8(i * 25)) },
                frameTimestamps: timestamps
            )
            let gifURL = dir.url(named: "out.gif")

            let outURL = try await GIFExporter.export(
                source: sourceURL,
                quality: .web,
                destination: gifURL
            )

            let (count, delays, totalDelay) = try readGIFTimings(from: outURL)
            #expect(count == 10, "Expected all 10 source frames to be preserved, got \(count)")
            for delay in delays {
                #expect(abs(delay - 0.10) <= 0.015, "Expected ~0.10s per frame delay, got \(delay)")
            }
            #expect(abs(totalDelay - 1.0) <= 0.02, "Expected total delay ~1.00s, got \(totalDelay)")
        }
    }

    @Test("GIFExporter VFR 5s static + 5s 60fps scroll aligns nextSampleTime and does not truncate tail", .timeLimit(.minutes(1)))
    func gifExportVFRStaticGapFollowedBy60fpsScrollPreservesTail() async throws {
        try await withTemporaryDirectory(prefix: "capso-vfr-tail") { dir in
            // Frame 0 at t=0.0s is pure RED (holds 5.0s static gap).
            // Frames from t=5.0s..9.0s at 60fps are BLUE.
            // Frames from t=9.0s..9.983s at 60fps are pure GREEN (tail marker).
            let timestamps = [0.0] + (0..<300).map { 5.0 + Double($0) / 60.0 }
            let sourceURL = try await makeVideoFile(
                url: dir.url(named: "source.mov"),
                width: 120,
                height: 80,
                duration: 10.0,
                frameColor: { idx, t in
                    if idx == 0 { return .red }
                    return t >= 9.0 ? .green : .blue
                },
                frameTimestamps: timestamps
            )
            let gifURL = dir.url(named: "out.gif")

            // .web = 15fps -> maxFrameCount = 150. Without VFR alignment, the 60fps burst at t=5s
            // would consume all 149 remaining frames by t=7.48s and truncate the green tail at t=9..10s.
            let outURL = try await GIFExporter.export(
                source: sourceURL,
                quality: .web,
                destination: gifURL
            )

            let (count, delays, totalDelay) = try readGIFTimings(from: outURL)
            #expect(count >= 60 && count <= 85, "Expected ~76 frames (1 static + 5s*15fps), got \(count)")
            #expect(abs(delays[0] - 5.0) <= 0.05, "First static frame delay should cover 5.0s gap, got \(delays[0])")
            #expect(abs(totalDelay - 10.0) <= 0.05, "Total GIF delay should match 10.0s, got \(totalDelay)")

            let imageSource = try #require(CGImageSourceCreateWithURL(outURL as CFURL, nil))
            let lastFrame = try #require(CGImageSourceCreateImageAtIndex(imageSource, count - 1, nil))
            let tailColor = sampleCenterRGBA(lastFrame)
            #expect(tailColor.g > 180 && tailColor.r < 60 && tailColor.b < 60,
                    "Tail frame at t>=9.0s must be green (not truncated), got \(tailColor)")
        }
    }

    @Test("Non-integer budget FPS GIF readback matches rational frame count and total delay in standard and HTML paths", .timeLimit(.minutes(1)))
    func gifExportNonIntegerBudgetFpsImageIOReadback() async throws {
        try await withTemporaryDirectory(prefix: "capso-nonint") { dir in
            // 3.0s @ 30fps, constrained to 26 frames (~8.6667 non-integer fps).
            let sourceURL = try await makeVideoFile(
                url: dir.url(named: "source.mov"),
                width: 160,
                height: 90,
                fps: 30,
                duration: 3.0,
                frameColor: { i, _ in TestRGBA(r: 180, g: UInt8((i * 2) % 255), b: 40) }
            )
            let standardGIFURL = dir.url(named: "std.gif")
            let htmlGIFURL = dir.url(named: "html.gif")

            let plan = GIFExportPlan.make(
                sourceSize: CGSize(width: 160, height: 90),
                quality: .maximum,
                totalSeconds: 3.0,
                maxFrames: 26
            )
            #expect(plan.maxFrameCount == 26)

            // 1. Standard GIFExporter path
            let stdOut = try await GIFExporter.export(
                asset: AVURLAsset(url: sourceURL),
                videoComposition: nil,
                quality: .maximum,
                planOverride: plan,
                destination: standardGIFURL
            )
            let (stdCount, _, stdTotalDelay) = try readGIFTimings(from: stdOut)
            #expect(stdCount >= 24 && stdCount <= 26, "Expected ~26 frames, got \(stdCount)")
            #expect(abs(stdTotalDelay - 3.0) <= 0.04, "Standard GIF total delay drift: \(stdTotalDelay)")

            // 2. Async HTML GIF path
            final class PassThroughRasterizer: HTMLFrameRasterizing, @unchecked Sendable {
                func renderFrame(
                    payload: HTMLOverlayPayload,
                    localTime: TimeInterval,
                    duration: TimeInterval,
                    canvasSize: CGSize
                ) async throws -> CIImage {
                    CIImage(color: CIColor(red: 0, green: 0.5, blue: 1, alpha: 0.3))
                        .cropped(to: CGRect(origin: .zero, size: canvasSize))
                }
            }

            var project = RecordingProject(
                sourceVideoURL: sourceURL,
                showsCursor: false,
                videoDuration: 3.0,
                videoSize: CGSize(width: 160, height: 90),
                recordingAreaSize: CGSize(width: 160, height: 90),
                backgroundStyle: BackgroundStyle(enabled: false)
            )
            project.effectSegments = [
                RecordingEffectSegment(
                    startTime: 0.0,
                    endTime: 3.0,
                    payload: .htmlOverlay(HTMLOverlayPayload(templateID: "nonint", rect: .fullFrame))
                )
            ]

            let htmlOut = try await CompositorExporter.exportGIF(
                source: sourceURL,
                project: project,
                applyTrimRegions: true,
                destination: htmlGIFURL,
                quality: .maximum,
                planOverride: plan,
                htmlRasterizer: PassThroughRasterizer()
            )
            let (htmlCount, _, htmlTotalDelay) = try readGIFTimings(from: htmlOut)
            #expect(htmlCount == 26, "HTML GIF should emit exact 26 frames on single rational timebase, got \(htmlCount)")
            #expect(abs(htmlTotalDelay - 3.0) <= 0.03, "HTML GIF total delay drift: \(htmlTotalDelay)")
        }
    }

    @Test("HTML GIF 60fps->15fps uses independent timing and >600s clip matches exact frame count and total delay", .timeLimit(.minutes(1)))
    func htmlGIFIndependentTimingAndOver600sReadback() async throws {
        final class CountingRasterizer: HTMLFrameRasterizing, @unchecked Sendable {
            let count = OSAllocatedUnfairLock(initialState: 0)

            func renderFrame(
                payload: HTMLOverlayPayload,
                localTime: TimeInterval,
                duration: TimeInterval,
                canvasSize: CGSize
            ) async throws -> CIImage {
                count.withLock { $0 += 1 }
                return CIImage(color: CIColor(red: 0.1, green: 0.9, blue: 0.1, alpha: 0.5))
                    .cropped(to: CGRect(origin: .zero, size: canvasSize))
            }
        }

        try await withTemporaryDirectory(prefix: "capso-html-readback") { dir in
            // Part A: 1.0s @ 60fps -> .web (15fps) HTML GIF
            let source60URL = try await makeVideoFile(
                url: dir.url(named: "source60.mov"),
                width: 160,
                height: 90,
                fps: 60,
                duration: 1.0,
                color: TestRGBA(r: 50, g: 100, b: 200)
            )
            let gif15URL = dir.url(named: "out15.gif")

            // Part B: 650s clip -> 8-frame sub-1fps HTML GIF
            let source650URL = try await makeVideoFile(
                url: dir.url(named: "source650.mov"),
                width: 160,
                height: 90,
                duration: 650.0,
                frameColor: { idx, _ in idx == 0 ? TestRGBA(r: 40, g: 40, b: 40) : TestRGBA(r: 40, g: 200, b: 40) },
                frameTimestamps: [0.0, 649.5]
            )
            let gif650URL = dir.url(named: "out650.gif")

            let rasterizer15 = CountingRasterizer()
            var project15 = RecordingProject(
                sourceVideoURL: source60URL,
                showsCursor: false,
                videoDuration: 1.0,
                videoSize: CGSize(width: 160, height: 90),
                recordingAreaSize: CGSize(width: 160, height: 90),
                backgroundStyle: BackgroundStyle(enabled: false)
            )
            project15.effectSegments = [
                RecordingEffectSegment(
                    startTime: 0.0,
                    endTime: 1.0,
                    payload: .htmlOverlay(HTMLOverlayPayload(templateID: "60to15", rect: .fullFrame))
                )
            ]

            let out15 = try await CompositorExporter.exportGIF(
                source: source60URL,
                project: project15,
                applyTrimRegions: true,
                destination: gif15URL,
                quality: .web,
                htmlRasterizer: rasterizer15
            )
            let (count15, _, delay15) = try readGIFTimings(from: out15)
            #expect(count15 == 15, "Expected exact 15 frames for 1.0s @ 15fps HTML GIF, got \(count15)")
            #expect(abs(delay15 - 1.0) <= 0.02, "Expected 1.00s total delay, got \(delay15)")
            #expect(rasterizer15.count.withLock { $0 } == 15)

            let plan650 = GIFExportPlan.make(
                sourceSize: CGSize(width: 160, height: 90),
                quality: .web,
                totalSeconds: 650.0,
                maxFrames: 8
            )
            let rasterizer650 = CountingRasterizer()
            var project650 = RecordingProject(
                sourceVideoURL: source650URL,
                showsCursor: false,
                videoDuration: 650.0,
                videoSize: CGSize(width: 160, height: 90),
                recordingAreaSize: CGSize(width: 160, height: 90),
                backgroundStyle: BackgroundStyle(enabled: false)
            )
            project650.effectSegments = [
                RecordingEffectSegment(
                    startTime: 0.0,
                    endTime: 650.0,
                    payload: .htmlOverlay(HTMLOverlayPayload(templateID: "650s", rect: .fullFrame))
                )
            ]

            let out650 = try await CompositorExporter.exportGIF(
                source: source650URL,
                project: project650,
                applyTrimRegions: true,
                destination: gif650URL,
                quality: .web,
                planOverride: plan650,
                htmlRasterizer: rasterizer650
            )
            let (count650, _, delay650) = try readGIFTimings(from: out650)
            #expect(count650 == 8, "Expected exact 8 frames for 650s HTML GIF, got \(count650)")
            #expect(abs(delay650 - 650.0) <= 0.08, "Expected total delay ~650.00s, got \(delay650)")
        }
    }

    // MARK: - STD-3 / SPEC-1 / ARCH-2 / ARCH-V1: AudioAnalysisStore & Non-Contiguous CMBlockBuffer

    @Test("AudioMixHelper safely reads non-contiguous multi-segment CMBlockBuffer without out-of-bounds access")
    func nonContiguousCMBlockBufferLoudnessAccuracy() throws {
        // Build a genuinely non-contiguous CMBlockBuffer composed of 3 separate memory blocks.
        let seg1: [Float] = [0.25, -0.25, 0.25, -0.25]
        let seg2: [Float] = [0.5, -0.5, 0.5, -0.5]
        let seg3: [Float] = [0.0, 0.8, 0.0, -0.8]

        var blockOpt: CMBlockBuffer?
        let createStatus = CMBlockBufferCreateEmpty(
            allocator: kCFAllocatorDefault,
            capacity: 3,
            flags: 0,
            blockBufferOut: &blockOpt
        )
        #expect(createStatus == kCMBlockBufferNoErr)
        let blockBuffer = try #require(blockOpt)

        func appendSegment(_ samples: [Float]) throws {
            let byteCount = samples.count * MemoryLayout<Float>.size
            guard let mem = malloc(byteCount) else {
                Issue.record("malloc failed")
                return
            }
            samples.withUnsafeBytes { raw in
                if let src = raw.baseAddress {
                    memcpy(mem, src, byteCount)
                }
            }
            let status = CMBlockBufferAppendMemoryBlock(
                blockBuffer,
                memoryBlock: mem,
                length: byteCount,
                blockAllocator: kCFAllocatorMalloc,
                customBlockSource: nil,
                offsetToData: 0,
                dataLength: byteCount,
                flags: 0
            )
            #expect(status == kCMBlockBufferNoErr)
        }

        try appendSegment(seg1)
        try appendSegment(seg2)
        try appendSegment(seg3)

        // Confirm the constructed block buffer is genuinely non-contiguous (lengthAtOffset < totalLength).
        var lengthAtOffset = 0
        var totalLength = 0
        var ptr: UnsafeMutablePointer<Int8>?
        let ptrStatus = CMBlockBufferGetDataPointer(
            blockBuffer,
            atOffset: 0,
            lengthAtOffsetOut: &lengthAtOffset,
            totalLengthOut: &totalLength,
            dataPointerOut: &ptr
        )
        #expect(ptrStatus == kCMBlockBufferNoErr)
        #expect(lengthAtOffset < totalLength, "Test fixture must be non-contiguous (got \(lengthAtOffset) of \(totalLength))")

        var scratch: [Float] = []
        var sumSquares: Double = 0
        var totalSamples = 0
        var peak: Float = 0

        AudioMixHelper.accumulateLoudnessStats(
            from: blockBuffer,
            scratchBuffer: &scratch,
            sumSquares: &sumSquares,
            totalSamples: &totalSamples,
            peak: &peak
        )

        let allSamples = seg1 + seg2 + seg3
        let expectedSumSq = allSamples.reduce(0.0) { $0 + Double($1) * Double($1) }
        #expect(totalSamples == allSamples.count)
        #expect(abs(sumSquares - expectedSumSq) < 1e-5)
        #expect(abs(peak - 0.8) < 1e-6)
    }

    @Test("AudioAnalysisStore interrupts real detached PCM reader on multi-waiter cancel and recovers on same-key rebuild", .timeLimit(.minutes(1)))
    func audioAnalysisStoreMultiWaiterCancellationAndSameKeyRebuild() async throws {
        // 5.0s dual-audio fixture produces hundreds of PCM sample buffers.
        let sourceURL = try await DualAudioFixture.make(audioTrackCount: 2, durationSeconds: 5.0)
        defer { try? FileManager.default.removeItem(at: sourceURL) }
        let asset = AVURLAsset(url: sourceURL)

        // Count total buffers in an uncancelled run first so we can verify early abort.
        let totalBuffersInFullRun = OSAllocatedUnfairLock(initialState: 0)
        let baselineStore = AudioAnalysisStore(
            maxConcurrentReaders: 2,
            onLoudnessSampleBufferRead: {
                totalBuffersInFullRun.withLock { $0 += 1 }
            }
        )
        let baselineMix = try await baselineStore.buildLiveAudioMixThrowing(
            asset: asset,
            settings: AudioMixSettings(systemVolume: 1.0, normalizeLoudness: true, targetLoudnessDBFS: -16.0)
        )
        #expect(baselineMix != nil)
        let fullBufferCount = totalBuffersInFullRun.withLock { $0 }
        try #require(fullBufferCount >= 10, "Expected >= 10 PCM buffers for 5s clip, got \(fullBufferCount)")

        // --- Scenario A: Two waiters both cancel -> detached PCM reader aborts early & permit is freed ---
        final class PCMGate: @unchecked Sendable {
            private let lock = NSLock()
            private let releaseSem = DispatchSemaphore(value: 0)
            private let firstBufferSignal = AsyncSignal()
            private var shouldPause = true
            private var readCount = 0

            func onBufferRead() {
                let pauseNow: Bool = lock.withLock {
                    readCount += 1
                    if shouldPause && readCount == 1 {
                        shouldPause = false
                        return true
                    }
                    return false
                }
                if pauseNow {
                    firstBufferSignal.signal()
                    _ = releaseSem.wait(timeout: .now() + .seconds(15))
                }
            }

            func waitUntilFirstBuffer() async throws {
                try await firstBufferSignal.wait()
            }

            func release() {
                releaseSem.signal()
            }

            func currentReadCount() -> Int {
                lock.withLock { readCount }
            }

            func armNextPause() {
                lock.withLock {
                    readCount = 0
                    shouldPause = true
                }
                firstBufferSignal.reset()
            }
        }

        let gate = PCMGate()
        defer {
            gate.release()
            gate.release()
        }
        let store = AudioAnalysisStore(
            maxConcurrentReaders: 2,
            onLoudnessSampleBufferRead: {
                gate.onBufferRead()
            }
        )
        let settings = AudioMixSettings(systemVolume: 0.9, normalizeLoudness: true, targetLoudnessDBFS: -16.0)

        let waiter1 = Task<Bool, Error> {
            let mix = try await store.buildLiveAudioMixThrowing(asset: asset, settings: settings)
            return mix != nil
        }
        let waiter2 = Task<Bool, Error> {
            let mix = try await store.buildLiveAudioMixThrowing(asset: asset, settings: settings)
            return mix != nil
        }

        // Wait until the single shared PCM reader has started and paused on buffer #1.
        try await gate.waitUntilFirstBuffer()
        let statsDuring = await store.stats()
        #expect(statsDuring.loudnessMeasurementCount == 1, "Two same-key callers must single-flight onto 1 measurement")

        // Cancel waiter 1: waiter 1 must exit promptly while the shared task stays alive for waiter 2.
        waiter1.cancel()
        do {
            _ = try await waiter1.value
            Issue.record("Expected waiter1 to throw CancellationError")
        } catch is CancellationError {
            // Expected
        }

        // Cancel waiter 2 (last waiter): entry is evicted first, then detached PCM task is cancelled.
        waiter2.cancel()
        do {
            _ = try await waiter2.value
            Issue.record("Expected waiter2 to throw CancellationError")
        } catch is CancellationError {
            // Expected
        }

        // Release the blocked PCM worker so it hits `Task.checkCancellation()` on the very next check.
        gate.release()

        // Immediately issue a brand-new request for the EXACT SAME key right after cancellation.
        // It MUST NOT join the cancelled entry or fail with CancellationError!
        let rebuiltMix = try await store.buildLiveAudioMixThrowing(asset: asset, settings: settings)
        #expect(rebuiltMix != nil, "Same-key request after cancellation must rebuild cleanly instead of returning nil/CancellationError")

        // Confirm the first cancelled PCM reader aborted early (total reads across cancelled run + fresh run
        // should be strictly less than 2 * fullBufferCount, and activeReaderCount must be 0).
        let totalReadsAcrossBothRuns = gate.currentReadCount()
        #expect(
            totalReadsAcrossBothRuns < fullBufferCount + 5,
            "Cancelled detached PCM reader must abort early (expected < \(fullBufferCount + 5) total buffers across cancelled+rebuilt runs, got \(totalReadsAcrossBothRuns) vs full=\(fullBufferCount))"
        )
        let activeAfter = await store.activeReaderCount()
        #expect(activeAfter == 0, "Reader permits must be fully released after cancellation and rebuild")
        let statsAfterRebuild = await store.stats()
        #expect(statsAfterRebuild.loudnessMeasurementCount == 2)
        #expect(statsAfterRebuild.peakConcurrentReaders <= 2)

        // --- Scenario B: 2 waiters on a new volume key, 1 cancels -> other still succeeds ---
        gate.armNextPause()
        let settingsB = AudioMixSettings(systemVolume: 0.75, normalizeLoudness: true, targetLoudnessDBFS: -16.0)
        let wB1 = Task<Bool, Error> {
            let mix = try await store.buildLiveAudioMixThrowing(asset: asset, settings: settingsB)
            return mix != nil
        }
        let wB2 = Task<Bool, Error> {
            let mix = try await store.buildLiveAudioMixThrowing(asset: asset, settings: settingsB)
            return mix != nil
        }

        try await gate.waitUntilFirstBuffer()
        wB1.cancel()
        do {
            _ = try await wB1.value
            Issue.record("Expected wB1 to cancel immediately while wB2 keeps running")
        } catch is CancellationError {
            // Expected
        }
        gate.release()
        let hasMixB2 = try await wB2.value
        #expect(hasMixB2, "Remaining waiter wB2 must succeed even after wB1 cancelled")
        #expect(await store.activeReaderCount() == 0)
    }

    @Test("AudioAnalysisStore guards non-finite volume settings and caches pre-mix loudness across target dBFS changes", .timeLimit(.minutes(1)))
    func audioAnalysisStoreGuardsNonFiniteAndCachesLoudness() async throws {
        let sourceURL = try await DualAudioFixture.make(audioTrackCount: 2, durationSeconds: 0.8)
        defer { try? FileManager.default.removeItem(at: sourceURL) }
        let asset = AVURLAsset(url: sourceURL)
        let store = AudioAnalysisStore(maxConcurrentReaders: 2)

        // 1. Target dBFS change reuses cached pre-mix RMS/peak with 0 extra AVAssetReaders.
        let mix14 = await store.buildLiveAudioMix(
            asset: asset,
            settings: AudioMixSettings(systemVolume: 1.0, normalizeLoudness: true, targetLoudnessDBFS: -14.0)
        )
        #expect(mix14 != nil)
        let mix20 = await store.buildLiveAudioMix(
            asset: asset,
            settings: AudioMixSettings(systemVolume: 1.0, normalizeLoudness: true, targetLoudnessDBFS: -20.0)
        )
        #expect(mix20 != nil)
        let stats1 = await store.stats()
        #expect(stats1.metadataLoadCount == 1)
        #expect(stats1.loudnessMeasurementCount == 1)

        // 2. Non-finite volume values (NaN / +inf) must not trap during key quantization.
        let nanMix = await store.buildLiveAudioMix(
            asset: asset,
            settings: AudioMixSettings(
                systemVolume: .nan,
                microphoneVolume: .infinity,
                duckingEnabled: true,
                duckingAttenuationDB: .nan,
                duckingAttackDuration: .infinity,
                duckingReleaseDuration: -.infinity,
                normalizeLoudness: true,
                targetLoudnessDBFS: -16.0
            )
        )
        #expect(nanMix != nil)

        // 3. Distinct in-memory AVMutableCompositions use direct ObjectIdentifier keys.
        let compA = AVMutableComposition()
        let compB = AVMutableComposition()
        _ = await store.buildLiveAudioMix(asset: compA, settings: .default)
        _ = await store.buildLiveAudioMix(asset: compB, settings: .default)
        let stats2 = await store.stats()
        #expect(stats2.metadataLoadCount == 3)
    }
}
