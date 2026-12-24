import CaptureKit
import CoreGraphics
import Testing

@Suite("CaptureStageState & SubtitleBand Scaling")
struct CaptureStageStateTests {
    private func makeFrame(width: Int, height: Int) -> CGImage {
        let context = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        context.setFillColor(CGColor(gray: 0.25, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return context.makeImage()!
    }

    @Test("Staging allows lossless mode switches and selection resizing across all three modes")
    func stagingTransitions() {
        let rect = CGRect(x: 100, y: 120, width: 400, height: 300)
        var state = CaptureStageState(mode: .still, selectionRect: rect)

        #expect(state.canSwitchMode)
        #expect(state.isSelectionResizable)
        #expect(state.usesFrozenBackdrop)
        let noop = state.requestModeSwitch(to: .still)
        #expect(noop == .noop)

        // Still -> Scroll
        let toScroll = state.requestModeSwitch(to: .scroll)
        #expect(toScroll == .apply(from: .still, to: .scroll))
        #expect(state.mode == .scroll)
        #expect(!state.usesFrozenBackdrop)
        #expect(state.isSelectionResizable)

        // Resize in Scroll staging
        let resized = CGRect(x: 80, y: 100, width: 520, height: 360)
        let didResize = state.updateSelectionRect(resized)
        #expect(didResize)
        #expect(state.selectionRect == resized)

        // Scroll -> Subtitles preserves resized rect
        let toSubtitles = state.requestModeSwitch(to: .subtitles)
        #expect(toSubtitles == .apply(from: .scroll, to: .subtitles))
        #expect(state.selectionRect == resized)

        // Subtitles -> Still preserves resized rect and restores frozen backdrop flag
        let toStill = state.requestModeSwitch(to: .still)
        #expect(toStill == .apply(from: .subtitles, to: .still))
        #expect(state.usesFrozenBackdrop)
        #expect(state.selectionRect == resized)
    }

    @Test("Capturing locks mode switching and selection resizing")
    func capturingLocksStage() {
        var state = CaptureStageState(mode: .scroll, selectionRect: CGRect(x: 0, y: 0, width: 300, height: 200))
        let started = state.beginCapturing()
        #expect(started)
        #expect(state.phase == .capturing)
        #expect(!state.canSwitchMode)
        #expect(!state.isSelectionResizable)
        let blockedSwitch = state.requestModeSwitch(to: .still)
        #expect(blockedSwitch == .blocked)
        let blockedResize = state.updateSelectionRect(CGRect(x: 0, y: 0, width: 400, height: 300))
        #expect(!blockedResize)

        // Still cannot enter capturing
        var still = CaptureStageState(mode: .still, selectionRect: CGRect(x: 0, y: 0, width: 300, height: 200))
        let stillStarted = still.beginCapturing()
        #expect(!stillStarted)
    }

    @Test("SubtitleBand preserves normalized range across frame height changes")
    func subtitleBandNormalizedScaling() {
        let initial = SubtitleBand(frameHeight: 200)
        #expect(initial.rows == 160..<200)
        #expect(abs(initial.normalizedRange.lowerBound - 0.8) < 1e-6)
        #expect(abs(initial.normalizedRange.upperBound - 1.0) < 1e-6)

        let scaledUp = SubtitleBand(frameHeight: 400, normalizedRange: initial.normalizedRange)
        #expect(scaledUp.rows == 320..<400)

        let scaledDown = SubtitleBand(frameHeight: 100, normalizedRange: initial.normalizedRange)
        #expect(scaledDown.rows == 80..<100)

        let collapsed = SubtitleBand(frameHeight: 200, normalizedRange: 0.5...0.5)
        #expect(collapsed.rows.count >= max(1, 200 / 50))
    }

    @Test("SubtitleSession.updateScreenSelection refreshes firstFrame and scales band when strips are empty")
    @MainActor
    func subtitleSessionSelectionUpdate() async throws {
        let initialFrame = makeFrame(width: 400, height: 200)
        let source1 = SubtitleSource(duration: nil, frameInterval: 0) { _ in initialFrame }
        let session = try await SubtitleSession(source: source1, firstFrame: initialFrame)
        session.band = SubtitleBand(frameHeight: 200, normalizedRange: 0.7...0.9)
        #expect(session.band.rows == 140..<180)

        let resizedFrame = makeFrame(width: 600, height: 400)
        let source2 = SubtitleSource(duration: nil, frameInterval: 0) { _ in resizedFrame }
        session.updateScreenSelection(source: source2, firstFrame: resizedFrame)

        #expect(session.stack.firstFrame.width == 600)
        #expect(session.stack.firstFrame.height == 400)
        #expect(session.currentFrame.width == 600)
        #expect(session.band.frameHeight == 400)
        #expect(session.band.rows == 280..<360)

        // Once a strip has been appended, updateScreenSelection is a no-op.
        try await session.append()
        #expect(session.stack.strips.count == 1)
        let ignoredFrame = makeFrame(width: 300, height: 150)
        session.updateScreenSelection(source: source1, firstFrame: ignoredFrame)
        #expect(session.stack.firstFrame.width == 600)
        #expect(session.stack.strips.count == 1)
    }
}
