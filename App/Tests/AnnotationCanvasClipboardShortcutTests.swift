import AnnotationKit
import AppKit
import SharedKit
import XCTest

@testable import Capso

@MainActor
final class AnnotationCanvasClipboardShortcutTests: XCTestCase {
    func testCommandCopyPasteAndDuplicateUseTheSharedAnnotationClipboard() throws {
        let clipboard = AnnotationClipboard()

        let sourceDocument = AnnotationDocument(imageSize: CGSize(width: 400, height: 300))
        let source = RectangleObject(rect: CGRect(x: 20, y: 30, width: 80, height: 50))
        sourceDocument.addObject(source)

        let sourceCanvas = AnnotationCanvasNSView(frame: CGRect(x: 0, y: 0, width: 400, height: 300))
        sourceCanvas.document = sourceDocument
        sourceCanvas.annotationClipboard = clipboard
        sourceCanvas.keyDown(with: try commandEvent(character: "c", keyCode: 8))

        let destinationDocument = AnnotationDocument(imageSize: CGSize(width: 400, height: 300))
        let destinationCanvas = AnnotationCanvasNSView(frame: CGRect(x: 0, y: 0, width: 800, height: 600))
        destinationCanvas.document = destinationDocument
        destinationCanvas.annotationClipboard = clipboard
        destinationCanvas.zoomScale = 2

        destinationCanvas.keyDown(with: try commandEvent(character: "v", keyCode: 9))
        let pasted = try XCTUnwrap(destinationDocument.objects.first as? RectangleObject)
        XCTAssertEqual(pasted.rect, CGRect(x: 26, y: 36, width: 80, height: 50))

        destinationCanvas.keyDown(with: try commandEvent(character: "d", keyCode: 2))
        let duplicate = try XCTUnwrap(destinationDocument.objects.last as? RectangleObject)
        XCTAssertEqual(duplicate.rect, CGRect(x: 32, y: 42, width: 80, height: 50))
        XCTAssertEqual(destinationDocument.selectedObjectID, duplicate.id)
    }

    func testCommandZUndoesAndShiftCommandZRedoes() throws {
        let document = AnnotationDocument(imageSize: CGSize(width: 400, height: 300))
        document.addObject(RectangleObject(rect: CGRect(x: 20, y: 30, width: 80, height: 50)))
        let canvas = AnnotationCanvasNSView(frame: CGRect(x: 0, y: 0, width: 400, height: 300))
        canvas.document = document
        var changes = 0
        canvas.onDocumentChanged = { changes += 1 }

        XCTAssertTrue(canvas.performAnnotationClipboardShortcut(
            with: try commandEvent(character: "z", keyCode: 6)
        ))
        XCTAssertTrue(document.objects.isEmpty)

        XCTAssertTrue(canvas.performAnnotationClipboardShortcut(
            with: try commandEvent(character: "Z", keyCode: 6, modifiers: [.command, .shift])
        ))
        XCTAssertEqual(document.objects.count, 1)
        XCTAssertEqual(changes, 2)
    }

    func testCommandCReturnsFalseWhenNothingIsSelected() throws {
        let document = AnnotationDocument(imageSize: CGSize(width: 400, height: 300))
        let canvas = AnnotationCanvasNSView(frame: CGRect(x: 0, y: 0, width: 400, height: 300))
        canvas.document = document
        canvas.annotationClipboard = AnnotationClipboard()

        let event = try commandEvent(character: "c", keyCode: 8)
        XCTAssertFalse(canvas.performAnnotationClipboardShortcut(with: event))
    }

    func testCommandCReturnsTrueWhenSelectionIsCopied() throws {
        let document = AnnotationDocument(imageSize: CGSize(width: 400, height: 300))
        document.addObject(RectangleObject(rect: CGRect(x: 20, y: 30, width: 80, height: 50)))
        let canvas = AnnotationCanvasNSView(frame: CGRect(x: 0, y: 0, width: 400, height: 300))
        canvas.document = document
        canvas.annotationClipboard = AnnotationClipboard()

        let event = try commandEvent(character: "c", keyCode: 8)
        XCTAssertTrue(canvas.performAnnotationClipboardShortcut(with: event))
    }

    func testFullEditorDispatchesCommandCToTheCanvasSelection() throws {
        let clipboard = AnnotationClipboard()
        var copiedRenderedImage = false
        let window = AnnotationEditorWindow(
            image: try makeImage(),
            screenshotOutput: ScreenshotOutputOptions(format: .png, quality: 0.85),
            screenshotFilenameTemplate: "Screenshot",
            onSave: { _ in true },
            onCopy: { _ in copiedRenderedImage = true },
            onPin: { _, _ in },
            onClose: {}
        )
        defer { window.close() }

        let source = RectangleObject(rect: CGRect(x: 20, y: 30, width: 80, height: 50))
        window.document.addObject(source)
        window.show()
        window.contentView?.layoutSubtreeIfNeeded()

        let canvas = try XCTUnwrap(firstSubview(of: AnnotationCanvasNSView.self, in: window.contentView))
        canvas.annotationClipboard = clipboard
        let focusView = ShortcutFocusView()
        window.contentView?.addSubview(focusView)
        XCTAssertTrue(window.makeFirstResponder(focusView))

        let event = try commandEvent(character: "c", keyCode: 8, windowNumber: window.windowNumber)
        window.sendEvent(event)

        XCTAssertFalse(copiedRenderedImage)
        let destination = AnnotationDocument(imageSize: CGSize(width: 400, height: 300))
        XCTAssertTrue(clipboard.paste(into: destination, offset: .zero))
        let pasted = try XCTUnwrap(destination.objects.first as? RectangleObject)
        XCTAssertEqual(pasted.rect, source.rect)
    }

    func testInlineEditorDispatchesCommandCToTheCanvasSelection() throws {
        let screen = try XCTUnwrap(NSScreen.main)
        let clipboard = AnnotationClipboard()
        var copiedRenderedImage = false
        let window = InlineAnnotationEditorWindow(
            image: try makeImage(),
            screen: screen,
            screenLocalRect: CGRect(x: 100, y: 100, width: 400, height: 300),
            onSave: { _ in },
            onCopy: { _ in copiedRenderedImage = true },
            onPin: { _, _ in },
            onClose: {}
        )
        defer { window.close() }

        let source = RectangleObject(rect: CGRect(x: 20, y: 30, width: 80, height: 50))
        window.document.addObject(source)
        window.show()
        window.contentView?.layoutSubtreeIfNeeded()

        let canvas = try XCTUnwrap(firstSubview(of: AnnotationCanvasNSView.self, in: window.contentView))
        canvas.annotationClipboard = clipboard
        let focusView = ShortcutFocusView()
        window.contentView?.addSubview(focusView)
        XCTAssertTrue(window.makeFirstResponder(focusView))

        let event = try commandEvent(character: "c", keyCode: 8, windowNumber: window.windowNumber)
        window.sendEvent(event)

        XCTAssertFalse(copiedRenderedImage)
        let destination = AnnotationDocument(imageSize: CGSize(width: 400, height: 300))
        XCTAssertTrue(clipboard.paste(into: destination, offset: .zero))
        let pasted = try XCTUnwrap(destination.objects.first as? RectangleObject)
        XCTAssertEqual(pasted.rect, source.rect)
    }

    /// Issue #236: with no annotation object selected, ⌘C in the full editor
    /// must fall back to copy-image-and-close instead of doing nothing.
    func testFullEditorCommandCFallsBackToCopyRenderedImageWhenNothingIsSelected() throws {
        let copied = expectation(description: "Full editor image copied with ⌘C")
        let window = AnnotationEditorWindow(
            image: try makeImage(),
            screenshotOutput: ScreenshotOutputOptions(format: .png, quality: 0.85),
            screenshotFilenameTemplate: "Screenshot",
            onSave: { _ in true },
            onCopy: { _ in copied.fulfill() },
            onPin: { _, _ in },
            onClose: {}
        )
        defer { window.close() }

        window.show()
        window.contentView?.layoutSubtreeIfNeeded()
        window.sendEvent(try commandEvent(character: "c", keyCode: 8, windowNumber: window.windowNumber))

        wait(for: [copied], timeout: 1)
    }

    func testInlineEditorCommandCFallsBackToCopyRenderedImageWhenNothingIsSelected() throws {
        let screen = try XCTUnwrap(NSScreen.main)
        let copied = expectation(description: "Inline editor image copied with ⌘C")
        let window = InlineAnnotationEditorWindow(
            image: try makeImage(),
            screen: screen,
            screenLocalRect: CGRect(x: 100, y: 100, width: 400, height: 300),
            onSave: { _ in },
            onCopy: { _ in copied.fulfill() },
            onPin: { _, _ in },
            onClose: {}
        )
        defer { window.close() }

        window.show()
        window.contentView?.layoutSubtreeIfNeeded()
        window.sendEvent(try commandEvent(character: "c", keyCode: 8, windowNumber: window.windowNumber))

        wait(for: [copied], timeout: 1)
    }

    /// ⌘C must not copy-and-close out from under a focused text responder —
    /// the keystroke belongs to the text being edited.
    func testFullEditorCommandCDoesNotCopyTheImageWhileATextResponderHasFocus() throws {
        let copied = expectation(description: "Image must not be copied while editing text")
        copied.isInverted = true
        let window = AnnotationEditorWindow(
            image: try makeImage(),
            screenshotOutput: ScreenshotOutputOptions(format: .png, quality: 0.85),
            screenshotFilenameTemplate: "Screenshot",
            onSave: { _ in true },
            onCopy: { _ in copied.fulfill() },
            onPin: { _, _ in },
            onClose: {}
        )
        defer { window.close() }

        window.show()
        window.contentView?.layoutSubtreeIfNeeded()

        let textView = NSTextView()
        window.contentView?.addSubview(textView)
        XCTAssertTrue(window.makeFirstResponder(textView))

        window.sendEvent(try commandEvent(character: "c", keyCode: 8, windowNumber: window.windowNumber))

        wait(for: [copied], timeout: 0.5)
    }

    func testFullEditorReturnCopiesTheRenderedImage() throws {
        let copied = expectation(description: "Full editor image copied with Return")
        let window = AnnotationEditorWindow(
            image: try makeImage(),
            screenshotOutput: ScreenshotOutputOptions(format: .png, quality: 0.85),
            screenshotFilenameTemplate: "Screenshot",
            onSave: { _ in true },
            onCopy: { _ in copied.fulfill() },
            onPin: { _, _ in },
            onClose: {}
        )
        defer { window.close() }

        window.show()
        window.contentView?.layoutSubtreeIfNeeded()
        window.sendEvent(try returnEvent(windowNumber: window.windowNumber))

        wait(for: [copied], timeout: 1)
    }

    func testInlineEditorReturnCopiesTheRenderedImage() throws {
        let screen = try XCTUnwrap(NSScreen.main)
        let copied = expectation(description: "Inline editor image copied with Return")
        let window = InlineAnnotationEditorWindow(
            image: try makeImage(),
            screen: screen,
            screenLocalRect: CGRect(x: 100, y: 100, width: 400, height: 300),
            onSave: { _ in },
            onCopy: { _ in copied.fulfill() },
            onPin: { _, _ in },
            onClose: {}
        )
        defer { window.close() }

        window.show()
        window.contentView?.layoutSubtreeIfNeeded()
        window.sendEvent(try returnEvent(windowNumber: window.windowNumber))

        wait(for: [copied], timeout: 1)
    }

    func testCommandZWhileTypingUndoesTheTextInsteadOfAnAnnotation() throws {
        let window = AnnotationEditorWindow(
            image: try makeImage(),
            screenshotOutput: ScreenshotOutputOptions(format: .png, quality: 0.85),
            screenshotFilenameTemplate: "Screenshot",
            onSave: { _ in true },
            onCopy: { _ in },
            onPin: { _, _ in },
            onClose: {}
        )
        defer { window.close() }

        window.document.addObject(RectangleObject(rect: CGRect(x: 100, y: 120, width: 60, height: 50)))
        window.show()
        window.contentView?.layoutSubtreeIfNeeded()

        let textView = NSTextView(frame: CGRect(x: 0, y: 0, width: 100, height: 30))
        textView.allowsUndo = true
        window.contentView?.addSubview(textView)
        XCTAssertTrue(window.makeFirstResponder(textView))
        textView.insertText("hello", replacementRange: NSRange(location: 0, length: 0))

        let event = try commandEvent(character: "z", keyCode: 6, windowNumber: window.windowNumber)
        XCTAssertTrue(window.performKeyEquivalent(with: event))

        XCTAssertEqual(textView.string, "")
        XCTAssertEqual(window.document.objects.count, 1)
    }

    func testTextResponderKeepsNativeCommandCopyInsteadOfCopyingAnAnnotation() throws {
        let clipboard = AnnotationClipboard()
        let clipboardDocument = AnnotationDocument(imageSize: CGSize(width: 400, height: 300))
        let clipboardSource = RectangleObject(rect: CGRect(x: 10, y: 20, width: 30, height: 40))
        clipboardDocument.addObject(clipboardSource)
        XCTAssertTrue(clipboard.copySelection(from: clipboardDocument))

        let window = AnnotationEditorWindow(
            image: try makeImage(),
            screenshotOutput: ScreenshotOutputOptions(format: .png, quality: 0.85),
            screenshotFilenameTemplate: "Screenshot",
            onSave: { _ in true },
            onCopy: { _ in },
            onPin: { _, _ in },
            onClose: {}
        )
        defer { window.close() }

        window.document.addObject(RectangleObject(rect: CGRect(x: 100, y: 120, width: 60, height: 50)))
        window.show()
        window.contentView?.layoutSubtreeIfNeeded()

        let canvas = try XCTUnwrap(firstSubview(of: AnnotationCanvasNSView.self, in: window.contentView))
        canvas.annotationClipboard = clipboard
        let textView = NSTextView()
        window.contentView?.addSubview(textView)
        XCTAssertTrue(window.makeFirstResponder(textView))

        let event = try commandEvent(character: "c", keyCode: 8, windowNumber: window.windowNumber)
        XCTAssertFalse(window.routeAnnotationClipboardShortcutToCanvas(event))

        let destination = AnnotationDocument(imageSize: CGSize(width: 400, height: 300))
        XCTAssertTrue(clipboard.paste(into: destination, offset: .zero))
        let pasted = try XCTUnwrap(destination.objects.first as? RectangleObject)
        XCTAssertEqual(pasted.rect, clipboardSource.rect)
    }

    func testAllInOneSessionRenderImagePreventsReentrancyAndSuppressesCallbackAfterInvalidate() throws {
        let image = try makeImage()

        // Rapid double invocation should only deliver one rendered callback.
        let session = AllInOneAnnotationSession(sourceImage: image, displayScale: 1)
        let firstDone = expectation(description: "First render completes")
        var callCount = 0
        session.renderImage { rendered in
            XCTAssertNotNil(rendered)
            callCount += 1
            firstDone.fulfill()
        }
        session.renderImage { _ in
            callCount += 1
        }
        wait(for: [firstDone], timeout: 1)
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertEqual(callCount, 1)

        // Closing/invalidating mid-render must suppress completion completely (even nil).
        let cancelledSession = AllInOneAnnotationSession(sourceImage: image, displayScale: 1)
        let shouldNotFire = expectation(description: "Invalidated session must not invoke completion")
        shouldNotFire.isInverted = true
        cancelledSession.renderImage { _ in
            shouldNotFire.fulfill()
        }
        cancelledSession.invalidate()
        wait(for: [shouldNotFire], timeout: 0.25)
    }

    func testFullEditorClosingWindowMidExportCancelsCopyCallback() throws {
        let shouldNotCopy = expectation(description: "Closed full editor must not invoke onCopy")
        shouldNotCopy.isInverted = true
        let window = AnnotationEditorWindow(
            image: try makeImage(),
            screenshotOutput: ScreenshotOutputOptions(format: .png, quality: 0.85),
            screenshotFilenameTemplate: "Screenshot",
            onSave: { _ in true },
            onCopy: { _ in shouldNotCopy.fulfill() },
            onPin: { _, _ in },
            onClose: {}
        )

        window.show()
        window.contentView?.layoutSubtreeIfNeeded()
        window.sendEvent(try commandEvent(character: "c", keyCode: 8, windowNumber: window.windowNumber))
        window.close()

        wait(for: [shouldNotCopy], timeout: 0.3)
    }

    func testFullEditorRapidDoubleCommandCOnlyCopiesOnce() throws {
        let copied = expectation(description: "Full editor copies once")
        copied.assertForOverFulfill = true
        let window = AnnotationEditorWindow(
            image: try makeImage(),
            screenshotOutput: ScreenshotOutputOptions(format: .png, quality: 0.85),
            screenshotFilenameTemplate: "Screenshot",
            onSave: { _ in true },
            onCopy: { _ in copied.fulfill() },
            onPin: { _, _ in },
            onClose: {}
        )
        defer { window.close() }

        window.show()
        window.contentView?.layoutSubtreeIfNeeded()
        let event = try commandEvent(character: "c", keyCode: 8, windowNumber: window.windowNumber)
        window.sendEvent(event)
        window.sendEvent(event)

        wait(for: [copied], timeout: 1)
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
    }

    func testInlineEditorClosingWindowMidExportCancelsCopyCallback() throws {
        let screen = try XCTUnwrap(NSScreen.main)
        let shouldNotCopy = expectation(description: "Closed inline editor must not invoke onCopy")
        shouldNotCopy.isInverted = true
        let window = InlineAnnotationEditorWindow(
            image: try makeImage(),
            screen: screen,
            screenLocalRect: CGRect(x: 100, y: 100, width: 400, height: 300),
            onSave: { _ in },
            onCopy: { _ in shouldNotCopy.fulfill() },
            onPin: { _, _ in },
            onClose: {}
        )

        window.show()
        window.contentView?.layoutSubtreeIfNeeded()
        window.sendEvent(try commandEvent(character: "c", keyCode: 8, windowNumber: window.windowNumber))
        window.close()

        wait(for: [shouldNotCopy], timeout: 0.3)
    }

    func testInlineEditorRapidDoubleCommandCOnlyCopiesOnce() throws {
        let screen = try XCTUnwrap(NSScreen.main)
        let copied = expectation(description: "Inline editor copies once")
        copied.assertForOverFulfill = true
        let window = InlineAnnotationEditorWindow(
            image: try makeImage(),
            screen: screen,
            screenLocalRect: CGRect(x: 100, y: 100, width: 400, height: 300),
            onSave: { _ in },
            onCopy: { _ in copied.fulfill() },
            onPin: { _, _ in },
            onClose: {}
        )
        defer { window.close() }

        window.show()
        window.contentView?.layoutSubtreeIfNeeded()
        let event = try commandEvent(character: "c", keyCode: 8, windowNumber: window.windowNumber)
        window.sendEvent(event)
        window.sendEvent(event)

        wait(for: [copied], timeout: 1)
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
    }

    func testSharedAnnotationExportControllerPreventsReentrancyCancelsAndDropsNilOnRendered() throws {
        let image = try makeImage()

        // 1. Single-flight reentrancy guard + normal completion.
        let controller = AnnotationExportController()
        let firstDone = expectation(description: "Shared controller completes once")
        var completions = 0
        controller.export(
            beforeCommit: {},
            makeSnapshot: { image },
            render: { $0 },
            onRendered: { rendered in
                XCTAssertTrue(rendered === image)
                completions += 1
                firstDone.fulfill()
            }
        )
        XCTAssertTrue(controller.isExporting)
        controller.export(
            beforeCommit: {},
            makeSnapshot: { image },
            render: { $0 },
            onRendered: { _ in
                completions += 1
            }
        )
        wait(for: [firstDone], timeout: 1)
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertEqual(completions, 1)
        XCTAssertFalse(controller.isExporting)

        // 2. Non-optional `onRendered` drops nil results without unannotated fallback.
        let shouldNotDeliverNil = expectation(description: "onRendered must not fire when render returns nil")
        shouldNotDeliverNil.isInverted = true
        controller.export(
            beforeCommit: {},
            makeSnapshot: { image },
            render: { _ in nil },
            onRendered: { _ in shouldNotDeliverNil.fulfill() }
        )
        wait(for: [shouldNotDeliverNil], timeout: 0.2)
        XCTAssertFalse(controller.isExporting)

        // 3. Optional `completion` delivers nil when active, but suppresses all callbacks after invalidate().
        let nilDelivered = expectation(description: "Optional completion receives nil when active")
        controller.export(
            beforeCommit: {},
            makeSnapshot: { image },
            render: { _ in nil },
            completion: { rendered in
                XCTAssertNil(rendered)
                nilDelivered.fulfill()
            }
        )
        wait(for: [nilDelivered], timeout: 1)

        let cancelledCallback = expectation(description: "Invalidated controller suppresses completion")
        cancelledCallback.isInverted = true
        controller.export(
            beforeCommit: {},
            makeSnapshot: { image },
            render: { $0 },
            completion: { _ in cancelledCallback.fulfill() }
        )
        controller.invalidate()
        XCTAssertTrue(controller.isClosed)
        XCTAssertFalse(controller.isExporting)
        wait(for: [cancelledCallback], timeout: 0.2)
    }

    func testExportControllerDiscardsStaleRenderWhenEditsOccurDuringExportAndAllowsRetry() throws {
        let controller = AnnotationExportController()
        let image = try makeImage()
        let enteredRender = DispatchSemaphore(value: 0)
        let releaseRender = DispatchSemaphore(value: 0)
        var revision = 1

        let staleCallback = expectation(description: "Stale render must not complete after intervening edit")
        staleCallback.isInverted = true

        controller.export(
            beforeCommit: {},
            makeSnapshot: { image },
            captureEditGuard: {
                let snapshotRevision = revision
                return { revision == snapshotRevision }
            },
            render: { snapshot in
                enteredRender.signal()
                _ = releaseRender.wait(timeout: .now() + 2)
                return snapshot
            },
            onRendered: { _ in
                staleCallback.fulfill()
            }
        )

        let waitDone = expectation(description: "Detached render started")
        DispatchQueue.global(qos: .userInitiated).async {
            if enteredRender.wait(timeout: .now() + 2) == .success {
                waitDone.fulfill()
            }
        }
        wait(for: [waitDone], timeout: 3.0)

        // Simulate an edit arriving while rendering was suspended.
        revision += 1
        releaseRender.signal()

        wait(for: [staleCallback], timeout: 0.3)
        XCTAssertFalse(controller.isExporting)

        // A subsequent export with no intervening edit succeeds normally.
        let retryDone = expectation(description: "Retry export completes after revision stabilizes")
        controller.export(
            beforeCommit: {},
            makeSnapshot: { image },
            captureEditGuard: {
                let snapshotRevision = revision
                return { revision == snapshotRevision }
            },
            render: { $0 },
            onRendered: { _ in retryDone.fulfill() }
        )
        wait(for: [retryDone], timeout: 2.0)
        XCTAssertFalse(controller.isExporting)
    }

    func testAnnotationCanvasIgnoresMouseAndKeyMutationsWhileInteractionDisabled() throws {
        let image = try makeImage()
        let document = AnnotationDocument(imageSize: CGSize(width: image.width, height: image.height))
        let existing = RectangleObject(
            rect: CGRect(x: 20, y: 20, width: 80, height: 60),
            style: AnnotationKit.StrokeStyle(color: .red, lineWidth: 3)
        )
        document.addObject(existing)
        document.selectObject(id: existing.id)

        let canvas = AnnotationCanvasNSView(frame: CGRect(x: 0, y: 0, width: 400, height: 300))
        canvas.document = document
        canvas.sourceImage = image
        canvas.currentTool = .rectangle
        canvas.isInteractionDisabled = true

        // Delete key should be ignored while interaction is disabled.
        let deleteEvent = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [],
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            characters: "\u{7F}",
            charactersIgnoringModifiers: "\u{7F}",
            isARepeat: false,
            keyCode: 51
        ))
        canvas.keyDown(with: deleteEvent)
        XCTAssertEqual(document.objects.count, 1)

        // Mouse drag creation should be ignored while interaction is disabled.
        let downEvent = try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseDown,
            location: CGPoint(x: 150, y: 150),
            modifierFlags: [],
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            eventNumber: 0,
            clickCount: 1,
            pressure: 1
        ))
        let dragEvent = try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseDragged,
            location: CGPoint(x: 240, y: 220),
            modifierFlags: [],
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            eventNumber: 0,
            clickCount: 1,
            pressure: 1
        ))
        let upEvent = try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseUp,
            location: CGPoint(x: 240, y: 220),
            modifierFlags: [],
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            eventNumber: 0,
            clickCount: 1,
            pressure: 1
        ))
        canvas.mouseDown(with: downEvent)
        canvas.mouseDragged(with: dragEvent)
        canvas.mouseUp(with: upEvent)
        XCTAssertEqual(document.objects.count, 1)

        // Once re-enabled, delete key removes the selected object as expected.
        canvas.isInteractionDisabled = false
        canvas.keyDown(with: deleteEvent)
        XCTAssertEqual(document.objects.count, 0)
    }

    private func makeImage() throws -> CGImage {
        let context = try XCTUnwrap(CGContext(
            data: nil,
            width: 400,
            height: 300,
            bitsPerComponent: 8,
            bytesPerRow: 400 * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        return try XCTUnwrap(context.makeImage())
    }

    private func firstSubview<T: NSView>(of type: T.Type, in root: NSView?) -> T? {
        guard let root else { return nil }
        if let match = root as? T { return match }
        for subview in root.subviews {
            if let match = firstSubview(of: type, in: subview) {
                return match
            }
        }
        return nil
    }

    private func commandEvent(
        character: String,
        keyCode: UInt16,
        modifiers: NSEvent.ModifierFlags = .command,
        windowNumber: Int = 0
    ) throws -> NSEvent {
        try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: modifiers,
            timestamp: 0,
            windowNumber: windowNumber,
            context: nil,
            characters: character,
            charactersIgnoringModifiers: character,
            isARepeat: false,
            keyCode: keyCode
        ))
    }

    private func returnEvent(windowNumber: Int) throws -> NSEvent {
        try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [],
            timestamp: 0,
            windowNumber: windowNumber,
            context: nil,
            characters: "\r",
            charactersIgnoringModifiers: "\r",
            isARepeat: false,
            keyCode: 36
        ))
    }
}

@MainActor
private final class ShortcutFocusView: NSView {
    override var acceptsFirstResponder: Bool { true }
}
