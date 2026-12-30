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
            cropOrigin: .zero,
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
            cropOrigin: .zero,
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
            cropOrigin: .zero,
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

    // MARK: - Center lock

    func testCenterLockTogglesMidAnnotationDrag() throws {
        for shortcut in [SquareCenterLockShortcut.default, SquareCenterLockShortcut(keyCode: 0, displayCharacter: "A")] {
            try withCenterLockToolbar(tool: .rectangle, shortcut: shortcut) { toolbar, canvas in
                canvas.isCenterLockKeyPressed = { _ in false }
                let down = try mouse(.leftMouseDown, at: NSPoint(x: 100, y: 80), in: canvas)
                let drag = try mouse(.leftMouseDragged, at: NSPoint(x: 140, y: 60), in: canvas)
                let up = try mouse(.leftMouseUp, at: NSPoint(x: 140, y: 60), in: canvas)
                canvas.mouseDown(with: down)
                canvas.mouseDragged(with: drag)
                let corner = try XCTUnwrap(canvas.previewDragStart)
                try sendLockKey(.keyDown, shortcut)
                try sendLockKey(.keyDown, shortcut, isRepeat: true)
                let preview = try XCTUnwrap(canvas.previewDrag)
                XCTAssertEqual((preview.start.x + preview.end.x) / 2, corner.x, accuracy: 0.001)
                XCTAssertEqual((preview.start.y + preview.end.y) / 2, corner.y, accuracy: 0.001)
                XCTAssertEqual(toolbar.annotationOverlay?.session?.currentTool, .rectangle)
                try sendLockKey(.keyUp, shortcut)
                XCTAssertEqual(canvas.previewDragStart, corner)

                try sendLockKey(.keyDown, shortcut)
                try sendLockKey(.flagsChanged, shortcut, modifiers: [])
                try sendLockKey(.keyUp, shortcut, modifiers: [])
                try sendLockKey(.flagsChanged, shortcut)
                XCTAssertEqual(canvas.previewDragStart, corner)
                canvas.mouseUp(with: up)
                canvas.document?.clearSelection()
                canvas.mouseDown(with: down)
                canvas.mouseDragged(with: drag)
                XCTAssertEqual(canvas.previewDragStart, corner)
                canvas.mouseUp(with: up)
                XCTAssertEqual(canvas.document?.objects.count, 2)
            }
        }
    }

    func testCenterLockAlreadyHeldAtMouseDown() throws {
        let shortcut = SquareCenterLockShortcut(keyCode: 0, displayCharacter: "A")
        try withCenterLockToolbar(tool: .rectangle, shortcut: shortcut) { _, canvas in
            canvas.isCenterLockKeyPressed = { $0 == shortcut }
            let end = NSPoint(x: 140, y: 60)
            canvas.mouseDown(with: try mouse(.leftMouseDown, at: NSPoint(x: 100, y: 80), in: canvas))
            let origin = try XCTUnwrap(canvas.previewDragStart)
            canvas.mouseDragged(with: try mouse(.leftMouseDragged, at: end, in: canvas))
            let preview = try XCTUnwrap(canvas.previewDrag)
            XCTAssertNotEqual(preview.start, origin)
            XCTAssertEqual((preview.start.x + preview.end.x) / 2, origin.x, accuracy: 0.001)
            XCTAssertEqual((preview.start.y + preview.end.y) / 2, origin.y, accuracy: 0.001)
            canvas.mouseUp(with: try mouse(.leftMouseUp, at: end, in: canvas))
        }
    }

    func testNumberShortcutsUseTheFullCaptureOrderOnTheCanvas() throws {
        let keys = ["annotationLastTool", AppSettings.annotationToolOrderKey, AppSettings.annotationHiddenToolsKey]
        let previous = keys.map { UserDefaults.standard.object(forKey: $0) }
        defer { for (key, value) in zip(keys, previous) { UserDefaults.standard.set(value, forKey: key) } }
        UserDefaults.standard.set("arrow", forKey: keys[0])
        UserDefaults.standard.set("rectangle,select,arrow,line,ellipse,text,freehand,pixelate,loupe", forKey: keys[1])
        UserDefaults.standard.set("rectangle,loupe", forKey: keys[2])

        let (toolbar, window) = try showNudgeToolbar(x: 200)
        defer { toolbar.close() }
        let session = try XCTUnwrap(toolbar.annotationOverlay?.session)
        XCTAssertTrue(window.isKeyWindow)
        XCTAssertEqual(toolbar.toolbarWindow?.canBecomeKey, false)
        func send(_ key: String, _ code: UInt16, _ flags: NSEvent.ModifierFlags) throws {
            NSApp.sendEvent(try commandEvent(
                character: key, keyCode: code, modifiers: flags, windowNumber: window.windowNumber
            ))
        }
        try send("&", 18, [])
        XCTAssertEqual(session.currentTool, .rectangle)
        try send("9", 25, .command)
        XCTAssertEqual(session.currentTool, .loupe)
        try send("t", 17, [])
        XCTAssertEqual(session.currentTool, .text)

        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
        let canvas = try XCTUnwrap(window.contentView?.firstSubview(of: AnnotationCanvasNSView.self))
        let point = NSPoint(x: 60, y: 80)
        canvas.mouseDown(with: try mouse(.leftMouseDown, at: point, in: canvas, modifiers: []))
        canvas.mouseUp(with: try mouse(.leftMouseUp, at: point, in: canvas, modifiers: []))
        let text = try XCTUnwrap(canvas.firstSubview(of: NSTextView.self))
        try send("1", 18, [])
        try send("9", 25, .command)
        XCTAssertEqual(text.string, "1")
        XCTAssertEqual(session.currentTool, .text)
    }

    func testShiftCReachesFocusedAnnotationText() throws {
        try withCenterLockToolbar(tool: .text) { toolbar, canvas in
            let point = NSPoint(x: 60, y: 80)
            canvas.mouseDown(with: try mouse(.leftMouseDown, at: point, in: canvas, modifiers: []))
            canvas.mouseUp(with: try mouse(.leftMouseUp, at: point, in: canvas, modifiers: []))
            let text = try XCTUnwrap(canvas.firstSubview(of: NSTextView.self))
            XCTAssertEqual(toolbar.annotationOverlay?.isTextViewFocused, true)
            try sendLockKey(.keyDown, .default)
            try sendLockKey(.keyUp, .default)
            XCTAssertEqual(text.string, "C")
            XCTAssertEqual(canvas.currentTool, .text)
        }
    }

    func testCenterLockStillTogglesDuringSelectionCreation() throws {
        try withCenterLockToolbar(tool: .rectangle) { _, _ in
            let selection = try XCTUnwrap(NSApp.windows.filter(\.isVisible).compactMap {
                $0.contentView as? AllInOneSelectionOverlayView
            }.first)
            var preview: CGRect?
            selection.onSelectionPreviewChanged = { preview = $0 }
            let end = NSPoint(x: 90, y: 70)
            selection.mouseDown(with: try mouse(.leftMouseDown, at: NSPoint(x: 50, y: 50), in: selection))
            selection.mouseDragged(with: try mouse(.leftMouseDragged, at: end, in: selection))
            let corner = CGRect(x: 50, y: 50, width: 40, height: 40)
            XCTAssertEqual(preview, corner)
            try sendLockKey(.keyDown, .default)
            XCTAssertEqual(preview, CGRect(x: 10, y: 10, width: 80, height: 80))
            try sendLockKey(.keyUp, .default)
            XCTAssertEqual(preview, corner)
            selection.mouseUp(with: try mouse(.leftMouseUp, at: end, in: selection))
        }
    }

    private func withCenterLockToolbar(
        tool: AnnotationTool, shortcut: SquareCenterLockShortcut = .default,
        perform: (CaptureAllInOneToolbarWindow, AnnotationCanvasNSView) throws -> Void
    ) throws {
        let keys = ["annotationLastTool", "squareCenterLockKeyCode", "squareCenterLockDisplayCharacter"]
        let previous = keys.map { UserDefaults.standard.object(forKey: $0) }
        defer { for (key, value) in zip(keys, previous) { UserDefaults.standard.set(value, forKey: key) } }
        UserDefaults.standard.set(tool.rawValue, forKey: keys[0])
        AppSettings().squareCenterLockShortcut = shortcut
        let (toolbar, window) = try showNudgeToolbar(x: 200)
        defer { toolbar.close() }
        let canvas = try XCTUnwrap(window.contentView?.firstSubview(of: AnnotationCanvasNSView.self))
        try perform(toolbar, canvas)
    }

    private func mouse(
        _ type: NSEvent.EventType, at point: NSPoint, in view: NSView, modifiers: NSEvent.ModifierFlags = .shift
    ) throws -> NSEvent {
        try XCTUnwrap(NSEvent.mouseEvent(
            with: type, location: point, modifierFlags: modifiers, timestamp: 0,
            windowNumber: try XCTUnwrap(view.window).windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1
        ))
    }

    private func sendLockKey(
        _ type: NSEvent.EventType, _ shortcut: SquareCenterLockShortcut,
        modifiers: NSEvent.ModifierFlags = .shift, isRepeat: Bool = false
    ) throws {
        let character = type == .flagsChanged ? "" : shortcut.displayCharacter
        NSApp.sendEvent(try XCTUnwrap(NSEvent.keyEvent(
            with: type, location: .zero, modifierFlags: modifiers, timestamp: 0,
            windowNumber: try XCTUnwrap(NSApp.keyWindow).windowNumber, context: nil, characters: character,
            charactersIgnoringModifiers: character, isARepeat: isRepeat, keyCode: type == .flagsChanged ? 56 : shortcut.keyCode
        )))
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

    // MARK: - Arrow keys

    func testArrowNudgeRules() {
        func delta(
            _ keyCode: UInt16, _ modifiers: NSEvent.ModifierFlags = [], editing: Bool = false,
            selected: Bool = false, colorPanel: Bool = false, external: Bool = false
        ) -> CGPoint? {
            AllInOneArrowNudge.delta(
                keyCode: keyCode, modifiers: modifiers, isEditingText: editing, hasSelectedObject: selected,
                isColorPanelVisible: colorPanel, isExternalWindowKey: external
            )
        }
        XCTAssertEqual(delta(123), CGPoint(x: -1, y: 0))
        XCTAssertEqual(delta(124), CGPoint(x: 1, y: 0))
        XCTAssertEqual(delta(125), CGPoint(x: 0, y: -1))
        XCTAssertEqual(delta(126), CGPoint(x: 0, y: 1))
        XCTAssertEqual(delta(126, .shift), CGPoint(x: 0, y: 10))
        // Real arrow events carry these flags too.
        XCTAssertEqual(delta(123, [.shift, .numericPad, .function]), CGPoint(x: -10, y: 0))
        for modifier in [NSEvent.ModifierFlags.command, .option, .control, [.command, .shift]] {
            XCTAssertNil(delta(123, modifier))
        }
        XCTAssertNil(delta(0))
        XCTAssertNil(delta(123, editing: true))
        XCTAssertNil(delta(123, selected: true))
        XCTAssertNil(delta(123, colorPanel: true))
        XCTAssertNil(delta(123, external: true))
    }

    func testArrowKeysMoveTheSelectionCanvasAndToolbar() throws {
        let (toolbar, canvasWindow) = try showNudgeToolbar(x: 200)
        defer { toolbar.close() }
        let start = canvasWindow.frame
        let panel = try XCTUnwrap(toolbar.toolbarWindow)
        let panelStart = panel.frame

        try sendArrow(124)
        XCTAssertEqual(canvasWindow.frame, start.offsetBy(dx: 1, dy: 0))
        // Back to back, as when the key is held.
        for _ in 0..<5 { try sendArrow(126, isRepeat: true) }
        XCTAssertEqual(canvasWindow.frame, start.offsetBy(dx: 1, dy: 5))
        // Only vertically: on a narrow display the wide panel is held at the side margin.
        XCTAssertEqual(panel.frame.minY, panelStart.minY + 5)
        try sendArrow(125, modifiers: .shift)
        try sendArrow(123, modifiers: .shift)
        XCTAssertEqual(canvasWindow.frame, start.offsetBy(dx: -9, dy: -5))
        XCTAssertEqual(panel.frame.minY, panelStart.minY - 5)
    }

    func testArrowKeysStopAtTheScreenEdgeWithoutResizing() throws {
        let (toolbar, canvasWindow) = try showNudgeToolbar(x: 14)
        defer { toolbar.close() }
        let start = canvasWindow.frame
        for _ in 0..<3 { try sendArrow(123, modifiers: .shift) }
        XCTAssertEqual(canvasWindow.frame, start.offsetBy(dx: -14, dy: 0))
    }

    func testArrowKeysMoveTheSelectedObjectUntilEscapeDeselectsIt() throws {
        let (toolbar, canvasWindow) = try showNudgeToolbar(x: 200)
        defer { toolbar.close() }
        let start = canvasWindow.frame
        let session = try XCTUnwrap(toolbar.annotationOverlay?.session)
        let point = max(1, 1 / session.displayScale)
        let origin = CGRect(x: 60, y: 60, width: 80, height: 50)
        session.document.addObject(RectangleObject(rect: origin))
        func rect() -> CGRect? { (session.document.objects.first as? RectangleObject)?.rect }

        try sendArrow(124)
        XCTAssertEqual(rect(), origin.offsetBy(dx: point, dy: 0))
        try sendArrow(126, modifiers: .shift)
        let moved = origin.offsetBy(dx: point, dy: -max(1, 10 / session.displayScale))
        XCTAssertEqual(rect(), moved)
        XCTAssertEqual(canvasWindow.frame, start)

        NSApp.sendEvent(try commandEvent(
            character: "z", keyCode: 6, modifiers: .command, windowNumber: canvasWindow.windowNumber
        ))
        XCTAssertEqual(rect(), origin.offsetBy(dx: point, dy: 0))
        session.document.selectObject(id: session.document.objects.first?.id)
        try sendEscape()
        try sendArrow(124)
        XCTAssertEqual(canvasWindow.frame, start.offsetBy(dx: 1, dy: 0))
    }

    func testArrowKeysLeaveTheSelectionAloneWhileAnObjectIsSelected() throws {
        let (toolbar, canvasWindow) = try showNudgeToolbar(x: 200)
        defer { toolbar.close() }
        let start = canvasWindow.frame
        let document = try XCTUnwrap(toolbar.annotationOverlay?.annotationDocument)
        document.addObject(RectangleObject(rect: CGRect(x: 20, y: 30, width: 80, height: 50)))
        XCTAssertNotNil(document.selectedObject)
        try sendArrow(124)
        XCTAssertEqual(canvasWindow.frame, start)

        document.clearSelection()
        try sendArrow(124)
        XCTAssertEqual(canvasWindow.frame, start.offsetBy(dx: 1, dy: 0))
    }

    func testArrowKeysMoveTheTextCaretWhileEditing() throws {
        let previousTool = UserDefaults.standard.object(forKey: "annotationLastTool")
        UserDefaults.standard.set(AnnotationTool.text.rawValue, forKey: "annotationLastTool")
        defer { UserDefaults.standard.set(previousTool, forKey: "annotationLastTool") }

        let (toolbar, canvasWindow) = try showNudgeToolbar(x: 200)
        defer { toolbar.close() }
        let start = canvasWindow.frame
        let canvas = try XCTUnwrap(canvasWindow.contentView?.firstSubview(of: AnnotationCanvasNSView.self))
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            let event = try XCTUnwrap(NSEvent.mouseEvent(
                with: type, location: NSPoint(x: 60, y: 80), modifierFlags: [], timestamp: 0,
                windowNumber: canvasWindow.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1
            ))
            if type == .leftMouseDown { canvas.mouseDown(with: event) } else { canvas.mouseUp(with: event) }
        }
        let textView = try XCTUnwrap(canvas.firstSubview(of: NSTextView.self))
        textView.insertText("Label", replacementRange: NSRange(location: 0, length: 0))
        XCTAssertEqual(textView.selectedRange().location, 5)

        try sendArrow(123)
        XCTAssertEqual(textView.selectedRange().location, 4)
        XCTAssertEqual(canvasWindow.frame, start)
    }

    // MARK: - Redaction stays on its content (2x display)

    func testSolidRedactionCoversItsContentAfterArrowNudges() throws {
        let fixture = try makeRedactedToolbar()
        defer { fixture.toolbar.close() }
        try assertRedacted(fixture)

        for _ in 0..<4 { try sendArrow(124, modifiers: .shift) }
        try assertRedacted(fixture)
        for _ in 0..<3 { try sendArrow(126, modifiers: .shift) }
        try assertRedacted(fixture)
        try sendArrow(123)
        try sendArrow(125)
        try assertRedacted(fixture)
    }

    func testSolidRedactionCoversItsContentAfterTheSelectionChanges() throws {
        let fixture = try makeRedactedToolbar()
        defer { fixture.toolbar.close() }
        let start = fixture.selection

        fixture.selectionView.onSelectionChanged?(start.offsetBy(dx: 40, dy: 0))
        try assertRedacted(fixture)
        fixture.selectionView.onSelectionChanged?(start.offsetBy(dx: 40, dy: 30))
        try assertRedacted(fixture)
        // Resizing from the left and top edges moves the image origin too.
        fixture.selectionView.onSelectionChanged?(
            CGRect(x: start.minX + 20, y: start.minY, width: start.width - 20, height: start.height + 15)
        )
        try assertRedacted(fixture)
    }

    func testSolidRedactionDoesNotDriftWithFractionalSelections() throws {
        let fixture = try makeRedactedToolbar()
        defer { fixture.toolbar.close() }
        var selection = fixture.selection
        selection.size = CGSize(width: 380.3, height: 260.3)
        for step in 0..<60 {
            let direction: CGFloat = step < 30 ? 1 : -1
            selection = selection.offsetBy(dx: 1.3 * direction, dy: 0.7 * direction)
            fixture.selectionView.onSelectionChanged?(selection)
            try assertRedacted(fixture)
        }
    }

    func testUndoAfterMovingTheSelectionKeepsTheRedactionInPlace() throws {
        let fixture = try makeRedactedToolbar()
        defer { fixture.toolbar.close() }
        let document = try XCTUnwrap(fixture.toolbar.annotationOverlay?.annotationDocument)
        // Off to the side, so removing it leaves only the redaction.
        document.addObject(RectangleObject(rect: CGRect(x: 10, y: 10, width: 20, height: 20)))
        document.clearSelection()
        for _ in 0..<4 { try sendArrow(124, modifiers: .shift) }

        document.undo()
        XCTAssertEqual(document.objects.count, 1)
        try assertRedacted(fixture)
    }

    private struct RedactionFixture {
        let toolbar: CaptureAllInOneToolbarWindow
        let selectionView: AllInOneSelectionOverlayView
        let selection: CGRect
    }

    private static let redactedPixelSize = CGSize(width: 120, height: 88)

    /// A white 2x desktop with a red secret, covered exactly by a black solid redaction.
    private func makeRedactedToolbar() throws -> RedactionFixture {
        let screen = try XCTUnwrap(NSScreen.main)
        let pixels = CGSize(width: screen.frame.width * 2, height: screen.frame.height * 2)
        let selection = CGRect(
            x: 200, y: screen.visibleFrame.minY - screen.frame.minY + 130, width: 380, height: 260
        )
        // Top-left pixel coordinates inside the selection.
        let block = CGRect(origin: CGPoint(x: 300, y: 200), size: Self.redactedPixelSize)

        let context = try XCTUnwrap(CGContext(
            data: nil, width: Int(pixels.width), height: Int(pixels.height), bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.setFillColor(red: 1, green: 1, blue: 1, alpha: 1)
        context.fill(CGRect(origin: .zero, size: pixels))
        context.setFillColor(red: 1, green: 0, blue: 0, alpha: 1)
        context.fill(CGRect(
            x: selection.minX * 2 + block.minX, y: selection.maxY * 2 - block.maxY,
            width: block.width, height: block.height
        ))

        let toolbar = CaptureAllInOneToolbarWindow(
            selectionRect: selection, screen: screen, presets: [.freeform], activePreset: .freeform,
            frozenImage: try XCTUnwrap(context.makeImage())
        )
        toolbar.show()
        let redaction = PixelateObject(rect: block, mode: .solid)
        redaction.style = AnnotationKit.StrokeStyle(color: .black)
        let document = try XCTUnwrap(toolbar.annotationOverlay?.annotationDocument)
        document.addObject(redaction)
        document.clearSelection()
        let selectionView = try XCTUnwrap(NSApp.windows.lazy
            .filter(\.isVisible)
            .compactMap { $0.contentView as? AllInOneSelectionOverlayView }.first)
        return RedactionFixture(toolbar: toolbar, selectionView: selectionView, selection: selection)
    }

    /// The export shows none of the secret, and the block covers nothing else.
    private func assertRedacted(
        _ fixture: RedactionFixture, file: StaticString = #filePath, line: UInt = #line
    ) throws {
        let session = try XCTUnwrap(fixture.toolbar.annotationOverlay?.session)
        let image = try XCTUnwrap(session.renderedOutputImage(for: .pin))
        let context = try XCTUnwrap(CGContext(
            data: nil, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: image.width * 4,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        let bytes = try XCTUnwrap(context.data).assumingMemoryBound(to: UInt8.self)
        var leaked = 0
        var covered = 0
        for index in stride(from: 0, to: image.width * image.height * 4, by: 4) where bytes[index + 1] < 250 {
            if bytes[index] > 5 { leaked += 1 } else { covered += 1 }
        }
        XCTAssertEqual(leaked, 0, "Pixels of the secret are visible", file: file, line: line)
        XCTAssertEqual(
            covered, Int(Self.redactedPixelSize.width * Self.redactedPixelSize.height), file: file, line: line
        )
    }

    private func showNudgeToolbar(x: CGFloat) throws -> (CaptureAllInOneToolbarWindow, NSWindow) {
        let screen = try XCTUnwrap(NSScreen.main)
        let visible = screen.visibleFrame.offsetBy(dx: -screen.frame.minX, dy: -screen.frame.minY)
        let toolbar = CaptureAllInOneToolbarWindow(
            // Leaves room for the tool panel below, even on a small CI display.
            selectionRect: CGRect(x: x, y: visible.minY + 130, width: 400, height: 160),
            screen: screen,
            presets: [.freeform],
            activePreset: .freeform,
            frozenImage: try makeImage(size: screen.frame.size)
        )
        toolbar.show()
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
        return (toolbar, try XCTUnwrap(toolbar.annotationOverlay?.canvasWindow))
    }

    private func sendArrow(
        _ keyCode: UInt16, modifiers: NSEvent.ModifierFlags = [], isRepeat: Bool = false
    ) throws {
        let key = [123: NSEvent.SpecialKey.leftArrow, 124: .rightArrow, 125: .downArrow, 126: .upArrow][Int(keyCode)]
        let characters = String(try XCTUnwrap(key).unicodeScalar)
        NSApp.sendEvent(try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: modifiers.union([.numericPad, .function]), timestamp: 0,
            windowNumber: try XCTUnwrap(NSApp.keyWindow).windowNumber, context: nil, characters: characters,
            charactersIgnoringModifiers: characters, isARepeat: isRepeat, keyCode: keyCode
        )))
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
