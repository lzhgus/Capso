import AppKit
import SharedKit
import XCTest
@testable import Capso
import AnnotationKit

@MainActor
final class AnnotationCanvasInteractionTests: XCTestCase {
    func testShiftDragCommitsASquareRectangle() throws {
        let (view, document) = makeCanvas(tool: .rectangle)

        drag(view, from: NSPoint(x: 100, y: 400), to: NSPoint(x: 300, y: 320), modifierFlags: .shift)

        let rect = try XCTUnwrap(document.objects.first as? RectangleObject).rect
        XCTAssertEqual(rect.width, rect.height, accuracy: 0.001)
        XCTAssertEqual(rect.width, 200, accuracy: 0.001)
    }

    func testFreeDragKeepsTheRectangleUnconstrained() throws {
        let (view, document) = makeCanvas(tool: .rectangle)

        drag(view, from: NSPoint(x: 100, y: 400), to: NSPoint(x: 300, y: 320))

        let rect = try XCTUnwrap(document.objects.first as? RectangleObject).rect
        XCTAssertEqual(rect.width, 200, accuracy: 0.001)
        XCTAssertEqual(rect.height, 80, accuracy: 0.001)
    }

    func testShiftDragCommitsACircularEllipse() throws {
        let (view, document) = makeCanvas(tool: .ellipse)

        drag(view, from: NSPoint(x: 120, y: 420), to: NSPoint(x: 260, y: 380), modifierFlags: .shift)

        let rect = try XCTUnwrap(document.objects.first as? EllipseObject).rect
        XCTAssertEqual(rect.width, rect.height, accuracy: 0.001)
        XCTAssertEqual(rect.width, 140, accuracy: 0.001)
    }

    func testShiftDragSnapsANearHorizontalLineFlat() throws {
        let (view, document) = makeCanvas(tool: .line)

        drag(view, from: NSPoint(x: 100, y: 300), to: NSPoint(x: 280, y: 288), modifierFlags: .shift)

        let line = try XCTUnwrap(document.objects.first as? LineObject)
        XCTAssertEqual(line.end.y, line.start.y, accuracy: 0.001)
        // The 45° snap rotates the drag rather than projecting it, so the line
        // keeps the length the pointer implied.
        let length = hypot(line.end.x - line.start.x, line.end.y - line.start.y)
        XCTAssertEqual(length, hypot(180, 12), accuracy: 0.001)
    }

    func testTogglingShiftMidDragUpdatesThePreviewLive() throws {
        let (view, _) = makeCanvas(tool: .rectangle)

        view.mouseDown(with: mouseEvent(.leftMouseDown, at: NSPoint(x: 100, y: 400)))
        view.mouseDragged(with: mouseEvent(.leftMouseDragged, at: NSPoint(x: 300, y: 320)))

        // The canvas is flipped, so the mouse-down at window y 400 anchors the
        // drag at image y 200 (view height 600).
        let anchor = CGPoint(x: 100, y: 200)

        let freeEnd = try XCTUnwrap(view.previewDragEnd)
        XCTAssertNotEqual(abs(freeEnd.x - anchor.x), abs(freeEnd.y - anchor.y), accuracy: 0.001)

        view.flagsChanged(with: flagsChangedEvent(modifierFlags: .shift))
        let lockedEnd = try XCTUnwrap(view.previewDragEnd)
        XCTAssertEqual(abs(lockedEnd.x - anchor.x), abs(lockedEnd.y - anchor.y), accuracy: 0.001)

        view.flagsChanged(with: flagsChangedEvent(modifierFlags: []))
        XCTAssertEqual(try XCTUnwrap(view.previewDragEnd), freeEnd)
    }

    func testShiftDoesNotConstrainThePreviewForFreehand() throws {
        let (view, _) = makeCanvas(tool: .freehand)

        view.mouseDown(with: mouseEvent(.leftMouseDown, at: NSPoint(x: 100, y: 400)))
        view.mouseDragged(with: mouseEvent(.leftMouseDragged, at: NSPoint(x: 300, y: 320)))
        let free = try XCTUnwrap(view.previewDragEnd)

        view.flagsChanged(with: flagsChangedEvent(modifierFlags: .shift))
        XCTAssertEqual(try XCTUnwrap(view.previewDragEnd), free, "Freehand strokes are not constrained by Shift")
    }

    func testShiftHeldBeforeMouseDownStillConstrainsTheDrag() throws {
        let (view, document) = makeCanvas(tool: .rectangle)

        // Shift is already down when the drag starts, so no flagsChanged arrives
        // during it — the lock has to come from mouseDown's modifier flags.
        view.mouseDown(with: mouseEvent(.leftMouseDown, at: NSPoint(x: 100, y: 400), modifierFlags: .shift))
        view.mouseUp(with: mouseEvent(.leftMouseUp, at: NSPoint(x: 300, y: 320), modifierFlags: .shift))

        let rect = try XCTUnwrap(document.objects.first as? RectangleObject).rect
        XCTAssertEqual(rect.width, rect.height, accuracy: 0.001)
    }

    func testShiftPlusCCommitsARectangleCenteredOnClick() throws {
        let (view, document) = makeCanvas(tool: .rectangle)

        view.mouseDown(with: mouseEvent(.leftMouseDown, at: NSPoint(x: 100, y: 400), modifierFlags: .shift))
        view.mouseDragged(with: mouseEvent(.leftMouseDragged, at: NSPoint(x: 300, y: 320), modifierFlags: .shift))
        view.handleCenterLockKeyEvent(keyEvent(keyCode: 8, characters: "c", modifierFlags: .shift))
        view.mouseUp(with: mouseEvent(.leftMouseUp, at: NSPoint(x: 300, y: 320), modifierFlags: .shift))

        let rect = try XCTUnwrap(document.objects.first as? RectangleObject).rect
        XCTAssertEqual(rect.origin.x, -100, accuracy: 0.001)
        XCTAssertEqual(rect.origin.y, 0, accuracy: 0.001)
        XCTAssertEqual(rect.width, 400, accuracy: 0.001)
        XCTAssertEqual(rect.height, 400, accuracy: 0.001)
        XCTAssertEqual(rect.midX, 100, accuracy: 0.001)
        XCTAssertEqual(rect.midY, 200, accuracy: 0.001)
    }

    func testShiftPlusCCommitsACircularEllipseCenteredOnClick() throws {
        let (view, document) = makeCanvas(tool: .ellipse)

        view.mouseDown(with: mouseEvent(.leftMouseDown, at: NSPoint(x: 120, y: 420), modifierFlags: .shift))
        view.mouseDragged(with: mouseEvent(.leftMouseDragged, at: NSPoint(x: 260, y: 380), modifierFlags: .shift))
        view.handleCenterLockKeyEvent(keyEvent(keyCode: 8, characters: "c", modifierFlags: .shift))
        view.mouseUp(with: mouseEvent(.leftMouseUp, at: NSPoint(x: 260, y: 380), modifierFlags: .shift))

        let rect = try XCTUnwrap(document.objects.first as? EllipseObject).rect
        XCTAssertEqual(rect.width, rect.height, accuracy: 0.001)
        XCTAssertEqual(rect.midX, 120, accuracy: 0.001)
        XCTAssertEqual(rect.midY, 180, accuracy: 0.001)
    }

    func testShiftPlusCCommitsALineCenteredOnClick() throws {
        let (view, document) = makeCanvas(tool: .line)

        view.mouseDown(with: mouseEvent(.leftMouseDown, at: NSPoint(x: 100, y: 300), modifierFlags: .shift))
        view.mouseDragged(with: mouseEvent(.leftMouseDragged, at: NSPoint(x: 280, y: 288), modifierFlags: .shift))
        view.handleCenterLockKeyEvent(keyEvent(keyCode: 8, characters: "c", modifierFlags: .shift))
        view.mouseUp(with: mouseEvent(.leftMouseUp, at: NSPoint(x: 280, y: 288), modifierFlags: .shift))

        let line = try XCTUnwrap(document.objects.first as? LineObject)
        let click = CGPoint(x: 100, y: 300)
        XCTAssertEqual((line.start.x + line.end.x) / 2, click.x, accuracy: 0.001)
        XCTAssertEqual((line.start.y + line.end.y) / 2, click.y, accuracy: 0.001)
        XCTAssertEqual(line.end.y, line.start.y, accuracy: 0.001)
    }

    func testTogglingCMidDragRecentersThePreviewLive() throws {
        let (view, _) = makeCanvas(tool: .rectangle)

        view.mouseDown(with: mouseEvent(.leftMouseDown, at: NSPoint(x: 100, y: 400)))
        view.mouseDragged(with: mouseEvent(.leftMouseDragged, at: NSPoint(x: 300, y: 320)))
        view.flagsChanged(with: flagsChangedEvent(modifierFlags: .shift))

        let cornerStart = try XCTUnwrap(view.previewDragStart)
        XCTAssertEqual(cornerStart.x, 100, accuracy: 0.001)
        XCTAssertEqual(cornerStart.y, 200, accuracy: 0.001)

        view.handleCenterLockKeyEvent(keyEvent(keyCode: 8, characters: "c", modifierFlags: .shift))
        let centeredStart = try XCTUnwrap(view.previewDragStart)
        let centeredEnd = try XCTUnwrap(view.previewDragEnd)
        XCTAssertEqual((centeredStart.x + centeredEnd.x) / 2, 100, accuracy: 0.001)
        XCTAssertEqual((centeredStart.y + centeredEnd.y) / 2, 200, accuracy: 0.001)

        view.handleCenterLockKeyEvent(keyEvent(type: .keyUp, keyCode: 8, characters: "c", modifierFlags: .shift))
        let restored = try XCTUnwrap(view.previewDragStart)
        XCTAssertEqual(restored.x, cornerStart.x, accuracy: 0.001)
        XCTAssertEqual(restored.y, cornerStart.y, accuracy: 0.001)
    }

    func testShiftPlusCDoesNotConstrainFreehand() throws {
        let (view, _) = makeCanvas(tool: .freehand)

        view.mouseDown(with: mouseEvent(.leftMouseDown, at: NSPoint(x: 100, y: 400)))
        view.mouseDragged(with: mouseEvent(.leftMouseDragged, at: NSPoint(x: 300, y: 320)))
        let free = try XCTUnwrap(view.previewDragEnd)

        view.flagsChanged(with: flagsChangedEvent(modifierFlags: .shift))
        view.handleCenterLockKeyEvent(keyEvent(keyCode: 8, characters: "c", modifierFlags: .shift))
        XCTAssertEqual(try XCTUnwrap(view.previewDragEnd), free)
    }

    func testAllDrawingToolsIncludingTextAreSticky() {
        for tool in AnnotationTool.allCases where tool != .select {
            XCTAssertTrue(
                AnnotationCanvasView.stickyTools.contains(tool),
                "Expected \(tool) to stay active after creating an annotation"
            )
        }
    }

    func testTextToolStaysActiveAcrossMultipleTextAnnotations() throws {
        let (view, document) = makeCanvas(tool: .text)
        var switchedToSelect = false
        view.onObjectCreated = {
            if !AnnotationCanvasView.stickyTools.contains(view.currentTool) {
                switchedToSelect = true
                view.currentTool = .select
            }
        }

        // First click opens inline text editor.
        click(view, at: NSPoint(x: 120, y: 460))
        XCTAssertTrue(view.isEditingText)
        let firstTextView = try XCTUnwrap(view.firstSubview(of: NSTextView.self))
        firstTextView.insertText("First", replacementRange: NSRange(location: 0, length: 0))

        // Clicking outside commits the first label without spawning an empty box
        // on the same click and keeps the Text tool active.
        click(view, at: NSPoint(x: 420, y: 260))
        XCTAssertFalse(view.isEditingText)
        XCTAssertFalse(switchedToSelect)
        XCTAssertEqual(view.currentTool, .text)
        XCTAssertEqual(document.objects.count, 1)
        let firstObject = try XCTUnwrap(document.objects.first as? TextObject)
        XCTAssertEqual(firstObject.text, "First")
        XCTAssertEqual(document.selectedObjectID, firstObject.id)

        // Next click immediately opens a new text box without re-selecting the tool,
        // and clears the prior selection so toolbar edits don't mutate the first box.
        click(view, at: NSPoint(x: 420, y: 260))
        XCTAssertTrue(view.isEditingText)
        XCTAssertNil(document.selectedObjectID)
        let secondTextView = try XCTUnwrap(view.firstSubview(of: NSTextView.self))
        secondTextView.insertText("Second", replacementRange: NSRange(location: 0, length: 0))

        view.commitTextEditingIfNeeded()
        XCTAssertFalse(view.isEditingText)
        XCTAssertFalse(switchedToSelect)
        XCTAssertEqual(view.currentTool, .text)
        XCTAssertEqual(document.objects.count, 2)
        XCTAssertEqual((document.objects.last as? TextObject)?.text, "Second")
    }

    func testOutsideClickWhileReeditingInSelectModeFallsThroughToSelectAnotherObject() throws {
        let (view, document) = makeCanvas(tool: .select)
        let text = TextObject(text: "Hello", origin: CGPoint(x: 100, y: 120), boxSize: CGSize(width: 140, height: 50))
        let rect = RectangleObject(
            rect: CGRect(x: 360, y: 300, width: 120, height: 80),
            style: StrokeStyle(filled: true)
        )
        document.addObject(text)
        document.addObject(rect)
        document.clearSelection()

        // Double-click text in flipped canvas coordinates (view height = 600 -> window y = 600 - imageY).
        view.mouseDown(with: mouseEvent(.leftMouseDown, at: NSPoint(x: 140, y: 460), clickCount: 2))
        XCTAssertTrue(view.isEditingText)

        // Click on the rectangle outside the text editor -> commits text AND selects rectangle.
        click(view, at: NSPoint(x: 420, y: 260))
        XCTAssertFalse(view.isEditingText)
        XCTAssertEqual(document.selectedObjectID, rect.id)
    }

    func testNumberKeysTrackVisibleOrderAndStayInTheirEditor() throws {
        let keys = ["annotationLastTool", AppSettings.annotationToolOrderKey, AppSettings.annotationHiddenToolsKey]
        let previous = keys.map { UserDefaults.standard.object(forKey: $0) }
        defer { for (key, value) in zip(keys, previous) { UserDefaults.standard.set(value, forKey: key) } }
        UserDefaults.standard.set("arrow", forKey: keys[0])
        UserDefaults.standard.set("ellipse,line,rectangle", forKey: keys[1])
        UserDefaults.standard.set("ellipse", forKey: keys[2])

        let editor = try makeEditor()
        defer { editor.close() }
        editor.show()
        pumpRunLoop()
        let canvas = try XCTUnwrap(editor.contentView?.firstSubview(of: AnnotationCanvasNSView.self))
        func send(_ window: NSWindow, _ code: UInt16, _ key: String, _ flags: NSEvent.ModifierFlags = []) {
            NSApp.sendEvent(keyEvent(keyCode: code, characters: key, modifierFlags: flags, windowNumber: window.windowNumber))
            pumpRunLoop()
        }

        send(editor, 18, "&")
        XCTAssertEqual(canvas.currentTool, .line)
        UserDefaults.standard.set("line", forKey: keys[2])
        pumpRunLoop()
        send(editor, 18, "1", .command)
        XCTAssertEqual(canvas.currentTool, .ellipse)
        send(editor, 37, "l")
        XCTAssertEqual(canvas.currentTool, .line, "Hidden tools still have letter shortcuts")

        let inline = InlineAnnotationEditorWindow(
            image: try makeImage(width: 400, height: 300), screen: try XCTUnwrap(NSScreen.main),
            screenLocalRect: CGRect(x: 100, y: 100, width: 400, height: 300),
            onSave: { _ in }, onCopy: { _ in }, onPin: { _, _ in }, onClose: {}
        )
        defer { inline.close() }
        inline.show()
        pumpRunLoop()
        let inlineCanvas = try XCTUnwrap(inline.contentView?.firstSubview(of: AnnotationCanvasNSView.self))
        XCTAssertEqual(inlineCanvas.currentTool, .line)
        send(inline, 83, "1", [.command, .numericPad])
        XCTAssertEqual(inlineCanvas.currentTool, .select)
        XCTAssertEqual(canvas.currentTool, .line)
        send(inline, 3, "f")
        XCTAssertEqual(inlineCanvas.currentTool, .freehand)
        XCTAssertEqual(canvas.currentTool, .line)

        let other = NSPanel(contentRect: CGRect(x: 0, y: 0, width: 200, height: 80),
                            styleMask: .titled, backing: .buffered, defer: false)
        defer { other.close() }
        other.makeKeyAndOrderFront(nil)
        send(other, 19, "2", .command)
        send(other, 0, "a")
        XCTAssertEqual(inlineCanvas.currentTool, .freehand)
        XCTAssertEqual(canvas.currentTool, .line)
    }

    func testNumberKeysLeaveFocusedFieldsAlone() throws {
        let keys = ["annotationLastTool", AppSettings.annotationToolOrderKey, AppSettings.annotationHiddenToolsKey]
        let previous = keys.map { UserDefaults.standard.object(forKey: $0) }
        defer { for (key, value) in zip(keys, previous) { UserDefaults.standard.set(value, forKey: key) } }
        UserDefaults.standard.set("arrow", forKey: keys[0])
        UserDefaults.standard.set("", forKey: keys[1])
        UserDefaults.standard.set("", forKey: keys[2])

        let editor = try makeEditor()
        defer { editor.close() }
        editor.show()
        pumpRunLoop()
        let canvas = try XCTUnwrap(editor.contentView?.firstSubview(of: AnnotationCanvasNSView.self))
        let field = NSTextField(frame: CGRect(x: 0, y: 0, width: 120, height: 24))
        editor.contentView?.addSubview(field)
        XCTAssertTrue(editor.makeFirstResponder(field))
        for flags: NSEvent.ModifierFlags in [[], .command] {
            NSApp.sendEvent(keyEvent(keyCode: 18, characters: "1", modifierFlags: flags, windowNumber: editor.windowNumber))
        }
        pumpRunLoop()
        XCTAssertEqual(field.currentEditor()?.string, "1")
        XCTAssertEqual(canvas.currentTool, .arrow)
    }

    func testFullEditorKeepsTextToolActiveAcrossMultipleLabelsAndNextSession() throws {
        let previousTool = UserDefaults.standard.object(forKey: "annotationLastTool")
        UserDefaults.standard.set(AnnotationTool.arrow.rawValue, forKey: "annotationLastTool")
        defer { UserDefaults.standard.set(previousTool, forKey: "annotationLastTool") }

        let image = try makeImage(width: 600, height: 400)
        let window1 = AnnotationEditorWindow(
            image: image,
            screenshotOutput: ScreenshotOutputOptions(format: .png, quality: 0.85),
            screenshotFilenameTemplate: "Screenshot",
            onSave: { _ in true },
            onCopy: { _ in },
            onPin: { _, _ in },
            onClose: {}
        )
        defer { window1.close() }

        window1.show()
        pumpRunLoop()
        window1.contentView?.layoutSubtreeIfNeeded()
        let canvas1 = try XCTUnwrap(window1.contentView?.firstSubview(of: AnnotationCanvasNSView.self))
        XCTAssertEqual(canvas1.currentTool, .arrow)

        // Press 'T' shortcut through the live AnnotationToolShortcutMonitor.
        NSApp.sendEvent(keyEvent(keyCode: 17, characters: "t", modifierFlags: [], windowNumber: window1.windowNumber))
        pumpRunLoop(until: { canvas1.currentTool == .text })
        XCTAssertEqual(canvas1.currentTool, .text)
        XCTAssertEqual(UserDefaults.standard.string(forKey: "annotationLastTool"), AnnotationTool.text.rawValue)

        // Place first text label and commit by clicking outside on the canvas.
        let point1 = canvas1.convert(NSPoint(x: 80, y: 80), to: nil)
        let point2 = canvas1.convert(NSPoint(x: 320, y: 220), to: nil)
        click(canvas1, at: point1, windowNumber: window1.windowNumber)
        pumpRunLoop()
        XCTAssertTrue(canvas1.isEditingText)
        let textView1 = try XCTUnwrap(canvas1.firstSubview(of: NSTextView.self))
        textView1.insertText("First Label", replacementRange: NSRange(location: 0, length: 0))

        click(canvas1, at: point2, windowNumber: window1.windowNumber)
        pumpRunLoop()
        XCTAssertFalse(canvas1.isEditingText, "Outside click should commit without spawning an empty box")
        XCTAssertEqual(canvas1.currentTool, .text, "Text tool must remain active after committing")
        XCTAssertEqual(UserDefaults.standard.string(forKey: "annotationLastTool"), AnnotationTool.text.rawValue)
        XCTAssertEqual((window1.document.objects.first as? TextObject)?.text, "First Label")

        // Immediately place a second label WITHOUT pressing T again.
        click(canvas1, at: point2, windowNumber: window1.windowNumber)
        pumpRunLoop()
        XCTAssertTrue(canvas1.isEditingText)
        XCTAssertNil(window1.document.selectedObjectID)
        let textView2 = try XCTUnwrap(canvas1.firstSubview(of: NSTextView.self))
        textView2.insertText("Second Label", replacementRange: NSRange(location: 0, length: 0))

        // Commit via Esc — Text tool should still stay active.
        let escEvent = keyEvent(keyCode: 53, characters: "\u{1B}", modifierFlags: [], windowNumber: window1.windowNumber)
        if !window1.performKeyEquivalent(with: escEvent) {
            textView2.keyDown(with: escEvent)
        }
        pumpRunLoop()
        XCTAssertFalse(canvas1.isEditingText)
        XCTAssertEqual(canvas1.currentTool, .text)
        XCTAssertEqual(window1.document.objects.compactMap { ($0 as? TextObject)?.text }, ["First Label", "Second Label"])
        XCTAssertEqual(UserDefaults.standard.string(forKey: "annotationLastTool"), AnnotationTool.text.rawValue)

        // Open a second editor session: Text tool must still be active on reopen.
        let window2 = AnnotationEditorWindow(
            image: image,
            screenshotOutput: ScreenshotOutputOptions(format: .png, quality: 0.85),
            screenshotFilenameTemplate: "Screenshot",
            onSave: { _ in true },
            onCopy: { _ in },
            onPin: { _, _ in },
            onClose: {}
        )
        defer { window2.close() }

        window2.show()
        pumpRunLoop()
        window2.contentView?.layoutSubtreeIfNeeded()
        let canvas2 = try XCTUnwrap(window2.contentView?.firstSubview(of: AnnotationCanvasNSView.self))
        XCTAssertEqual(canvas2.currentTool, .text)

        let point3 = canvas2.convert(NSPoint(x: 120, y: 120), to: nil)
        click(canvas2, at: point3, windowNumber: window2.windowNumber)
        pumpRunLoop()
        XCTAssertTrue(canvas2.isEditingText, "Clicking directly in a new session should start text editing without re-selecting T")
    }

    func testInlineEditorKeepsTextToolActiveAcrossMultipleLabels() throws {
        let previousTool = UserDefaults.standard.object(forKey: "annotationLastTool")
        UserDefaults.standard.set(AnnotationTool.text.rawValue, forKey: "annotationLastTool")
        defer { UserDefaults.standard.set(previousTool, forKey: "annotationLastTool") }

        let screen = try XCTUnwrap(NSScreen.main)
        let window = InlineAnnotationEditorWindow(
            image: try makeImage(width: 400, height: 300),
            screen: screen,
            screenLocalRect: CGRect(x: 100, y: 100, width: 400, height: 300),
            onSave: { _ in },
            onCopy: { _ in },
            onPin: { _, _ in },
            onClose: {}
        )
        defer { window.close() }

        window.show()
        pumpRunLoop()
        window.contentView?.layoutSubtreeIfNeeded()
        let canvas = try XCTUnwrap(window.contentView?.firstSubview(of: AnnotationCanvasNSView.self))
        XCTAssertEqual(canvas.currentTool, .text)

        let point1 = canvas.convert(NSPoint(x: 60, y: 60), to: nil)
        let point2 = canvas.convert(NSPoint(x: 240, y: 180), to: nil)

        click(canvas, at: point1, windowNumber: window.windowNumber)
        pumpRunLoop()
        XCTAssertTrue(canvas.isEditingText)
        let tv1 = try XCTUnwrap(canvas.firstSubview(of: NSTextView.self))
        tv1.insertText("Inline 1", replacementRange: NSRange(location: 0, length: 0))

        click(canvas, at: point2, windowNumber: window.windowNumber)
        pumpRunLoop()
        XCTAssertFalse(canvas.isEditingText)
        XCTAssertEqual(canvas.currentTool, .text)

        click(canvas, at: point2, windowNumber: window.windowNumber)
        pumpRunLoop()
        XCTAssertTrue(canvas.isEditingText)
        let tv2 = try XCTUnwrap(canvas.firstSubview(of: NSTextView.self))
        tv2.insertText("Inline 2", replacementRange: NSRange(location: 0, length: 0))

        canvas.commitTextEditingIfNeeded()
        pumpRunLoop()
        XCTAssertEqual(canvas.currentTool, .text)
        XCTAssertEqual(window.document.objects.compactMap { ($0 as? TextObject)?.text }, ["Inline 1", "Inline 2"])
    }

    // MARK: - Loupe

    func testDraggingTheLoupeToolSetsItsRadiusFromTheCenter() throws {
        let (view, document) = makeCanvas(tool: .loupe)
        view.loupeMagnification = 3
        drag(view, from: NSPoint(x: 200, y: 400), to: NSPoint(x: 260, y: 320))

        let loupe = try XCTUnwrap(document.objects.first as? LoupeObject)
        XCTAssertEqual(loupe.center, CGPoint(x: 200, y: 200))
        XCTAssertEqual(loupe.radius, 100, accuracy: 0.001)
        XCTAssertEqual(loupe.magnification, 3)
        XCTAssertEqual(document.selectedObjectID, loupe.id)
    }

    func testClickingWithTheLoupeToolMakesAComfortableSize() throws {
        let (view, document) = makeCanvas(tool: .loupe)
        view.zoomScale = 0.5
        click(view, at: NSPoint(x: 200, y: 400))

        let loupe = try XCTUnwrap(document.objects.first as? LoupeObject)
        XCTAssertEqual(loupe.center, CGPoint(x: 400, y: 400))
        XCTAssertEqual(loupe.radius, 120, "60 pt on screen")
    }

    func testLoupeMovesResizesCopiesAndUndoes() throws {
        let (view, document) = makeCanvas(tool: .select)
        view.annotationClipboard = AnnotationClipboard()
        document.addObject(LoupeObject(center: CGPoint(x: 300, y: 300), radius: 80))

        drag(view, from: NSPoint(x: 300, y: 300), to: NSPoint(x: 340, y: 320))
        XCTAssertEqual((document.selectedObject as? LoupeObject)?.center, CGPoint(x: 340, y: 280))

        // Each handle sits on the round border: radius, half the ring, then 6 pt.
        let offset = (80 + 1.5 + 6) / 2.0.squareRoot()
        for (x, y) in [(-1.0, -1.0), (1, -1), (-1, 1), (1, 1)] {
            let loupe = try XCTUnwrap(document.objects.first as? LoupeObject)
            document.selectObject(id: loupe.id)
            let handle = NSPoint(x: 340 + x * offset, y: 600 - (280 + y * offset))
            drag(view, from: handle, to: NSPoint(x: handle.x + x * 20, y: handle.y - y * 20))
            XCTAssertEqual(loupe.radius, 80 + 20 * 2.0.squareRoot(), accuracy: 0.001)
            XCTAssertEqual(loupe.center, CGPoint(x: 340, y: 280))
            view.keyDown(with: keyEvent(keyCode: 6, characters: "z", modifierFlags: .command))
            XCTAssertEqual((document.objects.first as? LoupeObject)?.radius, 80)
        }

        document.selectObject(id: document.objects.first?.id)
        view.keyDown(with: keyEvent(keyCode: 8, characters: "c", modifierFlags: .command))
        view.keyDown(with: keyEvent(keyCode: 9, characters: "v", modifierFlags: .command))
        XCTAssertEqual(document.objects.compactMap { ($0 as? LoupeObject)?.radius }, [80, 80])
        view.keyDown(with: keyEvent(keyCode: 51, characters: "\u{7F}", modifierFlags: []))
        XCTAssertEqual(document.objects.count, 1)
        view.keyDown(with: keyEvent(keyCode: 6, characters: "z", modifierFlags: .command))
        XCTAssertEqual(document.objects.count, 2)
        view.keyDown(with: keyEvent(keyCode: 6, characters: "z", modifierFlags: [.command, .shift]))
        XCTAssertEqual(document.objects.count, 1)
    }

    /// Checks what is on screen, during the drag and after it, not the export.
    func testLiveLoupeEnlargesContentButNotRedactedContent() throws {
        let secret = CGRect(x: 180, y: 180, width: 40, height: 40)
        for mode in [nil] + RedactionMode.allCases.map(Optional.some) {
            let (view, document) = makeCanvas(tool: .loupe)
            view.sourceImage = try makeImage(width: 800, height: 600, red: secret)
            if let mode {
                let redaction = PixelateObject(rect: secret, blockSize: 12, mode: mode)
                redaction.style = StrokeStyle(color: .black)
                document.addObject(redaction)
                document.clearSelection()
            }
            func isEnlarged() throws -> Bool {
                let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
                view.cacheDisplay(in: view.bounds, to: bitmap)
                let scale = CGFloat(bitmap.pixelsWide) / view.bounds.width
                // Outside the original, where only the enlarged copy can be red.
                let color = try XCTUnwrap(bitmap.colorAt(x: Int(170 * scale), y: Int(200 * scale))?.usingColorSpace(.deviceRGB))
                return color.redComponent > 0.6 && color.greenComponent < 0.5
            }
            // A uniform secret keeps its color when pixelated or blurred; only solid hides it.
            let expected = mode != .solid
            XCTAssertFalse(try isEnlarged())
            view.mouseDown(with: mouseEvent(.leftMouseDown, at: NSPoint(x: 200, y: 400)))
            view.mouseDragged(with: mouseEvent(.leftMouseDragged, at: NSPoint(x: 280, y: 400)))
            XCTAssertEqual(try isEnlarged(), expected, "\(String(describing: mode)) while dragging")
            view.mouseUp(with: mouseEvent(.leftMouseUp, at: NSPoint(x: 280, y: 400)))
            XCTAssertEqual(try isEnlarged(), expected, "\(String(describing: mode))")
        }
    }

    func testEditorMagnificationControlUpdatesTheSelectedLoupe() throws {
        let keys = ["annotationLastTool", AnnotationToolbarLoupeMagnificationControl.storageKey]
        let previous = keys.map { UserDefaults.standard.object(forKey: $0) }
        defer { for (key, value) in zip(keys, previous) { UserDefaults.standard.set(value, forKey: key) } }
        UserDefaults.standard.set(AnnotationTool.arrow.rawValue, forKey: keys[0])
        UserDefaults.standard.removeObject(forKey: keys[1])

        let window = try makeEditor()
        defer { window.close() }
        window.show()
        pumpRunLoop()
        let canvas = try XCTUnwrap(window.contentView?.firstSubview(of: AnnotationCanvasNSView.self))
        NSApp.sendEvent(keyEvent(keyCode: 46, characters: "m", modifierFlags: [], windowNumber: window.windowNumber))
        pumpRunLoop(until: { canvas.currentTool == .loupe })
        XCTAssertEqual(canvas.currentTool, .loupe)

        click(canvas, at: canvas.convert(NSPoint(x: 150, y: 100), to: nil), windowNumber: window.windowNumber)
        pumpRunLoop()
        let loupe = try XCTUnwrap(window.document.selectedObject as? LoupeObject)
        XCTAssertEqual(loupe.magnification, 2)
        for (index, magnification) in LoupeObject.magnifications.enumerated() {
            try clickMagnification(index, in: window)
            XCTAssertEqual(loupe.magnification, magnification)
            XCTAssertEqual(canvas.loupeMagnification, magnification)
            XCTAssertEqual(UserDefaults.standard.double(forKey: keys[1]), Double(magnification))
        }

        // Picked again with the Select tool; a choice equal to the stored one must still apply.
        UserDefaults.standard.set(AnnotationTool.select.rawValue, forKey: keys[0])
        pumpRunLoop(until: { canvas.currentTool == .select })
        loupe.magnification = 3
        window.document.selectObject(id: loupe.id)
        pumpRunLoop()
        try clickMagnification(3, in: window)
        XCTAssertEqual(loupe.magnification, 4)
    }

    // MARK: - Option-drag

    func testOptionDragDuplicatesOnceWithFullOffsetAndOneUndo() {
        let objects: [any AnnotationObject] = [
            ArrowObject(start: CGPoint(x: 100, y: 200), end: CGPoint(x: 300, y: 200)),
            TextObject(text: "Hello", origin: CGPoint(x: 100, y: 180), boxSize: CGSize(width: 140, height: 50)),
            CounterObject(center: CGPoint(x: 150, y: 200), number: 7),
            FreehandObject(points: [CGPoint(x: 100, y: 200), CGPoint(x: 200, y: 200)]),
        ]
        for object in objects {
            let (view, document) = makeCanvas(tool: .select)
            document.addObject(object)
            document.clearSelection()
            let original = object.bounds
            let moved = original.offsetBy(dx: 40, dy: -20)
            view.mouseDown(with: mouseEvent(.leftMouseDown, at: NSPoint(x: 150, y: 400), modifierFlags: .option))
            XCTAssertEqual(document.selectedObjectID, object.id)
            view.mouseDragged(with: mouseEvent(.leftMouseDragged, at: NSPoint(x: 152, y: 400), modifierFlags: .option))
            XCTAssertEqual(document.objects.count, 1)
            view.flagsChanged(with: flagsChangedEvent(modifierFlags: []))
            view.mouseDragged(with: mouseEvent(.leftMouseDragged, at: NSPoint(x: 160, y: 400)))
            XCTAssertEqual(document.selectedObject?.bounds, original.offsetBy(dx: 10, dy: 0))
            view.mouseDragged(with: mouseEvent(.leftMouseDragged, at: NSPoint(x: 190, y: 420)))
            view.mouseUp(with: mouseEvent(.leftMouseUp, at: NSPoint(x: 190, y: 420)))

            XCTAssertEqual(document.objects.map(\.bounds), [original, moved])
            XCTAssertEqual(document.selectedObjectID, document.objects.last?.id)
            XCTAssertNotEqual(document.selectedObjectID, object.id)
            if object is CounterObject {
                XCTAssertEqual((document.selectedObject as? CounterObject)?.number, 7)
            }
            view.keyDown(with: keyEvent(keyCode: 6, characters: "z", modifierFlags: .command))
            XCTAssertEqual(document.objects.map(\.bounds), [original])
            view.keyDown(with: keyEvent(keyCode: 6, characters: "z", modifierFlags: [.command, .shift]))
            XCTAssertEqual(document.objects.map(\.bounds), [original, moved])
        }
    }

    func testOptionClickAndSmallDragPreserveUndoHistoryAtDifferentZooms() {
        for zoom: CGFloat in [0.5, 2] {
            let (view, document) = makeCanvas(tool: .select)
            view.zoomScale = zoom
            let center = CGPoint(x: 100, y: 100)
            document.addObject(CounterObject(center: center, number: 1))
            let start = NSPoint(x: 100 * zoom, y: 600 - 100 * zoom)
            let canUndo = document.canUndo
            click(view, at: start, modifierFlags: .option)
            drag(view, from: start, to: NSPoint(x: start.x + 2, y: start.y), modifierFlags: .option)
            XCTAssertEqual(document.canUndo, canUndo)
            XCTAssertEqual(document.objects.count, 1)
            XCTAssertEqual((document.selectedObject as? CounterObject)?.center, center)
            document.undo()
            XCTAssertTrue(document.objects.isEmpty)
            document.redo()
            drag(view, from: start, to: NSPoint(x: start.x + 4, y: start.y), modifierFlags: .option)
            XCTAssertEqual(document.objects.count, 2)
            XCTAssertEqual((document.selectedObject as? CounterObject)?.center, CGPoint(x: 100 + 4 / zoom, y: 100))
        }
    }

    func testOnlyOptionAtMouseDownEnablesDuplication() {
        let modifiers: [NSEvent.ModifierFlags] = [[], .shift, [.shift, .option], [.command, .option], [.control, .option]]
        for flags in modifiers {
            let (view, document) = makeCanvas(tool: .select)
            let counter = CounterObject(center: CGPoint(x: 150, y: 200), number: 1)
            document.addObject(counter)
            view.mouseDown(with: mouseEvent(.leftMouseDown, at: NSPoint(x: 150, y: 400), modifierFlags: flags))
            view.flagsChanged(with: flagsChangedEvent(modifierFlags: .option))
            view.mouseDragged(with: mouseEvent(.leftMouseDragged, at: NSPoint(x: 190, y: 420), modifierFlags: .option))
            view.mouseUp(with: mouseEvent(.leftMouseUp, at: NSPoint(x: 190, y: 420), modifierFlags: .option))
            XCTAssertEqual(document.objects.count, 1)
            XCTAssertEqual(counter.center, CGPoint(x: 190, y: 180))
        }
    }

    func testOptionDragRespectsHandlesAndDrawingTools() {
        let (view, document) = makeCanvas(tool: .select)
        let rect = RectangleObject(rect: CGRect(x: 100, y: 100, width: 100, height: 100), style: StrokeStyle(filled: true))
        document.addObject(rect)
        drag(view, from: NSPoint(x: 206, y: 394), to: NSPoint(x: 226, y: 384), modifierFlags: .option)
        XCTAssertEqual(rect.rect.size, CGSize(width: 120, height: 110))
        XCTAssertEqual(document.objects.count, 1)

        view.currentTool = .arrow
        drag(view, from: NSPoint(x: 150, y: 450), to: NSPoint(x: 300, y: 450), modifierFlags: .option)
        view.currentTool = .select
        drag(view, from: NSPoint(x: 300, y: 450), to: NSPoint(x: 320, y: 430), modifierFlags: .option)
        XCTAssertEqual((document.selectedObject as? ArrowObject)?.end, CGPoint(x: 320, y: 170))
        XCTAssertEqual(document.objects.count, 2)
    }

    func testOptionClickUsesCounterButtonsAndDoubleClickEditsText() {
        let (view, document) = makeCanvas(tool: .select)
        let counter = CounterObject(center: CGPoint(x: 150, y: 200), number: 1)
        document.addObject(counter)
        click(view, at: NSPoint(x: 162, y: 362), modifierFlags: .option)
        XCTAssertEqual(counter.number, 2)
        click(view, at: NSPoint(x: 138, y: 362), modifierFlags: .option)
        XCTAssertEqual(counter.number, 1)
        click(view, at: NSPoint(x: 192, y: 426), modifierFlags: .option)
        XCTAssertTrue(document.objects.isEmpty)

        document.addObject(TextObject(text: "Hello", origin: CGPoint(x: 100, y: 180), boxSize: CGSize(width: 140, height: 50)))
        click(view, at: NSPoint(x: 150, y: 400), modifierFlags: .option, clickCount: 2)
        XCTAssertTrue(view.isEditingText)
        XCTAssertEqual(document.objects.count, 1)
    }

    func testShortcutsDuringOptionDragDoNotRestartDuplication() {
        let shortcuts = [
            keyEvent(keyCode: 2, characters: "d", modifierFlags: .command),
            keyEvent(keyCode: 9, characters: "v", modifierFlags: .command),
            keyEvent(keyCode: 51, characters: "\u{7F}", modifierFlags: []),
        ]
        for shortcut in shortcuts {
            for crossedThreshold in [false, true] {
                let (view, document) = makeCanvas(tool: .select)
                view.annotationClipboard = AnnotationClipboard()
                let counter = CounterObject(center: CGPoint(x: 150, y: 200), number: 1)
                document.addObject(counter)
                view.keyDown(with: keyEvent(keyCode: 8, characters: "c", modifierFlags: .command))
                view.mouseDown(with: mouseEvent(.leftMouseDown, at: NSPoint(x: 150, y: 400), modifierFlags: .option))
                if crossedThreshold {
                    view.mouseDragged(with: mouseEvent(.leftMouseDragged, at: NSPoint(x: 160, y: 400)))
                }
                view.keyDown(with: keyEvent(keyCode: 6, characters: "z", modifierFlags: .command))
                let count = crossedThreshold ? 2 : 1
                XCTAssertEqual(document.objects.count, count)
                view.keyDown(with: shortcut)
                view.mouseDragged(with: mouseEvent(.leftMouseDragged, at: NSPoint(x: 180, y: 400)))
                view.mouseUp(with: mouseEvent(.leftMouseUp, at: NSPoint(x: 180, y: 400)))
                XCTAssertEqual(document.objects.count, count + (shortcut.keyCode == 51 ? -1 : 1))
                XCTAssertEqual(counter.center, CGPoint(x: 150, y: 200))
                document.undo()
                XCTAssertEqual(document.objects.count, count)
                if crossedThreshold { document.undo() }
                XCTAssertEqual(document.objects.count, 1)
                document.undo()
                XCTAssertTrue(document.objects.isEmpty)
            }
        }
    }

    func testEscapeDuringOptionDragDeselectsWithoutAnotherCopyOrUndo() throws {
        let previousTool = UserDefaults.standard.object(forKey: "annotationLastTool")
        defer { UserDefaults.standard.set(previousTool, forKey: "annotationLastTool") }
        UserDefaults.standard.set(AnnotationTool.select.rawValue, forKey: "annotationLastTool")
        let window = try makeEditor()
        defer { window.close() }
        window.show()
        pumpRunLoop()
        let canvas = try XCTUnwrap(window.contentView?.firstSubview(of: AnnotationCanvasNSView.self))
        let center = CGPoint(x: 150, y: 100)
        window.document.addObject(CounterObject(center: center, number: 1))
        let start = canvas.convert(NSPoint(x: center.x * canvas.zoomScale, y: center.y * canvas.zoomScale), to: nil)
        let end = NSPoint(x: start.x + 40, y: start.y)
        canvas.mouseDown(with: mouseEvent(.leftMouseDown, at: start, modifierFlags: .option))
        canvas.mouseDragged(with: mouseEvent(.leftMouseDragged, at: NSPoint(x: start.x + 20, y: start.y)))
        XCTAssertEqual(window.document.objects.count, 2)
        NSApp.sendEvent(keyEvent(keyCode: 53, characters: "\u{1B}", modifierFlags: [], windowNumber: window.windowNumber))
        pumpRunLoop()
        canvas.mouseDragged(with: mouseEvent(.leftMouseDragged, at: end))
        canvas.mouseUp(with: mouseEvent(.leftMouseUp, at: end))
        XCTAssertNil(window.document.selectedObjectID)
        XCTAssertEqual(window.document.objects.count, 2)
        window.document.undo()
        XCTAssertEqual(window.document.objects.count, 1)
        XCTAssertEqual((window.document.objects.first as? CounterObject)?.center, center)
    }

    // MARK: - Arrow keys

    func testArrowKeysNudgeTheSelectedObjectInScreenPoints() throws {
        for (zoom, small, large) in [(CGFloat(1), CGFloat(1), CGFloat(10)), (0.5, 2, 20), (4, 1, 2.5)] {
            let (view, document) = makeCanvas(tool: .rectangle)
            view.zoomScale = zoom
            var changes = 0
            view.onDocumentChanged = { changes += 1 }
            let start = CGRect(x: 100, y: 100, width: 50, height: 40)
            document.addObject(RectangleObject(rect: start))
            func rect() -> CGRect? { (document.objects.first as? RectangleObject)?.rect }

            for (key, dx, dy) in [(UInt16(123), CGFloat(-1), CGFloat(0)), (124, 1, 0), (125, 0, 1), (126, 0, -1)] {
                for (modifiers, step) in [(NSEvent.ModifierFlags(), small), (.shift, large)] {
                    document.selectObject(id: document.objects.first?.id)
                    sendArrow(key, modifiers, to: view)
                    XCTAssertEqual(rect(), start.offsetBy(dx: dx * step, dy: dy * step))
                    view.keyDown(with: keyEvent(keyCode: 6, characters: "z", modifierFlags: .command))
                    XCTAssertEqual(rect(), start)
                }
            }
            XCTAssertEqual(changes, 16)
        }
    }

    func testRepeatedNudgesUndoOneByOneAndRedo() throws {
        let (view, document) = makeCanvas(tool: .select)
        document.addObject(LoupeObject(center: CGPoint(x: 100, y: 100), radius: 40))
        for _ in 0..<3 { sendArrow(124, [], to: view) }
        func x() -> CGFloat? { (document.objects.first as? LoupeObject)?.center.x }
        XCTAssertEqual(x(), 103)
        document.undo()
        XCTAssertEqual(x(), 102)
        document.undo()
        document.undo()
        XCTAssertEqual(x(), 100)
        document.redo()
        XCTAssertEqual(x(), 101)
    }

    func testArrowKeysWithOtherModifiersOrWithoutASelectionDoNotNudge() throws {
        let (view, document) = makeCanvas(tool: .select)
        let object = RectangleObject(rect: CGRect(x: 100, y: 100, width: 50, height: 40))
        document.addObject(object)
        for modifiers in [NSEvent.ModifierFlags.command, .option, .control, [.command, .shift]] {
            sendArrow(124, modifiers, to: view)
        }
        document.clearSelection()
        sendArrow(124, [], to: view)
        XCTAssertEqual(object.rect.minX, 100)
    }

    func testArrowKeysNudgeTheSelectedObjectInTheEditorWindow() throws {
        let window = try makeEditor()
        defer { window.close() }
        window.show()
        pumpRunLoop()
        let canvas = try XCTUnwrap(window.contentView?.firstSubview(of: AnnotationCanvasNSView.self))
        let object = RectangleObject(rect: CGRect(x: 100, y: 100, width: 50, height: 40))
        window.document.addObject(object)
        let function = String(try XCTUnwrap(NSEvent.SpecialKey.rightArrow.unicodeScalar))
        NSApp.sendEvent(keyEvent(
            keyCode: 124, characters: function, modifierFlags: [.numericPad, .function], windowNumber: window.windowNumber
        ))
        XCTAssertEqual(object.rect.minX, 100 + max(1, 1 / canvas.zoomScale), accuracy: 0.001)
    }

    func testSliderDragLeavesCanvasShortcutsAvailable() throws {
        let keys = ["annotationLastTool", "annotationShapeWidth"]
        let previous = keys.map { UserDefaults.standard.object(forKey: $0) }
        defer { for (key, value) in zip(keys, previous) { UserDefaults.standard.set(value, forKey: key) } }
        UserDefaults.standard.set("rectangle", forKey: keys[0])
        UserDefaults.standard.set(3.0, forKey: keys[1])

        let window = try makeEditor()
        defer { window.close() }
        window.show()
        pumpRunLoop()
        let content = try XCTUnwrap(window.contentView)
        let canvas = try XCTUnwrap(content.firstSubview(of: AnnotationCanvasNSView.self))
        canvas.annotationClipboard = AnnotationClipboard()
        let object = RectangleObject(rect: CGRect(x: 100, y: 100, width: 50, height: 40))
        window.document.addObject(object)
        func sliderAnchor(in view: NSView) -> NSView? {
            if view is FloatingTooltipAnchorView, view.bounds.width == 92 { return view }
            return view.subviews.lazy.compactMap(sliderAnchor).first
        }
        let slider = try XCTUnwrap(sliderAnchor(in: content))
        let frame = slider.convert(slider.bounds, to: nil)
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseDragged, .leftMouseUp] {
            let point = NSPoint(x: type == .leftMouseDown ? frame.midX : frame.maxX - 5, y: frame.midY)
            NSApp.sendEvent(mouseEvent(type, at: point, windowNumber: window.windowNumber))
            pumpRunLoop()
        }
        XCTAssertGreaterThan(object.style.lineWidth, 3)
        XCTAssertTrue(window.firstResponder === canvas)

        func send(_ code: UInt16, _ characters: String, _ modifiers: NSEvent.ModifierFlags = []) {
            NSApp.sendEvent(keyEvent(
                keyCode: code, characters: characters, modifierFlags: modifiers, windowNumber: window.windowNumber
            ))
        }
        send(124, "\u{F703}", [.numericPad, .function])
        XCTAssertGreaterThan(object.rect.minX, 100)
        let copy = keyEvent(keyCode: 8, characters: "c", modifierFlags: .command, windowNumber: window.windowNumber)
        XCTAssertTrue(window.performKeyEquivalent(with: copy))
        let destination = AnnotationDocument(imageSize: window.document.imageSize)
        XCTAssertTrue(canvas.annotationClipboard.paste(into: destination, offset: .zero))
        send(51, "\u{7F}")
        XCTAssertTrue(window.document.objects.isEmpty)
        send(46, "m")
        pumpRunLoop(until: { canvas.currentTool == .loupe })
        XCTAssertEqual(canvas.currentTool, .loupe)
    }

    // MARK: - Helpers

    private func sendArrow(_ keyCode: UInt16, _ modifiers: NSEvent.ModifierFlags, to view: AnnotationCanvasNSView) {
        let key = [123: NSEvent.SpecialKey.leftArrow, 124: .rightArrow, 125: .downArrow, 126: .upArrow][Int(keyCode)]!
        view.keyDown(with: keyEvent(
            keyCode: keyCode, characters: String(key.unicodeScalar), modifierFlags: modifiers.union([.numericPad, .function])
        ))
    }

    private func makeEditor() throws -> AnnotationEditorWindow {
        AnnotationEditorWindow(
            image: try makeImage(width: 400, height: 300),
            anchorScreen: try XCTUnwrap(NSScreen.main),
            screenshotOutput: ScreenshotOutputOptions(format: .png, quality: 0.85),
            screenshotFilenameTemplate: "Screenshot",
            onSave: { _ in true }, onCopy: { _ in }, onPin: { _, _ in }, onClose: {}
        )
    }

    private func clickMagnification(_ index: Int, in window: NSWindow) throws {
        let point = try loupeMagnificationSegment(index, in: window)
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            NSApp.sendEvent(mouseEvent(type, at: point, windowNumber: window.windowNumber))
        }
        pumpRunLoop()
    }

    private func pumpRunLoop(_ duration: TimeInterval = 0.05) {
        RunLoop.main.run(until: Date(timeIntervalSinceNow: duration))
    }

    private func pumpRunLoop(until condition: () -> Bool, timeout: TimeInterval = 2) {
        let deadline = Date(timeIntervalSinceNow: timeout)
        while !condition(), Date() < deadline {
            pumpRunLoop(0.01)
        }
    }

    private func makeImage(width: Int, height: Int, red: CGRect? = nil) throws -> CGImage {
        let context = try XCTUnwrap(CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        if let red {
            context.setFillColor(NSColor.white.cgColor)
            context.fill(CGRect(x: 0, y: 0, width: width, height: height))
            context.setFillColor(NSColor.red.cgColor)
            context.fill(CGRect(x: red.minX, y: CGFloat(height) - red.maxY, width: red.width, height: red.height))
        }
        return try XCTUnwrap(context.makeImage())
    }

    private func makeCanvas(tool: AnnotationTool) -> (AnnotationCanvasNSView, AnnotationDocument) {
        let frame = NSRect(x: 0, y: 0, width: 800, height: 600)
        let document = AnnotationDocument(imageSize: frame.size)
        let view = AnnotationCanvasNSView(frame: frame)
        view.document = document
        view.currentTool = tool

        let hostWindow = NSWindow(
            contentRect: frame,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        hostWindow.contentView = view
        return (view, document)
    }

    private func click(
        _ view: AnnotationCanvasNSView,
        at point: NSPoint,
        modifierFlags: NSEvent.ModifierFlags = [],
        clickCount: Int = 1,
        windowNumber: Int = 0
    ) {
        view.mouseDown(with: mouseEvent(.leftMouseDown, at: point, modifierFlags: modifierFlags, clickCount: clickCount, windowNumber: windowNumber))
        view.mouseUp(with: mouseEvent(.leftMouseUp, at: point, modifierFlags: modifierFlags, clickCount: clickCount, windowNumber: windowNumber))
    }

    private func drag(
        _ view: AnnotationCanvasNSView,
        from start: NSPoint,
        to end: NSPoint,
        modifierFlags: NSEvent.ModifierFlags = []
    ) {
        view.mouseDown(with: mouseEvent(.leftMouseDown, at: start, modifierFlags: modifierFlags))
        view.mouseDragged(with: mouseEvent(.leftMouseDragged, at: end, modifierFlags: modifierFlags))
        view.mouseUp(with: mouseEvent(.leftMouseUp, at: end, modifierFlags: modifierFlags))
    }

    private func mouseEvent(
        _ type: NSEvent.EventType,
        at location: NSPoint,
        modifierFlags: NSEvent.ModifierFlags = [],
        clickCount: Int = 1,
        windowNumber: Int = 0
    ) -> NSEvent {
        NSEvent.mouseEvent(
            with: type,
            location: location,
            modifierFlags: modifierFlags,
            timestamp: 0,
            windowNumber: windowNumber,
            context: nil,
            eventNumber: 0,
            clickCount: clickCount,
            pressure: 1
        )!
    }

    private func flagsChangedEvent(modifierFlags: NSEvent.ModifierFlags) -> NSEvent {
        NSEvent.keyEvent(
            with: .flagsChanged,
            location: .zero,
            modifierFlags: modifierFlags,
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            characters: "",
            charactersIgnoringModifiers: "",
            isARepeat: false,
            keyCode: 56
        )!
    }

    private func keyEvent(
        type: NSEvent.EventType = .keyDown,
        keyCode: UInt16,
        characters: String,
        modifierFlags: NSEvent.ModifierFlags,
        windowNumber: Int = 0
    ) -> NSEvent {
        NSEvent.keyEvent(
            with: type,
            location: .zero,
            modifierFlags: modifierFlags,
            timestamp: 0,
            windowNumber: windowNumber,
            context: nil,
            characters: characters,
            charactersIgnoringModifiers: characters,
            isARepeat: false,
            keyCode: keyCode
        )!
    }
}

/// Center of a magnification button, scrolled into view in case the toolbar doesn't fit the display.
@MainActor
func loupeMagnificationSegment(
    _ index: Int, in window: NSWindow, file: StaticString = #filePath, line: UInt = #line
) throws -> NSPoint {
    func anchors(_ view: NSView) -> [NSView] {
        (view is FloatingTooltipAnchorView ? [view] : []) + view.subviews.flatMap(anchors)
    }
    func frame(_ view: NSView) -> NSRect { view.convert(view.bounds, to: nil) }
    let content = try XCTUnwrap(window.contentView, file: file, line: line)
    content.layoutSubtreeIfNeeded()
    let segments = anchors(content).filter { $0.bounds.width == 38 }.sorted { frame($0).minX < frame($1).minX }
    XCTAssertEqual(segments.count, LoupeObject.magnifications.count, file: file, line: line)
    let segment = try XCTUnwrap(segments.indices.contains(index) ? segments[index] : nil, file: file, line: line)
    segment.scrollToVisible(segment.bounds)
    content.layoutSubtreeIfNeeded()
    let clip = segment.enclosingScrollView.map(frame) ?? frame(content)
    XCTAssertTrue(clip.insetBy(dx: -1, dy: -1).contains(frame(segment)), file: file, line: line)
    return NSPoint(x: frame(segment).midX, y: frame(segment).midY)
}
