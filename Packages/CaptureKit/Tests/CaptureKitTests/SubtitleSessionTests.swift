import AppKit
import CaptureKit
import XCTest

@MainActor
final class SubtitleSessionTests: XCTestCase {
    func testResumingAfterEditingDoesNotUndoTheEditOrRepeatTheCurrentSubtitle() async throws {
        let frames = [makeFrame(0.2), makeFrame(0.4), makeFrame(0.6), makeFrame(0), makeFrame(0.6), makeFrame(1)]
        let source = SubtitleSource(duration: 5.0 / 3, frameInterval: 1 / 30) { time in
            frames[Int((time * 3).rounded())]
        }
        func cue(_ strip: CGImage) -> String {
            let value = NSBitmapImageRep(cgImage: strip).colorAt(x: 0, y: 0)!.redComponent
            return value == 0 ? "" : String(Int((value * 10).rounded()))
        }
        for (manual, deleteLast) in [(true, true), (true, false), (false, true), (false, false)] {
            let session = try await SubtitleSession(source: source)
            if manual {
                try await session.seek(to: 1.0 / 3)
                try await session.append()
                try await session.seek(to: 2.0 / 3)
                try await session.append()
            } else {
                let firstPass = Task {
                    try await session.scan { strip in
                        let text = cue(strip)
                        if text.isEmpty { withUnsafeCurrentTask { $0?.cancel() } }
                        return text
                    }
                }
                do {
                    try await firstPass.value
                    XCTFail("Expected to pause during the blank interval")
                } catch is CancellationError {}
            }
            XCTAssertEqual(session.stack.strips.count, 2)
            let last = try XCTUnwrap(session.stack.strips.last)
            if deleteLast { session.stack.remove(id: last.id) }
            else { session.stack.move(id: last.id, by: -1) }
            let edited = session.stack.strips.map(\.id)
            // Switch from manual while paused or after playback has advanced into the gap.
            let playhead: TimeInterval? = manual && !deleteLast ? 1 : nil
            try await session.scan(startingAt: playhead) { cue($0) }
            XCTAssertEqual(session.stack.strips.dropLast().map(\.id), edited)
            XCTAssertEqual(cue(try XCTUnwrap(session.stack.strips.last).image), "10")
        }
    }

    func testConsecutiveFrameStepsKeepMovingAt24FPS() throws {
        let image = makeFrame(0)
        let source = SubtitleSource(duration: 1, frameInterval: 1 / 24) { _ in image }
        var time: TimeInterval = 0
        for _ in 0..<12 {
            time = try XCTUnwrap(source.steppedTime(from: time, by: 1))
        }
        XCTAssertEqual(time, 0.5, accuracy: 0.0001)
    }

    func testScreenSelectionMatchesTheFrozenRetinaPixelsAndLiveCaptureRect() throws {
        let screen = makeFrame(1, filling: CGRect(x: 20, y: 10, width: 80, height: 40))
        let selection = try SubtitleScreenSelection(
            rect: CGRect(x: 10, y: 5, width: 40, height: 20),
            screenSize: CGSize(width: 80, height: 50), frozenImage: screen
        )
        XCTAssertEqual(selection.captureRect, CGRect(x: 10, y: 25, width: 40, height: 20))
        let first = try XCTUnwrap(selection.firstFrame)
        XCTAssertEqual(first.width, 80)
        XCTAssertEqual(first.height, 40)
        let pixels = NSBitmapImageRep(cgImage: first)
        XCTAssertEqual(pixels.colorAt(x: 0, y: 0)?.redComponent, 1)
        XCTAssertEqual(pixels.colorAt(x: 79, y: 39)?.redComponent, 1)
    }

    func testFractionalSelectionUsesTheSamePixelBoundariesForFrozenAndLiveFrames() throws {
        let selection = try SubtitleScreenSelection(
            rect: CGRect(x: 10.25, y: 5.25, width: 40, height: 22.5),
            screenSize: CGSize(width: 80, height: 50), frozenImage: makeFrame(1)
        )
        let first = try XCTUnwrap(selection.firstFrame)
        XCTAssertEqual(first.width, 81)
        XCTAssertEqual(first.height, 46)
        XCTAssertEqual(selection.captureRect, CGRect(x: 10, y: 22, width: 40.5, height: 23))
    }

    func testNewFirstFrameSeedsAutomaticScanAtCurrentVideoPosition() async throws {
        let old = makeFrame(0)
        let new = makeFrame(1)
        let source = SubtitleSource(duration: 1, frameInterval: 1 / 30) { $0 < 0.5 ? old : new }
        let session = try await SubtitleSession(source: source)
        try await session.seek(to: 0.5)
        try await session.replaceFirstFrame()
        try await session.scan { image in
            NSBitmapImageRep(cgImage: image).colorAt(x: 0, y: 0)!.redComponent == 1 ? "新首帧" : "原首帧"
        }
        XCTAssertTrue(session.stack.strips.isEmpty)
        XCTAssertEqual(NSBitmapImageRep(cgImage: session.stack.firstFrame).colorAt(x: 0, y: 0)?.redComponent, 1)
    }

    func testPausedLiveRecognitionCannotAppendLateResults() async throws {
        let first = makeFrame(0)
        let second = makeFrame(1)
        let source = SubtitleSource(duration: nil, frameInterval: 0) { _ in second }
        let session = try await SubtitleSession(source: source, firstFrame: first)
        let scan = Task {
            try await session.scan { image in
                let pixel = NSBitmapImageRep(cgImage: image).colorAt(x: 0, y: 0)!
                if pixel.redComponent == 0 { return "第一句" }
                withUnsafeCurrentTask { $0?.cancel() }
                return "取消后才识别完的台词"
            }
        }
        do {
            try await scan.value
            XCTFail("The paused scan should stop")
        } catch is CancellationError {}
        XCTAssertTrue(session.stack.strips.isEmpty)
        try await session.append()
        XCTAssertEqual(session.stack.strips.count, 1)
    }

    func testAutomaticScanKeepsOnlyNewBandsAndIncludesTheLastPartialInterval() async throws {
        let frames = [makeFrame(0), makeFrame(0.25), makeFrame(0.5), makeFrame(1)]
        let source = SubtitleSource(duration: 1.1, frameInterval: 1 / 30) { time in
            frames[time < 0.4 ? 0 : time < 0.8 ? 1 : time < 1.08 ? 2 : 3]
        }
        let session = try await SubtitleSession(source: source)
        try await session.scan { strip in
            XCTAssertEqual(strip.height, 20)
            let color = NSBitmapImageRep(cgImage: strip).colorAt(x: 0, y: 0)!.redComponent
            if color < 0.1 { return "首句" }
            if color < 0.4 { return "第二句" }
            if color < 0.8 { return "" }
            return "最后一句"
        }
        XCTAssertEqual(session.stack.strips.count, 2)
        XCTAssertEqual(session.stack.height, 140)
        XCTAssertEqual(session.position, 1.1)
    }

    func testLiveAppendReadsFreshPixelsButKeepsOriginalSelectionAsFirstFrame() async throws {
        let first = makeFrame(0)
        let live = makeFrame(1)
        let source = SubtitleSource(duration: nil, frameInterval: 0) { _ in live }
        let session = try await SubtitleSession(source: source, firstFrame: first)
        try await session.append()
        let result = NSBitmapImageRep(cgImage: try session.stack.render())
        XCTAssertEqual(result.pixelsHigh, 120)
        XCTAssertEqual(result.colorAt(x: 50, y: 99)?.redComponent, 0)
        XCTAssertEqual(result.colorAt(x: 50, y: 100)?.redComponent, 1)
    }

    private func makeFrame(
        _ shade: CGFloat, filling rect: CGRect = CGRect(x: 0, y: 0, width: 160, height: 100)
    ) -> CGImage {
        let context = CGContext(
            data: nil, width: 160, height: 100, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        context.setFillColor(CGColor(gray: shade, alpha: 1))
        context.fill(rect)
        return context.makeImage()!
    }
}
