import AnnotationKit
import AppKit
import SharedKit
import SwiftUI
import XCTest
@testable import Capso

@MainActor
final class CropKeyboardTests: XCTestCase {
    private var commits = 0
    private var cancels = 0

    private func makeImage() throws -> CGImage {
        let context = try XCTUnwrap(CGContext(
            data: nil, width: 600, height: 400, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        return try XCTUnwrap(context.makeImage())
    }

    private func withCrop(
        customRatios: [CustomCropRatio] = [],
        _ test: (NSWindow, CropAreaNSView) throws -> Void
    ) throws {
        let suite = "CropKeyboardTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(CustomCropRatioList(items: customRatios).rawValue, forKey: "annotationCustomCropRatios")
        let window = NSPanel(contentRect: NSRect(x: 100, y: 100, width: 1080, height: 640),
                             styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        let host = NSHostingView(rootView: AnyView(Color.clear))
        window.contentView = host
        window.hidesOnDeactivate = false
        window.becomesKeyOnlyIfNeeded = false
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        defer {
            if let sheet = window.attachedSheet { window.endSheet(sheet) }
            window.close()
        }
        // Like entering Crop in an already open annotation window.
        host.rootView = AnyView(CropEditorView(
            sourceImage: try makeImage(),
            initialCropRect: CGRect(x: 50, y: 50, width: 300, height: 200),
            initialOutputSize: nil, canTransformImage: true,
            onCancel: { self.cancels += 1 },
            onCommit: { _, _, _, _ in self.commits += 1 }
        ).defaultAppStorage(defaults))
        settle()
        let area = try XCTUnwrap(host.firstSubview(of: CropAreaNSView.self))
        XCTAssertTrue(window.firstResponder === area)
        try test(window, area)
    }

    private func waitUntil(_ condition: () -> Bool) {
        let deadline = Date(timeIntervalSinceNow: 2)
        while !condition(), Date() < deadline { settle(0.01) }
    }

    private func settle(_ duration: TimeInterval = 0.05) {
        RunLoop.main.run(until: Date(timeIntervalSinceNow: duration))
    }

    private func send(_ key: String, _ code: UInt16, to window: NSWindow, flags: NSEvent.ModifierFlags = []) throws {
        let event = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0,
            windowNumber: window.windowNumber, context: nil, characters: key,
            charactersIgnoringModifiers: key, isARepeat: false, keyCode: code
        ))
        // Synthetic events sent by the test host can skip the key equivalent
        // pass, particularly when the app is still becoming active.
        if (code == 36 || flags.contains(.command)), window.performKeyEquivalent(with: event) { return }
        NSApp.sendEvent(event)
    }

    private func chooseRatioMenuItem(_ title: String, in window: NSWindow) throws {
        try withRatioMenu(in: window) { menu in
            let index = menu.indexOfItem(withTitle: title)
            guard index >= 0 else { return XCTFail("Missing ratio menu item: \(title)") }
            menu.performActionForItem(at: index)
        }
    }

    private func withRatioMenu(in window: NSWindow, action: @escaping @MainActor (NSMenu) -> Void) throws {
        let popup = try XCTUnwrap(window.contentView?.firstSubview(of: NSPopUpButton.self))
        // SwiftUI builds the menu lazily during tracking.
        let select = Timer(timeInterval: 0.1, repeats: false) { _ in
            MainActor.assumeIsolated {
                guard let menu = popup.menu else { return XCTFail("Missing crop ratio menu") }
                menu.cancelTracking()
                action(menu)
            }
        }
        RunLoop.main.add(select, forMode: .eventTracking)
        popup.performClick(nil)
        select.invalidate()
    }

    private func openRatioSheet(in window: NSWindow) throws -> NSWindow {
        try chooseRatioMenuItem(String(localized: "Add Custom Ratio…"), in: window)
        waitUntil { window.attachedSheet?.isKeyWindow == true && window.attachedSheet?.firstResponder is NSTextView }
        let sheet = try XCTUnwrap(window.attachedSheet)
        XCTAssertTrue(sheet.isKeyWindow)
        return sheet
    }

    private let sevenFive = CustomCropRatio(width: 7, height: 5)
    private let fiveFour = CustomCropRatio(width: 5, height: 4)
    private typealias RatioState = (rect: CGRect, ratio: CGFloat?, title: String)

    private func checkRatioHistory(
        _ states: [RatioState], in window: NSWindow, area: CropAreaNSView,
        removed: CustomCropRatio? = nil
    ) throws {
        let popup = try XCTUnwrap(window.contentView?.firstSubview(of: NSPopUpButton.self))
        func check(_ state: RatioState) throws {
            settle()
            XCTAssertEqual(area.cropRect, state.rect)
            XCTAssertEqual(area.aspectRatio, state.ratio)
            if let ratio = state.ratio {
                XCTAssertEqual(area.cropRect.width, area.cropRect.height * ratio, accuracy: 0.001)
            }
            XCTAssertEqual(popup.title, state.title)
            try withRatioMenu(in: window) { menu in
                // SwiftUI renders the selected item's checkmark as an image.
                let marked = menu.items.filter { $0.image != nil || $0.state == .on }.map(\.title)
                XCTAssertEqual(marked, state.title == removed?.label ? [] : [state.title])
                if let removed { XCTAssertNil(menu.item(withTitle: removed.label)) }
            }
        }
        try check(try XCTUnwrap(states.last))
        for state in states.dropLast().reversed() {
            try send("z", 6, to: window, flags: .command)
            try check(state)
        }
        for state in states.dropFirst() {
            try send("Z", 6, to: window, flags: [.command, .shift])
            try check(state)
        }
    }

    func testCustomHistorySquareAndBack() throws {
        try withCrop(customRatios: [sevenFive]) { window, area in
            try chooseRatioMenuItem(sevenFive.label, in: window)
            settle()
            let custom = area.cropRect
            try send("3", 20, to: window)
            settle()
            try checkRatioHistory([
                (custom, sevenFive.ratio, sevenFive.label),
                (area.cropRect, 1, CropPreset.square.displayName)
            ], in: window, area: area)
        }
    }

    func testCustomHistorySwitchesBetweenTwoCustomRatios() throws {
        try withCrop(customRatios: [sevenFive, fiveFour]) { window, area in
            try chooseRatioMenuItem(sevenFive.label, in: window)
            settle()
            let first = area.cropRect
            try chooseRatioMenuItem(fiveFour.label, in: window)
            settle()
            XCTAssertNotEqual(first, area.cropRect)
            try checkRatioHistory([
                (first, sevenFive.ratio, sevenFive.label),
                (area.cropRect, fiveFour.ratio, fiveFour.label)
            ], in: window, area: area)
        }
    }

    func testCustomHistoryDragThenSquare() throws {
        try withCrop(customRatios: [sevenFive]) { window, area in
            try chooseRatioMenuItem(sevenFive.label, in: window)
            settle()
            let first = area.cropRect
            try dragCrop(in: area)
            let moved = area.cropRect
            try send("3", 20, to: window)
            settle()
            try checkRatioHistory([
                (first, sevenFive.ratio, sevenFive.label),
                (moved, sevenFive.ratio, sevenFive.label),
                (area.cropRect, 1, CropPreset.square.displayName)
            ], in: window, area: area)
        }
    }

    func testCustomHistoryRemovalKeepsRectAndDoesNotReinsertRatio() throws {
        try withCrop(customRatios: [sevenFive]) { window, area in
            try send("3", 20, to: window)
            settle()
            let square = area.cropRect
            try chooseRatioMenuItem(sevenFive.label, in: window)
            settle()
            let custom = area.cropRect
            try chooseRatioMenuItem(String(localized: "Remove \(sevenFive.label)"), in: window)
            try checkRatioHistory([
                (square, 1, CropPreset.square.displayName),
                (custom, sevenFive.ratio, sevenFive.label),
                (custom, nil, CropPreset.freeform.displayName)
            ], in: window, area: area, removed: sevenFive)
        }
    }

    func testCustomHistoryRevertToOriginal() throws {
        try withCrop(customRatios: [sevenFive]) { window, area in
            try chooseRatioMenuItem(sevenFive.label, in: window)
            settle()
            let custom = area.cropRect
            // Revert to Original is the trailing button in the bottom bar.
            let point = NSPoint(x: window.contentLayoutRect.maxX - 40, y: 16)
            for type: NSEvent.EventType in [.leftMouseDown, .leftMouseUp] {
                NSApp.sendEvent(try XCTUnwrap(NSEvent.mouseEvent(
                    with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                    windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1
                )))
            }
            try checkRatioHistory([
                (custom, sevenFive.ratio, sevenFive.label),
                (CGRect(origin: .zero, size: area.imageSize), nil, CropPreset.freeform.displayName)
            ], in: window, area: area)
        }
    }

    private typealias CropState = (rect: CGRect, ratio: CGFloat?)

    private func checkHistory(_ states: [CropState], in window: NSWindow, area: CropAreaNSView) throws {
        for state in states.dropLast().reversed() {
            try send("z", 6, to: window, flags: .command)
            settle()
            XCTAssertEqual(area.cropRect, state.rect)
            XCTAssertEqual(area.aspectRatio, state.ratio)
        }
        for state in states.dropFirst() {
            try send("Z", 6, to: window, flags: [.command, .shift])
            settle()
            XCTAssertEqual(area.cropRect, state.rect)
            XCTAssertEqual(area.aspectRatio, state.ratio)
        }
    }

    private func dragCrop(in area: CropAreaNSView) throws {
        let window = try XCTUnwrap(area.window)
        let rect = area.cropRect
        let center = NSPoint(x: rect.midX * area.zoomScale, y: rect.midY * area.zoomScale)
        let start = area.convert(center, to: nil)
        let end = NSPoint(x: start.x + 20 * area.zoomScale, y: start.y)
        func event(_ type: NSEvent.EventType, at point: NSPoint) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(
                with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1
            ))
        }
        area.mouseDown(with: try event(.leftMouseDown, at: start))
        area.mouseDragged(with: try event(.leftMouseDragged, at: end))
        area.mouseUp(with: try event(.leftMouseUp, at: end))
        settle()
        XCTAssertEqual(area.cropRect, rect.offsetBy(dx: 20, dy: 0))
    }

    func testHistoryRedoesRatioAfterUndo() throws {
        try withCrop { window, area in
            let original = area.cropRect
            try send("3", 20, to: window)
            settle()
            XCTAssertEqual(area.aspectRatio, 1)
            XCTAssertNotEqual(area.cropRect, original)
            try checkHistory([(original, nil), (area.cropRect, 1)], in: window, area: area)
            // A redo must not push a second entry for the restored preset.
            try send("z", 6, to: window, flags: .command)
            settle()
            XCTAssertEqual(area.cropRect, original)
            XCTAssertNil(area.aspectRatio)
        }
    }

    func testHistoryUndoesAndRedoesEveryPresetInOrder() throws {
        try withCrop { window, area in
            var states: [CropState] = [(area.cropRect, nil)]
            let steps: [(String, UInt16, NSEvent.ModifierFlags, CropPreset)] = [
                ("3", 20, [], .square), ("r", 15, [], .ratio4x3),
                ("6", 22, [], .ratio16x9), ("R", 15, .shift, .ratio3x2)
            ]
            for (key, code, flags, preset) in steps {
                try send(key, code, to: window, flags: flags)
                settle()
                let ratio = preset.ratio(imageSize: area.imageSize)
                XCTAssertEqual(area.aspectRatio, ratio)
                states.append((area.cropRect, ratio))
            }
            try checkHistory(states, in: window, area: area)
        }
    }

    func testHistoryKeepsBothPresetsBeforeTheNextViewUpdate() throws {
        try withCrop { window, area in
            let original = area.cropRect
            try send("3", 20, to: window)
            try send("4", 21, to: window)
            settle()
            let square = CGRect(x: 100, y: 50, width: 200, height: 200)
            let landscape = CGRect(x: 100, y: 75, width: 200, height: 150)
            XCTAssertEqual(area.cropRect, landscape)
            try checkHistory([(original, nil), (square, 1), (landscape, 4.0 / 3)], in: window, area: area)
        }
    }

    func testHistoryMenuSelectionClearsRedo() throws {
        try withCrop { window, area in
            let original = area.cropRect
            try send("3", 20, to: window)
            settle()
            try send("z", 6, to: window, flags: .command)
            settle()
            XCTAssertEqual(area.cropRect, original)
            try chooseRatioMenuItem(CropPreset.ratio16x9.displayName, in: window)
            settle()
            XCTAssertEqual(area.aspectRatio, 16.0 / 9)
            let landscape = area.cropRect
            try send("Z", 6, to: window, flags: [.command, .shift])
            settle()
            XCTAssertEqual(area.cropRect, landscape)
            XCTAssertEqual(area.aspectRatio, 16.0 / 9)
            try checkHistory([(original, nil), (landscape, 16.0 / 9)], in: window, area: area)
        }
    }

    func testHistoryRecordsPresetAfterUndoingDrag() throws {
        try withCrop { window, area in
            let original = area.cropRect
            try dragCrop(in: area)
            try send("z", 6, to: window, flags: .command)
            settle()
            XCTAssertEqual(area.cropRect, original)
            try send("3", 20, to: window)
            settle()
            XCTAssertEqual(area.aspectRatio, 1)
            try checkHistory([(original, nil), (area.cropRect, 1)], in: window, area: area)
        }
    }

    func testHistoryInterleavesDragsAndPresets() throws {
        try withCrop { window, area in
            let original = area.cropRect
            try send("3", 20, to: window)
            settle()
            let square = area.cropRect
            try dragCrop(in: area)
            let moved = area.cropRect
            try send("4", 21, to: window)
            settle()
            try checkHistory([
                (original, nil), (square, 1), (moved, 1), (area.cropRect, 4.0 / 3)
            ], in: window, area: area)
        }
    }

    func testHistoryDragKeepsTheActiveCustomRatio() throws {
        try withCrop { window, area in
            try send("3", 20, to: window)
            settle()
            try addFourByThreeRatio(in: window, area: area)
            let custom = area.cropRect
            try dragCrop(in: area)
            try checkHistory([(custom, 4.0 / 3), (area.cropRect, 4.0 / 3)], in: window, area: area)
        }
    }

    func testHistoryCustomRatioClearsRedoAndRestoresTheCropRect() throws {
        try withCrop { window, area in
            let original = area.cropRect
            try send("3", 20, to: window)
            settle()
            try send("z", 6, to: window, flags: .command)
            settle()
            try addFourByThreeRatio(in: window, area: area)
            let custom = area.cropRect
            XCTAssertNotEqual(original, custom)
            try send("Z", 6, to: window, flags: [.command, .shift])
            settle()
            XCTAssertEqual(area.cropRect, custom)
            XCTAssertEqual(area.aspectRatio, 4.0 / 3)
            try send("z", 6, to: window, flags: .command)
            settle()
            XCTAssertEqual(area.cropRect, original)
            XCTAssertNil(area.aspectRatio)
            try send("Z", 6, to: window, flags: [.command, .shift])
            settle()
            XCTAssertEqual(area.cropRect, custom)
        }
    }

    func testLeavingCropReturnsLetterShortcutsToAnnotationTools() throws {
        let defaults = UserDefaults.standard
        let keys = ["annotationLastTool", "annotationLastCropPreset"]
        let previous = keys.map { defaults.object(forKey: $0) }
        defer { for (key, value) in zip(keys, previous) { defaults.set(value, forKey: key) } }
        defaults.set("arrow", forKey: keys[0])
        defaults.set("freeform", forKey: keys[1])
        let window = AnnotationEditorWindow(
            image: try makeImage(), screenshotOutput: ScreenshotOutputOptions(format: .png, quality: 0.85),
            screenshotFilenameTemplate: "Screenshot", onSave: { _ in true },
            onCopy: { _ in }, onPin: { _, _ in }, onClose: {}
        )
        defer { window.close() }
        window.show()
        settle()
        let content = try XCTUnwrap(window.contentView)
        content.layoutSubtreeIfNeeded()
        // Crop is the first fixed toolbar button after the style presets menu.
        func buttons(_ view: NSView) -> [CGRect] {
            if view is FloatingTooltipAnchorView, view.enclosingScrollView == nil,
               view.bounds.size == CGSize(width: 30, height: 28) {
                return [view.convert(view.bounds, to: nil)]
            }
            return view.subviews.flatMap { buttons($0) }
        }
        let fixed = buttons(content).sorted { $0.minX < $1.minX }
        let crop = try XCTUnwrap(fixed.dropFirst().first)
        for type: NSEvent.EventType in [.leftMouseDown, .leftMouseUp] {
            NSApp.sendEvent(try XCTUnwrap(NSEvent.mouseEvent(
                with: type, location: NSPoint(x: crop.midX, y: crop.midY), modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, eventNumber: 0, clickCount: 1, pressure: 1
            )))
        }
        waitUntil { window.firstResponder is CropAreaNSView }
        let area = try XCTUnwrap(window.firstResponder as? CropAreaNSView)
        try send("3", 20, to: window)
        settle()
        XCTAssertEqual(area.aspectRatio, 1)
        try send("\u{1B}", 53, to: window)
        waitUntil { window.firstResponder is AnnotationCanvasNSView }
        let canvas = try XCTUnwrap(window.firstResponder as? AnnotationCanvasNSView)
        try send("l", 37, to: window)
        waitUntil { canvas.currentTool == .line }
        XCTAssertEqual(canvas.currentTool, .line)
    }

    private func checkCropShortcuts(in window: NSWindow, area: CropAreaNSView) throws {
        XCTAssertTrue(window.firstResponder === area)
        for (digit, code) in [(4, 21), (5, 23), (6, 22), (1, 18), (2, 19), (3, 20)] {
            try send(String(digit), UInt16(code), to: window)
            settle()
            XCTAssertEqual(area.aspectRatio, CropPreset.allCases[digit - 1].ratio(imageSize: area.imageSize))
        }
        let square = area.cropRect
        try send("r", 15, to: window)
        settle()
        XCTAssertEqual(area.aspectRatio, 4.0 / 3)
        XCTAssertNotEqual(area.cropRect, square)
        try send("z", 6, to: window, flags: .command)
        settle()
        XCTAssertEqual(area.aspectRatio, 1)
        XCTAssertEqual(area.cropRect, square)
    }

    func testPresetsWorkWithoutClickingTheCanvas() throws {
        try withCrop { window, area in
            try checkCropShortcuts(in: window, area: area)
        }
    }

    func testShiftedNumberRowSelectsPresetsOnlyWhenItProducesDigits() throws {
        try withCrop { window, area in
            try send("3", 20, to: window, flags: .shift) // French AZERTY
            settle()
            XCTAssertEqual(area.aspectRatio, 1)
            let square = area.cropRect

            try send("!", 18, to: window, flags: .shift) // US Shift+1
            settle()
            XCTAssertEqual(area.aspectRatio, 1)
            XCTAssertEqual(area.cropRect, square)

            try send("1", 18, to: window, flags: .shift) // Same key on French AZERTY
            settle()
            XCTAssertNil(area.aspectRatio)
        }
    }

    private func addFourByThreeRatio(in window: NSWindow, area: CropAreaNSView) throws {
        let sheet = try openRatioSheet(in: window)
        try send("4", 21, to: sheet)
        settle()
        try send("\t", 48, to: sheet)
        settle()
        try send("3", 20, to: sheet)
        settle()
        try send("\r", 36, to: sheet)
        waitUntil { window.attachedSheet == nil && window.firstResponder === area && area.aspectRatio == 4.0 / 3 }
        XCTAssertNil(window.attachedSheet)
        XCTAssertEqual(area.aspectRatio, 4.0 / 3)
        XCTAssertEqual(commits, 0)
        XCTAssertTrue(window.firstResponder === area)
    }

    func testUndoRestoresCustomCropRectAfterReselectingStoredPreset() throws {
        try withCrop { window, area in
            try send("3", 20, to: window)
            settle()
            XCTAssertEqual(area.aspectRatio, 1)
            try addFourByThreeRatio(in: window, area: area)
            let customRect = area.cropRect

            try send("3", 20, to: window)
            settle()
            XCTAssertEqual(area.aspectRatio, 1)
            XCTAssertNotEqual(area.cropRect, customRect)

            try send("z", 6, to: window, flags: .command)
            settle()
            XCTAssertEqual(area.cropRect, customRect)
        }
    }

    func testReturnAddsRatioWithoutApplyingCropAndRestoresShortcuts() throws {
        try withCrop { window, area in
            try send("3", 20, to: window)
            settle()
            try addFourByThreeRatio(in: window, area: area)
            try send("3", 85, to: window, flags: .numericPad)
            settle()
            XCTAssertEqual(area.aspectRatio, 1)
            XCTAssertEqual(area.cropRect.width, area.cropRect.height)
            try checkCropShortcuts(in: window, area: area)
            try send("\r", 36, to: window)
            settle()
            XCTAssertEqual(commits, 1)
        }
    }

    func testRatioFieldsOwnTheirKeysUntilEscape() throws {
        try withCrop { window, area in
            // Leave a real crop edit on the undo stack while editing the fields.
            let initial = area.cropRect
            try send("3", 20, to: window)
            settle()
            let before = area.cropRect
            XCTAssertNotEqual(before, initial)
            let sheet = try openRatioSheet(in: window)
            for field in 0..<2 {
                if field == 1 {
                    try send("\t", 48, to: sheet)
                    settle()
                }
                let editor = try XCTUnwrap(sheet.firstResponder as? NSTextView)
                // Undo a single character so text coalescing can't affect the result.
                try send("r", 15, to: sheet)
                settle()
                XCTAssertEqual(editor.string, "r")
                try send("z", 6, to: sheet, flags: .command)
                settle()
                XCTAssertEqual(editor.string, "")
                XCTAssertEqual(area.aspectRatio, 1)
                XCTAssertEqual(area.cropRect, before)

                // Type on the number row in Width and the numeric keypad in Height.
                let codes: [UInt16] = field == 0
                    ? [18, 19, 20, 21, 23, 22, 26, 28, 25, 29]
                    : [83, 84, 85, 86, 87, 88, 89, 91, 92, 82]
                for (digit, code) in zip("1234567890", codes) {
                    try send(String(digit), code, to: sheet, flags: field == 0 ? [] : .numericPad)
                }
                settle()
                XCTAssertEqual(editor.string, "1234567890")
                XCTAssertEqual(area.aspectRatio, 1)
                XCTAssertEqual(area.cropRect, before)
                try send("r", 15, to: sheet)
                try send("z", 6, to: sheet)
                try send("\u{F702}", 123, to: sheet, flags: [.numericPad, .function])
                try send("\u{7F}", 51, to: sheet)
                settle()
                XCTAssertEqual(editor.string, "1234567890z")
                XCTAssertEqual(area.aspectRatio, 1)
                XCTAssertEqual(area.cropRect, before)
            }
            try send("\u{1B}", 53, to: sheet)
            waitUntil { window.attachedSheet == nil && window.firstResponder === area }
            XCTAssertNil(window.attachedSheet)
            XCTAssertEqual(cancels, 0)
            XCTAssertEqual(commits, 0)
            XCTAssertTrue(window.firstResponder === area)
            try send("z", 6, to: window, flags: .command)
            settle()
            XCTAssertEqual(area.cropRect, initial)
            XCTAssertNil(area.aspectRatio)
            try checkCropShortcuts(in: window, area: area)
            try send("\u{1B}", 53, to: window)
            settle()
            XCTAssertEqual(cancels, 1)
        }
    }
}
