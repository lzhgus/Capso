import AVFoundation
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

        // Delay both deliveries until the renderer has stopped polling.
        try await waitUntil { view.isPaused }
        XCTAssertNil(output.lastFrameTime)
        player.replaceCurrentItem(with: item)
        try await waitUntil { output.lastFrameTime == .zero && view.isPaused }

        renderer.syncPlaybackState(isPlaying: false, didSeek: true, settingsChanged: false, in: view)
        XCTAssertFalse(view.isPaused)
        try await waitUntil { view.isPaused }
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
