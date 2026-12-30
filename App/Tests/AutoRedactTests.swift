import AnnotationKit
import AppKit
import OCRKit
import SharedKit
import SwiftUI
import XCTest
@testable import Capso

@MainActor
final class AutoRedactTests: XCTestCase {
    private let keys = ["annotationLastTool", "annotationBlockSize", "annotationRedactionMode", "annotationLastColor"]
    private var saved: [String: Any] = [:]

    override func setUp() async throws {
        for key in keys { saved[key] = UserDefaults.standard.object(forKey: key) }
        UserDefaults.standard.set("pixelate", forKey: "annotationLastTool")
        UserDefaults.standard.set(18.0, forKey: "annotationBlockSize")
        UserDefaults.standard.set(RedactionMode.solid.rawValue, forKey: "annotationRedactionMode")
        UserDefaults.standard.set("blue", forKey: "annotationLastColor")
    }

    override func tearDown() async throws {
        for key in keys { UserDefaults.standard.set(saved[key], forKey: key) }
    }

    private nonisolated static let regions = [10, 40, 70].map { y in
        SensitiveRegion(kind: .email, matchedText: "a@b.com", boundingBox: CGRect(x: 10, y: y, width: 80, height: 20))
    }

    // MARK: - Both editors, through the real button

    func testAllInOneButtonRedactsOnceAndUndoesInOneStep() async throws {
        let toolbar = try makeToolbar()
        defer { toolbar.close() }
        toolbar.show()
        let session = try XCTUnwrap(toolbar.annotationOverlay?.session)
        try await checkButton(
            in: try XCTUnwrap(toolbar.toolbarWindow), document: session.document, redactor: session.autoRedactor
        )
    }

    func testEditorButtonRedactsOnceAndUndoesInOneStep() async throws {
        for width in editorWidths {
            let window = try makeEditor()
            defer { window.close() }
            show(window, width: width)
            try await checkButton(in: window, document: window.document, redactor: window.autoRedactor)
        }
    }

    /// Exercise the natural width and widths on either side of the tool group’s scrolling threshold.
    private let editorWidths: [CGFloat?] = [nil, 800, 900, 1000, 1024]

    private func show(_ window: AnnotationEditorWindow, width: CGFloat?) {
        window.show()
        guard let width else { return }
        window.setContentSize(CGSize(width: width, height: window.contentLayoutRect.height))
        XCTAssertEqual(window.contentView?.bounds.width, width)
    }

    private func checkButton(in window: NSWindow, document: AnnotationDocument, redactor: AutoRedactor) async throws {
        let outcomes = record(redactor)
        redactor.detect = { _ in Self.regions }
        try await settle()

        try click(autoRedactButton(in: window), in: window)
        try await wait { outcomes.values.count == 1 }
        XCTAssertEqual(outcomes.values, [.redacted(3)])
        let objects = try document.objects.map { try XCTUnwrap($0 as? PixelateObject) }
        XCTAssertEqual(objects.map(\.rect), Self.regions.map(\.boundingBox))
        for object in objects {
            XCTAssertEqual(object.mode, .solid)
            XCTAssertEqual(object.blockSize, 18)
            XCTAssertEqual(object.style.color, .blue)
        }

        try await settle()
        try click(autoRedactButton(in: window), in: window)
        try await wait { outcomes.values.count == 2 }
        XCTAssertEqual(outcomes.values.last, .alreadyRedacted)
        XCTAssertEqual(document.objects.count, 3)

        document.undo()
        XCTAssertTrue(document.objects.isEmpty)
        XCTAssertFalse(document.canUndo)
    }

    // MARK: - Toolbar width

    func testEditorToolbarFitsAfterSwitchingToPixelate() async throws {
        let visibleWidth = try XCTUnwrap(NSScreen.main).visibleFrame.width
        for (tool, mode) in [("rectangle", RedactionMode.pixelate), ("arrow", .pixelate), ("pixelate", .solid)] {
            UserDefaults.standard.set(tool, forKey: "annotationLastTool")
            UserDefaults.standard.set(mode.rawValue, forKey: "annotationRedactionMode")
            let window = try makeEditor()
            defer { window.close() }
            window.show()
            try await settle()
            let openedWidth = window.frame.width

            for (target, key, code) in [(AnnotationTool.pixelate, "p", 35), (.loupe, "m", 46)] {
                let label = "\(tool) to \(target)"
                NSApp.sendEvent(try XCTUnwrap(NSEvent.keyEvent(
                    with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                    windowNumber: window.windowNumber, context: nil, characters: key,
                    charactersIgnoringModifiers: key, isARepeat: false, keyCode: UInt16(code)
                )))
                UserDefaults.standard.set(RedactionMode.pixelate.rawValue, forKey: "annotationRedactionMode")
                try await settle()
                let content = try XCTUnwrap(window.contentView)
                XCTAssertEqual(content.firstSubview(of: AnnotationCanvasNSView.self)?.currentTool, target, label)
                let needed = content.fittingSize.width
                XCTAssertLessThanOrEqual(needed, 1440, "Must fit a 1440 pt display")
                XCTAssertEqual(window.frame.width, openedWidth, label)
                XCTAssertGreaterThanOrEqual(window.frame.width, min(needed, visibleWidth) - 1, label)

                // On displays too narrow for the toolbar the tools scroll instead.
                guard visibleWidth >= needed else { continue }
                let rows = scrollViews(in: content).filter { !anchors(in: $0).isEmpty }
                XCTAssertEqual(rows.count, 2)
                for toolbarScroll in rows {
                    let document = try XCTUnwrap(toolbarScroll.documentView)
                    XCTAssertLessThanOrEqual(document.frame.width, toolbarScroll.contentView.bounds.width + 1, label)
                    let visible = toolbarScroll.convert(toolbarScroll.bounds, to: nil).insetBy(dx: -1, dy: 0)
                    for anchor in anchors(in: toolbarScroll) {
                        let frame = anchor.convert(anchor.bounds, to: nil)
                        XCTAssertTrue(frame.minX >= visible.minX && frame.maxX <= visible.maxX, "\(label): \(frame)")
                    }
                }
            }
        }
    }

    func testCompactButtonIsAsWideAsAnIconInEveryLanguage() {
        for language in ["en", "de", "tr"] {
            for isRunning in [false, true] {
                let button = AnnotationToolbarAutoRedactButton(isRunning: isRunning, showsLabel: false, action: {})
                    .environment(\.locale, Locale(identifier: language))
                XCTAssertEqual(NSHostingView(rootView: button).fittingSize, CGSize(width: 30, height: 28), language)
            }
        }
    }

    private func scrollViews(in view: NSView) -> [NSScrollView] {
        (view as? NSScrollView).map { [$0] } ?? view.subviews.flatMap(scrollViews)
    }

    private func anchors(in view: NSView) -> [NSView] {
        (view is FloatingTooltipAnchorView ? [view] : []) + view.subviews.flatMap(anchors)
    }

    // MARK: - Scan lifecycle

    func testFindingNothingOrFailingLeavesTheHistoryAlone() async throws {
        let session = try makeSession()
        let outcomes = record(session.autoRedactor)
        session.autoRedactor.detect = { _ in [] }
        session.autoRedact()
        try await wait { outcomes.values == [.nothingFound] }
        session.autoRedactor.detect = { _ in throw URLError(.unknown) }
        session.autoRedact()
        try await wait { outcomes.values == [.nothingFound, .failed] }
        XCTAssertFalse(session.document.canUndo)
        XCTAssertFalse(session.autoRedactor.isRunning)
    }

    func testASecondRequestDuringAScanIsIgnored() async throws {
        let session = try makeSession()
        let outcomes = record(session.autoRedactor)
        let gate = Gate()
        session.autoRedactor.detect = { _ in await gate.wait(); return Self.regions }
        session.autoRedact()
        session.autoRedact()
        XCTAssertTrue(session.autoRedactor.isRunning)
        try await waitForScans(1, in: gate)
        await gate.open()
        try await wait { !session.autoRedactor.isRunning }
        try await settle()
        XCTAssertEqual(outcomes.values, [.redacted(3)])
        let scans = await gate.arrivals
        XCTAssertEqual(scans, 1)
    }

    func testClosingDiscardsTheScan() async throws {
        let toolbar = try makeToolbar()
        toolbar.show()
        let session = try XCTUnwrap(toolbar.annotationOverlay?.session)
        try await checkClosing(document: session.document, redactor: session.autoRedactor, start: session.autoRedact) {
            toolbar.close()
        }

        for width in editorWidths {
            let window = try makeEditor()
            defer { window.close() }
            show(window, width: width)
            try await settle()
            let button = try autoRedactButton(in: window)
            try await settle()
            try await checkClosing(document: window.document, redactor: window.autoRedactor, start: {
                try self.click(button, in: window)
            }, close: { window.close() })
        }
    }

    private func checkClosing(
        document: AnnotationDocument, redactor: AutoRedactor, start: () throws -> Void, close: () -> Void
    ) async throws {
        let outcomes = record(redactor)
        let gate = Gate()
        redactor.detect = { _ in await gate.wait(); return Self.regions }
        try start()
        try await waitForScans(1, in: gate)
        close()
        XCTAssertFalse(redactor.isRunning)
        await gate.open()
        try await settle()
        XCTAssertEqual(outcomes.values, [])
        XCTAssertTrue(document.objects.isEmpty)
    }

    func testMovingTheSelectionDuringAScanScansTheNewImage() async throws {
        let session = try makeSession()
        let outcomes = record(session.autoRedactor)
        let gate = Gate()
        session.autoRedactor.detect = { image in
            await gate.wait()
            return image.width == 120 ? [] : [Self.regions[0]]
        }
        session.autoRedact()
        try await waitForScans(1, in: gate)
        session.replaceSourceImage(try makeImage(width: 200, height: 100), displayScale: 1)
        await gate.open()
        try await wait { !outcomes.values.isEmpty }
        XCTAssertEqual(outcomes.values, [.redacted(1)])
    }

    /// The message must be visible above the All-in-One windows and not take the keyboard.
    func testResultMessageShowsAboveAllInOneAndGoesAwayWithIt() async throws {
        let toolbar = try makeToolbar()
        toolbar.show()
        let session = try XCTUnwrap(toolbar.annotationOverlay?.session)
        session.autoRedactor.detect = { _ in [] }
        session.autoRedact()
        func toast() -> NSWindow? { NSApp.windows.first { $0 is ToastWindow && $0.isVisible } }
        try await wait { toast() != nil }
        let level = try XCTUnwrap(toast()).level
        XCTAssertGreaterThan(level, try XCTUnwrap(toolbar.toolbarWindow).level)
        XCTAssertEqual(toolbar.annotationOverlay?.canvasWindow?.isKeyWindow, true)
        toolbar.close()
        XCTAssertNil(toast())
    }

    func testOnlyRecaptureClosesTheRedactionToastWithoutFading() throws {
        for recapturing in [true, false] {
            let toolbar = try makeToolbar()
            defer { toolbar.close() }
            toolbar.show()
            let session = try XCTUnwrap(toolbar.annotationOverlay?.session)
            session.autoRedactor.present(.nothingFound)
            let toast = try XCTUnwrap(NSApp.windows.first {
                $0 is ToastWindow && $0.isVisible && $0.level == CaptureAllInOneToolbarWindow.colorPanelLevel
            })
            XCTAssertEqual(toast.animationBehavior, .utilityWindow)

            toolbar.close(forRecapture: recapturing)

            XCTAssertFalse(toast.isVisible)
            XCTAssertEqual(toast.animationBehavior, recapturing ? .none : .utilityWindow)
        }
    }

    // MARK: - Helpers

    @MainActor
    private final class Outcomes { var values: [AutoRedactor.Outcome] = [] }

    private func record(_ redactor: AutoRedactor) -> Outcomes {
        let outcomes = Outcomes()
        redactor.present = { outcomes.values.append($0) }
        return outcomes
    }

    /// Holds scans until opened.
    private actor Gate {
        private(set) var arrivals = 0
        private var isOpen = false
        private var waiting: [CheckedContinuation<Void, Never>] = []

        func wait() async {
            arrivals += 1
            if !isOpen { await withCheckedContinuation { waiting.append($0) } }
        }

        func open() {
            isOpen = true
            waiting.forEach { $0.resume() }
            waiting = []
        }
    }

    private func waitForScans(_ count: Int, in gate: Gate) async throws {
        for _ in 0..<300 {
            if await gate.arrivals >= count { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("The scan did not start")
    }

    private func wait(_ condition: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async throws {
        for _ in 0..<300 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("Timed out", file: file, line: line)
    }

    private func settle() async throws {
        try await Task.sleep(for: .milliseconds(100))
    }

    /// Center of the button, found as the control after the three redaction modes.
    /// Scrolls it into view first: on a narrow display the editor's tools don't all fit.
    /// Looks only among the scrolling tools, as the fixed buttons can share their x positions.
    private func autoRedactButton(in window: NSWindow) throws -> NSPoint {
        let content = try XCTUnwrap(window.contentView)
        func frame(_ view: NSView) -> NSRect { view.convert(view.bounds, to: nil) }
        let scope = scrollViews(in: content).first { row in
            anchors(in: row).contains { $0.bounds.width == 48 }
        } ?? content
        let all = anchors(in: scope)
        let lastMode = try XCTUnwrap(all.filter { $0.bounds.width == 48 }.map(frame).max { $0.minX < $1.minX })
        let button = try XCTUnwrap(all
            .filter { frame($0).minX >= lastMode.maxX && abs(frame($0).midY - lastMode.midY) < 4 }
            .min { frame($0).minX < frame($1).minX })
        button.scrollToVisible(button.bounds.insetBy(dx: -24, dy: 0))
        content.layoutSubtreeIfNeeded()

        let visible = frame(button)
        let clip = button.enclosingScrollView.map(frame) ?? frame(content)
        XCTAssertTrue(clip.insetBy(dx: -1, dy: -1).contains(visible), "\(visible) is outside \(clip)")
        return NSPoint(x: visible.midX, y: visible.midY)
    }

    private func click(_ point: NSPoint, in window: NSWindow) throws {
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            NSApp.sendEvent(try XCTUnwrap(NSEvent.mouseEvent(
                with: type, location: point, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, eventNumber: 0, clickCount: 1, pressure: 1
            )))
        }
    }

    private func makeSession() throws -> AllInOneAnnotationSession {
        AllInOneAnnotationSession(sourceImage: try makeImage(width: 120, height: 100), displayScale: 1)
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

    private func makeToolbar() throws -> CaptureAllInOneToolbarWindow {
        let screen = try XCTUnwrap(NSScreen.main)
        let visible = screen.visibleFrame.offsetBy(dx: -screen.frame.minX, dy: -screen.frame.minY)
        return CaptureAllInOneToolbarWindow(
            selectionRect: CGRect(x: visible.midX - 150, y: visible.minY + 130, width: 300, height: 160),
            screen: screen,
            presets: [.freeform],
            activePreset: .freeform,
            frozenImage: try makeImage(width: Int(screen.frame.width), height: Int(screen.frame.height))
        )
    }

    private func makeImage(width: Int, height: Int) throws -> CGImage {
        let context = try XCTUnwrap(CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        return try XCTUnwrap(context.makeImage())
    }
}
