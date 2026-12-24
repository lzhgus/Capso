import AVFoundation
import CoreVideo
import EditorKit
import EffectsKit
import ExportKit
import MetalKit
import os
import XCTest
@testable import Capso

@MainActor
final class MetalPreviewRendererTests: XCTestCase {
    func testPausedPreviewConsumesLateInitialAndSeekFramesThenGoesIdle() async throws {
        let url = try EditorVideoFixture.make(frames: [(0, 0), (1, 255), (2, 128)], timescale: 1)
        defer { try? FileManager.default.removeItem(at: url) }
        let player = AVPlayer()
        let item = AVPlayerItem(url: url)
        let output = ObservedVideoOutput(pixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferMetalCompatibilityKey as String: true,
        ])
        item.add(output)
        defer { item.remove(output) }
        guard let renderer = MetalPreviewRenderer(player: player, videoOutput: output) else {
            throw XCTSkip("Metal is unavailable")
        }
        let view = MTKView(frame: CGRect(x: 0, y: 0, width: 160, height: 120), device: renderer.device)
        let window = NSWindow(contentRect: view.frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.contentView = view
        defer { window.contentView = nil }
        view.framebufferOnly = false
        view.delegate = renderer
        renderer.syncPlaybackState(isPlaying: false, didSeek: false, settingsChanged: false, in: view)

        // Stay paused immediately without a 60-tick 30Hz polling spin before media arrives.
        XCTAssertTrue(view.isPaused)
        XCTAssertNil(output.lastFrameTime)
        player.replaceCurrentItem(with: item)
        try await waitUntil { output.lastFrameTime == .zero && view.isPaused }

        // A seek notification before the new frame is decoded must not spin 30Hz polling.
        renderer.syncPlaybackState(isPlaying: false, didSeek: true, settingsChanged: false, in: view)
        XCTAssertTrue(view.isPaused)
        XCTAssertEqual(output.lastFrameTime, .zero)

        let target = CMTime(seconds: 1, preferredTimescale: 600)
        let finished = await player.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero)
        XCTAssertTrue(finished)
        try await waitUntil { output.lastFrameTime == target && view.isPaused }
        XCTAssertTrue(view.delegate === renderer)
        XCTAssertTrue(view.enableSetNeedsDisplay)
        XCTAssertEqual(player.rate, 0)
    }

    func testDismantledPreviewIgnoresAnAlreadyQueuedWakeup() throws {
        let output = AVPlayerItemVideoOutput(pixelBufferAttributes: nil)
        guard let renderer = MetalPreviewRenderer(player: AVPlayer(), videoOutput: output) else {
            throw XCTSkip("Metal is unavailable")
        }
        let view = MTKView(frame: .zero, device: renderer.device)
        view.delegate = renderer
        renderer.syncPlaybackState(isPlaying: true, didSeek: false, settingsChanged: false, in: view)
        renderer.syncPlaybackState(isPlaying: false, didSeek: false, settingsChanged: false, in: view)
        XCTAssertTrue(view.isPaused)

        let delegate = try XCTUnwrap(output.delegate)
        let coordinator = MetalPreviewView.Coordinator()
        coordinator.mtkView = view
        coordinator.renderer = renderer
        coordinator.videoOutput = output
        MetalPreviewView.dismantleNSView(view, coordinator: coordinator)
        XCTAssertNil(output.delegate)
        delegate.outputMediaDataWillChange?(output)
        XCTAssertTrue(view.isPaused)
    }

    func testIdleDrawSkipsCurrentDrawableWhenNoNewFrameOrDirtyState() throws {
        let output = StubVideoOutput(pixelBufferAttributes: nil)
        guard let renderer = MetalPreviewRenderer(player: AVPlayer(), videoOutput: output) else {
            throw XCTSkip("Metal is unavailable")
        }
        let view = CountingDrawableMTKView(
            frame: CGRect(x: 0, y: 0, width: 160, height: 120),
            device: renderer.device
        )
        let window = NSWindow(contentRect: view.frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.contentView = view
        defer { window.contentView = nil }
        view.framebufferOnly = false
        view.isPaused = true
        view.enableSetNeedsDisplay = true
        view.delegate = renderer

        // 1. No frame yet -> must early-return BEFORE requesting `currentDrawable`.
        renderer.draw(in: view)
        renderer.draw(in: view)
        XCTAssertEqual(view.drawableRequestCount, 0)
        XCTAssertEqual(renderer.renderedFrameCount, 0)
        XCTAssertEqual(renderer.skippedDrawCount, 2)

        // 2. Deliver one frame -> acquires drawable once and composites once.
        output.enqueue(try makeTwoTonePixelBuffer(width: 64, height: 64))
        renderer.draw(in: view)
        XCTAssertEqual(view.drawableRequestCount, 1)
        XCTAssertEqual(renderer.renderedFrameCount, 1)
        XCTAssertEqual(renderer.recompositeCount, 1)

        // 3. Subsequent ticks with no new frame and no dirty flags skip `currentDrawable`.
        for _ in 0..<5 {
            renderer.draw(in: view)
        }
        XCTAssertEqual(view.drawableRequestCount, 1)
        XCTAssertEqual(renderer.renderedFrameCount, 1)
        XCTAssertEqual(renderer.recompositeCount, 1)
        XCTAssertEqual(renderer.skippedDrawCount, 7)

        // 4. Changing compositor settings marks dirty and renders exactly once.
        XCTAssertTrue(
            renderer.updateCompositor(
                sourceSize: CGSize(width: 64, height: 64),
                backgroundStyle: BackgroundStyle(enabled: false)
            )
        )
        renderer.draw(in: view)
        XCTAssertEqual(view.drawableRequestCount, 2)
        XCTAssertEqual(renderer.renderedFrameCount, 2)
        XCTAssertEqual(renderer.recompositeCount, 2)

        // Next idle draw skips again.
        renderer.draw(in: view)
        XCTAssertEqual(view.drawableRequestCount, 2)

        // 5. Repeated resizes while paused rasterize once and avoid re-running the CI compositor.
        view.drawableSize = CGSize(width: 180, height: 140)
        renderer.mtkView(view, drawableSizeWillChange: view.drawableSize)
        renderer.draw(in: view)
        XCTAssertEqual(view.drawableRequestCount, 3)
        let recompositesAfterFirstResize = renderer.recompositeCount

        view.drawableSize = CGSize(width: 200, height: 150)
        renderer.mtkView(view, drawableSizeWillChange: view.drawableSize)
        renderer.draw(in: view)
        XCTAssertEqual(view.drawableRequestCount, 4)
        XCTAssertEqual(renderer.recompositeCount, recompositesAfterFirstResize)
    }

    func testPausedResizeCachedTexturePreservesVerticalOrientation() throws {
        let output = StubVideoOutput(pixelBufferAttributes: nil)
        guard let renderer = MetalPreviewRenderer(player: AVPlayer(), videoOutput: output) else {
            throw XCTSkip("Metal is unavailable")
        }
        let view = CountingDrawableMTKView(
            frame: CGRect(x: 0, y: 0, width: 64, height: 64),
            device: renderer.device
        )
        let window = NSWindow(contentRect: view.frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.contentView = view
        defer { window.contentView = nil }
        view.autoResizeDrawable = false
        view.framebufferOnly = false
        view.drawableSize = CGSize(width: 64, height: 64)
        view.isPaused = true
        view.enableSetNeedsDisplay = true
        view.delegate = renderer

        func attachReadback(
            to targetRenderer: MetalPreviewRenderer
        ) -> () -> MTLTexture? {
            var latestTexture: MTLTexture?
            targetRenderer.onRenderedTextureForTesting = { sourceTexture, commandBuffer in
                let descriptor = MTLTextureDescriptor.texture2DDescriptor(
                    pixelFormat: sourceTexture.pixelFormat,
                    width: sourceTexture.width,
                    height: sourceTexture.height,
                    mipmapped: false
                )
                descriptor.usage = [.shaderRead]
                descriptor.storageMode = .shared
                guard let copy = targetRenderer.device.makeTexture(descriptor: descriptor),
                      let blit = commandBuffer.makeBlitCommandEncoder() else { return }
                blit.copy(
                    from: sourceTexture,
                    sourceSlice: 0,
                    sourceLevel: 0,
                    sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0),
                    sourceSize: MTLSize(width: sourceTexture.width, height: sourceTexture.height, depth: 1),
                    to: copy,
                    destinationSlice: 0,
                    destinationLevel: 0,
                    destinationOrigin: MTLOrigin(x: 0, y: 0, z: 0)
                )
                blit.endEncoding()
                latestTexture = copy
            }
            return { latestTexture }
        }

        let cachedReadback = attachReadback(to: renderer)

        // Deliver a frame whose TOP half is red and BOTTOM half is blue.
        output.enqueue(try makeTwoTonePixelBuffer(width: 64, height: 64))
        view.draw()

        // Resize #1 populates `cachedRasterizedFrame`; resize #2 blits from `cachedRasterizedFrame`.
        view.drawableSize = CGSize(width: 80, height: 80)
        renderer.mtkView(view, drawableSizeWillChange: view.drawableSize)
        view.draw()

        view.drawableSize = CGSize(width: 96, height: 96)
        renderer.mtkView(view, drawableSizeWillChange: view.drawableSize)
        view.draw()
        renderer.waitUntilRenderedForTesting()

        let texture = try XCTUnwrap(cachedReadback())
        let width = texture.width
        let height = texture.height
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        texture.getBytes(
            &bytes,
            bytesPerRow: width * 4,
            from: MTLRegionMake2D(0, 0, width, height),
            mipmapLevel: 0
        )

        // Compare with a fresh uncached render to guarantee identical orientation!
        let freshOutput = StubVideoOutput(pixelBufferAttributes: nil)
        let freshRenderer = try XCTUnwrap(MetalPreviewRenderer(player: AVPlayer(), videoOutput: freshOutput))
        let freshReadback = attachReadback(to: freshRenderer)
        let freshView = CountingDrawableMTKView(
            frame: CGRect(x: 0, y: 0, width: 96, height: 96),
            device: freshRenderer.device
        )
        let freshWindow = NSWindow(contentRect: freshView.frame, styleMask: .borderless, backing: .buffered, defer: false)
        freshWindow.contentView = freshView
        defer { freshWindow.contentView = nil }
        freshView.autoResizeDrawable = false
        freshView.framebufferOnly = false
        freshView.drawableSize = CGSize(width: 96, height: 96)
        freshView.isPaused = true
        freshView.enableSetNeedsDisplay = true
        freshView.delegate = freshRenderer

        freshOutput.enqueue(try makeTwoTonePixelBuffer(width: 64, height: 64))
        freshView.draw()
        freshRenderer.waitUntilRenderedForTesting()

        let freshTexture = try XCTUnwrap(freshReadback())
        XCTAssertEqual(freshTexture.width, width)
        XCTAssertEqual(freshTexture.height, height)
        var freshBytes = [UInt8](repeating: 0, count: width * height * 4)
        freshTexture.getBytes(
            &freshBytes,
            bytesPerRow: width * 4,
            from: MTLRegionMake2D(0, 0, width, height),
            mipmapLevel: 0
        )

        // MTKView default colorPixelFormat is `.bgra8Unorm` (B, G, R, A).
        func pixel(_ buf: [UInt8], x: Int, row: Int) -> (r: UInt8, g: UInt8, b: UInt8) {
            let offset = (row * width + x) * 4
            return (buf[offset + 2], buf[offset + 1], buf[offset])
        }

        let cachedTop = pixel(bytes, x: width / 2, row: height / 4)
        let cachedBottom = pixel(bytes, x: width / 2, row: (height * 3) / 4)
        let freshTop = pixel(freshBytes, x: width / 2, row: height / 4)
        let freshBottom = pixel(freshBytes, x: width / 2, row: (height * 3) / 4)

        XCTAssertGreaterThan(freshTop.r, 200, "fresh render top half should be red")
        XCTAssertLessThan(freshTop.b, 50, "fresh render top half should be red")
        XCTAssertGreaterThan(freshBottom.b, 200, "fresh render bottom half should be blue")
        XCTAssertLessThan(freshBottom.r, 50, "fresh render bottom half should be blue")
        XCTAssertEqual(cachedTop.r > cachedTop.b, freshTop.r > freshTop.b, "cached resize flipped top half")
        XCTAssertEqual(cachedBottom.b > cachedBottom.r, freshBottom.b > freshBottom.r, "cached resize flipped bottom half")
    }

    func testSeekCoalescerKeepsAtMostOneInFlightSeekAndChasesLatestTarget() async {
        var dispatched: [(time: TimeInterval, tolerance: TimeInterval, completion: @Sendable (Bool) -> Void)] = []
        var settled: [SeekCoalescer.Request] = []

        let coalescer = SeekCoalescer(
            performSeek: { time, tolerance, completion in
                dispatched.append((time.seconds, tolerance.seconds, completion))
            },
            onSeekSettled: { request, _ in
                settled.append(request)
            }
        )

        // Rapid scrubbing at 120Hz: only the first seek is dispatched immediately.
        coalescer.requestSeek(to: 1.0, exact: false)
        coalescer.requestSeek(to: 1.2, exact: false)
        coalescer.requestSeek(to: 1.8, exact: false)
        coalescer.requestSeek(to: 2.5, exact: false)

        XCTAssertEqual(dispatched.count, 1)
        XCTAssertEqual(dispatched[0].time, 1.0, accuracy: 1e-4)
        XCTAssertEqual(dispatched[0].tolerance, 0.05, accuracy: 1e-4)
        XCTAssertTrue(coalescer.isSeekInProgress)
        XCTAssertEqual(coalescer.pendingRequest, SeekCoalescer.Request(time: 2.5, exact: false))

        // Completing seek #1 immediately chases ONLY the latest target (2.5), skipping 1.2 and 1.8.
        dispatched[0].completion(true)
        await Task.yield()
        await Task.yield()

        XCTAssertEqual(dispatched.count, 2)
        XCTAssertEqual(dispatched[1].time, 2.5, accuracy: 1e-4)
        XCTAssertEqual(dispatched[1].tolerance, 0.05, accuracy: 1e-4)
        XCTAssertEqual(settled, [SeekCoalescer.Request(time: 1.0, exact: false)])

        // User releases drag at the SAME timestamp 2.5 -> exact seek queues behind approximate in-flight seek.
        coalescer.requestSeek(to: 2.5, exact: true)
        XCTAssertEqual(dispatched.count, 2)
        XCTAssertEqual(coalescer.pendingRequest, SeekCoalescer.Request(time: 2.5, exact: true))

        dispatched[1].completion(true)
        await Task.yield()
        await Task.yield()

        XCTAssertEqual(dispatched.count, 3)
        XCTAssertEqual(dispatched[2].time, 2.5, accuracy: 1e-4)
        XCTAssertEqual(dispatched[2].tolerance, 0, accuracy: 1e-6)

        dispatched[2].completion(true)
        await Task.yield()
        await Task.yield()

        XCTAssertFalse(coalescer.isSeekInProgress)
        XCTAssertNil(coalescer.pendingRequest)
        XCTAssertEqual(settled.count, 3)
        XCTAssertTrue(coalescer.lastRequestedExact)
    }

    func testSeekCoalescerCancelPendingIgnoresStaleCompletion() async {
        var dispatched: [@Sendable (Bool) -> Void] = []
        var settledCount = 0

        let coalescer = SeekCoalescer(
            performSeek: { _, _, completion in
                dispatched.append(completion)
            },
            onSeekSettled: { _, _ in
                settledCount += 1
            }
        )

        coalescer.requestSeek(to: 1.0, exact: false)
        coalescer.requestSeek(to: 3.0, exact: false)
        XCTAssertEqual(dispatched.count, 1)

        coalescer.cancelPending()
        XCTAssertFalse(coalescer.isSeekInProgress)
        XCTAssertNil(coalescer.pendingRequest)

        // Late callback from cancelled seek must not dispatch the old pending seek or settle.
        dispatched[0](false)
        await Task.yield()
        await Task.yield()

        XCTAssertEqual(dispatched.count, 1)
        XCTAssertEqual(settledCount, 0)
    }

    func testEditorCoordinatorScrubAndCommitExactSeekSettlesAndUpdatesRevision() async throws {
        let url = try EditorVideoFixture.make(frames: [(0, 0), (1, 128), (2, 255)], timescale: 1)
        defer { try? FileManager.default.removeItem(at: url) }

        let project = RecordingProject(
            sourceVideoURL: url,
            videoDuration: 3.0,
            videoSize: CGSize(width: 64, height: 64),
            recordingAreaSize: CGSize(width: 64, height: 64)
        )
        let coordinator = EditorCoordinator(project: project, outputFormat: .mp4)
        let initialRevision = coordinator.seekRevision

        coordinator.scrub(to: 0.5)
        coordinator.scrub(to: 1.0)
        coordinator.scrub(to: 1.5)
        XCTAssertEqual(coordinator.currentTime, 1.5, accuracy: 1e-4)

        coordinator.commitExactSeekIfNeeded()
        try await waitUntil { coordinator.seekRevision > initialRevision }
        XCTAssertEqual(coordinator.currentTime, 1.5, accuracy: 1e-4)
    }

    func testVFRFrameUsesPlayerCurrentTimeForOverlaysAndRefreshesSameFrameSeek() throws {
        let player = StubCurrentTimePlayer()
        player.stubbedTime = CMTime(seconds: 2.5, preferredTimescale: 600)
        let output = StubVideoOutput(pixelBufferAttributes: nil)
        output.stubbedDisplayTime = CMTime(seconds: 0.5, preferredTimescale: 600)

        guard let renderer = MetalPreviewRenderer(player: player, videoOutput: output) else {
            throw XCTSkip("Metal is unavailable")
        }
        let view = CountingDrawableMTKView(
            frame: CGRect(x: 0, y: 0, width: 64, height: 64),
            device: renderer.device
        )
        let window = NSWindow(contentRect: view.frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.contentView = view
        defer { window.contentView = nil }
        view.framebufferOnly = false
        view.isPaused = true
        view.enableSetNeedsDisplay = true
        view.delegate = renderer

        renderer.updateCompositor(
            sourceSize: CGSize(width: 64, height: 64),
            backgroundStyle: BackgroundStyle(enabled: false)
        )
        renderer.updateEffects([
            RecordingEffectSegment(
                startTime: 2.0,
                endTime: 4.0,
                payload: .blur(BlurEffectPayload(rect: NormalizedRect(x: 0.25, y: 0.25, width: 0.5, height: 0.5), radius: 10))
            )
        ])

        // 1. Frame PTS is 0.5s (VFR static frame), while player clock is 2.5s.
        //    Overlay timestamp must follow player.currentTime() (2.5s), not jump back to 0.5s.
        output.enqueue(try makeTwoTonePixelBuffer(width: 64, height: 64))
        renderer.draw(in: view)
        XCTAssertEqual(renderer.renderedFrameCount, 1)
        XCTAssertEqual(renderer.recompositeCount, 1)
        XCTAssertEqual(renderer.debugLastFrameTime, 2.5, accuracy: 1e-4)

        // 2. Seeking within the same static VFR frame (no new pixel buffer) while paused
        //    with active time-varying overlays must advance timestamp and re-composite.
        player.stubbedTime = CMTime(seconds: 3.2, preferredTimescale: 600)
        renderer.syncPlaybackState(isPlaying: false, didSeek: true, settingsChanged: false, in: view)
        XCTAssertEqual(renderer.debugLastFrameTime, 3.2, accuracy: 1e-4)
        XCTAssertEqual(renderer.renderedFrameCount, 2)
        XCTAssertEqual(renderer.recompositeCount, 2)
        XCTAssertTrue(view.isPaused)

        // 3. Without any time-varying overlays, same-frame VFR seek updates lastFrameTime
        //    without triggering an unnecessary redraw.
        renderer.updateEffects([])
        renderer.draw(in: view) // consume dirty from clearing effects
        let rendersBeforePlainSeek = renderer.renderedFrameCount
        player.stubbedTime = CMTime(seconds: 3.8, preferredTimescale: 600)
        renderer.syncPlaybackState(isPlaying: false, didSeek: true, settingsChanged: false, in: view)
        XCTAssertEqual(renderer.debugLastFrameTime, 3.8, accuracy: 1e-4)
        XCTAssertEqual(renderer.renderedFrameCount, rendersBeforePlainSeek)
    }

    func testSyncPlaybackStateDidSeekDoesNotCancelActiveShortWakeup() throws {
        let player = StubCurrentTimePlayer()
        player.stubbedTime = CMTime(seconds: 1.0, preferredTimescale: 600)
        let output = StubVideoOutput(pixelBufferAttributes: nil)

        guard let renderer = MetalPreviewRenderer(player: player, videoOutput: output) else {
            throw XCTSkip("Metal is unavailable")
        }
        let view = CountingDrawableMTKView(
            frame: CGRect(x: 0, y: 0, width: 64, height: 64),
            device: renderer.device
        )
        let window = NSWindow(contentRect: view.frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.contentView = view
        defer { window.contentView = nil }
        view.framebufferOnly = false
        view.delegate = renderer

        // Enter paused idle state.
        renderer.syncPlaybackState(isPlaying: false, didSeek: false, settingsChanged: false, in: view)
        XCTAssertTrue(view.isPaused)

        // AVFoundation signals media data will change slightly before hasNewPixelBuffer turns true.
        let delegate = try XCTUnwrap(output.delegate)
        delegate.outputMediaDataWillChange?(output)
        XCTAssertFalse(view.isPaused, "outputMediaDataWillChange should start short wakeup fallback")

        // A trailing seekRevision update arrives while hasNewPixelBuffer is still false.
        // It must NOT cancel the active short wakeup.
        renderer.syncPlaybackState(isPlaying: false, didSeek: true, settingsChanged: false, in: view)
        XCTAssertFalse(view.isPaused, "didSeek must preserve active short wakeup until frame lands")

        // Frame arrives on the next tick -> renders and returns to paused idle immediately.
        output.enqueue(try makeTwoTonePixelBuffer(width: 64, height: 64))
        renderer.draw(in: view)
        XCTAssertEqual(renderer.renderedFrameCount, 1)
        XCTAssertTrue(view.isPaused)
    }

    func testEditorCoordinatorLoadsTelemetryOffMainThreadAndReusesSortedSnapshotAcrossSettingChanges() async throws {
        let videoURL = try EditorVideoFixture.make(frames: [(0, 40), (1, 80), (2, 120)], timescale: 1)
        defer { try? FileManager.default.removeItem(at: videoURL) }
        let telemetryURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("capso-test-telemetry-\(UUID().uuidString).json")

        let gate = DispatchSemaphore(value: 0)
        let stats = TelemetryLoaderStats()

        // Intentionally unsorted events with an idle gap between 1.0s and 4.0s.
        let unsortedEvents: [CursorEvent] = [
            CursorEvent(timestamp: 4.5, x: 0.8, y: 0.7, type: .move),
            CursorEvent(timestamp: 0.2, x: 0.2, y: 0.3, type: .move),
            CursorEvent(timestamp: 1.0, x: 0.5, y: 0.5, type: .leftClick),
            CursorEvent(timestamp: 0.0, x: 0.1, y: 0.1, type: .move),
            CursorEvent(timestamp: 4.0, x: 0.7, y: 0.6, type: .move),
        ]

        let project = RecordingProject(
            sourceVideoURL: videoURL,
            cursorTelemetryURL: telemetryURL,
            showsCursor: true,
            videoDuration: 5.0,
            videoSize: CGSize(width: 160, height: 120),
            recordingAreaSize: CGSize(width: 160, height: 120),
            hidesIdleCursor: false
        )

        let coordinator = EditorCoordinator(
            project: project,
            outputFormat: .mp4,
            telemetryLoader: { _ in
                stats.recordCall(wasMainThread: Thread.isMainThread)
                gate.wait()
                return CursorTelemetryData(
                    recordingAreaWidth: 160,
                    recordingAreaHeight: 120,
                    events: unsortedEvents
                )
            }
        )

        // Init must return immediately without blocking @MainActor.
        XCTAssertNil(coordinator.cursorTimeline)
        XCTAssertNil(coordinator.cursorOverlayProvider)
        XCTAssertEqual(coordinator.cursorTimelineRevision, 0)

        // Release background loader and await completion.
        gate.signal()
        await coordinator.waitForTelemetryReady()

        XCTAssertEqual(stats.callCount, 1)
        XCTAssertEqual(stats.mainThreadCallCount, 0, "Telemetry load must never run on the main thread")
        XCTAssertNotNil(coordinator.cursorTimeline)
        XCTAssertGreaterThan(coordinator.cursorTimelineRevision, 0)
        let initialProvider = try XCTUnwrap(coordinator.cursorOverlayProvider)
        XCTAssertEqual(initialProvider.opacity(at: 2.8), 1.0, accuracy: 1e-6)

        // Toggling hidesIdleCursor rebuilds provider asynchronously reusing the sorted snapshot (no disk reload).
        coordinator.project.hidesIdleCursor = true
        await coordinator.waitForTelemetryReady()
        XCTAssertEqual(stats.callCount, 1, "Toggling hidesIdleCursor must reuse cached telemetry")
        let idleProvider = try XCTUnwrap(coordinator.cursorOverlayProvider)
        XCTAssertFalse(idleProvider === initialProvider)
        XCTAssertEqual(idleProvider.opacity(at: 2.8), 0.0, accuracy: 1e-6)

        // Switching cursor smoothing preset rebuilds timeline asynchronously without reloading telemetry.
        let revisionBeforePresetChange = coordinator.cursorTimelineRevision
        coordinator.project.cursorSmoothing = .snappy
        await coordinator.waitForTelemetryReady()
        XCTAssertEqual(stats.callCount, 1, "Changing smoothing preset must reuse cached telemetry")
        XCTAssertGreaterThan(coordinator.cursorTimelineRevision, revisionBeforePresetChange)
        XCTAssertNotNil(coordinator.cursorTimeline)
    }

    func testEditorCoordinatorAutoZoomAndExportAwaitInFlightTelemetryLoad() async throws {
        let videoURL = try EditorVideoFixture.make(
            frames: (0..<6).map { (Int64($0), 0x44) },
            timescale: 15,
            width: 160,
            height: 120
        )
        let exportURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("capso-telemetry-export-\(UUID().uuidString).mp4")
        defer {
            try? FileManager.default.removeItem(at: videoURL)
            try? FileManager.default.removeItem(at: exportURL)
        }
        let telemetryURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("capso-test-telemetry-\(UUID().uuidString).json")

        let gate = DispatchSemaphore(value: 0)
        let stats = TelemetryLoaderStats()
        let events: [CursorEvent] = [
            CursorEvent(timestamp: 0.0, x: 0.2, y: 0.2, type: .move),
            CursorEvent(timestamp: 0.2, x: 0.5, y: 0.5, type: .leftClick),
            CursorEvent(timestamp: 0.3, x: 0.5, y: 0.5, type: .mouseUp),
            CursorEvent(timestamp: 0.4, x: 0.6, y: 0.6, type: .move),
        ]

        let project = RecordingProject(
            sourceVideoURL: videoURL,
            cursorTelemetryURL: telemetryURL,
            showsCursor: true,
            videoDuration: 0.4,
            videoSize: CGSize(width: 160, height: 120),
            recordingAreaSize: CGSize(width: 160, height: 120),
            hidesIdleCursor: false
        )

        let coordinator = EditorCoordinator(
            project: project,
            outputFormat: .mp4,
            telemetryLoader: { _ in
                stats.recordCall(wasMainThread: Thread.isMainThread)
                gate.wait()
                return CursorTelemetryData(
                    recordingAreaWidth: 160,
                    recordingAreaHeight: 120,
                    events: events
                )
            }
        )

        // Immediately invoke BOTH autoZoom() and prepareTelemetryForExport() while telemetry
        // is still loading in the background.
        let autoZoomTask = Task { @MainActor in
            await coordinator.autoZoom()
        }
        let exportPrepTask = Task { @MainActor in
            await coordinator.prepareTelemetryForExport()
        }

        // Neither may return prematurely before the in-flight load finishes.
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertNil(coordinator.cursorTimeline)
        XCTAssertTrue(coordinator.project.zoomSegments.isEmpty)

        // Unblock the background loader.
        gate.signal()

        let detectedCount = await autoZoomTask.value
        let exportInputs = await exportPrepTask.value

        XCTAssertEqual(stats.callCount, 1)
        XCTAssertEqual(stats.mainThreadCallCount, 0)
        XCTAssertGreaterThan(detectedCount, 0, "autoZoom() must await telemetry load and detect click zoom")
        XCTAssertEqual(coordinator.project.zoomSegments.filter { $0.source == .auto }.count, detectedCount)
        XCTAssertNotNil(exportInputs.cursorTimeline, "Export must await and receive cursor timeline")
        XCTAssertNotNil(exportInputs.cursorOverlayProvider, "Export must await and receive cursor overlay provider")

        // Verify full exportVideo() immediately after init also awaits delayed telemetry cleanly.
        let delayedCoordinator = EditorCoordinator(
            project: project,
            outputFormat: .mp4,
            telemetryLoader: { _ in
                Thread.sleep(forTimeInterval: 0.04)
                return CursorTelemetryData(
                    recordingAreaWidth: 160,
                    recordingAreaHeight: 120,
                    events: events
                )
            }
        )
        XCTAssertNil(delayedCoordinator.cursorTimeline)
        let exported = try await delayedCoordinator.exportVideo(
            format: .mp4,
            quality: .maximum,
            destination: exportURL
        )
        XCTAssertTrue(FileManager.default.fileExists(atPath: exported.path))
        XCTAssertNotNil(delayedCoordinator.cursorTimeline)
        XCTAssertNotNil(delayedCoordinator.cursorOverlayProvider)
    }

    func testEditorCoordinatorAutoZoomRunsOffMainThreadEvenWhenTelemetryAlreadyLoaded() async throws {
        let videoURL = try EditorVideoFixture.make(frames: [(0, 40), (1, 80)], timescale: 1)
        defer { try? FileManager.default.removeItem(at: videoURL) }
        let telemetryURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("capso-test-autozoom-bg-\(UUID().uuidString).json")

        let detectGate = DispatchSemaphore(value: 0)
        let detectStats = TelemetryLoaderStats()

        let events: [CursorEvent] = [
            CursorEvent(timestamp: 0.0, x: 0.2, y: 0.2, type: .move),
            CursorEvent(timestamp: 1.0, x: 0.5, y: 0.5, type: .leftClick),
            CursorEvent(timestamp: 1.1, x: 0.5, y: 0.5, type: .mouseUp),
        ]

        let project = RecordingProject(
            sourceVideoURL: videoURL,
            cursorTelemetryURL: telemetryURL,
            showsCursor: true,
            videoDuration: 3.0,
            videoSize: CGSize(width: 160, height: 120),
            recordingAreaSize: CGSize(width: 160, height: 120)
        )

        let coordinator = EditorCoordinator(
            project: project,
            outputFormat: .mp4,
            telemetryLoader: { _ in
                CursorTelemetryData(recordingAreaWidth: 160, recordingAreaHeight: 120, events: events)
            },
            autoZoomDetector: { sortedTelemetry, duration in
                detectStats.recordCall(wasMainThread: Thread.isMainThread)
                detectGate.wait()
                return AutoZoomDetector.detect(sortedTelemetry: sortedTelemetry, duration: duration)
            }
        )

        // Wait until telemetry is completely loaded BEFORE calling autoZoom().
        await coordinator.waitForTelemetryReady()

        let autoZoomTask = Task { @MainActor in
            await coordinator.autoZoom()
        }

        // Await detector entry while @MainActor remains responsive (proving off-main-thread execution).
        try await waitUntil { detectStats.callCount == 1 }

        // Prove @MainActor is not blocked while detection is paused on `detectGate`.
        let mainActorResponsive = await Task { @MainActor in
            coordinator.canAutoZoom
        }.value
        XCTAssertTrue(mainActorResponsive)

        detectGate.signal()
        let count = await autoZoomTask.value

        XCTAssertEqual(detectStats.callCount, 1)
        XCTAssertEqual(detectStats.mainThreadCallCount, 0, "AutoZoomDetector.detect must never run on @MainActor")
        XCTAssertEqual(count, 1)
        XCTAssertEqual(coordinator.project.zoomSegments.filter { $0.source == .auto }.count, 1)
    }

    func testPreviewOutputScaleQuantizesAndAppliesHysteresis() {
        let source4K = CGSize(width: 3840, height: 2160)
        let style = BackgroundStyle(enabled: true, colorType: .liquidGlass, padding: 40)

        // 1200x800 preview of 4K (3920x2240 with padding): fitRatio ~ 0.306 -> quantizes to 0.375.
        let smallScale = MetalPreviewRenderer.previewOutputScale(
            sourceSize: source4K,
            drawableSize: CGSize(width: 1200, height: 800),
            backgroundStyle: style
        )
        XCTAssertEqual(smallScale, 0.375, accuracy: 1e-6)

        // Tiny drawable clamps to minimum 0.25.
        let tinyScale = MetalPreviewRenderer.previewOutputScale(
            sourceSize: source4K,
            drawableSize: CGSize(width: 300, height: 200),
            backgroundStyle: style
        )
        XCTAssertEqual(tinyScale, 0.25, accuracy: 1e-6)

        // Large drawable clamps to maximum 1.0.
        let fullScale = MetalPreviewRenderer.previewOutputScale(
            sourceSize: source4K,
            drawableSize: CGSize(width: 4800, height: 3000),
            backgroundStyle: style
        )
        XCTAssertEqual(fullScale, 1.0, accuracy: 1e-6)

        // Hysteresis: slight jitter just across 0.375 boundary (fitRatio ~ 0.385) stays at 0.375.
        let jitteredUp = MetalPreviewRenderer.previewOutputScale(
            sourceSize: source4K,
            drawableSize: CGSize(width: 1510, height: 950),
            backgroundStyle: style,
            currentScale: 0.375
        )
        XCTAssertEqual(jitteredUp, 0.375, accuracy: 1e-6)

        // Meaningful enlarge well past hysteresis (fitRatio ~ 0.56) steps up to 0.625.
        let enlarged = MetalPreviewRenderer.previewOutputScale(
            sourceSize: source4K,
            drawableSize: CGSize(width: 2200, height: 1400),
            backgroundStyle: style,
            currentScale: 0.375
        )
        XCTAssertEqual(enlarged, 0.625, accuracy: 1e-6)

        // Meaningful shrink below 0.25 - hysteresis drops from 0.375 down to 0.25.
        let shrunk = MetalPreviewRenderer.previewOutputScale(
            sourceSize: source4K,
            drawableSize: CGSize(width: 700, height: 450),
            backgroundStyle: style,
            currentScale: 0.375
        )
        XCTAssertEqual(shrunk, 0.25, accuracy: 1e-6)
    }

    func testFourKPreviewUsesQuantizedSubOneScaleAndSlightResizeDoesNotRebuildCompositor() throws {
        let output = StubVideoOutput(pixelBufferAttributes: nil)
        guard let renderer = MetalPreviewRenderer(player: AVPlayer(), videoOutput: output) else {
            throw XCTSkip("Metal is unavailable")
        }
        let view = CountingDrawableMTKView(
            frame: CGRect(x: 0, y: 0, width: 600, height: 400),
            device: renderer.device
        )
        let window = NSWindow(contentRect: view.frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.contentView = view
        defer { window.contentView = nil }
        view.framebufferOnly = false
        view.drawableSize = CGSize(width: 1200, height: 800)
        view.isPaused = true
        view.enableSetNeedsDisplay = true
        view.delegate = renderer

        let source4K = CGSize(width: 3840, height: 2160)
        let liquidGlass = BackgroundStyle(
            enabled: true,
            colorType: .liquidGlass,
            padding: 40,
            cornerRadius: 24,
            shadowEnabled: true,
            shadowRadius: 16,
            shadowOpacity: 0.5
        )

        // Before drawableSize is known, updateCompositor defers building a throwaway 4K compositor.
        XCTAssertTrue(renderer.updateCompositor(sourceSize: source4K, backgroundStyle: liquidGlass))
        XCTAssertEqual(renderer.compositorRebuildCount, 0)

        // Delivering drawableSize builds the compositor once at quantized 0.375x (not 1.0x 4K).
        renderer.mtkView(view, drawableSizeWillChange: view.drawableSize)
        XCTAssertEqual(renderer.compositorRebuildCount, 1)
        XCTAssertEqual(renderer.currentOutputScale, 0.375, accuracy: 1e-6)
        let scaledOutput = try XCTUnwrap(renderer.currentCompositorOutputSize)
        XCTAssertLessThan(scaledOutput.width, source4K.width * 0.5)
        XCTAssertEqual(scaledOutput, CGSize(width: 1470, height: 840))

        // Render an initial frame (small backing buffer is fine for verifying draw/cache flow).
        output.enqueue(try makeTwoTonePixelBuffer(width: 64, height: 64))
        renderer.draw(in: view)
        XCTAssertEqual(renderer.renderedFrameCount, 1)
        XCTAssertEqual(renderer.compositorRebuildCount, 1)

        // Slight interactive resizes within the same quantized tier must NOT rebuild FrameCompositor
        // and must reuse the paused rasterized texture after the first resize rasterize.
        view.drawableSize = CGSize(width: 1240, height: 820)
        renderer.mtkView(view, drawableSizeWillChange: view.drawableSize)
        renderer.draw(in: view)
        XCTAssertEqual(renderer.compositorRebuildCount, 1)
        XCTAssertEqual(renderer.currentOutputScale, 0.375, accuracy: 1e-6)
        let recompositesAfterFirstResize = renderer.recompositeCount

        view.drawableSize = CGSize(width: 1180, height: 790)
        renderer.mtkView(view, drawableSizeWillChange: view.drawableSize)
        renderer.draw(in: view)
        XCTAssertEqual(renderer.compositorRebuildCount, 1)
        XCTAssertEqual(renderer.recompositeCount, recompositesAfterFirstResize)

        // Large resize crossing tier boundary rebuilds FrameCompositor at higher quantized scale.
        view.drawableSize = CGSize(width: 2400, height: 1600)
        renderer.mtkView(view, drawableSizeWillChange: view.drawableSize)
        renderer.draw(in: view)
        XCTAssertEqual(renderer.compositorRebuildCount, 2)
        XCTAssertEqual(renderer.currentOutputScale, 0.625, accuracy: 1e-6)
        XCTAssertGreaterThan(renderer.recompositeCount, recompositesAfterFirstResize)
    }

    func testPreferredTransformOrients90_180_270AndMirroredFramesAccurately() throws {
        // 64x36 landscape pixel buffer with 4 distinct corner quadrants (top-left Red,
        // top-right Green, bottom-left Blue, bottom-right Yellow).
        let naturalW = 64
        let naturalH = 36
        let naturalSize = CGSize(width: naturalW, height: naturalH)
        let rawPB = try makeFourQuadrantPixelBuffer(width: naturalW, height: naturalH)
        let rawCI = CIImage(cvPixelBuffer: rawPB)
        let ciContext = CIContext(options: [.workingColorSpace: CGColorSpaceCreateDeviceRGB()])

        func cornerRGB(
            of image: CIImage
        ) throws -> (tl: (r: UInt8, g: UInt8, b: UInt8), tr: (r: UInt8, g: UInt8, b: UInt8), br: (r: UInt8, g: UInt8, b: UInt8), bl: (r: UInt8, g: UInt8, b: UInt8)) {
            let w = Int(image.extent.width)
            let h = Int(image.extent.height)
            XCTAssertEqual(image.extent.origin, .zero)
            var rgba = [UInt8](repeating: 0, count: w * h * 4)
            ciContext.render(
                image,
                toBitmap: &rgba,
                rowBytes: w * 4,
                bounds: CGRect(x: 0, y: 0, width: w, height: h),
                format: .RGBA8,
                colorSpace: CGColorSpaceCreateDeviceRGB()
            )
            // CIContext.render(..., toBitmap:) writes row 0 at TOP (y_av = 0).
            func px(_ x: Int, _ y: Int) -> (r: UInt8, g: UInt8, b: UInt8) {
                let off = (y * w + x) * 4
                return (rgba[off], rgba[off + 1], rgba[off + 2])
            }
            let ix = max(2, w / 6)
            let iy = max(2, h / 6)
            return (
                tl: px(ix, iy),
                tr: px(w - 1 - ix, iy),
                br: px(w - 1 - ix, h - 1 - iy),
                bl: px(ix, h - 1 - iy)
            )
        }

        func assertRed(_ c: (r: UInt8, g: UInt8, b: UInt8), _ label: String) {
            XCTAssertTrue(c.r > 200 && c.g < 40 && c.b < 40, "\(label) expected Red, got \(c)")
        }
        func assertGreen(_ c: (r: UInt8, g: UInt8, b: UInt8), _ label: String) {
            XCTAssertTrue(c.g > 200 && c.r < 40 && c.b < 40, "\(label) expected Green, got \(c)")
        }
        func assertBlue(_ c: (r: UInt8, g: UInt8, b: UInt8), _ label: String) {
            XCTAssertTrue(c.b > 200 && c.r < 40 && c.g < 40, "\(label) expected Blue, got \(c)")
        }
        func assertYellow(_ c: (r: UInt8, g: UInt8, b: UInt8), _ label: String) {
            XCTAssertTrue(c.r > 200 && c.g > 200 && c.b < 40, "\(label) expected Yellow, got \(c)")
        }

        // 1. 90° clockwise: 64x36 -> 36x64 portrait (TL=Blue, TR=Red, BR=Green, BL=Yellow)
        let rot90 = CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: CGFloat(naturalH), ty: 0)
        XCTAssertEqual(MetalPreviewRenderer.orientedVideoSize(naturalSize: naturalSize, preferredTransform: rot90), CGSize(width: 36, height: 64))
        let img90 = MetalPreviewRenderer.orientRawFrame(rawCI, preferredTransform: rot90)
        XCTAssertEqual(img90.extent, CGRect(x: 0, y: 0, width: 36, height: 64))
        let c90 = try cornerRGB(of: img90)
        assertBlue(c90.tl, "90° TL")
        assertRed(c90.tr, "90° TR")
        assertGreen(c90.br, "90° BR")
        assertYellow(c90.bl, "90° BL")

        // 2. 180° rotation: 64x36 -> 64x36 (TL=Yellow, TR=Blue, BR=Red, BL=Green)
        let rot180 = CGAffineTransform(a: -1, b: 0, c: 0, d: -1, tx: CGFloat(naturalW), ty: CGFloat(naturalH))
        XCTAssertEqual(MetalPreviewRenderer.orientedVideoSize(naturalSize: naturalSize, preferredTransform: rot180), naturalSize)
        let img180 = MetalPreviewRenderer.orientRawFrame(rawCI, preferredTransform: rot180)
        XCTAssertEqual(img180.extent, CGRect(x: 0, y: 0, width: 64, height: 36))
        let c180 = try cornerRGB(of: img180)
        assertYellow(c180.tl, "180° TL")
        assertBlue(c180.tr, "180° TR")
        assertRed(c180.br, "180° BR")
        assertGreen(c180.bl, "180° BL")

        // 3. 270° clockwise (90° CCW): 64x36 -> 36x64 portrait (TL=Green, TR=Yellow, BR=Blue, BL=Red)
        let rot270 = CGAffineTransform(a: 0, b: -1, c: 1, d: 0, tx: 0, ty: CGFloat(naturalW))
        XCTAssertEqual(MetalPreviewRenderer.orientedVideoSize(naturalSize: naturalSize, preferredTransform: rot270), CGSize(width: 36, height: 64))
        let img270 = MetalPreviewRenderer.orientRawFrame(rawCI, preferredTransform: rot270)
        XCTAssertEqual(img270.extent, CGRect(x: 0, y: 0, width: 36, height: 64))
        let c270 = try cornerRGB(of: img270)
        assertGreen(c270.tl, "270° TL")
        assertYellow(c270.tr, "270° TR")
        assertBlue(c270.br, "270° BR")
        assertRed(c270.bl, "270° BL")

        // 4. Horizontal mirror: 64x36 -> 64x36 (TL=Green, TR=Red, BR=Blue, BL=Yellow)
        let mirrorH = CGAffineTransform(a: -1, b: 0, c: 0, d: 1, tx: CGFloat(naturalW), ty: 0)
        let imgMirror = MetalPreviewRenderer.orientRawFrame(rawCI, preferredTransform: mirrorH)
        XCTAssertEqual(imgMirror.extent, CGRect(x: 0, y: 0, width: 64, height: 36))
        let cMirror = try cornerRGB(of: imgMirror)
        assertGreen(cMirror.tl, "MirrorH TL")
        assertRed(cMirror.tr, "MirrorH TR")
        assertBlue(cMirror.br, "MirrorH BR")
        assertYellow(cMirror.bl, "MirrorH BL")

        // 5. Updating preferredTransform on a paused renderer re-orients the cached raw frame immediately.
        let output = StubVideoOutput(pixelBufferAttributes: nil)
        guard let renderer = MetalPreviewRenderer(player: AVPlayer(), videoOutput: output) else {
            throw XCTSkip("Metal is unavailable")
        }
        let view = CountingDrawableMTKView(
            frame: CGRect(x: 0, y: 0, width: 36, height: 64),
            device: renderer.device
        )
        let window = NSWindow(contentRect: view.frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.contentView = view
        defer { window.contentView = nil }
        view.autoResizeDrawable = false
        view.framebufferOnly = false
        view.drawableSize = CGSize(width: 36, height: 64)
        view.isPaused = true
        view.enableSetNeedsDisplay = true
        view.delegate = renderer

        output.enqueue(rawPB)
        renderer.draw(in: view)
        let recompositesBefore = renderer.recompositeCount

        XCTAssertTrue(renderer.updateVideoPreferredTransform(rot90))
        XCTAssertFalse(renderer.updateVideoPreferredTransform(rot90))
        renderer.draw(in: view)
        XCTAssertEqual(renderer.recompositeCount, recompositesBefore + 1)
    }

    func testUpdateCropRectRebuildsZoomInterpolatorAndCentersFollowCursorMarker() throws {
        let sourceW = 200
        let sourceH = 100
        let sourceSize = CGSize(width: sourceW, height: sourceH)
        let player = StubCurrentTimePlayer()
        player.stubbedTime = CMTime(seconds: 2.0, preferredTimescale: 600)
        let output = StubVideoOutput(pixelBufferAttributes: nil)

        guard let renderer = MetalPreviewRenderer(player: player, videoOutput: output) else {
            throw XCTSkip("Metal is unavailable")
        }
        let view = CountingDrawableMTKView(
            frame: CGRect(x: 0, y: 0, width: 100, height: 100),
            device: renderer.device
        )
        let window = NSWindow(contentRect: view.frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.contentView = view
        defer { window.contentView = nil }
        view.autoResizeDrawable = false
        view.framebufferOnly = false
        view.drawableSize = CGSize(width: 100, height: 100)
        view.isPaused = true
        view.enableSetNeedsDisplay = true
        view.delegate = renderer

        var latestTexture: MTLTexture?
        renderer.onRenderedTextureForTesting = { sourceTexture, commandBuffer in
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: sourceTexture.pixelFormat,
                width: sourceTexture.width,
                height: sourceTexture.height,
                mipmapped: false
            )
            descriptor.usage = [.shaderRead]
            descriptor.storageMode = .shared
            guard let copy = renderer.device.makeTexture(descriptor: descriptor),
                  let blit = commandBuffer.makeBlitCommandEncoder() else { return }
            blit.copy(
                from: sourceTexture,
                sourceSlice: 0,
                sourceLevel: 0,
                sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0),
                sourceSize: MTLSize(width: sourceTexture.width, height: sourceTexture.height, depth: 1),
                to: copy,
                destinationSlice: 0,
                destinationLevel: 0,
                destinationOrigin: MTLOrigin(x: 0, y: 0, z: 0)
            )
            blit.endEncoding()
            latestTexture = copy
        }

        // Build a 200x100 black pixel buffer with a bright red 12x12 marker at source (0.75, 0.5) -> (150, 50).
        var bufferOpt: CVPixelBuffer?
        let createStatus = CVPixelBufferCreate(
            kCFAllocatorDefault,
            sourceW,
            sourceH,
            kCVPixelFormatType_32BGRA,
            [kCVPixelBufferMetalCompatibilityKey as String: true] as CFDictionary,
            &bufferOpt
        )
        XCTAssertEqual(createStatus, kCVReturnSuccess)
        let markerBuffer = try XCTUnwrap(bufferOpt)
        CVPixelBufferLockBaseAddress(markerBuffer, [])
        let base = try XCTUnwrap(CVPixelBufferGetBaseAddress(markerBuffer)).assumingMemoryBound(to: UInt8.self)
        let bpr = CVPixelBufferGetBytesPerRow(markerBuffer)
        for y in 0..<sourceH {
            for x in 0..<sourceW {
                let off = y * bpr + x * 4
                let inMarker = abs(x - 150) <= 5 && abs(y - 50) <= 5
                base[off + 0] = 0
                base[off + 1] = 0
                base[off + 2] = inMarker ? 255 : 0
                base[off + 3] = 255
            }
        }
        CVPixelBufferUnlockBaseAddress(markerBuffer, [])

        // Start uncropped with a 2x follow-cursor zoom and cursor settled at source (0.75, 0.5).
        let telemetry = CursorTelemetryData(
            recordingAreaWidth: Double(sourceW),
            recordingAreaHeight: Double(sourceH),
            events: [
                CursorEvent(timestamp: 0.0, x: 0.75, y: 0.5, type: .move),
                CursorEvent(timestamp: 5.0, x: 0.75, y: 0.5, type: .move),
            ]
        )
        let timeline = try CursorSmoother(telemetry: telemetry, config: CursorSmoothingConfig())
            .buildSmoothedTimelineCancellable(fps: 30, duration: 5.0)

        renderer.updateCompositor(
            sourceSize: sourceSize,
            backgroundStyle: BackgroundStyle(enabled: false)
        )
        renderer.updateZoom(
            segments: [ZoomSegment(startTime: 0.0, endTime: 5.0, zoomLevel: 2.0, focusMode: .followCursor)],
            frameSize: sourceSize
        )
        renderer.updateCursorTimeline(timeline, revision: 1)

        output.enqueue(markerBuffer)
        view.draw()
        renderer.waitUntilRenderedForTesting()

        // Apply right-half crop via updateCompositor: must rebuild ZoomInterpolator so the marker centers.
        let rightHalf = NormalizedRect(x: 0.5, y: 0.0, width: 0.5, height: 1.0)
        XCTAssertTrue(renderer.updateCompositor(
            sourceSize: sourceSize,
            backgroundStyle: BackgroundStyle(enabled: false),
            cropRect: rightHalf
        ))
        XCTAssertFalse(renderer.updateCompositor(
            sourceSize: sourceSize,
            backgroundStyle: BackgroundStyle(enabled: false),
            cropRect: rightHalf
        ))
        view.draw()
        renderer.waitUntilRenderedForTesting()

        let texture = try XCTUnwrap(latestTexture)
        let width = texture.width
        let height = texture.height
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        texture.getBytes(
            &bytes,
            bytesPerRow: width * 4,
            from: MTLRegionMake2D(0, 0, width, height),
            mipmapLevel: 0
        )

        func pixel(x: Int, y: Int) -> (r: UInt8, g: UInt8, b: UInt8) {
            let off = (y * width + x) * 4
            return (bytes[off + 2], bytes[off + 1], bytes[off])
        }

        let center = pixel(x: width / 2, y: height / 2)
        let leftEdge = pixel(x: 2, y: height / 2)
        XCTAssertGreaterThan(center.r, 200, "Follow-cursor zoom after right-half crop must center red marker, got \(center)")
        XCTAssertLessThan(center.g, 40)
        XCTAssertLessThan(center.b, 40)
        XCTAssertLessThan(leftEdge.r, 40, "Red marker must not be pushed to the left edge, got \(leftEdge)")
    }

    func testHTMLOverlayCanvasSizeRemainsLogicalOutputSizeAcrossPreviewDrawableResizes() async throws {
        let sourceSize = CGSize(width: 1920, height: 1080)
        let paddedStyle = BackgroundStyle(
            enabled: true,
            colorType: .solid,
            solidColor: CodableColor(red: 0.1, green: 0.12, blue: 0.16, alpha: 1.0),
            padding: 60,
            cornerRadius: 20,
            shadowEnabled: false
        )
        let expectedLogicalSize = FrameCompositor(
            sourceSize: sourceSize,
            backgroundStyle: paddedStyle,
            outputScale: 1.0
        ).outputSize
        XCTAssertEqual(expectedLogicalSize, CGSize(width: 2040, height: 1200))

        let player = StubCurrentTimePlayer()
        player.stubbedTime = CMTime(seconds: 0.5, preferredTimescale: 600)
        let output = StubVideoOutput(pixelBufferAttributes: nil)
        guard let renderer = MetalPreviewRenderer(player: player, videoOutput: output) else {
            throw XCTSkip("Metal is unavailable")
        }
        defer { renderer.teardown() }

        let view = CountingDrawableMTKView(
            frame: CGRect(x: 0, y: 0, width: 480, height: 270),
            device: renderer.device
        )
        let window = NSWindow(contentRect: view.frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.contentView = view
        defer { window.contentView = nil }
        view.autoResizeDrawable = false
        view.framebufferOnly = false
        view.drawableSize = CGSize(width: 480, height: 270)
        view.isPaused = true
        view.enableSetNeedsDisplay = true
        view.delegate = renderer

        let spy = CanvasSizeSpyHTMLRasterizer()
        renderer.updateHTMLRasterizer(spy)
        renderer.mtkView(view, drawableSizeWillChange: view.drawableSize)
        XCTAssertTrue(renderer.updateCompositor(sourceSize: sourceSize, backgroundStyle: paddedStyle))

        // Deliver initial frame at 0.5s first so lastFrameTime matches player.stubbedTime before adding the overlay.
        output.enqueue(try makeTwoTonePixelBuffer(width: 64, height: 36))
        view.draw()

        renderer.updateEffects([
            RecordingEffectSegment(
                startTime: 0.0,
                endTime: 5.0,
                payload: .htmlOverlay(
                    HTMLOverlayPayload(
                        templateID: "lower-third",
                        parameters: ["title": .string("Scale Independent")],
                        rect: NormalizedRect(x: 0.05, y: 0.72, width: 0.45, height: 0.2)
                    )
                )
            )
        ])

        // 1. Small downscaled preview (480x270 -> outputScale 0.25) renders HTML at logicalOutputSize (2040x1200).
        XCTAssertEqual(renderer.currentOutputScale, 0.25, accuracy: 1e-6)
        XCTAssertLessThan(renderer.currentCompositorOutputSize?.width ?? .greatestFiniteMagnitude, 600)
        XCTAssertEqual(renderer.currentCompositorLogicalOutputSize, expectedLogicalSize)

        view.draw()
        try await waitUntil { renderer.htmlOverlayRefreshCount == 1 }

        let callsAtSmall = spy.recordedCanvasSizes()
        XCTAssertEqual(callsAtSmall, [expectedLogicalSize], "480x270 preview must lay out HTML at logicalOutputSize")

        // 2. Resizing drawable to 960x540 (outputScale 0.5) rebuilds compositor at 0.5x
        //    but keeps logicalOutputSize unchanged and avoids redundant HTML viewport reflow on the same timestamp.
        view.drawableSize = CGSize(width: 960, height: 540)
        renderer.mtkView(view, drawableSizeWillChange: view.drawableSize)
        XCTAssertEqual(renderer.currentOutputScale, 0.5, accuracy: 1e-6)
        XCTAssertEqual(renderer.currentCompositorLogicalOutputSize, expectedLogicalSize)
        view.draw()
        try await Task.sleep(for: .milliseconds(60))
        XCTAssertEqual(
            renderer.htmlOverlayRefreshCount,
            1,
            "Resizing drawable must not reflow HTML overlay when logicalOutputSize and timestamp are unchanged"
        )

        // Seeking at 960x540 still passes exact logicalOutputSize.
        player.stubbedTime = CMTime(seconds: 1.5, preferredTimescale: 600)
        renderer.syncPlaybackState(isPlaying: false, didSeek: true, settingsChanged: false, in: view)
        try await waitUntil { renderer.htmlOverlayRefreshCount == 2 }

        // 3. Resizing drawable to 1920x1080 (outputScale 1.0) and seeking still passes exact logicalOutputSize.
        view.drawableSize = CGSize(width: 1920, height: 1080)
        renderer.mtkView(view, drawableSizeWillChange: view.drawableSize)
        XCTAssertEqual(renderer.currentOutputScale, 1.0, accuracy: 1e-6)
        XCTAssertEqual(renderer.currentCompositorLogicalOutputSize, expectedLogicalSize)
        view.draw()
        try await Task.sleep(for: .milliseconds(60))
        XCTAssertEqual(renderer.htmlOverlayRefreshCount, 2)

        player.stubbedTime = CMTime(seconds: 2.5, preferredTimescale: 600)
        renderer.syncPlaybackState(isPlaying: false, didSeek: true, settingsChanged: false, in: view)
        try await waitUntil { renderer.htmlOverlayRefreshCount == 3 }

        let allRecordedSizes = spy.recordedCanvasSizes()
        XCTAssertEqual(
            allRecordedSizes,
            [expectedLogicalSize, expectedLogicalSize, expectedLogicalSize],
            "Every preview drawable size (480x270, 960x540, 1920x1080) must pass logicalOutputSize \(expectedLogicalSize), got \(allRecordedSizes)"
        )
    }

    func testSubtitleTextOnlyEditsDoNotRebuildSubtitleTimelineIndex() throws {
        let player = StubCurrentTimePlayer()
        player.stubbedTime = CMTime(seconds: 1.5, preferredTimescale: 600)
        let output = StubVideoOutput(pixelBufferAttributes: nil)
        guard let renderer = MetalPreviewRenderer(player: player, videoOutput: output) else {
            throw XCTSkip("Metal is unavailable")
        }
        defer { renderer.teardown() }

        let cue1 = SubtitleCue(startTime: 0.0, endTime: 2.0, primaryText: "First")
        let cue2 = SubtitleCue(startTime: 2.5, endTime: 4.5, primaryText: "Second")
        let style = SubtitleStyle.default

        // 1. Initial load builds SubtitleTimelineIndex once.
        XCTAssertTrue(renderer.updateSubtitles(cues: [cue1, cue2], style: style, timingRevision: 0, textRevision: 0))
        XCTAssertEqual(renderer.subtitleIndexRebuildCount, 1)

        // 2. Identical revisions short-circuit in O(1) without dirtying or rebuilding.
        XCTAssertFalse(renderer.updateSubtitles(cues: [cue1, cue2], style: style, timingRevision: 0, textRevision: 0))
        XCTAssertEqual(renderer.subtitleIndexRebuildCount, 1)

        // 3. Pure text edit bumps textRevision only -> updates text & dirties preview, 0 index rebuilds.
        var editedCue1 = cue1
        editedCue1.primaryText = "First (edited)"
        XCTAssertTrue(renderer.updateSubtitles(cues: [editedCue1, cue2], style: style, timingRevision: 0, textRevision: 1))
        XCTAssertEqual(renderer.subtitleIndexRebuildCount, 1)

        // 4. Pure text edit without explicit revisions also avoids rebuilding SubtitleTimelineIndex.
        editedCue1.primaryText = "First (edited again)"
        XCTAssertTrue(renderer.updateSubtitles(cues: [editedCue1, cue2], style: style))
        XCTAssertEqual(renderer.subtitleIndexRebuildCount, 1)

        // 5. Timing change bumps timingRevision -> rebuilds SubtitleTimelineIndex.
        var retimedCue1 = editedCue1
        retimedCue1.endTime = 2.2
        XCTAssertTrue(renderer.updateSubtitles(cues: [retimedCue1, cue2], style: style, timingRevision: 1, textRevision: 2))
        XCTAssertEqual(renderer.subtitleIndexRebuildCount, 2)
    }

    private func makeFourQuadrantPixelBuffer(width: Int, height: Int) throws -> CVPixelBuffer {
        var buffer: CVPixelBuffer?
        let status = CVPixelBufferCreate(
            kCFAllocatorDefault,
            width,
            height,
            kCVPixelFormatType_32BGRA,
            [kCVPixelBufferMetalCompatibilityKey as String: true] as CFDictionary,
            &buffer
        )
        XCTAssertEqual(status, kCVReturnSuccess)
        let pixelBuffer = try XCTUnwrap(buffer)
        CVPixelBufferLockBaseAddress(pixelBuffer, [])
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, []) }

        let base = try XCTUnwrap(CVPixelBufferGetBaseAddress(pixelBuffer))
            .assumingMemoryBound(to: UInt8.self)
        let bytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer)
        for y in 0..<height {
            let isTop = y < height / 2
            for x in 0..<width {
                let isLeft = x < width / 2
                let offset = y * bytesPerRow + x * 4
                if isTop && isLeft {
                    // Red (BGRA)
                    base[offset] = 0; base[offset + 1] = 0; base[offset + 2] = 255; base[offset + 3] = 255
                } else if isTop && !isLeft {
                    // Green (BGRA)
                    base[offset] = 0; base[offset + 1] = 255; base[offset + 2] = 0; base[offset + 3] = 255
                } else if !isTop && isLeft {
                    // Blue (BGRA)
                    base[offset] = 255; base[offset + 1] = 0; base[offset + 2] = 0; base[offset + 3] = 255
                } else {
                    // Yellow (BGRA)
                    base[offset] = 0; base[offset + 1] = 255; base[offset + 2] = 255; base[offset + 3] = 255
                }
            }
        }
        return pixelBuffer
    }

    private func makeTwoTonePixelBuffer(width: Int, height: Int) throws -> CVPixelBuffer {
        var buffer: CVPixelBuffer?
        let status = CVPixelBufferCreate(
            kCFAllocatorDefault,
            width,
            height,
            kCVPixelFormatType_32BGRA,
            [kCVPixelBufferMetalCompatibilityKey as String: true] as CFDictionary,
            &buffer
        )
        XCTAssertEqual(status, kCVReturnSuccess)
        let pixelBuffer = try XCTUnwrap(buffer)
        CVPixelBufferLockBaseAddress(pixelBuffer, [])
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, []) }

        let base = try XCTUnwrap(CVPixelBufferGetBaseAddress(pixelBuffer))
            .assumingMemoryBound(to: UInt8.self)
        let bytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer)
        for y in 0..<height {
            let isTopHalf = y < height / 2
            for x in 0..<width {
                let offset = y * bytesPerRow + x * 4
                // BGRA8
                base[offset + 0] = isTopHalf ? 0 : 255   // B
                base[offset + 1] = 0                     // G
                base[offset + 2] = isTopHalf ? 255 : 0   // R
                base[offset + 3] = 255                   // A
            }
        }
        return pixelBuffer
    }

    func testRemovingHTMLRasterizerWhilePausedTriggersRedrawAndClearsOverlay() async throws {
        let sourceSize = CGSize(width: 640, height: 360)
        let player = StubCurrentTimePlayer()
        player.stubbedTime = CMTime(seconds: 0.5, preferredTimescale: 600)
        let output = StubVideoOutput(pixelBufferAttributes: nil)
        guard let renderer = MetalPreviewRenderer(player: player, videoOutput: output) else {
            throw XCTSkip("Metal is unavailable")
        }
        defer { renderer.teardown() }

        let view = CountingDrawableMTKView(
            frame: CGRect(origin: .zero, size: sourceSize),
            device: renderer.device
        )
        let window = NSWindow(contentRect: view.frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.contentView = view
        defer { window.contentView = nil }
        view.autoResizeDrawable = false
        view.framebufferOnly = false
        view.drawableSize = sourceSize
        view.isPaused = true
        view.enableSetNeedsDisplay = true
        view.delegate = renderer

        let spy = CanvasSizeSpyHTMLRasterizer()
        let overlaySegment = RecordingEffectSegment(
            startTime: 0.0,
            endTime: 5.0,
            payload: .htmlOverlay(
                HTMLOverlayPayload(
                    templateID: "lower-third",
                    parameters: ["title": .string("Visible")],
                    rect: NormalizedRect(x: 0.05, y: 0.72, width: 0.45, height: 0.2)
                )
            )
        )
        var state = MetalPreviewRenderer.RenderState(
            sourceSize: sourceSize,
            backgroundStyle: BackgroundStyle(enabled: false)
        )

        renderer.mtkView(view, drawableSizeWillChange: sourceSize)
        XCTAssertTrue(renderer.apply(state))

        // Deliver initial frame at 0.5s first so lastFrameTime matches player.stubbedTime
        // before attaching the HTML overlay and rasterizer.
        output.enqueue(try makeTwoTonePixelBuffer(width: 64, height: 36))
        view.draw()

        state.effectSegments = [overlaySegment]
        state.htmlFrameRasterizer = spy
        XCTAssertTrue(renderer.apply(state))
        try await waitUntil { renderer.htmlOverlayRefreshCount == 1 && renderer.debugCachedHTMLOverlayCount == 1 }
        view.draw()
        XCTAssertEqual(renderer.debugCachedHTMLOverlayCount, 1)

        let renderedBeforeRemoval = renderer.renderedFrameCount
        let recompositedBeforeRemoval = renderer.recompositeCount

        // Remove the rasterizer while paused (no seek, no playback): apply(_:) must report a
        // state change so syncPlaybackState triggers a redraw and clears the displayed overlay.
        state.htmlFrameRasterizer = nil
        let changed = renderer.apply(state)
        XCTAssertTrue(changed, "Removing htmlFrameRasterizer must report state change from apply(_:)")
        XCTAssertEqual(renderer.debugCachedHTMLOverlayCount, 0)

        renderer.syncPlaybackState(isPlaying: false, didSeek: false, settingsChanged: changed, in: view)
        view.draw()
        XCTAssertGreaterThan(renderer.recompositeCount, recompositedBeforeRemoval)
        XCTAssertGreaterThan(renderer.renderedFrameCount, renderedBeforeRemoval)
        XCTAssertEqual(renderer.debugCachedHTMLOverlayCount, 0)

        // Repeatedly applying nil rasterizer must report no further change.
        XCTAssertFalse(renderer.apply(state))
    }

    func testRenderStateHasTimeVaryingOverlaysCoversCameraKeystrokesAndCaptions() {
        let base = MetalPreviewRenderer.RenderState(
            sourceSize: CGSize(width: 640, height: 360),
            backgroundStyle: BackgroundStyle(enabled: false)
        )
        XCTAssertFalse(base.hasTimeVaryingOverlays)

        var withCamera = base
        withCamera.hasCamera = true
        withCamera.cameraOverlay = CameraOverlayStyle(enabled: true)
        XCTAssertTrue(withCamera.hasTimeVaryingOverlays)

        var withKeystrokes = base
        withKeystrokes.keystrokeOverlay = KeystrokeOverlayStyle(enabled: true)
        withKeystrokes.keystrokeTimeline = KeystrokeTimeline(events: [
            KeystrokeEvent(timestamp: 1.0, label: "⌘K", isCommand: true)
        ])
        XCTAssertTrue(withKeystrokes.hasTimeVaryingOverlays)

        var withCaptions = base
        withCaptions.captionStyle = CaptionStyle(enabled: true)
        withCaptions.captionTimeline = CaptionTimeline(cues: [
            CaptionCue(startTime: 0.0, endTime: 1.0, text: "Hello")
        ])
        XCTAssertTrue(withCaptions.hasTimeVaryingOverlays)
    }

    private func waitUntil(
        file: StaticString = #filePath, line: UInt = #line, _ condition: () -> Bool
    ) async throws {
        let deadline = ContinuousClock.now + .seconds(4)
        while !condition() && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(condition(), file: file, line: line)
    }
}

private final class CountingDrawableMTKView: MTKView {
    private(set) var drawableRequestCount = 0
    private(set) var lastReturnedDrawable: CAMetalDrawable?

    override var currentDrawable: CAMetalDrawable? {
        drawableRequestCount += 1
        let drawable = super.currentDrawable
        lastReturnedDrawable = drawable
        return drawable
    }
}

private final class StubCurrentTimePlayer: AVPlayer {
    var stubbedTime: CMTime = .zero

    override func currentTime() -> CMTime {
        stubbedTime
    }
}

private final class StubVideoOutput: AVPlayerItemVideoOutput, @unchecked Sendable {
    private var nextPixelBuffer: CVPixelBuffer?
    var stubbedDisplayTime: CMTime?

    func enqueue(_ buffer: CVPixelBuffer) {
        nextPixelBuffer = buffer
    }

    override func hasNewPixelBuffer(forItemTime itemTime: CMTime) -> Bool {
        nextPixelBuffer != nil
    }

    override func copyPixelBuffer(
        forItemTime itemTime: CMTime,
        itemTimeForDisplay outItemTimeForDisplay: UnsafeMutablePointer<CMTime>?
    ) -> CVPixelBuffer? {
        guard let buffer = nextPixelBuffer else { return nil }
        nextPixelBuffer = nil
        outItemTimeForDisplay?.pointee = stubbedDisplayTime ?? itemTime
        return buffer
    }
}

private final class ObservedVideoOutput: AVPlayerItemVideoOutput, @unchecked Sendable {
    @MainActor private(set) var lastFrameTime: CMTime?

    override func copyPixelBuffer(
        forItemTime time: CMTime, itemTimeForDisplay displayTime: UnsafeMutablePointer<CMTime>?
    ) -> CVPixelBuffer? {
        var actualTime = CMTime.invalid
        let buffer = super.copyPixelBuffer(forItemTime: time, itemTimeForDisplay: &actualTime)
        if buffer != nil {
            displayTime?.pointee = actualTime
            MainActor.assumeIsolated { lastFrameTime = actualTime }
        }
        return buffer
    }
}

private final class TelemetryLoaderStats: Sendable {
    private let state = OSAllocatedUnfairLock(initialState: (calls: 0, mainThreadCalls: 0))

    var callCount: Int {
        state.withLock { $0.calls }
    }

    var mainThreadCallCount: Int {
        state.withLock { $0.mainThreadCalls }
    }

    func recordCall(wasMainThread: Bool) {
        state.withLock {
            $0.calls += 1
            if wasMainThread {
                $0.mainThreadCalls += 1
            }
        }
    }
}

private final class CanvasSizeSpyHTMLRasterizer: HTMLFrameRasterizing, @unchecked Sendable {
    private let recordedSizesLock = OSAllocatedUnfairLock(initialState: [CGSize]())

    func recordedCanvasSizes() -> [CGSize] {
        recordedSizesLock.withLock { $0 }
    }

    func renderFrame(
        payload: HTMLOverlayPayload,
        localTime: TimeInterval,
        duration: TimeInterval,
        canvasSize: CGSize
    ) async throws -> CIImage {
        recordedSizesLock.withLock { $0.append(canvasSize) }
        let overlaySize = CGSize(
            width: max(2, (canvasSize.width * CGFloat(payload.rect.width)).rounded()),
            height: max(2, (canvasSize.height * CGFloat(payload.rect.height)).rounded())
        )
        return CIImage(color: .green).cropped(to: CGRect(origin: .zero, size: overlaySize))
    }
}
