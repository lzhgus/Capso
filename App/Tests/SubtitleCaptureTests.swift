import AppKit
import AVFoundation
import CaptureKit
import ImageIO
import Observation
import SharedKit
import XCTest
@testable import Capso

@MainActor
final class SubtitleCaptureTests: XCTestCase {
    private func openMovie(_ movie: URL, on coordinator: CaptureCoordinator) async throws -> SubtitleCaptureController {
        coordinator.openPanelURLsProvider = { [movie] }
        coordinator.openSubtitleVideo()
        let deadline = Date(timeIntervalSinceNow: 3)
        while coordinator.subtitleController == nil && Date() < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        return try XCTUnwrap(coordinator.subtitleController)
    }

    func testFailedAutoSaveKeepsEditorOpenAndAllowsPNGRetry() async throws {
        let movie = try EditorVideoFixture.make()
        let png = movie.deletingPathExtension().appendingPathExtension("png")
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer {
            try? FileManager.default.removeItem(at: movie)
            try? FileManager.default.removeItem(at: png)
            defaults.removePersistentDomain(forName: suite)
        }
        let settings = AppSettings(defaults: defaults)
        settings.screenshotShowPreview = false
        settings.screenshotAutoSave = true
        settings.playShutterSound = false
        settings.setExportLocation(movie) // A regular file cannot be a destination directory.
        let coordinator = CaptureCoordinator(settings: settings, capturePasteboard: NSPasteboard.withUniqueName())
        let editor = try await openMovie(movie, on: coordinator)
        editor.capture()
        await editor.operation?.value
        editor.finish(.done)
        await editor.operation?.value
        XCTAssertTrue(coordinator.subtitleController === editor)
        XCTAssertNotNil(editor.message)
        XCTAssertEqual(editor.session.stack.strips.count, 1)

        editor.capture()
        await editor.operation?.value
        editor.finish(.done)
        await editor.operation?.value
        XCTAssertTrue(coordinator.subtitleController === editor)
        editor.finish(.png(png))
        await editor.operation?.value
        XCTAssertNil(coordinator.subtitleController)
        XCTAssertNil(coordinator.subtitleWindow)
        let file = try XCTUnwrap(CGImageSourceCreateWithURL(png as CFURL, nil))
        XCTAssertEqual(CGImageSourceGetType(file) as String?, "public.png")
        let exported = try XCTUnwrap(CGImageSourceCreateImageAtIndex(file, 0, nil))
        XCTAssertEqual(exported.width, 160)
        XCTAssertEqual(exported.height, 168)
    }

    func testAllInOneDoesNotAcceptAnotherRegionWhileEditingAMovie() async throws {
        let screen = try XCTUnwrap(NSScreen.main)
        let movie = try EditorVideoFixture.make()
        defer { try? FileManager.default.removeItem(at: movie) }
        let coordinator = CaptureCoordinator(settings: AppSettings())
        let editor = try await openMovie(movie, on: coordinator)
        defer { coordinator.dismissAllInOneForTesting() }
        let rect = CGRect(x: 100, y: 100, width: 240, height: 160)
        let busy = try XCTUnwrap(coordinator.showAllInOneToolbarForTesting(
            selectionRect: rect, screen: screen, frozenImage: nil
        ))
        XCTAssertNil(busy.onSubtitles)
        coordinator.dismissAllInOneForTesting()
        editor.cancel()
        let ready = try XCTUnwrap(coordinator.showAllInOneToolbarForTesting(
            selectionRect: rect, screen: screen, frozenImage: nil
        ))
        XCTAssertNotNil(ready.onSubtitles)
    }

    func testSavePanelReservesTheCompositionAndReleasesItAfterCancel() async throws {
        let frame = makeFrame(1)
        let session = try await SubtitleSession(source: .init(duration: nil, frameInterval: 0) { _ in frame })
        let window = SubtitleCaptureController(session: session)
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).png")
        defer { try? FileManager.default.removeItem(at: file) }
        var completions: [@MainActor () -> Void] = []
        var chosen: URL?
        window.savePanelPresentation = SavePanelPresentation(
            schedule: { completions.append($0) }, chooseURL: { _ in chosen }
        )
        var outputs: [Int] = []
        window.onOutput = { image, _ in outputs.append(image.height) }
        window.savePNG()
        window.capture()
        try XCTUnwrap(completions.first)()
        XCTAssertTrue(window.canCapture)
        XCTAssertTrue(outputs.isEmpty)
        window.capture()
        await window.operation?.value

        chosen = file
        window.savePNG()
        window.capture()
        window.seek(to: 1)
        window.finish(.done)
        try XCTUnwrap(completions.last)()
        await window.operation?.value
        XCTAssertEqual(outputs, [120])
        let saved = try XCTUnwrap(CGImageSourceCreateWithURL(file as CFURL, nil))
        XCTAssertEqual(CGImageSourceCreateImageAtIndex(saved, 0, nil)?.height, 120)
    }

    func testSteppingBackFromVideoEndCapturesThePreviousFrame() async throws {
        let black = makeFrame(0)
        let white = makeFrame(1)
        let source = SubtitleSource(duration: 1, frameInterval: 0.25) { $0 < 0.75 ? black : white }
        let session = try await SubtitleSession(source: source)
        try await session.seek(to: 1)
        let window = SubtitleCaptureController(session: session)
        window.stepFrame(by: -1)
        await window.operation?.value
        window.capture()
        await window.operation?.value
        XCTAssertEqual(session.position, 0.5)
        let strip = try XCTUnwrap(session.stack.strips.last)
        XCTAssertEqual(NSBitmapImageRep(cgImage: strip.image).colorAt(x: 0, y: 0)?.redComponent, 0)
    }

    func testPausingPlaybackOrCancellingSavePreservesDeletedManualCueWhenScanning() async throws {
        let movie = try EditorVideoFixture.make(frames: [(0, 0), (1, 128), (2, 128), (3, 255)], timescale: 1)
        defer { try? FileManager.default.removeItem(at: movie) }
        for cancelSave in [false, true] {
            let session = try await SubtitleSession(source: .video(url: movie))
            let window = SubtitleCaptureController(session: session)
            let player = try XCTUnwrap(window.player)
            window.togglePlayback()
            // Hold the playhead on the second cue for both capture and pause.
            player.pause()
            await player.seek(to: CMTime(value: 1, timescale: 1), toleranceBefore: .zero, toleranceAfter: .zero)
            window.capture()
            await window.operation?.value
            let captured = try XCTUnwrap(session.stack.strips.last)
            if cancelSave {
                window.savePanelPresentation = SavePanelPresentation(schedule: { $0() }, chooseURL: { _ in nil })
                window.savePNG()
            } else {
                window.togglePlayback()
            }
            await window.operation?.value
            XCTAssertNil(window.playhead)
            XCTAssertEqual(session.position, 1, accuracy: 0.01)
            session.stack.remove(id: captured.id)
            try await session.scan { strip in
                let pixel = try XCTUnwrap(NSBitmapImageRep(cgImage: strip).colorAt(x: 5, y: 5))
                return pixel.redComponent < 0.2 ? "首句" : pixel.redComponent < 0.8 ? "已删除" : "下一句"
            }
            XCTAssertEqual(session.stack.strips.count, 1)
            let next = try XCTUnwrap(session.stack.strips.first)
            XCTAssertGreaterThan(try XCTUnwrap(NSBitmapImageRep(cgImage: next.image).colorAt(x: 5, y: 5)).redComponent, 0.8)
        }
    }

    private func makeFrame(_ shade: CGFloat) -> CGImage {
        let context = CGContext(
            data: nil, width: 160, height: 100, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        context.setFillColor(CGColor(gray: shade, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 160, height: 100))
        return context.makeImage()!
    }

    func testVariableRateMovieStepsToTheAdjacentSamplesInBothDirections() async throws {
        let movie = try EditorVideoFixture.make(
            frames: [(0, 0), (1, 255), (2, 32), (10, 0)], timescale: 10
        )
        defer { try? FileManager.default.removeItem(at: movie) }
        let session = try await SubtitleSession(source: .video(url: movie))
        let window = SubtitleCaptureController(session: session)
        for (step, target) in [(1, 0.1), (1, 0.2), (1, 1.0), (-1, 0.2), (-1, 0.1)] {
            window.stepFrame(by: step)
            await window.operation?.value
            XCTAssertNil(window.message)
            XCTAssertEqual(session.position, target, accuracy: 0.001)
        }
        let pixels = NSBitmapImageRep(cgImage: session.currentFrame)
        XCTAssertGreaterThan(try XCTUnwrap(pixels.colorAt(x: 5, y: 5)).redComponent, 0.9)
    }

    func testMovieScanAfterManualCaptureSkipsTheLastStripAcrossABlank() async throws {
        // Luminance encodes a subtitle cue so this exercises real movie decoding
        // without making the assertion depend on a particular Vision model.
        let movie = try EditorVideoFixture.make(
            frames: [(0, 32), (1, 32), (2, 128), (3, 0), (4, 128), (5, 245)], timescale: 3
        )
        defer { try? FileManager.default.removeItem(at: movie) }
        let session = try await SubtitleSession(source: .video(url: movie))
        try await session.seek(to: 2.0 / 3)
        XCTAssertEqual(session.position, 2.0 / 3, accuracy: 0.001)
        try await session.append()
        try await session.scan { strip in
            let pixel = try XCTUnwrap(NSBitmapImageRep(cgImage: strip).colorAt(x: 5, y: 5))
            switch pixel.redComponent {
            case ..<0.05: return ""
            case ..<0.3: return "第一句"
            case ..<0.8: return "第二句"
            default: return "第三句"
            }
        }
        let image = NSBitmapImageRep(cgImage: try await session.render())
        XCTAssertEqual(image.pixelsHigh, 168)
        XCTAssertLessThan(try XCTUnwrap(image.colorAt(x: 5, y: 100)).redComponent, 0.3)
        XCTAssertEqual(try XCTUnwrap(image.colorAt(x: 5, y: 126)).redComponent, 0.5, accuracy: 0.15)
        XCTAssertGreaterThan(try XCTUnwrap(image.colorAt(x: 5, y: 150)).redComponent, 0.8)
    }

    func testVideoSubtitleControllerUsesAlignedInlineDiscardConfirmation() async throws {
        let frame = makeFrame(1)
        let session = try await SubtitleSession(source: .init(duration: nil, frameInterval: 0) { _ in frame })
        let controller = SubtitleCaptureController(session: session)
        var closeCount = 0
        controller.onClose = { closeCount += 1 }

        try await session.append()
        XCTAssertEqual(session.stack.strips.count, 1)

        controller.requestCancel()
        XCTAssertTrue(controller.isConfirmingDiscard)
        XCTAssertEqual(closeCount, 0)
        XCTAssertFalse(controller.canCapture)

        controller.keepEditing()
        XCTAssertFalse(controller.isConfirmingDiscard)
        XCTAssertTrue(controller.canCapture)

        controller.requestCancel()
        controller.confirmDiscard()
        XCTAssertEqual(closeCount, 1)
        XCTAssertFalse(controller.isConfirmingDiscard)
    }

    func testSubtitleStripDeleteRequiresTwoStepConfirmationAndResetsOnContextChange() {
        var guardState = SubtitleStripDeleteConfirmation()
        let first = UUID()
        let second = UUID()

        // Direct confirmation without first requesting delete does nothing.
        XCTAssertNil(guardState.confirmDelete(id: first))
        XCTAssertFalse(guardState.isConfirming(first))

        // First tap arms confirmation for the selected strip only.
        guardState.requestDelete(id: first)
        XCTAssertTrue(guardState.isConfirming(first))
        XCTAssertFalse(guardState.isConfirming(second))
        XCTAssertNil(guardState.confirmDelete(id: second))

        // Changing selection or leaving editable mode disarms confirmation.
        guardState.sync(selection: second, editable: true)
        XCTAssertFalse(guardState.isConfirming(first))

        guardState.requestDelete(id: first)
        guardState.sync(selection: first, editable: false)
        XCTAssertFalse(guardState.isConfirming(first))

        guardState.requestDelete(id: first)
        guardState.cancel()
        XCTAssertFalse(guardState.isConfirming(first))

        // Second tap on the armed strip consumes and returns its ID once.
        guardState.requestDelete(id: first)
        XCTAssertEqual(guardState.confirmDelete(id: first), first)
        XCTAssertFalse(guardState.isConfirming(first))
        XCTAssertNil(guardState.confirmDelete(id: first))
    }
}
