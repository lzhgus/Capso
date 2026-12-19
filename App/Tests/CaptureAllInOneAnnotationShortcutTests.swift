import AppKit
import AnnotationKit
import CaptureKit
import HistoryKit
import SharedKit
import XCTest

@testable import Capso

@MainActor
final class CaptureAllInOneAnnotationShortcutTests: XCTestCase {
    func testCommandShiftCCopiesTheRenderedAnnotationImage() throws {
        let screen = try XCTUnwrap(NSScreen.main)
        let frozenImage = try makeImage(size: screen.frame.size)
        let toolbar = CaptureAllInOneToolbarWindow(
            selectionRect: CGRect(x: 100, y: 100, width: 240, height: 160),
            screen: screen,
            presets: [.freeform],
            activePreset: .freeform,
            frozenImage: frozenImage
        )
        defer { toolbar.close() }

        let copied = expectation(description: "Rendered annotation image copied")
        toolbar.onCopyRendered = { _, _ in copied.fulfill() }
        toolbar.show()

        let event = try commandEvent(
            character: "c",
            keyCode: 8,
            modifiers: [.command, .shift],
            windowNumber: try XCTUnwrap(NSApp.keyWindow).windowNumber
        )
        NSApp.sendEvent(event)

        wait(for: [copied], timeout: 1)
    }

    func testCommandCFallsBackToCopyRenderedImageWhenNoAnnotationIsSelected() throws {
        let screen = try XCTUnwrap(NSScreen.main)
        let toolbar = CaptureAllInOneToolbarWindow(
            selectionRect: CGRect(x: 100, y: 100, width: 240, height: 160),
            screen: screen,
            presets: [.freeform],
            activePreset: .freeform,
            frozenImage: try makeImage(size: screen.frame.size)
        )
        defer { toolbar.close() }

        // Frozen All-in-One always has an annotation overlay, but with no
        // object selected ⌘C should fall back to copy-image-and-close (Issue #237).
        let copied = expectation(description: "Rendered annotation image copied with ⌘C fallback")
        toolbar.onCopyRendered = { _, _ in copied.fulfill() }
        toolbar.show()

        let event = try commandEvent(
            character: "c",
            keyCode: 8,
            modifiers: .command,
            windowNumber: NSApp.keyWindow?.windowNumber ?? 0
        )
        NSApp.sendEvent(event)

        wait(for: [copied], timeout: 1)
    }

    func testCommandCCopiesSelectedAnnotationObjectFromFrozenOverlay() throws {
        let screen = try XCTUnwrap(NSScreen.main)
        let overlay = CaptureAllInOneAnnotationOverlay(screen: screen)
        defer { overlay.close() }
        overlay.show(
            sourceImage: try makeImage(size: CGSize(width: 240, height: 160)),
            selectionRect: CGRect(x: 100, y: 100, width: 240, height: 160)
        )

        let document = try XCTUnwrap(overlay.annotationDocument)
        let source = RectangleObject(rect: CGRect(x: 20, y: 30, width: 80, height: 50))
        document.addObject(source)

        let event = try commandEvent(
            character: "c",
            keyCode: 8,
            modifiers: .command,
            windowNumber: NSApp.keyWindow?.windowNumber ?? 0
        )
        // Selected object → consume ⌘C as annotation clipboard (no image fallback).
        XCTAssertTrue(overlay.performAnnotationClipboardShortcut(with: event))

        let destination = AnnotationDocument(imageSize: CGSize(width: 400, height: 300))
        XCTAssertTrue(AnnotationClipboard.shared.paste(into: destination, offset: .zero))
        let pasted = try XCTUnwrap(destination.objects.first as? RectangleObject)
        XCTAssertEqual(pasted.rect, source.rect)
    }

    func testCommandCReturnsFalseFromFrozenOverlayWhenNothingIsSelected() throws {
        let screen = try XCTUnwrap(NSScreen.main)
        let overlay = CaptureAllInOneAnnotationOverlay(screen: screen)
        defer { overlay.close() }
        overlay.show(
            sourceImage: try makeImage(size: CGSize(width: 240, height: 160)),
            selectionRect: CGRect(x: 100, y: 100, width: 240, height: 160)
        )

        let event = try commandEvent(
            character: "c",
            keyCode: 8,
            modifiers: .command,
            windowNumber: NSApp.keyWindow?.windowNumber ?? 0
        )
        // No selection → do not consume; toolbar falls back to copy-image-and-close.
        XCTAssertFalse(overlay.performAnnotationClipboardShortcut(with: event))
    }

    func testCommandCStillCopiesASelectionWithoutAnAnnotationOverlay() throws {
        let screen = try XCTUnwrap(NSScreen.main)
        let toolbar = CaptureAllInOneToolbarWindow(
            selectionRect: CGRect(x: 100, y: 100, width: 240, height: 160),
            screen: screen,
            presets: [.freeform],
            activePreset: .freeform
        )
        defer { toolbar.close() }

        let copied = expectation(description: "Live selection copied")
        toolbar.onCopy = { _ in copied.fulfill() }
        toolbar.show()

        let event = try commandEvent(
            character: "c",
            keyCode: 8,
            modifiers: .command,
            windowNumber: NSApp.keyWindow?.windowNumber ?? 0
        )
        NSApp.sendEvent(event)

        wait(for: [copied], timeout: 1)
    }

    func testReturnCopiesTheRenderedAnnotationImage() throws {
        let screen = try XCTUnwrap(NSScreen.main)
        let toolbar = CaptureAllInOneToolbarWindow(
            selectionRect: CGRect(x: 100, y: 100, width: 240, height: 160),
            screen: screen,
            presets: [.freeform],
            activePreset: .freeform,
            frozenImage: try makeImage(size: screen.frame.size)
        )
        defer { toolbar.close() }

        let copied = expectation(description: "Rendered annotation image copied with Return")
        toolbar.onCopyRendered = { _, _ in copied.fulfill() }
        toolbar.show()

        let event = try commandEvent(
            character: "\r",
            keyCode: 36,
            modifiers: [],
            windowNumber: NSApp.keyWindow?.windowNumber ?? 0
        )
        NSApp.sendEvent(event)

        wait(for: [copied], timeout: 1)
    }

    func testFrozenOverlayRoutesCommandDToTheAnnotationCanvas() throws {
        let screen = try XCTUnwrap(NSScreen.main)
        let overlay = CaptureAllInOneAnnotationOverlay(screen: screen)
        defer { overlay.close() }
        overlay.show(
            sourceImage: try makeImage(size: CGSize(width: 240, height: 160)),
            selectionRect: CGRect(x: 100, y: 100, width: 240, height: 160)
        )

        let document = try XCTUnwrap(overlay.annotationDocument)
        let source = RectangleObject(rect: CGRect(x: 20, y: 30, width: 80, height: 50))
        document.addObject(source)

        let event = try commandEvent(
            character: "d",
            keyCode: 2,
            modifiers: .command,
            windowNumber: NSApp.keyWindow?.windowNumber ?? 0
        )
        XCTAssertTrue(overlay.performAnnotationClipboardShortcut(with: event))

        let duplicate = try XCTUnwrap(document.objects.last as? RectangleObject)
        XCTAssertEqual(duplicate.rect, CGRect(x: 32, y: 42, width: 80, height: 50))
        XCTAssertEqual(document.selectedObjectID, duplicate.id)

        document.undo()
        XCTAssertEqual(document.objects.count, 1)
    }

    func testReturnDoesNothingWithoutAnAnnotationOverlay() throws {
        let screen = try XCTUnwrap(NSScreen.main)
        let toolbar = CaptureAllInOneToolbarWindow(
            selectionRect: CGRect(x: 100, y: 100, width: 240, height: 160),
            screen: screen,
            presets: [.freeform],
            activePreset: .freeform
        )
        defer { toolbar.close() }

        let copied = expectation(description: "Live selection is not copied with Return")
        copied.isInverted = true
        toolbar.onCopy = { _ in copied.fulfill() }
        toolbar.show()

        let event = try commandEvent(
            character: "\r",
            keyCode: 36,
            modifiers: [],
            windowNumber: NSApp.keyWindow?.windowNumber ?? 0
        )
        NSApp.sendEvent(event)

        wait(for: [copied], timeout: 0.1)
    }

    func testEscapeWhileEditingTextInAllInOneCommitsTextWithoutCancellingCapture() throws {
        let previousTool = UserDefaults.standard.object(forKey: "annotationLastTool")
        UserDefaults.standard.set(AnnotationTool.text.rawValue, forKey: "annotationLastTool")
        defer { UserDefaults.standard.set(previousTool, forKey: "annotationLastTool") }

        let screen = try XCTUnwrap(NSScreen.main)
        let toolbar = CaptureAllInOneToolbarWindow(
            selectionRect: CGRect(x: 100, y: 100, width: 320, height: 220),
            screen: screen,
            presets: [.freeform],
            activePreset: .freeform,
            frozenImage: try makeImage(size: screen.frame.size)
        )
        defer { toolbar.close() }

        var cancelled = false
        toolbar.onCancel = { cancelled = true }
        toolbar.show()

        for window in NSApp.windows {
            window.contentView?.layoutSubtreeIfNeeded()
        }
        let canvasWindow = try XCTUnwrap(
            NSApp.windows.first { $0.contentView?.firstSubview(of: AnnotationCanvasNSView.self) != nil }
        )
        let canvas = try XCTUnwrap(canvasWindow.contentView?.firstSubview(of: AnnotationCanvasNSView.self))

        let clickPoint = NSPoint(x: 80, y: 100)
        canvas.mouseDown(with: try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseDown,
            location: clickPoint,
            modifierFlags: [],
            timestamp: 0,
            windowNumber: canvasWindow.windowNumber,
            context: nil,
            eventNumber: 0,
            clickCount: 1,
            pressure: 1
        )))
        canvas.mouseUp(with: try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseUp,
            location: clickPoint,
            modifierFlags: [],
            timestamp: 0,
            windowNumber: canvasWindow.windowNumber,
            context: nil,
            eventNumber: 0,
            clickCount: 1,
            pressure: 1
        )))
        XCTAssertTrue(canvas.isEditingText)

        let textView = try XCTUnwrap(canvas.firstSubview(of: NSTextView.self))
        textView.insertText("Label", replacementRange: NSRange(location: 0, length: 0))

        let escapeEvent = try commandEvent(
            character: "\u{1B}",
            keyCode: 53,
            modifiers: [],
            windowNumber: canvasWindow.windowNumber
        )
        NSApp.sendEvent(escapeEvent)
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))

        XCTAssertFalse(cancelled, "Esc should commit the text edit instead of cancelling capture")
        XCTAssertFalse(canvas.isEditingText)
        XCTAssertEqual(canvas.currentTool, .text)
        XCTAssertEqual((canvas.document?.objects.first as? TextObject)?.text, "Label")
        XCTAssertEqual(UserDefaults.standard.string(forKey: "annotationLastTool"), AnnotationTool.text.rawValue)

        // Next click immediately starts a second text box without pressing T again.
        let secondClick = NSPoint(x: 200, y: 140)
        canvas.mouseDown(with: try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseDown,
            location: secondClick,
            modifierFlags: [],
            timestamp: 0,
            windowNumber: canvasWindow.windowNumber,
            context: nil,
            eventNumber: 0,
            clickCount: 1,
            pressure: 1
        )))
        canvas.mouseUp(with: try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseUp,
            location: secondClick,
            modifierFlags: [],
            timestamp: 0,
            windowNumber: canvasWindow.windowNumber,
            context: nil,
            eventNumber: 0,
            clickCount: 1,
            pressure: 1
        )))
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
        XCTAssertTrue(canvas.isEditingText)
        let secondTextView = try XCTUnwrap(canvas.firstSubview(of: NSTextView.self))
        secondTextView.insertText("Label 2", replacementRange: NSRange(location: 0, length: 0))

        // Outside click commits without spawning a third empty box and keeps Text active.
        let outsideClick = NSPoint(x: 40, y: 40)
        canvas.mouseDown(with: try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseDown,
            location: outsideClick,
            modifierFlags: [],
            timestamp: 0,
            windowNumber: canvasWindow.windowNumber,
            context: nil,
            eventNumber: 0,
            clickCount: 1,
            pressure: 1
        )))
        canvas.mouseUp(with: try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseUp,
            location: outsideClick,
            modifierFlags: [],
            timestamp: 0,
            windowNumber: canvasWindow.windowNumber,
            context: nil,
            eventNumber: 0,
            clickCount: 1,
            pressure: 1
        )))
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
        XCTAssertFalse(canvas.isEditingText)
        XCTAssertEqual(canvas.currentTool, .text)
        XCTAssertEqual(canvas.document?.objects.compactMap { ($0 as? TextObject)?.text }, ["Label", "Label 2"])
    }

    func testAllInOneNextCaptureStartsWithTextToolActiveWhenLastUsed() throws {
        let previousTool = UserDefaults.standard.object(forKey: "annotationLastTool")
        UserDefaults.standard.set(AnnotationTool.arrow.rawValue, forKey: "annotationLastTool")
        defer { UserDefaults.standard.set(previousTool, forKey: "annotationLastTool") }

        let screen = try XCTUnwrap(NSScreen.main)
        let frozenImage = try makeImage(size: screen.frame.size)

        // Session 1: switch to Text via 'T', place a label, commit.
        let toolbar1 = CaptureAllInOneToolbarWindow(
            selectionRect: CGRect(x: 100, y: 100, width: 320, height: 220),
            screen: screen,
            presets: [.freeform],
            activePreset: .freeform,
            frozenImage: frozenImage
        )
        toolbar1.show()
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
        for window in NSApp.windows {
            window.contentView?.layoutSubtreeIfNeeded()
        }
        let canvasWindow1 = try XCTUnwrap(
            NSApp.windows.first { $0.contentView?.firstSubview(of: AnnotationCanvasNSView.self) != nil }
        )
        let canvas1 = try XCTUnwrap(canvasWindow1.contentView?.firstSubview(of: AnnotationCanvasNSView.self))
        XCTAssertEqual(canvas1.currentTool, .arrow)

        NSApp.sendEvent(try commandEvent(character: "t", keyCode: 17, modifiers: [], windowNumber: canvasWindow1.windowNumber))
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
        XCTAssertEqual(canvas1.currentTool, .text)

        let p1 = NSPoint(x: 80, y: 100)
        canvas1.mouseDown(with: try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseDown, location: p1, modifierFlags: [], timestamp: 0,
            windowNumber: canvasWindow1.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1
        )))
        canvas1.mouseUp(with: try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseUp, location: p1, modifierFlags: [], timestamp: 0,
            windowNumber: canvasWindow1.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1
        )))
        let tv1 = try XCTUnwrap(canvas1.firstSubview(of: NSTextView.self))
        tv1.insertText("Session 1", replacementRange: NSRange(location: 0, length: 0))
        canvas1.commitTextEditingIfNeeded()
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
        toolbar1.close()
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))

        // Session 2: next screenshot opens with Text still active, ready to click & type immediately.
        let toolbar2 = CaptureAllInOneToolbarWindow(
            selectionRect: CGRect(x: 100, y: 100, width: 320, height: 220),
            screen: screen,
            presets: [.freeform],
            activePreset: .freeform,
            frozenImage: frozenImage
        )
        defer { toolbar2.close() }
        toolbar2.show()
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
        for window in NSApp.windows {
            window.contentView?.layoutSubtreeIfNeeded()
        }
        let canvasWindow2 = try XCTUnwrap(
            NSApp.windows.first { $0.isVisible && $0.contentView?.firstSubview(of: AnnotationCanvasNSView.self) != nil }
        )
        let canvas2 = try XCTUnwrap(canvasWindow2.contentView?.firstSubview(of: AnnotationCanvasNSView.self))
        XCTAssertEqual(canvas2.currentTool, .text)

        canvas2.mouseDown(with: try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseDown, location: p1, modifierFlags: [], timestamp: 0,
            windowNumber: canvasWindow2.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1
        )))
        canvas2.mouseUp(with: try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseUp, location: p1, modifierFlags: [], timestamp: 0,
            windowNumber: canvasWindow2.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1
        )))
        XCTAssertTrue(canvas2.isEditingText)
    }

    func testAllInOneCommandCRecordsRenderedCaptureToHistory() async throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let settings = AppSettings()
        let previousHistoryEnabled = settings.historyEnabled
        settings.historyEnabled = true
        defer { settings.historyEnabled = previousHistoryEnabled }

        let store = try HistoryStore(directory: tempDir)
        let historyCoordinator = HistoryCoordinator(settings: settings, store: store)
        let captureCoordinator = CaptureCoordinator(settings: settings)
        captureCoordinator.historyCoordinator = historyCoordinator

        let screen = try XCTUnwrap(NSScreen.main)
        let frozenImage = try makeImage(size: screen.frame.size)
        captureCoordinator.showAllInOneToolbarForTesting(
            selectionRect: CGRect(x: 100, y: 100, width: 240, height: 160),
            screen: screen,
            frozenImage: frozenImage
        )
        defer { captureCoordinator.dismissAllInOneForTesting() }

        let event = try commandEvent(
            character: "c",
            keyCode: 8,
            modifiers: .command,
            windowNumber: NSApp.keyWindow?.windowNumber ?? 0
        )
        NSApp.sendEvent(event)

        let deadline = Date(timeIntervalSinceNow: 2.0)
        while Date() < deadline {
            if ((try? store.count(filter: .screenshots)) ?? 0) == 1 {
                break
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertEqual(try store.count(filter: .screenshots), 1)
    }

    // MARK: - Escape

    func testEscapeLadderOrder() {
        func resolve(editing: Bool = false, colorPanel: Bool = false, external: Bool = false, selected: Bool = false)
            -> AllInOneEscapeAction {
            .resolve(
                isEditingText: editing,
                isColorPanelVisible: colorPanel,
                isExternalWindowKey: external,
                hasSelectedObject: selected
            )
        }
        XCTAssertEqual(resolve(editing: true, colorPanel: true, external: true, selected: true), .commitText)
        XCTAssertEqual(resolve(editing: true), .commitText)
        XCTAssertEqual(resolve(colorPanel: true, external: true, selected: true), .closeColorPanel)
        // The color panel is open but never became key.
        XCTAssertEqual(resolve(colorPanel: true, selected: true), .closeColorPanel)
        XCTAssertEqual(resolve(colorPanel: true), .closeColorPanel)
        XCTAssertEqual(resolve(external: true, selected: true), .passThrough)
        XCTAssertEqual(resolve(external: true), .passThrough)
        XCTAssertEqual(resolve(selected: true), .clearSelection)
        XCTAssertEqual(resolve(), .cancelCapture)
    }

    func testEscapeClosesAVisibleColorPanelWhileTheCanvasIsKey() throws {
        for hasSelection in [false, true] {
            let toolbar = try makeFrozenToolbar()
            defer { toolbar.close() }
            var cancelCount = 0
            toolbar.onCancel = { cancelCount += 1 }
            toolbar.show()
            let document = try XCTUnwrap(toolbar.annotationOverlay?.annotationDocument)
            document.addObject(RectangleObject(rect: CGRect(x: 20, y: 30, width: 80, height: 50)))
            if !hasSelection { document.clearSelection() }

            let colorPanel = NSColorPanel.shared
            colorPanel.level = CaptureAllInOneToolbarWindow.colorPanelLevel
            colorPanel.orderFront(nil)
            let canvasWindow = try XCTUnwrap(toolbar.annotationOverlay?.canvasWindow)
            canvasWindow.makeKey()
            XCTAssertTrue(colorPanel.isVisible)
            XCTAssertTrue(canvasWindow.isKeyWindow)

            try sendEscape()
            XCTAssertFalse(colorPanel.isVisible)
            XCTAssertEqual(cancelCount, 0)
            XCTAssertEqual(document.objects.count, 1)
            XCTAssertEqual(document.selectedObject != nil, hasSelection)
            XCTAssertTrue(canvasWindow.isKeyWindow)
        }
    }

    func testEscapeDeselectsBeforeCancellingCapture() throws {
        let toolbar = try makeFrozenToolbar()
        defer { toolbar.close() }
        var cancelCount = 0
        toolbar.onCancel = { cancelCount += 1 }
        toolbar.show()

        let document = try XCTUnwrap(toolbar.annotationOverlay?.annotationDocument)
        document.addObject(RectangleObject(rect: CGRect(x: 20, y: 30, width: 80, height: 50)))

        try sendEscape()
        XCTAssertNil(document.selectedObject)
        XCTAssertEqual(document.objects.count, 1)
        XCTAssertEqual(cancelCount, 0)

        try sendEscape(isRepeat: true)
        XCTAssertEqual(cancelCount, 0, "Holding Esc must not go on to cancel the capture")

        try sendEscape()
        XCTAssertEqual(cancelCount, 1)
    }

    func testEscapeInTheColorPanelDoesNotCancelCapture() throws {
        let toolbar = try makeFrozenToolbar()
        defer { toolbar.close() }
        var cancelled = false
        toolbar.onCancel = { cancelled = true }
        toolbar.show()

        let colorPanel = NSColorPanel.shared
        colorPanel.level = CaptureAllInOneToolbarWindow.colorPanelLevel
        NSApp.activate(ignoringOtherApps: true)
        colorPanel.makeKeyAndOrderFront(nil)
        let deadline = Date(timeIntervalSinceNow: 2)
        while !colorPanel.isKeyWindow, Date() < deadline {
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
        }
        try XCTSkipUnless(colorPanel.isKeyWindow, "The test host could not be activated")

        try sendEscape()
        XCTAssertFalse(cancelled)
        XCTAssertFalse(colorPanel.isVisible, "Esc closes the color panel")
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
        XCTAssertEqual(toolbar.annotationOverlay?.canvasWindow?.isKeyWindow, true)

        toolbar.close()
        XCTAssertEqual(colorPanel.level, .floating)
    }

    private func sendEscape(isRepeat: Bool = false) throws {
        NSApp.sendEvent(try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [],
            timestamp: 0,
            windowNumber: try XCTUnwrap(NSApp.keyWindow).windowNumber,
            context: nil,
            characters: "\u{1B}",
            charactersIgnoringModifiers: "\u{1B}",
            isARepeat: isRepeat,
            keyCode: 53
        )))
    }

    private func makeFrozenToolbar() throws -> CaptureAllInOneToolbarWindow {
        let screen = try XCTUnwrap(NSScreen.main)
        return CaptureAllInOneToolbarWindow(
            selectionRect: CGRect(x: 100, y: 300, width: 320, height: 220),
            screen: screen,
            presets: [.freeform],
            activePreset: .freeform,
            frozenImage: try makeImage(size: screen.frame.size)
        )
    }

    private func makeImage(size: CGSize) throws -> CGImage {
        let width = max(1, Int(size.width))
        let height = max(1, Int(size.height))
        let context = try XCTUnwrap(CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        return try XCTUnwrap(context.makeImage())
    }

    private func commandEvent(
        character: String,
        keyCode: UInt16,
        modifiers: NSEvent.ModifierFlags,
        windowNumber: Int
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
}
