import AppKit
import AnnotationKit
import CaptureKit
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
        let completed = Counter()
        let fixture = try Fixture(destination: StubDestination(fails: false, gate: gate, completed: completed))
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
        try await waitUntil { completed.count == 1 }
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertTrue(canvasIsOpen())

        try sendCommandU()
        try await waitUntil { gate.count == 2 }
        gate.finish(true)
        try await waitUntil { !canvasIsOpen() }
        XCTAssertEqual(completed.count, 2)
    }

    func testFailedOrOfflineUploadReturnsFalse() async throws {
        for offline in [false, true] {
            let fixture = try Fixture(destination: StubDestination(fails: true), offline: offline)
            defer { fixture.tearDown() }
            let original = CaptureResult(image: try makeImage(), mode: .area, captureRect: .zero)

            let uploaded = await fixture.capture.uploadEditedImage(original.image, from: original, editor: nil)

            XCTAssertFalse(uploaded)
        }
    }

    // MARK: - Helpers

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
    let capture: CaptureCoordinator
    private let suite: String
    private let clipboard = NSPasteboard.general.string(forType: .string)

    init(destination: StubDestination, offline: Bool = false) throws {
        suite = "AnnotationEditorUploadTests.\(UUID().uuidString)"
        let settings = AppSettings(defaults: try XCTUnwrap(UserDefaults(suiteName: suite)))
        let policy = NetworkPolicy(isOffline: offline)
        capture = CaptureCoordinator(settings: settings, networkPolicy: policy)
        capture.shareCoordinator = ShareCoordinator(destination: destination, networkPolicy: policy)
    }

    func tearDown() {
        UserDefaults().removePersistentDomain(forName: suite)
        if let clipboard {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(clipboard, forType: .string)
        }
    }
}

private struct StubDestination: ShareDestination {
    let fails: Bool
    var gate: PendingUpload?
    var completed: Counter?

    func publicURL(for key: String) -> URL {
        URL(string: "https://example.com")!.appendingPathComponent(key)
    }

    func upload(file: URL, key: String, contentType: String) async throws -> URL {
        _ = await gate?.run()
        if fails { throw ShareError.invalidCredentials }
        await MainActor.run { completed?.count += 1 }
        return publicURL(for: key)
    }

    func delete(key: String) async throws {}
    func validateConfig() async throws {}
}
