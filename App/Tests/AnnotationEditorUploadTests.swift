import AppKit
import AnnotationKit
import CaptureKit
import HistoryKit
import ShareKit
import SharedKit
import XCTest
@testable import Capso

@MainActor
final class AnnotationEditorUploadTests: XCTestCase {
    // MARK: - Editor windows

    func testCommandUUploadsOnceAndClosesTheEditor() async throws {
        let upload = PendingUpload()
        var closeCount = 0
        let window = try makeEditor(upload: upload) { closeCount += 1 }
        defer { window.orderOut(nil) }

        try pressCommandU(in: window)
        try await waitUntil { upload.count == 1 }
        try pressCommandU(in: window)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(upload.count, 1)
        XCTAssertEqual(closeCount, 0)

        upload.finish(true)
        try await waitUntil { closeCount == 1 }
    }

    func testFailedUploadKeepsEditorOpenAndCanBeRetried() async throws {
        let upload = PendingUpload()
        var closeCount = 0
        let window = try makeEditor(upload: upload) { closeCount += 1 }
        defer { window.orderOut(nil) }

        try pressCommandU(in: window)
        try await waitUntil { upload.count == 1 }
        upload.finish(false)
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(closeCount, 0)

        try pressCommandU(in: window)
        try await waitUntil { upload.count == 2 }
        upload.finish(true)
        try await waitUntil { closeCount == 1 }
    }

    func testEditsMadeDuringUploadKeepEditorOpen() async throws {
        let upload = PendingUpload()
        var closeCount = 0
        let window = try makeEditor(upload: upload) { closeCount += 1 }
        defer { window.orderOut(nil) }
        let document = try XCTUnwrap(window.document)

        try pressCommandU(in: window)
        try await waitUntil { upload.count == 1 }
        document.addObject(ArrowObject(
            start: CGPoint(x: 5, y: 5), end: CGPoint(x: 80, y: 80),
            style: StrokeStyle(color: .blue, lineWidth: 6)
        ))
        upload.finish(true)
        try await Task.sleep(for: .milliseconds(300))

        XCTAssertEqual(closeCount, 0)
    }

    // MARK: - All-in-One

    func testAllInOneUploadsOnceAndStaysOpenUntilItSucceeds() async throws {
        let upload = PendingUpload()
        let (toolbar, finished) = try makeAllInOne(upload: upload)
        defer { toolbar.close() }
        let session = try XCTUnwrap(toolbar.annotationOverlay?.session)

        try sendCommandU()
        try await waitUntil { upload.count == 1 }
        XCTAssertTrue(session.isUploading)
        try sendCommandU()
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(upload.count, 1)

        upload.finish(false)
        try await waitUntil { !session.isUploading }
        XCTAssertEqual(finished.count, 0)

        try sendCommandU()
        try await waitUntil { upload.count == 2 }
        upload.finish(true)
        try await waitUntil { finished.count == 1 }
    }

    func testAllInOneStaysOpenWhenEditedDuringUpload() async throws {
        let upload = PendingUpload()
        let (toolbar, finished) = try makeAllInOne(upload: upload)
        defer { toolbar.close() }
        let session = try XCTUnwrap(toolbar.annotationOverlay?.session)

        try sendCommandU()
        try await waitUntil { upload.count == 1 }
        session.document.addObject(ArrowObject(
            start: CGPoint(x: 5, y: 5), end: CGPoint(x: 80, y: 80),
            style: StrokeStyle(color: .blue, lineWidth: 6)
        ))
        upload.finish(true)
        try await waitUntil { !session.isUploading }
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(finished.count, 0)
    }

    func testAllInOneUploadFinishingAfterCancelLeavesTheNextCaptureOpen() async throws {
        let gate = PendingUpload()
        let fixture = try Fixture(destination: StubDestination(fails: false, gate: gate))
        defer { fixture.tearDown() }
        let screen = try XCTUnwrap(NSScreen.main)
        let frozen = try makeImage(width: 800, height: 600)
        func show() {
            fixture.capture.showAllInOneToolbarForTesting(
                selectionRect: CGRect(x: 100, y: 300, width: 240, height: 160), screen: screen, frozenImage: frozen
            )
        }
        func canvasIsOpen() -> Bool {
            NSApp.windows.contains { $0.isVisible && $0.level == .screenSaver + 1 }
        }
        defer { fixture.capture.dismissAllInOneForTesting() }

        show()
        try sendCommandU()
        try await waitUntil { gate.count == 1 }
        fixture.capture.dismissAllInOneForTesting()
        XCTAssertFalse(canvasIsOpen())
        show()
        gate.finish(true)
        try await waitUntil { try fixture.store.fetchAll().first?.cloudURL != nil }
        XCTAssertTrue(canvasIsOpen())

        try sendCommandU()
        try await waitUntil { gate.count == 2 }
        gate.finish(true)
        try await waitUntil { !canvasIsOpen() }
        try await waitUntil { try fixture.store.fetchAll().filter { $0.cloudURL != nil }.count == 2 }
    }

    // MARK: - History

    func testUploadedEditGetsItsOwnHistoryEntryWithTheLink() async throws {
        let fixture = try Fixture(destination: StubDestination(fails: false))
        defer { fixture.tearDown() }
        let original = CaptureResult(image: try makeImage(), mode: .area, captureRect: .zero, appName: "App")
        let originalID = fixture.history.saveCapture(result: original)

        let uploaded = await fixture.capture.uploadEditedImage(try makeImage(width: 40), from: original, editor: nil)

        XCTAssertTrue(uploaded)
        try await waitUntil { try fixture.store.fetchAll().filter { $0.cloudURL != nil }.count == 1 }
        try await waitUntil { try fixture.store.fetchAll().count == 2 }
        let entries = try fixture.store.fetchAll()
        XCTAssertNil(entries.first { $0.id == originalID }?.cloudURL)
        XCTAssertEqual(entries.first { $0.id != originalID }?.imageWidth, 40)
    }

    func testFailedOrOfflineUploadAddsNothingToHistory() async throws {
        for offline in [false, true] {
            let fixture = try Fixture(destination: StubDestination(fails: true), offline: offline)
            defer { fixture.tearDown() }
            let original = CaptureResult(image: try makeImage(), mode: .area, captureRect: .zero)

            let uploaded = await fixture.capture.uploadEditedImage(original.image, from: original, editor: nil)

            XCTAssertFalse(uploaded)
            try await Task.sleep(for: .milliseconds(100))
            XCTAssertTrue(try fixture.store.fetchAll().isEmpty)
        }
    }

    func testReplacingAHistoryImageStoresTheLinkToTheNewImage() async throws {
        let fixture = try Fixture(destination: StubDestination(fails: false))
        defer { fixture.tearDown() }
        fixture.history.saveCapture(result: CaptureResult(image: try makeImage(), mode: .area, captureRect: .zero))
        try await waitUntil { try fixture.store.fetchAll().count == 1 }
        let entry = try XCTUnwrap(try fixture.store.fetchAll().first)

        fixture.history.replaceImage(
            for: entry, with: try makeImage(width: 40), pixelScale: 1, cloudURL: "https://example.com/new.png"
        )
        try await waitUntil { try fixture.store.fetchAll().first?.cloudURL == "https://example.com/new.png" }
        XCTAssertEqual(try fixture.store.fetchAll().first?.imageWidth, 40)

        fixture.history.replaceImage(for: entry, with: try makeImage(width: 50), pixelScale: 1)
        try await waitUntil { try fixture.store.fetchAll().first?.imageWidth == 50 }
        XCTAssertNil(try fixture.store.fetchAll().first?.cloudURL)
    }

    func testReplacingAHistoryImageReportsFailureAndSurvivesAMissingThumbnail() async throws {
        let fixture = try Fixture(destination: StubDestination(fails: false))
        defer { fixture.tearDown() }
        let entry = try await savedEntry(in: fixture)
        try FileManager.default.removeItem(at: try XCTUnwrap(fixture.history.thumbnailURL(for: entry)))

        let saved = await fixture.history.replaceImage(
            for: entry, with: try makeImage(width: 40), pixelScale: 1, cloudURL: "https://example.com/a.png"
        ).value
        XCTAssertTrue(saved)
        XCTAssertNotNil(fixture.history.thumbnailURL(for: entry))
        XCTAssertEqual(try fixture.store.fetchAll().first?.cloudURL, "https://example.com/a.png")

        try FileManager.default.removeItem(at: try XCTUnwrap(fixture.history.fullImageURL(for: entry)))
        let savedWithoutFile = await fixture.history.replaceImage(
            for: entry, with: try makeImage(width: 50), pixelScale: 1, cloudURL: "https://example.com/b.png"
        ).value
        XCTAssertFalse(savedWithoutFile)
        XCTAssertEqual(try fixture.store.fetchAll().first?.cloudURL, "https://example.com/a.png")
    }

    func testLastOfSeveralReplacementsWins() async throws {
        let fixture = try Fixture(destination: StubDestination(fails: false))
        defer { fixture.tearDown() }
        let entry = try await savedEntry(in: fixture)

        fixture.history.replaceImage(
            for: entry, with: try makeImage(width: 3000), pixelScale: 1, cloudURL: "https://example.com/a.png"
        )
        _ = await fixture.history.replaceImage(for: entry, with: try makeImage(width: 50), pixelScale: 1).value

        XCTAssertEqual(try fixture.store.fetchAll().first?.imageWidth, 50)
        XCTAssertNil(try fixture.store.fetchAll().first?.cloudURL)
    }

    func testUploadOfTheOldImageDoesNotLinkToItsReplacement() async throws {
        let gate = PendingUpload()
        let fixture = try Fixture(destination: StubDestination(fails: false, gate: gate))
        defer { fixture.tearDown() }
        fixture.history.shareCoordinator = fixture.capture.shareCoordinator
        let entry = try await savedEntry(in: fixture)

        let upload = Task { try await fixture.history.uploadEntry(entry) }
        try await waitUntil { gate.count == 1 }
        _ = await fixture.history.replaceImage(
            for: entry, with: try makeImage(width: 40), pixelScale: 1, cloudURL: "https://example.com/new.png"
        ).value
        gate.finish(true)
        _ = try await upload.value

        XCTAssertEqual(try fixture.store.fetchAll().first?.cloudURL, "https://example.com/new.png")
    }

    // MARK: - Helpers

    private func savedEntry(in fixture: Fixture) async throws -> HistoryEntry {
        fixture.history.saveCapture(result: CaptureResult(image: try makeImage(), mode: .area, captureRect: .zero))
        try await waitUntil { try fixture.store.fetchAll().count == 1 }
        return try XCTUnwrap(try fixture.store.fetchAll().first)
    }

    private func makeEditor(upload: PendingUpload, onClose: @escaping () -> Void) throws -> AnnotationEditorWindow {
        let window = AnnotationEditorWindow(
            image: try makeImage(),
            screenshotOutput: ScreenshotOutputOptions(format: .png, quality: 0.85),
            screenshotFilenameTemplate: "Screenshot",
            onSave: { _ in true }, onCopy: { _ in }, onPin: { _, _ in },
            onUpload: { _ in await upload.run() },
            onClose: onClose
        )
        window.show()
        return window
    }

    private func makeAllInOne(
        upload: PendingUpload
    ) throws -> (toolbar: CaptureAllInOneToolbarWindow, finished: Counter) {
        let toolbar = CaptureAllInOneToolbarWindow(
            selectionRect: CGRect(x: 100, y: 300, width: 240, height: 160),
            screen: try XCTUnwrap(NSScreen.main),
            presets: [.freeform], activePreset: .freeform,
            frozenImage: try makeImage(width: 800, height: 600)
        )
        let finished = Counter()
        toolbar.onUploadRendered = { _, _ in await upload.run() }
        toolbar.onUploadFinished = { finished.count += 1 }
        toolbar.show()
        return (toolbar, finished)
    }

    private func pressCommandU(in window: NSWindow) throws {
        window.contentView?.layoutSubtreeIfNeeded()
        _ = window.performKeyEquivalent(with: try commandU(windowNumber: window.windowNumber))
    }

    private func sendCommandU() throws {
        NSApp.sendEvent(try commandU(windowNumber: NSApp.keyWindow?.windowNumber ?? 0))
    }

    private func commandU(windowNumber: Int) throws -> NSEvent {
        try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: .command,
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: windowNumber,
            context: nil, characters: "u", charactersIgnoringModifiers: "u", isARepeat: false, keyCode: 32
        ))
    }

    private func waitUntil(_ condition: () throws -> Bool) async throws {
        for _ in 0..<150 {
            if try condition() { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTFail("Timed out")
    }

    private func makeImage(width: Int = 100, height: Int = 100) throws -> CGImage {
        let context = try XCTUnwrap(CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.setFillColor(CGColor(red: 1, green: 0, blue: 0, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return try XCTUnwrap(context.makeImage())
    }
}

@MainActor
private final class Counter {
    var count = 0
}

@MainActor
private final class PendingUpload {
    private(set) var count = 0
    private var continuation: CheckedContinuation<Bool, Never>?

    func run() async -> Bool {
        count += 1
        return await withCheckedContinuation { continuation = $0 }
    }

    func finish(_ success: Bool) {
        continuation?.resume(returning: success)
        continuation = nil
    }
}

@MainActor
private struct Fixture {
    let store: HistoryStore
    let history: HistoryCoordinator
    let capture: CaptureCoordinator
    private let directory: URL
    private let suite: String
    private let clipboard = NSPasteboard.general.string(forType: .string)

    init(destination: StubDestination, offline: Bool = false) throws {
        suite = "AnnotationEditorUploadTests.\(UUID().uuidString)"
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite, isDirectory: true)
        let settings = AppSettings(defaults: try XCTUnwrap(UserDefaults(suiteName: suite)))
        settings.historyEnabled = true
        let policy = NetworkPolicy(isOffline: offline)
        store = try HistoryStore(directory: directory)
        history = HistoryCoordinator(settings: settings, store: store, networkPolicy: policy)
        capture = CaptureCoordinator(settings: settings, networkPolicy: policy)
        capture.historyCoordinator = history
        capture.shareCoordinator = ShareCoordinator(destination: destination, networkPolicy: policy)
    }

    func tearDown() {
        UserDefaults().removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: directory)
        if let clipboard {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(clipboard, forType: .string)
        }
    }
}

private struct StubDestination: ShareDestination {
    let fails: Bool
    var gate: PendingUpload?

    func publicURL(for key: String) -> URL {
        URL(string: "https://example.com")!.appendingPathComponent(key)
    }

    func upload(file: URL, key: String, contentType: String) async throws -> URL {
        _ = await gate?.run()
        if fails { throw ShareError.invalidCredentials }
        return publicURL(for: key)
    }

    func delete(key: String) async throws {}
    func validateConfig() async throws {}
}
