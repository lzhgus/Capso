import AVFoundation
import CoreVideo
import EditorKit
import MetalKit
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
        view.framebufferOnly = false
        view.drawableSize = CGSize(width: 64, height: 64)
        view.isPaused = true
        view.enableSetNeedsDisplay = true
        view.delegate = renderer

        // Deliver a frame whose TOP half is red and BOTTOM half is blue.
        output.enqueue(try makeTwoTonePixelBuffer(width: 64, height: 64))
        renderer.draw(in: view)

        // Resize #1 populates `cachedRasterizedFrame`; resize #2 blits from `cachedRasterizedFrame`.
        view.drawableSize = CGSize(width: 80, height: 80)
        renderer.mtkView(view, drawableSizeWillChange: view.drawableSize)
        renderer.draw(in: view)

        view.drawableSize = CGSize(width: 96, height: 96)
        renderer.mtkView(view, drawableSizeWillChange: view.drawableSize)
        renderer.draw(in: view)

        let texture = try XCTUnwrap(view.lastReturnedDrawable?.texture)
        // Wait for GPU work to finish by encoding a no-op barrier on a command buffer?
        // Read via a dedicated CIContext which synchronizes MTLTexture access.
        let ciContext = CIContext(mtlDevice: renderer.device)
        let width = texture.width
        let height = texture.height
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        let ciFromDrawable = try XCTUnwrap(
            CIImage(mtlTexture: texture, options: [.colorSpace: CGColorSpaceCreateDeviceRGB()])
        )
        ciContext.render(
            ciFromDrawable,
            toBitmap: &bytes,
            rowBytes: width * 4,
            bounds: CGRect(x: 0, y: 0, width: width, height: height),
            format: .RGBA8,
            colorSpace: CGColorSpaceCreateDeviceRGB()
        )

        // Compare with a fresh uncached render to guarantee identical orientation!
        let freshOutput = StubVideoOutput(pixelBufferAttributes: nil)
        let freshRenderer = try XCTUnwrap(MetalPreviewRenderer(player: AVPlayer(), videoOutput: freshOutput))
        let freshView = CountingDrawableMTKView(
            frame: CGRect(x: 0, y: 0, width: 96, height: 96),
            device: freshRenderer.device
        )
        let freshWindow = NSWindow(contentRect: freshView.frame, styleMask: .borderless, backing: .buffered, defer: false)
        freshWindow.contentView = freshView
        defer { freshWindow.contentView = nil }
        freshView.framebufferOnly = false
        freshView.drawableSize = CGSize(width: 96, height: 96)
        freshView.isPaused = true
        freshView.enableSetNeedsDisplay = true
        freshView.delegate = freshRenderer

        freshOutput.enqueue(try makeTwoTonePixelBuffer(width: 64, height: 64))
        freshRenderer.draw(in: freshView)
        let freshTexture = try XCTUnwrap(freshView.lastReturnedDrawable?.texture)
        var freshBytes = [UInt8](repeating: 0, count: width * height * 4)
        let freshCI = try XCTUnwrap(
            CIImage(mtlTexture: freshTexture, options: [.colorSpace: CGColorSpaceCreateDeviceRGB()])
        )
        ciContext.render(
            freshCI,
            toBitmap: &freshBytes,
            rowBytes: width * 4,
            bounds: CGRect(x: 0, y: 0, width: width, height: height),
            format: .RGBA8,
            colorSpace: CGColorSpaceCreateDeviceRGB()
        )

        func pixel(_ buf: [UInt8], x: Int, row: Int) -> (r: UInt8, g: UInt8, b: UInt8) {
            let offset = (row * width + x) * 4
            return (buf[offset], buf[offset + 1], buf[offset + 2])
        }

        let cachedTop = pixel(bytes, x: width / 2, row: height / 4)
        let cachedBottom = pixel(bytes, x: width / 2, row: (height * 3) / 4)
        let freshTop = pixel(freshBytes, x: width / 2, row: height / 4)
        let freshBottom = pixel(freshBytes, x: width / 2, row: (height * 3) / 4)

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
