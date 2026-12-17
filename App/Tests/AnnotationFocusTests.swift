import AppKit
import AnnotationKit
import CaptureKit
import SharedKit
import SwiftUI
import XCTest

@testable import Capso

@MainActor
final class AnnotationFocusTests: XCTestCase {
    func testToolShortcutMonitorHandlesOwningWindowAndIgnoresOtherWindows() throws {
        let stateA = ShortcutHostState(tool: .select)
        let stateB = ShortcutHostState(tool: .select)

        let windowA = makeHostedShortcutWindow(state: stateA)
        let windowB = makeHostedShortcutWindow(state: stateB)
        let (otherWindow, recorder) = makeKeyRecordingPanel()

        defer {
            windowA.close()
            windowB.close()
            otherWindow.close()
        }

        windowA.orderFrontRegardless()
        windowB.orderFrontRegardless()
        otherWindow.orderFrontRegardless()
        otherWindow.makeKey()
        pumpRunLoop()

        // Shortcut sent to an unrelated window must pass through without mutating either monitor.
        NSApp.sendEvent(try keyEvent(character: "t", keyCode: 17, windowNumber: otherWindow.windowNumber))
        pumpRunLoop()
        XCTAssertEqual(stateA.tool, .select)
        XCTAssertEqual(stateB.tool, .select)
        XCTAssertEqual(recorder.receivedCharacters, ["t"])

        // Shortcut sent to windowB must only update stateB.
        windowB.makeKey()
        NSApp.sendEvent(try keyEvent(character: "r", keyCode: 15, windowNumber: windowB.windowNumber))
        pumpRunLoop()
        XCTAssertEqual(stateA.tool, .select)
        XCTAssertEqual(stateB.tool, .rectangle)

        // Shortcut sent to windowA must only update stateA.
        windowA.makeKey()
        NSApp.sendEvent(try keyEvent(character: "a", keyCode: 0, windowNumber: windowA.windowNumber))
        pumpRunLoop()
        XCTAssertEqual(stateA.tool, .arrow)
        XCTAssertEqual(stateB.tool, .rectangle)

        // Windowless key events must not be hijacked.
        NSApp.sendEvent(try keyEvent(character: "e", keyCode: 14, windowNumber: 0))
        pumpRunLoop()
        XCTAssertEqual(stateA.tool, .arrow)
        XCTAssertEqual(stateB.tool, .rectangle)
    }

    func testBackgroundAnnotationEditorDoesNotHijackShortcutsFromOtherWindows() throws {
        let previousTool = UserDefaults.standard.object(forKey: "annotationLastTool")
        UserDefaults.standard.set(AnnotationTool.arrow.rawValue, forKey: "annotationLastTool")
        defer { UserDefaults.standard.set(previousTool, forKey: "annotationLastTool") }

        let image = try makeImage(size: CGSize(width: 400, height: 300))
        let editor = AnnotationEditorWindow(
            image: image,
            screenshotOutput: ScreenshotOutputOptions(format: .png, quality: 0.85),
            screenshotFilenameTemplate: "Screenshot",
            onSave: { _ in true },
            onCopy: { _ in },
            onPin: { _, _ in },
            onClose: {}
        )
        let (unrelatedWindow, recorder) = makeKeyRecordingPanel()

        defer {
            editor.close()
            editor.contentView = nil
            unrelatedWindow.close()
            pumpRunLoop()
        }

        editor.show()
        unrelatedWindow.orderFrontRegardless()
        unrelatedWindow.makeKey()
        pumpRunLoop()
        editor.contentView?.layoutSubtreeIfNeeded()

        let canvas = try XCTUnwrap(editor.contentView?.firstSubview(of: AnnotationCanvasNSView.self))
        XCTAssertEqual(canvas.currentTool, .arrow)

        // Pressing 't' in an unrelated window must not affect the background editor
        // and must reach the unrelated window unswallowed.
        NSApp.sendEvent(try keyEvent(character: "t", keyCode: 17, windowNumber: unrelatedWindow.windowNumber))
        pumpRunLoop()
        XCTAssertEqual(canvas.currentTool, .arrow)
        XCTAssertEqual(recorder.receivedCharacters, ["t"])

        // Pressing 't' targeting the editor window itself still switches tools.
        NSApp.sendEvent(try keyEvent(character: "t", keyCode: 17, windowNumber: editor.windowNumber))
        pumpRunLoop()
        XCTAssertEqual(canvas.currentTool, .text)
    }

    func testAllInOneAnnotationOverlayWindowFocusPropertiesAndOwnership() throws {
        let screen = try XCTUnwrap(NSScreen.main)
        let overlay = CaptureAllInOneAnnotationOverlay(screen: screen)
        let (unrelatedWindow, _) = makeKeyRecordingPanel()
        defer {
            overlay.close()
            unrelatedWindow.close()
        }

        overlay.show(
            sourceImage: try makeImage(size: CGSize(width: 240, height: 160)),
            selectionRect: CGRect(x: 100, y: 100, width: 240, height: 160),
            avoidingFrame: nil
        )

        let canvasWindow = try XCTUnwrap(overlay.canvasWindow)
        let toolbarWindow = try XCTUnwrap(overlay.toolbarWindow)

        XCTAssertTrue(canvasWindow.canBecomeKey)
        XCTAssertFalse(canvasWindow.canBecomeMain)
        XCTAssertFalse(toolbarWindow.canBecomeKey, "Annotation toolbar panel must not steal key focus from canvas")
        XCTAssertFalse(toolbarWindow.canBecomeMain)
        XCTAssertTrue(toolbarWindow.contentView?.acceptsFirstMouse(for: nil) == true)

        XCTAssertTrue(overlay.owns(window: canvasWindow))
        XCTAssertTrue(overlay.owns(window: toolbarWindow))
        XCTAssertFalse(overlay.owns(window: unrelatedWindow))
        XCTAssertFalse(overlay.owns(window: nil))
    }

    func testAllInOneAnnotationToolbarDoesNotStealFocusFromActiveTextEditor() throws {
        let previousTool = UserDefaults.standard.object(forKey: "annotationLastTool")
        UserDefaults.standard.set(AnnotationTool.text.rawValue, forKey: "annotationLastTool")
        defer { UserDefaults.standard.set(previousTool, forKey: "annotationLastTool") }

        let screen = try XCTUnwrap(NSScreen.main)
        let overlay = CaptureAllInOneAnnotationOverlay(screen: screen)
        defer { overlay.close() }

        overlay.show(
            sourceImage: try makeImage(size: CGSize(width: 320, height: 220)),
            selectionRect: CGRect(x: 100, y: 100, width: 320, height: 220),
            avoidingFrame: nil
        )
        pumpRunLoop()

        let canvasWindow = try XCTUnwrap(overlay.canvasWindow)
        let toolbarWindow = try XCTUnwrap(overlay.toolbarWindow)
        canvasWindow.contentView?.layoutSubtreeIfNeeded()

        let canvas = try XCTUnwrap(canvasWindow.contentView?.firstSubview(of: AnnotationCanvasNSView.self))
        let clickPoint = NSPoint(x: 80, y: 100)
        canvas.mouseDown(with: try mouseEvent(type: .leftMouseDown, location: clickPoint, windowNumber: canvasWindow.windowNumber))
        canvas.mouseUp(with: try mouseEvent(type: .leftMouseUp, location: clickPoint, windowNumber: canvasWindow.windowNumber))
        pumpRunLoop()

        XCTAssertTrue(canvas.isEditingText)
        let textView = try XCTUnwrap(canvasWindow.firstResponder as? NSTextView)

        // Attempting to make toolbarWindow key must fail and preserve both
        // canvasWindow focus and the active text editor first responder.
        toolbarWindow.makeKey()
        pumpRunLoop()

        XCTAssertFalse(toolbarWindow.isKeyWindow)
        XCTAssertTrue(canvasWindow.firstResponder === textView)
        XCTAssertTrue(canvas.isEditingText)
    }

    func testAllInOnePanelWindowFocusPropertiesAndKeyboardMonitorScoping() throws {
        let previousTool = UserDefaults.standard.object(forKey: "annotationLastTool")
        UserDefaults.standard.set(AnnotationTool.arrow.rawValue, forKey: "annotationLastTool")
        defer { UserDefaults.standard.set(previousTool, forKey: "annotationLastTool") }

        let screen = try XCTUnwrap(NSScreen.main)
        let toolbar = CaptureAllInOneToolbarWindow(
            selectionRect: CGRect(x: 100, y: 100, width: 320, height: 220),
            screen: screen,
            presets: [.freeform],
            activePreset: .freeform,
            frozenImage: try makeImage(size: screen.frame.size)
        )
        let (unrelatedWindow, recorder) = makeKeyRecordingPanel()

        var didCancel = false
        var didCopy = false
        var didSave = false
        var didPin = false
        toolbar.onCancel = { didCancel = true }
        toolbar.onCopyRendered = { _, _ in didCopy = true }
        toolbar.onSaveRendered = { _, _ in didSave = true }
        toolbar.onPinRendered = { _, _ in didPin = true }

        defer {
            toolbar.close()
            unrelatedWindow.close()
        }

        toolbar.show()
        unrelatedWindow.orderFrontRegardless()
        unrelatedWindow.makeKey()
        pumpRunLoop()

        let selectionWindow = try XCTUnwrap(toolbar.selectionOverlayWindow)
        let actionToolbarWindow = try XCTUnwrap(toolbar.toolbarWindow)
        let overlay = try XCTUnwrap(toolbar.annotationOverlay)
        let canvasWindow = try XCTUnwrap(overlay.canvasWindow)
        let annotationToolbarWindow = try XCTUnwrap(overlay.toolbarWindow)
        canvasWindow.contentView?.layoutSubtreeIfNeeded()
        let canvas = try XCTUnwrap(canvasWindow.contentView?.firstSubview(of: AnnotationCanvasNSView.self))

        XCTAssertTrue(selectionWindow.canBecomeKey)
        XCTAssertFalse(selectionWindow.canBecomeMain)
        XCTAssertTrue(actionToolbarWindow.canBecomeKey)
        XCTAssertFalse(actionToolbarWindow.canBecomeMain)

        XCTAssertTrue(toolbar.owns(window: selectionWindow))
        XCTAssertTrue(toolbar.owns(window: actionToolbarWindow))
        XCTAssertTrue(toolbar.owns(window: canvasWindow))
        XCTAssertTrue(toolbar.owns(window: annotationToolbarWindow))
        XCTAssertFalse(toolbar.owns(window: unrelatedWindow))
        XCTAssertFalse(toolbar.owns(window: nil))

        // Keys sent to an unrelated window (e.g. NSSavePanel or Preferences) must not trigger
        // All-in-One actions or annotation tool shortcuts and must reach the unrelated window.
        NSApp.sendEvent(try keyEvent(character: "\u{1B}", keyCode: 53, windowNumber: unrelatedWindow.windowNumber))
        NSApp.sendEvent(try keyEvent(character: "\r", keyCode: 36, windowNumber: unrelatedWindow.windowNumber))
        NSApp.sendEvent(try keyEvent(character: "c", keyCode: 8, modifiers: .command, windowNumber: unrelatedWindow.windowNumber))
        NSApp.sendEvent(try keyEvent(character: "s", keyCode: 1, modifiers: .command, windowNumber: unrelatedWindow.windowNumber))
        NSApp.sendEvent(try keyEvent(character: "p", keyCode: 35, modifiers: .command, windowNumber: unrelatedWindow.windowNumber))
        NSApp.sendEvent(try keyEvent(character: "t", keyCode: 17, windowNumber: unrelatedWindow.windowNumber))
        pumpRunLoop()

        XCTAssertFalse(didCancel)
        XCTAssertFalse(didCopy)
        XCTAssertFalse(didSave)
        XCTAssertFalse(didPin)
        XCTAssertEqual(canvas.currentTool, .arrow)
        XCTAssertTrue(recorder.receivedKeyCodes.contains(53))
        XCTAssertTrue(recorder.receivedKeyCodes.contains(36))
        XCTAssertTrue(recorder.receivedKeyCodes.contains(17))

        // Tool shortcuts targeting All-in-One's own windows still work cleanly.
        NSApp.sendEvent(try keyEvent(character: "t", keyCode: 17, windowNumber: canvasWindow.windowNumber))
        pumpRunLoop()
        XCTAssertEqual(canvas.currentTool, .text)

        NSApp.sendEvent(try keyEvent(character: "r", keyCode: 15, windowNumber: annotationToolbarWindow.windowNumber))
        pumpRunLoop()
        XCTAssertEqual(canvas.currentTool, .rectangle)

        NSApp.sendEvent(try keyEvent(character: "a", keyCode: 0, windowNumber: selectionWindow.windowNumber))
        pumpRunLoop()
        XCTAssertEqual(canvas.currentTool, .arrow)
    }

    private func makeHostedShortcutWindow(state: ShortcutHostState) -> NSPanel {
        let panel = TestFocusablePanel(
            contentRect: NSRect(x: 60, y: 60, width: 200, height: 120),
            styleMask: [.titled, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isReleasedWhenClosed = false
        panel.contentView = NSHostingView(rootView: ShortcutHostView(state: state))
        return panel
    }

    private func makeKeyRecordingPanel() -> (NSPanel, KeyRecordingView) {
        let panel = TestFocusablePanel(
            contentRect: NSRect(x: 120, y: 120, width: 240, height: 160),
            styleMask: [.titled, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isReleasedWhenClosed = false
        let recorder = KeyRecordingView(frame: NSRect(x: 0, y: 0, width: 240, height: 160))
        panel.contentView = recorder
        panel.makeFirstResponder(recorder)
        return (panel, recorder)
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

    private func keyEvent(
        character: String,
        keyCode: UInt16,
        modifiers: NSEvent.ModifierFlags = [],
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

    private func mouseEvent(
        type: NSEvent.EventType,
        location: NSPoint,
        windowNumber: Int
    ) throws -> NSEvent {
        try XCTUnwrap(NSEvent.mouseEvent(
            with: type,
            location: location,
            modifierFlags: [],
            timestamp: 0,
            windowNumber: windowNumber,
            context: nil,
            eventNumber: 0,
            clickCount: 1,
            pressure: 1
        ))
    }

    private func pumpRunLoop() {
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
    }
}

private final class TestFocusablePanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

@MainActor
private final class ShortcutHostState: ObservableObject {
    @Published var tool: AnnotationTool

    init(tool: AnnotationTool) {
        self.tool = tool
    }
}

private struct ShortcutHostView: View {
    @ObservedObject var state: ShortcutHostState

    var body: some View {
        Color.clear
            .frame(width: 100, height: 80)
            .annotationToolShortcuts(currentTool: $state.tool, isEnabled: true)
    }
}

private final class KeyRecordingView: NSView {
    var receivedCharacters: [String] = []
    var receivedKeyCodes: [UInt16] = []

    override var acceptsFirstResponder: Bool { true }

    override func keyDown(with event: NSEvent) {
        if let characters = event.charactersIgnoringModifiers {
            receivedCharacters.append(characters)
        }
        receivedKeyCodes.append(event.keyCode)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if let characters = event.charactersIgnoringModifiers {
            receivedCharacters.append(characters)
        }
        receivedKeyCodes.append(event.keyCode)
        return true
    }
}
