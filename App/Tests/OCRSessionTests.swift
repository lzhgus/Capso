import AnnotationKit
import AppKit
import OCRKit
import SharedKit
import XCTest
@testable import Capso

@MainActor
final class OCRSessionTests: XCTestCase {
    func testImageOpensImmediatelyThenFocusesEditableTextWithoutCopying() async throws {
        let context = try Context()
        defer { context.cleanUp() }
        let coordinator = context.coordinator
        context.settings.ocrKeepLineBreaks = false
        context.settings.ocrDetectLinks = true
        let (results, response) = AsyncStream<[TextRegion]>.makeStream()
        defer { response.finish() }
        coordinator.recognize = { [expected = context.image] image, detectLinks in
            XCTAssertTrue(image === expected)
            XCTAssertTrue(detectLinks)
            var iterator = results.makeAsyncIterator()
            return await iterator.next() ?? []
        }

        coordinator.startOCR(image: context.image, anchorScreen: context.screen)
        let window = try XCTUnwrap(coordinator.window)
        XCTAssertTrue(window.isVisible)
        XCTAssertFalse(window.firstResponder is NSTextView)
        XCTAssertTrue(context.copies.isEmpty)
        XCTAssertTrue(window.canBecomeKey)
        XCTAssertFalse(window.styleMask.contains(.nonactivatingPanel))
        let frame = window.frame
        context.settings.ocrKeepLineBreaks = true
        context.settings.ocrDetectLinks = false
        response.yield([
            TextRegion(text: "Hello", boundingBox: .zero, confidence: 1),
            TextRegion(text: "世界 🌏", boundingBox: .zero, confidence: 1)
        ])

        try await waitUntil { window.firstResponder is NSTextView }
        XCTAssertTrue(coordinator.window === window)
        XCTAssertEqual(window.frame, frame)
        let editor = try XCTUnwrap(window.firstResponder as? NSTextView)
        XCTAssertTrue(editor.isEditable)
        XCTAssertEqual(editor.string, "Hello 世界 🌏")
        XCTAssertEqual(editor.selectedRange(), NSRange(location: 11, length: 0))
        XCTAssertTrue(context.copies.isEmpty)
    }

    func testCommandReturnCopiesEditsAndClosesOnTheWindowScreen() async throws {
        let context = try Context()
        defer { context.cleanUp() }
        let coordinator = context.coordinator
        coordinator.recognize = { _, _ in
            [TextRegion(text: "Original text", boundingBox: .zero, confidence: 1)]
        }
        coordinator.startOCR(image: context.image)
        let window = try XCTUnwrap(coordinator.window)
        try await waitUntil { window.firstResponder is NSTextView }
        let editor = try XCTUnwrap(window.firstResponder as? NSTextView)
        editor.insertText("Edited", replacementRange: NSRange(location: 0, length: 8))
        editor.setSelectedRange(NSRange(location: 0, length: 6))
        let screen = window.screen
        XCTAssertTrue(context.copies.isEmpty)

        NSApp.sendEvent(try key("\r", code: 36, modifiers: .command, window: window))

        XCTAssertEqual(context.copies, ["Edited text"])
        XCTAssertFalse(window.isVisible)
        XCTAssertNil(coordinator.window)
        let toast = try XCTUnwrap(coordinator.toastWindow)
        XCTAssertTrue(toast.isVisible)
        XCTAssertEqual(toast.screen, screen)
    }

    func testCopyButtonKeepsEditsOnFailureAndClosesOnlyAfterWriting() async throws {
        let context = try Context()
        defer { context.cleanUp() }
        let coordinator = context.coordinator
        coordinator.recognize = { _, _ in [TextRegion(text: "First", boundingBox: .zero, confidence: 1)] }
        var writes: [String] = []
        coordinator.writeClipboard = { text in
            writes.append(text)
            return writes.count == 2
        }
        coordinator.startOCR(image: context.image)
        let window = try XCTUnwrap(coordinator.window)
        try await waitUntil { window.firstResponder is NSTextView }
        let editor = try XCTUnwrap(window.firstResponder as? NSTextView)
        editor.insertText("\nSecond", replacementRange: editor.selectedRange())
        let copy = String(localized: "Copy")
        try await press(copy, in: window)
        try await waitUntil { coordinator.toastWindow?.isVisible == true }
        XCTAssertTrue(window.isVisible)
        XCTAssertEqual(editor.string, "First\nSecond")

        try await press(copy, in: window)
        try await waitUntil { !window.isVisible }
        XCTAssertEqual(writes, ["First\nSecond", "First\nSecond"])
    }

    func testEscapeDuringRecognitionCancelsTheTaskAndDoesNotCopy() async throws {
        let context = try Context()
        defer { context.cleanUp() }
        let coordinator = context.coordinator
        let (results, stream) = AsyncStream<[TextRegion]>.makeStream()
        defer { stream.finish() }
        var started = false
        var cancelled = false
        coordinator.recognize = { _, _ in
            started = true
            var iterator = results.makeAsyncIterator()
            let regions = await iterator.next()
            cancelled = Task.isCancelled
            return regions ?? []
        }
        coordinator.startOCR(image: context.image)
        let window = try XCTUnwrap(coordinator.window)
        try await waitUntil { started }
        NSApp.sendEvent(try key("\u{1b}", code: 53, window: window))
        try await waitUntil { cancelled }
        XCTAssertFalse(window.isVisible)
        XCTAssertNil(coordinator.window)
        XCTAssertNil(coordinator.toastWindow)
        XCTAssertTrue(context.copies.isEmpty)
    }

    func testRetryKeepsTheCapturedImageAndOriginalPreferences() async throws {
        let context = try Context()
        defer { context.cleanUp() }
        let coordinator = context.coordinator
        context.settings.ocrDetectLinks = false
        context.settings.ocrKeepLineBreaks = true
        let screen = context.screen
        let image = context.image
        var captures = 0
        coordinator.captureArea = { rect, display in
            XCTAssertEqual(rect, CGRect(x: 10, y: screen.frame.height - 60, width: 80, height: 40))
            XCTAssertEqual(display, screen.displayID)
            captures += 1
            return image
        }
        let reason = "Vision 100% %@\nPlease retry"
        var attempts = 0
        coordinator.recognize = { source, detectLinks in
            XCTAssertTrue(source === image)
            XCTAssertFalse(detectLinks)
            attempts += 1
            if attempts == 1 {
                throw NSError(domain: "OCRSessionTests", code: 1, userInfo: [NSLocalizedDescriptionKey: reason])
            }
            return [
                TextRegion(text: "Visit", boundingBox: .zero, confidence: 1),
                TextRegion(text: "https://example.org", boundingBox: .zero, confidence: 1, isURL: true, isQRCode: true)
            ]
        }

        try await selectArea(in: context)
        context.settings.ocrDetectLinks = true
        context.settings.ocrKeepLineBreaks = false
        try await waitUntil {
            if case .failed(let message) = coordinator.window?.session.state { return message.contains(reason) }
            return false
        }
        let window = try XCTUnwrap(coordinator.window)
        XCTAssertTrue(window.isVisible)
        XCTAssertNil(coordinator.toastWindow)
        try await press(String(localized: "Retry"), in: window)
        try await waitUntil { window.firstResponder is NSTextView }
        XCTAssertTrue(coordinator.window === window)
        XCTAssertEqual(captures, 1)
        XCTAssertEqual((window.firstResponder as? NSTextView)?.string, "Visit\nhttps://example.org")
        XCTAssertTrue(window.session.links.isEmpty)
        XCTAssertTrue(context.copies.isEmpty)
    }

    func testLinkActionsOpenOnlyOnRequestAndLeaveTheEditedTextAlone() async throws {
        let context = try Context()
        defer { context.cleanUp() }
        let coordinator = context.coordinator
        let address = "https://example.org/guide"
        coordinator.recognize = { _, _ in
            [
                TextRegion(text: "See \(address)", boundingBox: .zero, confidence: 1, isURL: true),
                TextRegion(text: address, boundingBox: .zero, confidence: 1, isURL: true, isQRCode: true),
            ]
        }
        var opened: [URL] = []
        coordinator.openURL = { opened.append($0) }
        coordinator.startOCR(image: context.image)
        let window = try XCTUnwrap(coordinator.window)
        try await waitUntil { window.firstResponder is NSTextView }
        let editor = try XCTUnwrap(window.firstResponder as? NSTextView)
        XCTAssertEqual(editor.string, "See \(address)")
        editor.insertText(" now", replacementRange: editor.selectedRange())
        XCTAssertTrue(opened.isEmpty)
        try await press(String(localized: "QR Code"), in: window)
        try await waitUntil { !opened.isEmpty }
        XCTAssertEqual(opened.map(\.absoluteString), [address])
        XCTAssertTrue(window.isVisible)
        XCTAssertEqual(editor.string, "See \(address) now")
        XCTAssertTrue(context.copies.isEmpty)
    }

    func testEmptyRecognitionKeepsImageWindowAndCaptureFailureOnlyShowsToast() async throws {
        let context = try Context()
        defer { context.cleanUp() }
        let coordinator = context.coordinator
        coordinator.recognize = { _, _ in [] }
        coordinator.startOCR(image: context.image)
        let window = try XCTUnwrap(coordinator.window)
        try await waitUntil { window.session.state == .empty }
        XCTAssertTrue(window.isVisible)
        XCTAssertNil(coordinator.toastWindow)
        NSApp.sendEvent(try key("\r", code: 36, modifiers: .command, window: window))
        XCTAssertTrue(window.isVisible)

        coordinator.captureArea = { _, _ in throw CocoaError(.fileReadNoPermission) }
        try await selectArea(in: context)
        try await waitUntil { coordinator.toastWindow?.isVisible == true }
        XCTAssertFalse(window.isVisible)
        XCTAssertNil(coordinator.window)
        XCTAssertEqual(coordinator.toastWindow?.screen, context.screen)
        XCTAssertTrue(context.copies.isEmpty)
    }

    func testNewImageCancelsRecognitionAndIgnoresItsLateResult() async throws {
        let context = try Context()
        defer { context.cleanUp() }
        let coordinator = context.coordinator
        var first: CheckedContinuation<Void, Never>?
        var cancelled = false
        coordinator.recognize = { _, _ in
            await withCheckedContinuation { first = $0 }
            cancelled = Task.isCancelled
            return [TextRegion(text: "Old", boundingBox: .zero, confidence: 1)]
        }
        coordinator.startOCR(image: context.image)
        let oldWindow = try XCTUnwrap(coordinator.window)
        try await waitUntil { first != nil }
        coordinator.recognize = { _, _ in
            [TextRegion(text: "New", boundingBox: .zero, confidence: 1)]
        }
        coordinator.startOCR(image: context.image)
        first?.resume()
        let current = try XCTUnwrap(coordinator.window)
        try await waitUntil { cancelled && current.firstResponder is NSTextView }
        XCTAssertFalse(oldWindow.isVisible)
        XCTAssertTrue(current.isVisible)
        XCTAssertTrue(coordinator.window === current)
        XCTAssertEqual((current.firstResponder as? NSTextView)?.string, "New")
        XCTAssertTrue(context.copies.isEmpty)
    }

    func testLateAreaCaptureCannotReplaceANewerImageSession() async throws {
        let context = try Context()
        defer { context.cleanUp() }
        let coordinator = context.coordinator
        var capture: CheckedContinuation<CGImage, Never>?
        var cancelled = false
        coordinator.captureArea = { _, _ in
            let image = await withCheckedContinuation { capture = $0 }
            cancelled = Task.isCancelled
            return image
        }
        var recognitions = 0
        coordinator.recognize = { _, _ in
            recognitions += 1
            return []
        }
        try await selectArea(in: context)
        try await waitUntil { capture != nil }
        coordinator.startOCR(image: context.image)
        capture?.resume(returning: context.image)
        let current = try XCTUnwrap(coordinator.window)
        try await waitUntil { cancelled && current.session.state == .empty }
        XCTAssertTrue(coordinator.window === current)
        XCTAssertEqual(recognitions, 1)
        XCTAssertNil(coordinator.toastWindow)
        XCTAssertTrue(context.copies.isEmpty)
    }

    func testSelectionCopyAndEscapeLeaveFullTextAndClipboardAlone() async throws {
        let context = try Context()
        defer { context.cleanUp() }
        let coordinator = context.coordinator
        coordinator.recognize = { _, _ in
            [TextRegion(text: "Selected words", boundingBox: .zero, confidence: 1)]
        }
        coordinator.startOCR(image: context.image)
        let window = try XCTUnwrap(coordinator.window)
        try await waitUntil { window.firstResponder is NSTextView }
        let editor = try XCTUnwrap(window.firstResponder as? NSTextView)
        editor.setSelectedRange(NSRange(location: 9, length: 5))
        // Exercise AppKit's native selection copy without touching the user's pasteboard.
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        XCTAssertFalse(window.performKeyEquivalent(with: try key("c", code: 8, modifiers: .command, window: window)))
        XCTAssertTrue(editor.writeSelection(to: pasteboard, types: editor.writablePasteboardTypes))
        XCTAssertEqual(pasteboard.string(forType: .string), "words")
        XCTAssertTrue(window.isVisible)
        NSApp.sendEvent(try key("\u{1b}", code: 53, window: window))
        XCTAssertFalse(window.isVisible)
        XCTAssertTrue(context.copies.isEmpty)
    }

    func testActivatesWhileRecognizingAndSupportsNativeSelectAllAndUndo() async throws {
        let context = try Context()
        defer { context.cleanUp() }
        let coordinator = context.coordinator
        let (results, response) = AsyncStream<[TextRegion]>.makeStream()
        defer { response.finish() }
        coordinator.recognize = { _, _ in
            var iterator = results.makeAsyncIterator()
            return await iterator.next() ?? []
        }
        coordinator.startOCR(image: context.image)
        let window = try XCTUnwrap(coordinator.window)
        let deadline = ContinuousClock.now + .seconds(2)
        while !window.isKeyWindow && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        try XCTSkipUnless(NSApp.isActive, "The test host could not be activated for Edit menu shortcuts.")
        XCTAssertTrue(window.isKeyWindow)
        response.yield([TextRegion(text: "Original", boundingBox: .zero, confidence: 1)])
        try await waitUntil { window.firstResponder is NSTextView }
        let editor = try XCTUnwrap(window.firstResponder as? NSTextView)
        XCTAssertTrue(window.isKeyWindow)
        NSApp.sendEvent(try key("a", code: 0, modifiers: .command, window: window))
        XCTAssertEqual(editor.selectedRange(), NSRange(location: 0, length: 8))
        editor.insertText("Revised", replacementRange: editor.selectedRange())
        XCTAssertEqual(editor.string, "Revised")
        NSApp.sendEvent(try key("z", code: 6, modifiers: .command, window: window))
        XCTAssertEqual(editor.string, "Original")
        XCTAssertTrue(window.isVisible)
        XCTAssertTrue(context.copies.isEmpty)
    }

    func testPinnedScreenshotMenuOpensOCRWithoutClosingThePin() async throws {
        let context = try Context()
        defer { context.cleanUp() }
        let capture = CaptureCoordinator(settings: context.settings)
        capture.ocrCoordinator = context.coordinator
        context.coordinator.recognize = { image, _ in
            XCTAssertEqual(image.width, 48)
            XCTAssertEqual(image.height, 24)
            return [TextRegion(text: "From pin", boundingBox: .zero, confidence: 1)]
        }
        let pasteboard = try context.imagePasteboard()
        defer { pasteboard.releaseGlobally() }
        let existing = Set(NSApp.windows.map(ObjectIdentifier.init))
        capture.pinFromClipboard(pasteboard: pasteboard)
        await capture.waitForClipboardTasksForTesting()
        let pin = try XCTUnwrap(NSApp.windows.first {
            $0 is PinnedScreenshotWindow && !existing.contains(ObjectIdentifier($0))
        })
        defer { pin.close() }
        let menu = try XCTUnwrap(pin.contentView?.menu)
        let item = try XCTUnwrap(menu.item(withTitle: String(localized: "Extract Text")))
        menu.performActionForItem(at: menu.index(of: item))

        let window = try XCTUnwrap(context.coordinator.window)
        try await waitUntil { window.firstResponder is NSTextView }
        XCTAssertEqual(window.screen, pin.screen)
        XCTAssertTrue(pin.isVisible)
        XCTAssertEqual((window.firstResponder as? NSTextView)?.string, "From pin")
        XCTAssertTrue(context.copies.isEmpty)
    }

    func testEditorExtractsTextFromTheRenderedImageWithoutLosingEdits() async throws {
        let context = try Context()
        defer { context.cleanUp() }
        let capture = CaptureCoordinator(settings: context.settings)
        capture.ocrCoordinator = context.coordinator
        context.coordinator.recognize = { image, _ in
            let pixels = NSBitmapImageRep(cgImage: image)
            let center = try XCTUnwrap(pixels.colorAt(x: image.width / 2, y: image.height / 2)?.usingColorSpace(.sRGB))
            XCTAssertGreaterThan(center.redComponent, center.greenComponent)
            XCTAssertEqual(center.alphaComponent, 1)
            return [TextRegion(text: "From editor", boundingBox: .zero, confidence: 1)]
        }
        let pasteboard = try context.imagePasteboard()
        defer { pasteboard.releaseGlobally() }
        capture.editClipboardImage(pasteboard: pasteboard)
        await capture.waitForClipboardTasksForTesting()
        let editor = try XCTUnwrap(capture.annotationWindow)
        defer { editor.close() }
        editor.document.addObject(RectangleObject(
            rect: CGRect(x: 2, y: 2, width: 44, height: 20),
            style: StrokeStyle(color: .red, filled: true)
        ))

        try await press(String(localized: "Extract Text"), in: editor)
        try await waitUntil { context.coordinator.window?.firstResponder is NSTextView }

        let window = try XCTUnwrap(context.coordinator.window)
        XCTAssertEqual(window.screen, editor.screen)
        XCTAssertTrue(editor.isVisible)
        XCTAssertTrue(editor.document.hasUnsavedChanges)
        XCTAssertEqual((window.firstResponder as? NSTextView)?.string, "From editor")
        XCTAssertTrue(context.copies.isEmpty)
    }

    private func selectArea(in context: Context) async throws {
        let existing = Set(NSApp.windows.map(ObjectIdentifier.init))
        context.coordinator.startAreaOCR()
        func overlay() -> CaptureOverlayWindow? {
            NSApp.windows.compactMap { $0 as? CaptureOverlayWindow }.first {
                !existing.contains(ObjectIdentifier($0)) && $0.isVisible && $0.screen == context.screen
            }
        }
        try await waitUntil { overlay() != nil }
        let selection = try XCTUnwrap(overlay())
        selection.onAreaSelected?(CGRect(x: 10, y: 20, width: 80, height: 40), context.screen)
        XCTAssertFalse(selection.isVisible)
    }

    private func press(_ label: String, in window: NSWindow) async throws {
        func findButton(_ element: AnyObject) -> AnyObject? {
            if element.accessibilityRole?() == .button, element.accessibilityLabel?() == label { return element }
            for child in element.accessibilityChildren?() ?? [] {
                if let match = findButton(child as AnyObject) { return match }
            }
            return nil
        }
        try await waitUntil { findButton(window) != nil }
        let button = try XCTUnwrap(findButton(window), "Missing button \(label)")
        XCTAssertTrue(button.accessibilityPerformPress?() == true)
    }

    private func key(
        _ characters: String, code: UInt16, modifiers: NSEvent.ModifierFlags = [], window: NSWindow
    ) throws -> NSEvent {
        try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0,
            windowNumber: window.windowNumber, context: nil, characters: characters,
            charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code
        ))
    }

    @MainActor
    private final class Context {
        let suite = "OCRSessionTests.\(UUID().uuidString)"
        let settings: AppSettings
        let coordinator: OCRCoordinator
        let screen: NSScreen
        let image: CGImage
        var copies: [String] = []

        init() throws {
            screen = try XCTUnwrap(NSScreen.main ?? NSScreen.screens.first)
            let bitmap = try XCTUnwrap(CGContext(
                data: nil, width: 48, height: 24, bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ))
            image = try XCTUnwrap(bitmap.makeImage())
            settings = AppSettings(defaults: try XCTUnwrap(UserDefaults(suiteName: suite)))
            settings.ocrOnboardingShown = true
            coordinator = OCRCoordinator(settings: settings)
            coordinator.writeClipboard = { [weak self] text in
                self?.copies.append(text)
                return true
            }
        }

        func imagePasteboard() throws -> NSPasteboard {
            let png = try XCTUnwrap(NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]))
            let pasteboard = NSPasteboard.withUniqueName()
            pasteboard.setData(png, forType: .png)
            return pasteboard
        }

        func cleanUp() {
            coordinator.window?.close()
            coordinator.toastWindow?.orderOut(nil)
            UserDefaults.standard.removePersistentDomain(forName: suite)
        }
    }

    private func waitUntil(_ condition: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        while !condition() {
            guard ContinuousClock.now < deadline else {
                XCTFail("Timed out waiting for the OCR window", file: file, line: line)
                return
            }
            try await Task.sleep(for: .milliseconds(10))
        }
    }
}
