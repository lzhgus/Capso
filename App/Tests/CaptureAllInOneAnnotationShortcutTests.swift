import AppKit
import AnnotationKit
import CaptureKit
import SharedKit
import XCTest

@testable import Capso

@MainActor
final class CaptureAllInOneAnnotationShortcutTests: XCTestCase {
    override func setUp() async throws {
        try await super.setUp()
        NSApp.activate(ignoringOtherApps: true)
        try await Task.sleep(for: .milliseconds(50))
    }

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

        let targetWindow = try XCTUnwrap(toolbar.annotationOverlay?.canvasWindow ?? NSApp.keyWindow)
        let event = try commandEvent(
            character: "c",
            keyCode: 8,
            modifiers: [.command, .shift],
            windowNumber: targetWindow.windowNumber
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

        let targetWindow = try XCTUnwrap(toolbar.annotationOverlay?.canvasWindow ?? NSApp.keyWindow)
        let event = try commandEvent(
            character: "c",
            keyCode: 8,
            modifiers: .command,
            windowNumber: targetWindow.windowNumber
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
            windowNumber: try XCTUnwrap(toolbar.selectionOverlayWindow).windowNumber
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

        let targetWindow = try XCTUnwrap(toolbar.annotationOverlay?.canvasWindow ?? NSApp.keyWindow)
        let event = try commandEvent(
            character: "\r",
            keyCode: 36,
            modifiers: [],
            windowNumber: targetWindow.windowNumber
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
            windowNumber: try XCTUnwrap(toolbar.selectionOverlayWindow).windowNumber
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
        // Activate Text tool via 't' from the default idle single-row state.
        NSApp.sendEvent(try commandEvent(character: "t", keyCode: 17, modifiers: [], windowNumber: canvasWindow.windowNumber))
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
        let canvas = try XCTUnwrap(canvasWindow.contentView?.firstSubview(of: AnnotationCanvasNSView.self))
        XCTAssertEqual(canvas.currentTool, .text)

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

    func testAllInOneStartsIdleAndRemembersGroupedSlotSelectionAcrossSessions() throws {
        let shapeKey = AllInOneToolSlot.shape.defaultsKey
        let previousShape = UserDefaults.standard.object(forKey: shapeKey)
        UserDefaults.standard.removeObject(forKey: shapeKey)
        defer { UserDefaults.standard.set(previousShape, forKey: shapeKey) }

        let screen = try XCTUnwrap(NSScreen.main)
        let frozenImage = try makeImage(size: screen.frame.size)

        // Session 1: starts idle (no active tool, subbar collapsed).
        let toolbar1 = CaptureAllInOneToolbarWindow(
            selectionRect: CGRect(x: 100, y: 100, width: 320, height: 220),
            screen: screen,
            presets: [.freeform],
            activePreset: .freeform,
            frozenImage: frozenImage
        )
        toolbar1.show()
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))

        let overlay1 = try XCTUnwrap(toolbar1.annotationOverlay)
        let session1 = try XCTUnwrap(overlay1.session)
        XCTAssertNil(toolbar1.toolbarWindow, "Frozen capture uses the unified bottom toolbar without a separate side rail")
        XCTAssertNil(session1.activeTool)
        XCTAssertFalse(session1.showsSubbar)

        // Tap shape slot → activates default (.rectangle) and shows subbar.
        session1.tapSlot(.shape)
        XCTAssertEqual(session1.activeTool, .rectangle)
        XCTAssertTrue(session1.showsSubbar)

        // Switch subtool inside subbar to .ellipse.
        session1.selectSubtool(.ellipse)
        XCTAssertEqual(session1.activeTool, .ellipse)
        XCTAssertEqual(session1.displayedTool(for: .shape), .ellipse)

        // Re-tapping active grouped slot deactivates and collapses subbar.
        session1.tapSlot(.shape)
        XCTAssertNil(session1.activeTool)
        XCTAssertFalse(session1.showsSubbar)

        // Tapping .select activates select mode without opening the subbar.
        session1.tapSlot(.select)
        XCTAssertEqual(session1.activeTool, .select)
        XCTAssertFalse(session1.showsSubbar)

        toolbar1.close()
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))

        // Session 2: starts idle again, and tapping .shape restores remembered .ellipse.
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

        let session2 = try XCTUnwrap(toolbar2.annotationOverlay?.session)
        XCTAssertNil(session2.activeTool)
        XCTAssertFalse(session2.showsSubbar)
        session2.tapSlot(.shape)
        XCTAssertEqual(session2.activeTool, .ellipse)
        XCTAssertTrue(session2.showsSubbar)
    }

    func testSelectModeShowsStyleSubbarForSelectedAnnotationsAndTextEditing() throws {
        let screen = try XCTUnwrap(NSScreen.main)
        let overlay = CaptureAllInOneAnnotationOverlay(screen: screen)
        defer { overlay.close() }
        overlay.show(
            sourceImage: try makeImage(size: CGSize(width: 400, height: 260)),
            selectionRect: CGRect(x: 100, y: 100, width: 400, height: 260)
        )

        let session = try XCTUnwrap(overlay.session)
        let document = session.document

        // Switch to Select with nothing selected → subbar remains collapsed.
        session.tapSlot(.select)
        XCTAssertEqual(session.activeTool, .select)
        XCTAssertFalse(session.showsSubbar)

        // Selecting an existing rectangle reveals rectangle style controls anchored to .select.
        let rectObj = RectangleObject(
            rect: CGRect(x: 20, y: 20, width: 100, height: 60),
            style: AnnotationKit.StrokeStyle(color: .blue, lineWidth: 6, filled: false)
        )
        document.addObject(rectObj)
        session.markChanged()

        XCTAssertTrue(session.showsSubbar)
        XCTAssertEqual(session.subbarTool, .rectangle)
        XCTAssertEqual(session.subbarAnchorSlot, .select)
        XCTAssertTrue(session.isStylingSelectedObject)
        XCTAssertEqual(session.currentColor, .blue)
        XCTAssertEqual(session.lineWidth, 6)

        // Updating style mutates the selected object live (including scroll-wheel size steps).
        session.setColor(.green)
        session.handleSizeScroll(deltaY: 1)
        session.toggleFilled()
        XCTAssertEqual(rectObj.style.color, .green)
        XCTAssertEqual(rectObj.style.lineWidth, 7)
        XCTAssertTrue(rectObj.style.filled)

        // Selecting a TextObject enables font-size controls and updates TextObject.fontSize live.
        let textObj = TextObject(
            text: "Hello",
            origin: CGPoint(x: 40, y: 40),
            fontSize: 28,
            style: AnnotationKit.StrokeStyle(color: .red)
        )
        document.addObject(textObj)
        session.markChanged()

        XCTAssertTrue(session.showsSubbar)
        XCTAssertEqual(session.subbarTool, .text)
        XCTAssertTrue(session.isFontSizeMode)
        XCTAssertEqual(session.textFontSize, 28)

        session.handleSizeScroll(deltaY: 1)
        XCTAssertEqual(textObj.fontSize, 29)

        // Clearing selection collapses subbar back to single-row .select.
        document.clearSelection()
        session.markChanged()
        XCTAssertFalse(session.showsSubbar)

        // Starting text edit in .select (e.g. double-click) shows text subbar anchored to .text.
        session.handleTextEditingStarted(fontSize: 32, hasFill: false, hasOutline: false, hasStroke: true)
        XCTAssertTrue(session.showsSubbar)
        XCTAssertEqual(session.subbarTool, .text)
        XCTAssertEqual(session.subbarAnchorSlot, .text)

        session.handleTextEditingEnded()
        XCTAssertFalse(session.showsSubbar)
    }

    func testRepositionToolbarBeforeUpdatePreservesAnnotationObjectOffset() throws {
        let screen = try XCTUnwrap(NSScreen.main)
        let overlay = CaptureAllInOneAnnotationOverlay(screen: screen)
        defer { overlay.close() }

        let initialRect = CGRect(x: 100, y: 100, width: 200, height: 150)
        overlay.show(
            sourceImage: try makeImage(size: initialRect.size),
            selectionRect: initialRect
        )

        let document = try XCTUnwrap(overlay.annotationDocument)
        let rectObj = RectangleObject(rect: CGRect(x: 40, y: 30, width: 60, height: 40))
        document.addObject(rectObj)

        // Mimic CaptureAllInOneToolbarWindow.updateSelection(): layoutChrome() runs
        // repositionToolbar() BEFORE updateAnnotationOverlayIfPossible() calls update().
        let movedRect = CGRect(x: 120, y: 110, width: 200, height: 150)
        overlay.repositionToolbar(selectionRect: movedRect)
        overlay.update(
            sourceImage: try makeImage(size: movedRect.size),
            selectionRect: movedRect
        )

        // Moving selection right by +20 and up by +10 (top increases by +10) shifts
        // object coordinates by (-20, +10) to remain anchored to the same screen content.
        XCTAssertEqual(rectObj.rect.origin.x, 20, accuracy: 0.5)
        XCTAssertEqual(rectObj.rect.origin.y, 40, accuracy: 0.5)
    }

    func testResizedSelectedTextKeepsNewFontSizeWhenStyleChanges() throws {
        let screen = try XCTUnwrap(NSScreen.main)
        let overlay = CaptureAllInOneAnnotationOverlay(screen: screen)
        defer { overlay.close() }
        overlay.show(
            sourceImage: try makeImage(size: CGSize(width: 400, height: 260)),
            selectionRect: CGRect(x: 100, y: 100, width: 400, height: 260)
        )

        let session = try XCTUnwrap(overlay.session)
        session.tapSlot(.select)

        let textObj = TextObject(
            text: "Resize me",
            origin: CGPoint(x: 40, y: 40),
            fontSize: 24,
            style: AnnotationKit.StrokeStyle(color: .red)
        )
        session.document.addObject(textObj)
        session.markChanged()
        XCTAssertEqual(session.textFontSize, 24)

        // Simulate canvas handle resize mutating fontSize while selectedObjectID stays unchanged.
        textObj.fontSize = 44
        session.markChanged()
        XCTAssertEqual(session.textFontSize, 44)

        // Changing color afterward must preserve the resized 44pt font size.
        session.setColor(.blue)
        XCTAssertEqual(textObj.style.color, .blue)
        XCTAssertEqual(textObj.fontSize, 44)
    }

    func testSelectingPixelateInSelectModeDoesNotOverwriteSavedShapeWidth() throws {
        let previousWidth = UserDefaults.standard.object(forKey: "annotationShapeWidth")
        UserDefaults.standard.set(4.0, forKey: "annotationShapeWidth")
        defer { UserDefaults.standard.set(previousWidth, forKey: "annotationShapeWidth") }

        let screen = try XCTUnwrap(NSScreen.main)
        let overlay = CaptureAllInOneAnnotationOverlay(screen: screen)
        defer { overlay.close() }
        overlay.show(
            sourceImage: try makeImage(size: CGSize(width: 400, height: 260)),
            selectionRect: CGRect(x: 100, y: 100, width: 400, height: 260)
        )

        let session = try XCTUnwrap(overlay.session)
        session.tapSlot(.select)

        let pixelate = PixelateObject(
            rect: CGRect(x: 20, y: 20, width: 100, height: 60),
            blockSize: 24,
            mode: .pixelate
        )
        session.document.addObject(pixelate)
        session.markChanged()
        XCTAssertEqual(session.lineWidth, 24)

        // Switching to Rectangle or deactivating Select must not persist 24px as shape width.
        session.switchTool(.rectangle)
        XCTAssertEqual(session.lineWidth, 4)
        XCTAssertEqual(UserDefaults.standard.double(forKey: "annotationShapeWidth"), 4.0)
    }

    func testElevatedColorPanelRendersAboveCaptureStackAndDetachesOnClose() throws {
        let screen = try XCTUnwrap(NSScreen.main)
        let originalLevel = NSColorPanel.shared.level
        let overlay = CaptureAllInOneAnnotationOverlay(screen: screen)
        overlay.show(
            sourceImage: try makeImage(size: CGSize(width: 320, height: 220)),
            selectionRect: CGRect(x: 100, y: 100, width: 320, height: 220)
        )

        let session = try XCTUnwrap(overlay.session)
        session.showElevatedColorPanel()
        XCTAssertGreaterThan(NSColorPanel.shared.level.rawValue, NSWindow.Level.screenSaver.rawValue + 3)

        overlay.close()
        XCTAssertEqual(NSColorPanel.shared.level, originalLevel)
    }

    func testAllInOneCommandCCopiesRenderedCaptureToClipboard() async throws {
        let suite = "CaptureAllInOneAnnotationShortcutTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
        defer { defaults.removePersistentDomain(forName: suite) }

        let settings = AppSettings(defaults: defaults)
        settings.screenshotClipboardContent = .image
        settings.screenshotClipboardFormat = .png
        let pasteboard = NSPasteboard.withUniqueName()
        let captureCoordinator = CaptureCoordinator(settings: settings, capturePasteboard: pasteboard)

        let screen = try XCTUnwrap(NSScreen.main)
        let frozenImage = try makeImage(size: screen.frame.size)
        let toolbar = captureCoordinator.showAllInOneToolbarForTesting(
            selectionRect: CGRect(x: 100, y: 100, width: 240, height: 160),
            screen: screen,
            frozenImage: frozenImage
        )
        defer { captureCoordinator.dismissAllInOneForTesting() }

        let targetWindow = try XCTUnwrap(toolbar?.annotationOverlay?.canvasWindow ?? NSApp.keyWindow)
        let event = try commandEvent(
            character: "c",
            keyCode: 8,
            modifiers: .command,
            windowNumber: targetWindow.windowNumber
        )
        NSApp.sendEvent(event)

        let deadline = Date(timeIntervalSinceNow: 5.0)
        while Date() < deadline {
            if pasteboard.data(forType: .png) != nil {
                break
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertNotNil(pasteboard.data(forType: .png))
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
