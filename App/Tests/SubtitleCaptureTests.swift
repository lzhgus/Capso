import AppKit
import AVFoundation
import CaptureKit
import HistoryKit
import ImageIO
import Observation
import SharedKit
import XCTest
@testable import Capso

@MainActor
final class SubtitleCaptureTests: XCTestCase {
    private func openMovie(_ movie: URL, on coordinator: CaptureCoordinator) async throws -> SubtitleCaptureWindow {
        coordinator.openPanelURLsProvider = { [movie] }
        coordinator.openSubtitleVideo()
        let deadline = Date(timeIntervalSinceNow: 3)
        while coordinator.subtitleWindow == nil && Date() < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        return try XCTUnwrap(coordinator.subtitleWindow)
    }

    func testFailedAutoSaveKeepsOneHistoryEntryPerCompositionAndAllowsPNGRetry() async throws {
        let movie = try EditorVideoFixture.make()
        let png = movie.deletingPathExtension().appendingPathExtension("png")
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer {
            try? FileManager.default.removeItem(at: movie)
            try? FileManager.default.removeItem(at: png)
            try? FileManager.default.removeItem(at: root)
            defaults.removePersistentDomain(forName: suite)
        }
        let settings = AppSettings(defaults: defaults)
        settings.historyEnabled = true
        settings.screenshotShowPreview = false
        settings.screenshotAutoCopy = false
        settings.screenshotAutoSave = true
        settings.playShutterSound = false
        settings.setExportLocation(movie) // A regular file cannot be a destination directory.
        let coordinator = CaptureCoordinator(settings: settings)
        let history = HistoryCoordinator(settings: settings, store: try HistoryStore(directory: root))
        coordinator.historyCoordinator = history
        let editor = try await openMovie(movie, on: coordinator)
        editor.capture()
        await editor.operation?.value
        editor.finish(.done)
        await editor.operation?.value
        XCTAssertTrue(coordinator.subtitleWindow === editor)
        XCTAssertNotNil(editor.message)
        XCTAssertEqual(editor.session.stack.strips.count, 1)

        func waitForHistory(count: Int) async throws {
            let deadline = Date(timeIntervalSinceNow: 2)
            while history.entries.count < count && Date() < deadline {
                try await Task.sleep(for: .milliseconds(20))
            }
            XCTAssertEqual(history.entries.count, count)
        }
        try await waitForHistory(count: 1)
        let entry = try XCTUnwrap(history.entries.first)
        let recovered = try XCTUnwrap(history.loadFullImage(for: entry))
        XCTAssertEqual(recovered.width, 160)
        XCTAssertEqual(recovered.height, 144)

        editor.capture()
        await editor.operation?.value
        editor.finish(.done)
        await editor.operation?.value
        try await waitForHistory(count: 2)
        XCTAssertEqual(history.entries.map(\.imageHeight).sorted(), [144, 168])

        let duplicate = expectation(description: "Retry should reuse the same history entry")
        duplicate.isInverted = true
        withObservationTracking {
            _ = history.entries
        } onChange: {
            duplicate.fulfill()
        }
        editor.finish(.done)
        await editor.operation?.value
        XCTAssertTrue(coordinator.subtitleWindow === editor)
        editor.finish(.png(png))
        await editor.operation?.value
        XCTAssertNil(coordinator.subtitleWindow)
        let file = try XCTUnwrap(CGImageSourceCreateWithURL(png as CFURL, nil))
        XCTAssertEqual(CGImageSourceGetType(file) as String?, "public.png")
        let exported = try XCTUnwrap(CGImageSourceCreateImageAtIndex(file, 0, nil))
        XCTAssertEqual(exported.width, 160)
        XCTAssertEqual(exported.height, 168)
        await fulfillment(of: [duplicate], timeout: 0.5)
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

    func testExportHistoryKeepsOnlyTheOriginalSourceMetadata() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let defaults = try XCTUnwrap(UserDefaults(suiteName: root.lastPathComponent))
        defer { defaults.removePersistentDomain(forName: root.lastPathComponent) }
        let history = HistoryCoordinator(settings: AppSettings(defaults: defaults), store: try HistoryStore(directory: root))
        let image = makeFrame(1)
        let movie = history.saveCapture(result: CaptureResult(image: image, mode: .subtitles, captureRect: .zero))
        let screen = history.saveCapture(result: CaptureResult(
            image: image, mode: .subtitles, captureRect: CGRect(x: 4, y: 10, width: 80, height: 50),
            appName: "Video Player", appBundleIdentifier: "example.player"
        ))
        let deadline = Date(timeIntervalSinceNow: 2)
        while history.entries.count < 2 && Date() < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        let local = try XCTUnwrap(history.entries.first { $0.id == movie })
        XCTAssertNil(local.sourceAppName)
        XCTAssertNil(local.sourceAppBundleID)
        let live = try XCTUnwrap(history.entries.first { $0.id == screen })
        XCTAssertEqual(live.sourceAppName, "Video Player")
        XCTAssertEqual(live.sourceAppBundleID, "example.player")
    }

    func testDoneOffersPNGWhenNoDefaultActionWouldKeepTheImage() async throws {
        let image = makeFrame(1)
        let session = try await SubtitleSession(source: .init(duration: nil, frameInterval: 0) { _ in image })
        try await session.append()
        let window = SubtitleCaptureWindow(session: session)
        window.hasDefaultDestination = { false }
        var offeredSave = false
        window.savePanelPresentation = SavePanelPresentation(
            schedule: { $0() }, chooseURL: { _ in offeredSave = true; return nil }
        )
        window.onOutput = { _, _ in XCTFail("Cancelling save should keep editing") }
        window.finish(.done)
        await window.operation?.value
        XCTAssertTrue(offeredSave)
        XCTAssertTrue(window.canCapture)
        XCTAssertEqual(session.stack.height, 120)
    }

    func testSavePanelReservesTheCompositionAndReleasesItAfterCancel() async throws {
        let frame = makeFrame(1)
        let session = try await SubtitleSession(source: .init(duration: nil, frameInterval: 0) { _ in frame })
        let window = SubtitleCaptureWindow(session: session)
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
        let window = SubtitleCaptureWindow(session: session)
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
            let window = SubtitleCaptureWindow(session: session)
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
        let window = SubtitleCaptureWindow(session: session)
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
}
