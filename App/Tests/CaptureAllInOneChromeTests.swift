import AnnotationKit
import AppKit
import CaptureKit
import SharedKit
import SwiftUI
import XCTest
@testable import Capso

/// Drives the real tool panel with mouse events to check that it works without
/// ever taking the keyboard from the canvas.
@MainActor
final class CaptureAllInOneChromeTests: XCTestCase {
    private let keys = ["annotationLastTool", "annotationShapeWidth", "annotationTextFontSize", AppSettings.annotationToolOrderKey]
    private var saved: [String: Any] = [:]

    override func setUp() async throws {
        for key in keys { saved[key] = UserDefaults.standard.object(forKey: key) }
        UserDefaults.standard.removeObject(forKey: AppSettings.annotationToolOrderKey)
        UserDefaults.standard.set("arrow", forKey: "annotationLastTool")
        UserDefaults.standard.set(3.0, forKey: "annotationShapeWidth")
        UserDefaults.standard.set(48.0, forKey: "annotationTextFontSize")
    }

    override func tearDown() async throws {
        for key in keys { UserDefaults.standard.set(saved[key], forKey: key) }
    }

    func testContentFitsTheWidthsUsedForPlacement() throws {
        func fittingWidth(session: AllInOneAnnotationSession?, visibleTools: Int) -> CGFloat {
            let state = CaptureAllInOneChromeState(
                presets: [.freeform], activePreset: .freeform, visibleToolCount: visibleTools
            )
            let view = CaptureAllInOneChromeView(
                state: state, session: session, onAction: { _ in }, onPresetSelected: { _ in }
            )
            return NSHostingView(rootView: view.fixedSize(horizontal: true, vertical: false)).fittingSize.width
        }

        XCTAssertLessThanOrEqual(
            fittingWidth(session: nil, visibleTools: 11), CaptureChromeLayout.actionsOnlyBarWidth
        )
        let session = AllInOneAnnotationSession(sourceImage: try makeImage(size: CGSize(width: 8, height: 8)), displayScale: 1)
        for tool in AnnotationTool.allCases {
            session.switchTool(tool)
            let width = fittingWidth(session: session, visibleTools: 11)
            XCTAssertLessThanOrEqual(width, CaptureChromeLayout.fullMainBarWidth - 14, "\(tool)")
        }
    }

    func testPanelKeepsItsSizeAndMainBarPositionAcrossTools() throws {
        let toolbar = try makeToolbar()
        defer { toolbar.close() }
        toolbar.show()
        let panel = try XCTUnwrap(toolbar.toolbarWindow)
        let frame = panel.frame
        XCTAssertEqual(frame.height, 92)
        for tool in AnnotationTool.allCases {
            toolbar.annotationOverlay?.session?.switchTool(tool)
            spin()
            XCTAssertEqual(panel.frame, frame, "\(tool)")
        }
    }

    func testOnlyTheCanvasTakesTheKeyboard() throws {
        let toolbar = try makeToolbar()
        defer { toolbar.close() }
        toolbar.show()
        spin()
        let canvasWindow = try XCTUnwrap(toolbar.annotationOverlay?.canvasWindow)
        XCTAssertTrue(canvasWindow.isKeyWindow)
        for window in NSApp.windows where window.isVisible && window.level > .screenSaver && window !== canvasWindow {
            XCTAssertFalse(window.canBecomeKey, "\(window)")
        }
    }

    func testToolClickAndSliderDragWorkWhileTextStaysFocused() throws {
        UserDefaults.standard.set("text", forKey: "annotationLastTool")
        let toolbar = try makeToolbar()
        defer { toolbar.close() }
        toolbar.show()
        spin()
        let canvasWindow = try XCTUnwrap(toolbar.annotationOverlay?.canvasWindow)
        let panel = try XCTUnwrap(toolbar.toolbarWindow)
        let session = try XCTUnwrap(toolbar.annotationOverlay?.session)
        let canvas = try XCTUnwrap(canvasWindow.contentView?.firstSubview(of: AnnotationCanvasNSView.self))

        canvas.mouseDown(with: try mouse(.leftMouseDown, at: NSPoint(x: 80, y: 100), in: canvasWindow))
        canvas.mouseUp(with: try mouse(.leftMouseUp, at: NSPoint(x: 80, y: 100), in: canvasWindow))
        let textView = try XCTUnwrap(canvas.firstSubview(of: NSTextView.self))
        textView.insertText("Label", replacementRange: NSRange(location: 0, length: 0))
        spin()
        XCTAssertTrue(session.isEditingText)

        // Drag the font-size slider.
        let track = try frameOfControl(width: 92, in: panel)
        let end = NSPoint(x: track.maxX - 4, y: track.midY)
        NSApp.sendEvent(try mouse(.leftMouseDown, at: NSPoint(x: track.midX, y: track.midY), in: panel))
        spin()
        NSApp.sendEvent(try mouse(.leftMouseDragged, at: end, in: panel))
        spin()
        NSApp.sendEvent(try mouse(.leftMouseUp, at: end, in: panel))
        spin()
        XCTAssertGreaterThan(session.textFontSize, 100)
        assertTextKeepsFocus(textView, in: canvasWindow, canvas: canvas)

        // Click the first tool button (Select) of the main bar.
        let button = try frameOfControl(width: 29, in: panel)
        let firstTool = NSPoint(x: button.midX, y: button.midY)
        NSApp.sendEvent(try mouse(.leftMouseDown, at: firstTool, in: panel))
        NSApp.sendEvent(try mouse(.leftMouseUp, at: firstTool, in: panel))
        spin()
        XCTAssertEqual(session.currentTool, .select)
        assertTextKeepsFocus(textView, in: canvasWindow, canvas: canvas)
    }

    func testPanelFollowsDragsAtOnceAndAnimatesOtherChangesWithoutBlocking() throws {
        let toolbar = try makeToolbar()
        defer { toolbar.close() }
        toolbar.show()
        let panel = try XCTUnwrap(toolbar.toolbarWindow)
        let selectionView = try XCTUnwrap(NSApp.windows.lazy
            .filter(\.isVisible)
            .compactMap { $0.contentView as? AllInOneSelectionOverlayView }.first)
        let start = panel.frame
        let selection = CGRect(x: 200, y: 400, width: 400, height: 260)

        selectionView.onSelectionPreviewChanged?(selection.offsetBy(dx: 0, dy: 30))
        XCTAssertEqual(panel.frame, start.offsetBy(dx: 0, dy: 30))

        // The animated move returns before it finishes, and a drag overrides it.
        selectionView.onSelectionChanged?(selection.offsetBy(dx: 0, dy: 90))
        XCTAssertNotEqual(panel.frame, start.offsetBy(dx: 0, dy: 90))
        selectionView.onSelectionPreviewChanged?(selection.offsetBy(dx: 0, dy: 10))
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.3))
        XCTAssertEqual(panel.frame, start.offsetBy(dx: 0, dy: 10))

        selectionView.onSelectionChanged?(selection)
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.3))
        XCTAssertEqual(panel.frame, start)
    }

    func testEscapeClosesTheColorPanelOpenedFromThePalette() throws {
        let toolbar = try makeToolbar()
        defer { toolbar.close() }
        var cancelled = false
        toolbar.onCancel = { cancelled = true }
        toolbar.show()
        spin()
        let panel = try XCTUnwrap(toolbar.toolbarWindow)
        let document = try XCTUnwrap(toolbar.annotationOverlay?.annotationDocument)
        document.addObject(RectangleObject(rect: CGRect(x: 20, y: 30, width: 80, height: 50)))

        let palette = try frameOfControl(width: 25, in: panel)
        let point = NSPoint(x: palette.midX, y: palette.midY)
        NSApp.sendEvent(try mouse(.leftMouseDown, at: point, in: panel))
        NSApp.sendEvent(try mouse(.leftMouseUp, at: point, in: panel))
        spin()
        XCTAssertTrue(NSColorPanel.shared.isVisible)
        XCTAssertEqual(NSColorPanel.shared.level, CaptureAllInOneToolbarWindow.colorPanelLevel)

        NSApp.sendEvent(try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: NSApp.keyWindow?.windowNumber ?? 0, context: nil,
            characters: "\u{1B}", charactersIgnoringModifiers: "\u{1B}", isARepeat: false, keyCode: 53
        )))
        spin()
        XCTAssertFalse(NSColorPanel.shared.isVisible)
        XCTAssertFalse(cancelled)
        XCTAssertNotNil(document.selectedObject)
        XCTAssertEqual(toolbar.annotationOverlay?.canvasWindow?.isKeyWindow, true)
    }

    func testHoverTrackingIsActiveInTheNonKeyPanel() throws {
        let toolbar = try makeToolbar()
        defer { toolbar.close() }
        toolbar.show()
        spin()
        func areas(_ view: NSView) -> [NSTrackingArea] { view.trackingAreas + view.subviews.flatMap(areas) }
        let content = try XCTUnwrap(toolbar.toolbarWindow?.contentView)
        XCTAssertTrue(areas(content).contains {
            $0.options.contains(.activeAlways) && $0.options.contains(.mouseMoved)
        }, "\(areas(content))")
    }

    private func assertTextKeepsFocus(
        _ textView: NSTextView, in window: NSWindow, canvas: AnnotationCanvasNSView,
        file: StaticString = #filePath, line: UInt = #line
    ) {
        XCTAssertTrue(window.isKeyWindow, file: file, line: line)
        XCTAssertTrue(window.firstResponder === textView, file: file, line: line)
        XCTAssertTrue(canvas.isEditingText, file: file, line: line)
        XCTAssertEqual(textView.string, "Label", file: file, line: line)
    }

    /// Window frame of the first control with this width, found through its tooltip anchor.
    private func frameOfControl(width: CGFloat, in window: NSWindow) throws -> NSRect {
        func anchors(_ view: NSView) -> [NSView] {
            (view is FloatingTooltipAnchorView ? [view] : []) + view.subviews.flatMap(anchors)
        }
        let content = try XCTUnwrap(window.contentView)
        let anchor = try XCTUnwrap(anchors(content).first { $0.bounds.width == width })
        return anchor.convert(anchor.bounds, to: nil)
    }

    private func spin() {
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
    }

    private func mouse(_ type: NSEvent.EventType, at point: NSPoint, in window: NSWindow) throws -> NSEvent {
        try XCTUnwrap(NSEvent.mouseEvent(
            with: type, location: point, modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
            context: nil, eventNumber: 0, clickCount: 1, pressure: 1
        ))
    }

    private func makeToolbar() throws -> CaptureAllInOneToolbarWindow {
        let screen = try XCTUnwrap(NSScreen.main)
        return CaptureAllInOneToolbarWindow(
            selectionRect: CGRect(x: 200, y: 400, width: 400, height: 260),
            screen: screen,
            presets: [.freeform],
            activePreset: .freeform,
            frozenImage: try makeImage(size: screen.frame.size)
        )
    }

    private func makeImage(size: CGSize) throws -> CGImage {
        let context = try XCTUnwrap(CGContext(
            data: nil, width: Int(size.width), height: Int(size.height), bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        return try XCTUnwrap(context.makeImage())
    }
}
