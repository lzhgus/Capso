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

@Suite("ExportKit Performance & Correctness Fixes", .serialized)
struct ExportPerformanceFixTests {
    // MARK: - P0-4: GIFExportPlan Frame Count & Byte Budget Tests

    @Test("GIFExportPlan allows sub-1fps for >600s clips and keeps frame count within declared cap")
    func gifExportPlanSubOneFPSForLongVideos() {
        for quality in [ExportQuality.maximum, .social, .web] {
            for duration in [601.0, 1200.0, 3600.0] {
                let plan = GIFExportPlan.make(
                    sourceSize: CGSize(width: 1280, height: 720),
                    quality: quality,
                    totalSeconds: duration
                )
                #expect(plan.targetFps > 0 && plan.targetFps < 1.0,
                        "Expected sub-1fps for \(duration)s \(quality), got \(plan.targetFps)")
                #expect(plan.maxFrameCount >= 1 && plan.maxFrameCount <= GIFExportPlan.defaultMaxFrames)
                #expect(plan.frameDuration.isValid && plan.frameDuration.seconds > 1.0)
                #expect(abs(plan.frameDuration.seconds - (1.0 / plan.targetFps)) < 0.01)

                // Sampling indices 0..<maxFrameCount must never exceed declared maxFrameCount.
                let lastSample = plan.sampleTime(at: plan.maxFrameCount - 1)
                #expect(lastSample < duration)
            }
        }
    }

    @Test("GIFExportPlan enforces width, height, pixel, and uncompressed RGBA8 byte budgets without overflow")
    func gifExportPlanByteBudgetAndOverflowSafety() {
        // 1. Overflow-safe byte estimation never traps on huge inputs.
        #expect(GIFExportPlan.estimatedRGBA8Bytes(width: Int.max, height: Int.max, frameCount: 600) == .max)
        #expect(GIFExportPlan.estimatedRGBA8Bytes(width: 0, height: 1080, frameCount: 10) == 0)

        // 2. Extreme portrait 1920x3413 (previously 15.73 GB for 600 frames) stays within 512 MiB default budget.
        let portraitPlan = GIFExportPlan.make(
            sourceSize: CGSize(width: 1920, height: 3413),
            quality: .maximum,
            totalSeconds: 30.0
        )
        #expect(portraitPlan.targetWidth <= 1920)
        #expect(portraitPlan.targetHeight <= 1920)
        #expect(portraitPlan.wasConstrainedByBudget)
        #expect(portraitPlan.estimatedUncompressedBytes <= GIFExportPlan.defaultMaxUncompressedBytes)
        #expect(portraitPlan.maxFrameCount >= 1 && portraitPlan.targetFps > 0)

        // 3. Tight custom 2 MiB budget adapts resolution and frame count cleanly.
        let twoMiB: UInt64 = 2 * 1024 * 1024
        let tightPlan = GIFExportPlan.make(
            sourceSize: CGSize(width: 1920, height: 1080),
            quality: .maximum,
            totalSeconds: 10.0,
            maxUncompressedBytes: twoMiB
        )
        #expect(tightPlan.wasConstrainedByBudget)
        #expect(tightPlan.estimatedUncompressedBytes <= twoMiB)
        #expect(tightPlan.maxFrameCount >= 1 && tightPlan.targetFps > 0)

        // 4. Tiny single-frame budget (16 KiB) scales spatial size down so even 1 frame fits.
        let sixteenKiB: UInt64 = 16 * 1024
        let tinyPlan = GIFExportPlan.make(
            sourceSize: CGSize(width: 1920, height: 1080),
            quality: .maximum,
            totalSeconds: 5.0,
            maxUncompressedBytes: sixteenKiB
        )
        #expect(tinyPlan.wasConstrainedByBudget)
        #expect(tinyPlan.maxFrameCount == 1)
        #expect(tinyPlan.estimatedUncompressedBytes <= sixteenKiB)
    }

    @Test("Async HTML GIF export over 600s succeeds without exceeding ImageIO declared frame count", .timeLimit(.minutes(1)))
    func htmlGIFExportOver600SecondsMatchesDeclaredFrameCount() async throws {
        final class SpyHTMLRasterizer: HTMLFrameRasterizing, @unchecked Sendable {
            let sampledTimes = OSAllocatedUnfairLock(initialState: [TimeInterval]())

            func renderFrame(
                payload: HTMLOverlayPayload,
                localTime: TimeInterval,
                duration: TimeInterval,
                canvasSize: CGSize
            ) async throws -> CIImage {
                sampledTimes.withLock { $0.append(localTime) }
                let rect = CGRect(origin: .zero, size: canvasSize)
                return CIImage(color: CIColor(red: 0, green: 0.8, blue: 0.2, alpha: 1)).cropped(to: rect)
            }
        }

        try await withTemporaryDirectory(prefix: "capso-html-650s") { dir in
            // Build a lightweight 2-frame sparse video spanning 650s (> 600s).
            let sourceURL = try await makeVideoFile(
                url: dir.url(named: "source.mov"),
                width: 160,
                height: 90,
                duration: 650.0,
                color: TestRGBA(r: 40, g: 40, b: 40),
                frameTimestamps: [0.0, 649.5]
            )
            let gifURL = dir.url(named: "out.gif")

            // Use a sub-1fps plan (8 frames across 650s -> ~0.0123 fps).
            // Under the previous `max(1.0, config.targetFps)` bug, this submitted 650 frames
            // into an 8-frame CGImageDestination and failed in CGImageDestinationFinalize.
            let plan = GIFExportPlan.make(
                sourceSize: CGSize(width: 160, height: 90),
                quality: .web,
                totalSeconds: 650.0,
                maxFrames: 8
            )
            #expect(plan.targetFps < 1.0)
            #expect(plan.maxFrameCount == 8)

            var project = RecordingProject(
                sourceVideoURL: sourceURL,
                showsCursor: false,
                videoDuration: 650.0,
                videoSize: CGSize(width: 160, height: 90),
                recordingAreaSize: CGSize(width: 160, height: 90),
                backgroundStyle: BackgroundStyle(enabled: false)
            )
            project.effectSegments = [
                RecordingEffectSegment(
                    startTime: 0.0,
                    endTime: 650.0,
                    payload: .htmlOverlay(HTMLOverlayPayload(templateID: "long-clip-overlay", rect: .fullFrame))
                )
            ]

            let spy = SpyHTMLRasterizer()
            let outURL = try await CompositorExporter.exportGIF(
                source: sourceURL,
                project: project,
                applyTrimRegions: true,
                destination: gifURL,
                quality: .web,
                planOverride: plan,
                htmlRasterizer: spy
            )

            let imageSource = try #require(CGImageSourceCreateWithURL(outURL as CFURL, nil))
            let count = CGImageSourceGetCount(imageSource)
            #expect(count >= 2 && count <= plan.maxFrameCount,
                    "Expected 2...\(plan.maxFrameCount) frames, got \(count)")
            let times = spy.sampledTimes.withLock { $0 }
            #expect(times.count <= plan.maxFrameCount)
            #expect(times.contains { $0 > 100.0 }, "Expected sub-1fps sampling across 650s span")
        }
    }

    // MARK: - P0-3: GIF Compositor Target Scaling & Non-HTML Independent Frame Timing

    @Test("CompositorExporter.makeGIFCompositor scales to GIF target width while keeping 1.0x logicalOutputSize")
    func gifCompositorUsesGIFTargetResolution() {
        let project = RecordingProject(
            sourceVideoURL: URL(fileURLWithPath: "/tmp/nonexistent.mov"),
            videoDuration: 2.0,
            videoSize: CGSize(width: 3840, height: 2160),
            recordingAreaSize: CGSize(width: 3840, height: 2160),
            backgroundStyle: BackgroundStyle(enabled: false)
        )

        let (webCompositor, webPlan) = CompositorExporter.makeGIFCompositor(
            for: CGSize(width: 3840, height: 2160),
            project: project,
            quality: .web,
            totalSeconds: 2.0
        )
        // Video .web is 1280px wide, whereas GIF .web must scale directly to <= 720px wide.
        #expect(webPlan.targetWidth == 720)
        #expect(webPlan.targetHeight == 405)
        #expect(webCompositor.outputSize.width <= 722)
        #expect(webCompositor.logicalOutputSize == CGSize(width: 3840, height: 2160))
    }

    @Test("Non-HTML composited GIF from 60fps video composites at GIF target resolution and frame cadence", .timeLimit(.minutes(1)))
    func nonHTMLCompositedGIFDownsamplesAtTargetCadence() async throws {
        try await withTemporaryDirectory(prefix: "capso-nonhtml-gif") { dir in
            // 1.0s @ 60fps, 960x540 -> .web GIF targets 720x405 @ 15fps (15 frames, not 60).
            let sourceURL = try await makeVideoFile(
                url: dir.url(named: "source.mov"),
                width: 960,
                height: 540,
                fps: 60,
                duration: 1.0,
                color: TestRGBA(r: 0, g: 120, b: 255)
            )
            let gifURL = dir.url(named: "out.gif")

            let project = RecordingProject(
                sourceVideoURL: sourceURL,
                showsCursor: false,
                videoDuration: 1.0,
                videoSize: CGSize(width: 960, height: 540),
                recordingAreaSize: CGSize(width: 960, height: 540),
                backgroundStyle: BackgroundStyle(enabled: false)
            )

            let outURL = try await CompositorExporter.exportGIF(
                source: sourceURL,
                project: project,
                applyTrimRegions: true,
                destination: gifURL,
                quality: .web
            )

            let imageSource = try #require(CGImageSourceCreateWithURL(outURL as CFURL, nil))
            let count = CGImageSourceGetCount(imageSource)
            #expect(count >= 10 && count <= 16, "Expected ~15fps GIF frames for 1.0s clip, got \(count)")
            let frame = try #require(CGImageSourceCreateImageAtIndex(imageSource, 0, nil))
            #expect(frame.width <= 720)
            #expect(frame.height <= 406)
        }
    }

    @Test("Cancelled GIF export does not commit staging file or overwrite existing destination", .timeLimit(.minutes(1)))
    func cancelledGIFExportPreservesExistingDestination() async throws {
        try await withTemporaryDirectory(prefix: "capso-cancelled-gif") { dir in
            let sourceURL = try await makeVideoFile(
                url: dir.url(named: "source.mov"),
                width: 160,
                height: 120,
                fps: 15,
                duration: 0.4,
                color: .green
            )
            let destURL = dir.url(named: "out.gif")
            let sentinel = Data("EXISTING-GIF-SENTINEL".utf8)
            try sentinel.write(to: destURL)

            let task = Task {
                try await GIFExporter.export(
                    source: sourceURL,
                    quality: .web,
                    destination: destURL
                )
            }
            task.cancel()

            do {
                _ = try await task.value
                Issue.record("Expected ExportError.cancelled for pre-cancelled GIF export")
            } catch let error as ExportError {
                if case .cancelled = error {
                    // Expected
                } else {
                    Issue.record("Expected ExportError.cancelled, got \(error)")
                }
            } catch is CancellationError {
                // Also acceptable cancellation signal
            }

            let preserved = try Data(contentsOf: destURL)
            #expect(preserved == sentinel, "Cancelled GIF export must never overwrite existing destination")
        }
    }

    // MARK: - P0-2: AudioMixHelper Cancellation Propagation (No Fallback)

    @Test("AudioMixHelper.resolveDuckingRampsThrowing propagates CancellationError without entering fallback", .timeLimit(.minutes(1)))
    func audioMixResolveDuckingRampsDoesNotFallbackOnCancellation() async throws {
        let sourceURL = try await DualAudioFixture.make(audioTrackCount: 2, durationSeconds: 0.8)
        defer { try? FileManager.default.removeItem(at: sourceURL) }

        let asset = AVURLAsset(url: sourceURL)
        let audioTracks = try await asset.loadTracks(withMediaType: .audio)
        #expect(audioTracks.count == 2)

        let settings = AudioMixSettings(duckingEnabled: true, duckingAttenuationDB: -12)

        // 1. Waveform extractor throwing CancellationError MUST rethrow CancellationError and NEVER call fallback.
        let fallbackCalled = OSAllocatedUnfairLock(initialState: false)
        do {
            _ = try await AudioMixHelper.resolveDuckingRampsThrowing(
                asset: asset,
                audioTracks: audioTracks,
                trackRoles: [.system, .microphone],
                settings: settings,
                waveformExtractor: { _, _ in
                    throw CancellationError()
                },
                onFallbackStarted: {
                    fallbackCalled.withLock { $0 = true }
                }
            )
            Issue.record("Expected CancellationError to propagate from resolveDuckingRampsThrowing")
        } catch is CancellationError {
            // Expected
        }
        #expect(fallbackCalled.withLock { $0 } == false,
                "CancellationError from waveform extractor must NOT trigger fallback PCM loop")

        // 2. Non-cancellation error still falls back cleanly when task is active.
        struct FakeExtractorFailure: Error {}
        let fallbackReachedOnRealError = OSAllocatedUnfairLock(initialState: false)
        _ = try await AudioMixHelper.resolveDuckingRampsThrowing(
            asset: asset,
            audioTracks: audioTracks,
            trackRoles: [.system, .microphone],
            settings: settings,
            waveformExtractor: { _, _ in
                throw FakeExtractorFailure()
            },
            onFallbackStarted: {
                fallbackReachedOnRealError.withLock { $0 = true }
            }
        )
        #expect(fallbackReachedOnRealError.withLock { $0 } == true)

        // 3. Cancelled task calling measureLoudnessGainDBThrowing exits immediately with CancellationError.
        let loudnessTask = Task {
            try await AudioMixHelper.measureLoudnessGainDBThrowing(
                asset: asset,
                audioTracks: audioTracks,
                audioMix: nil,
                targetDBFS: -16.0
            )
        }
        loudnessTask.cancel()
        do {
            _ = try await loudnessTask.value
            Issue.record("Expected CancellationError from cancelled measureLoudnessGainDBThrowing")
        } catch is CancellationError {
            // Expected
        }
    }

    // MARK: - P1-21: Event-Driven HTML MP4 Export with Audio & Multi-Layer Overlay Z-Order

    @Test("Event-driven HTML MP4 pipeline exports audio + multi-layer overlays preserving z-order", .timeLimit(.minutes(1)))
    func eventDrivenHTMLMP4PreservesAudioAndMultiLayerOrder() async throws {
        final class ColorByTemplateRasterizer: HTMLFrameRasterizing, @unchecked Sendable {
            func renderFrame(
                payload: HTMLOverlayPayload,
                localTime: TimeInterval,
                duration: TimeInterval,
                canvasSize: CGSize
            ) async throws -> CIImage {
                let rect = CGRect(origin: .zero, size: canvasSize)
                if payload.templateID == "bottom-red" {
                    return CIImage(color: CIColor(red: 1, green: 0, blue: 0, alpha: 1)).cropped(to: rect)
                }
                return CIImage(color: CIColor(red: 0, green: 0, blue: 1, alpha: 1)).cropped(to: rect)
            }
        }

        let sourceURL = try await DualAudioFixture.make(audioTrackCount: 2, durationSeconds: 0.6)
        let mp4URL = FileManager.default.temporaryDirectory
            .appendingPathComponent("capso-html-multilayer-\(UUID().uuidString).mp4")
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
            videoDuration: 0.6,
            videoSize: naturalSize,
            recordingAreaSize: naturalSize,
            backgroundStyle: BackgroundStyle(enabled: false)
        )
        // Two overlapping full-frame HTML overlays: bottom red, top blue -> top blue must win z-order.
        project.effectSegments = [
            RecordingEffectSegment(
                startTime: 0.1,
                endTime: 0.5,
                payload: .htmlOverlay(HTMLOverlayPayload(templateID: "bottom-red", rect: .fullFrame))
            ),
            RecordingEffectSegment(
                startTime: 0.1,
                endTime: 0.5,
                payload: .htmlOverlay(HTMLOverlayPayload(templateID: "top-blue", rect: .fullFrame))
            ),
        ]

        let outURL = try await CompositorExporter.export(
            source: sourceURL,
            project: project,
            cursorTimeline: nil,
            zoomInterpolator: nil,
            destination: mp4URL,
            quality: .web,
            codec: .h264,
            htmlRasterizer: ColorByTemplateRasterizer()
        )

        let info = try await videoTrackInfo(url: outURL)
        #expect(info.videoTrackCount == 1)
        #expect(info.audioTrackCount == 1)

        // Sample middle frame at 0.3s -> must be blue (top layer), not red (bottom layer).
        let cgImage = try await extractFrame(from: outURL, at: 0.3, tolerance: .zero)
        let px = sampleCenterRGBA(cgImage)
        #expect(px.b > 180 && px.r < 60, "Top overlay (blue) must preserve z-order over bottom overlay (red), got \(px)")
    }

    @Test("BoundedBlockingExecutor enforces max concurrency and cancels queued waiters without leaking permits")
    func blockingExecutorCapsConcurrencyAndCancelsQueuedWaiters() async throws {
        let executor = BoundedBlockingExecutor(maxConcurrentOperations: 2, queueLabel: "test.export.blocking")
        let twoRunning = AsyncSignal()
        let releaseActive = DispatchSemaphore(value: 0)
        let activeCount = OSAllocatedUnfairLock(initialState: 0)
        defer {
            releaseActive.signal()
            releaseActive.signal()
        }

        let t1 = Task {
            try await executor.run { _ in
                let count = activeCount.withLock { c -> Int in
                    c += 1
                    return c
                }
                defer { activeCount.withLock { $0 -= 1 } }
                if count == 2 { twoRunning.signal() }
                _ = releaseActive.wait(timeout: .now() + 2.0)
                return 1
            }
        }
        let t2 = Task {
            try await executor.run { _ in
                let count = activeCount.withLock { c -> Int in
                    c += 1
                    return c
                }
                defer { activeCount.withLock { $0 -= 1 } }
                if count == 2 { twoRunning.signal() }
                _ = releaseActive.wait(timeout: .now() + 2.0)
                return 2
            }
        }

        let reachedTwo = try await twoRunning.wait(timeout: .seconds(2))
        #expect(reachedTwo)
        #expect(activeCount.withLock { $0 == 2 })

        let queued = Task {
            try await executor.run { _ in 3 }
        }
        let didEnqueue = try await waitUntil(timeout: .seconds(5)) {
            await executor.stats().queuedWaiters >= 1
        }
        try #require(didEnqueue)
        queued.cancel()

        do {
            _ = try await queued.value
            Issue.record("Expected queued BoundedBlockingExecutor waiter to throw CancellationError")
        } catch {
            #expect(error is CancellationError)
        }

        releaseActive.signal()
        releaseActive.signal()
        #expect(try await t1.value == 1)
        #expect(try await t2.value == 2)

        // Subsequent operations must acquire permits cleanly without deadlocking.
        #expect(try await executor.run { _ in 42 } == 42)
        let stats = await executor.stats()
        #expect(stats.activeOperations == 0)
        #expect(stats.peakConcurrentOperations == 2)
    }
}
