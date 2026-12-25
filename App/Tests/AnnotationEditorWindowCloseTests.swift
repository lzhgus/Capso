import AppKit
import XCTest
import AnnotationKit
import SharedKit
@testable import Capso

@MainActor
final class AnnotationEditorWindowCloseTests: XCTestCase {
    private func makeTestImage(width: Int = 2, height: Int = 2) throws -> CGImage {
        let context = try XCTUnwrap(CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.setFillColor(CGColor(red: 1, green: 0, blue: 0, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return try XCTUnwrap(context.makeImage())
    }

    private func makeWindow(
        initialDocument: AnnotationDocument? = nil,
        onClose: @escaping () -> Void
    ) throws -> AnnotationEditorWindow {
        AnnotationEditorWindow(
            image: try makeTestImage(),
            initialDocument: initialDocument,
            screenshotOutput: ScreenshotOutputOptions(format: .png, quality: 0.85),
            screenshotFilenameTemplate: "Screenshot",
            onSave: { _ in true },
            onCopy: { _ in },
            onPin: { _, _ in },
            onClose: onClose
        )
    }

    func testRequestCloseClosesCleanEditorWithoutPrompt() throws {
        var closeCount = 0
        let window = try makeWindow(onClose: { closeCount += 1 })

        XCTAssertFalse(window.closePromptState.isShowingDiscardConfirmation)
        window.requestClose()

        XCTAssertEqual(closeCount, 1)
        XCTAssertFalse(window.closePromptState.isShowingDiscardConfirmation)
    }

    func testRequestCloseKeepsDirtyEditorWhenDeclined() throws {
        var closeCount = 0
        let window = try makeWindow(onClose: { closeCount += 1 })
        defer { window.close() }
        window.document.addObject(ArrowObject(start: .zero, end: CGPoint(x: 10, y: 10)))

        window.requestClose()

        XCTAssertEqual(closeCount, 0)
        XCTAssertTrue(window.closePromptState.isShowingDiscardConfirmation)
        XCTAssertEqual(window.document.objects.count, 1)

        // Declining via "Keep Editing" dismisses the banner without closing.
        window.closePromptState.isShowingDiscardConfirmation = false
        XCTAssertEqual(closeCount, 0)
        XCTAssertFalse(window.closePromptState.isShowingDiscardConfirmation)
        XCTAssertEqual(window.document.objects.count, 1)
    }

    func testRequestCloseDiscardsWhenConfirmed() throws {
        var closeCount = 0
        let window = try makeWindow(onClose: { closeCount += 1 })
        window.document.addObject(ArrowObject(start: .zero, end: CGPoint(x: 10, y: 10)))

        XCTAssertFalse(window.closePromptState.isShowingDiscardConfirmation)
        window.requestClose()
        XCTAssertEqual(closeCount, 0)
        XCTAssertTrue(window.closePromptState.isShowingDiscardConfirmation)
        XCTAssertNil(NSApp.modalWindow)

        window.discardAndClose()

        XCTAssertEqual(closeCount, 1)
        XCTAssertFalse(window.closePromptState.isShowingDiscardConfirmation)
    }

    func testInitialDocumentPreservesLiveVectorAnnotationsAcrossStudioHandoff() throws {
        let doc = AnnotationDocument(imageSize: CGSize(width: 2, height: 2))
        let arrow = ArrowObject(start: .zero, end: CGPoint(x: 1, y: 1))
        doc.addObject(arrow)

        let window = try makeWindow(initialDocument: doc, onClose: {})
        defer { window.close() }

        XCTAssertTrue(window.document === doc)
        XCTAssertEqual(window.document.objects.count, 1)
        XCTAssertTrue(window.document.hasUnsavedChanges)
        XCTAssertTrue(window.document.canUndo)
    }

    func testWindowShouldCloseGuardsRedTitlebarButton() throws {
        let window = try makeWindow(onClose: {})
        defer { window.close() }
        window.document.addObject(ArrowObject(start: .zero, end: CGPoint(x: 10, y: 10)))

        XCTAssertFalse(window.windowShouldClose(window))
        XCTAssertTrue(window.closePromptState.isShowingDiscardConfirmation)

        window.document.undo()
        XCTAssertTrue(window.windowShouldClose(window))
        XCTAssertFalse(window.closePromptState.isShowingDiscardConfirmation)
    }

    func testDirectCloseBypassesConfirmationForSaveCopyPin() throws {
        var closeCount = 0
        let window = try makeWindow(onClose: { closeCount += 1 })
        window.document.addObject(ArrowObject(start: .zero, end: CGPoint(x: 10, y: 10)))

        window.close()

        XCTAssertEqual(closeCount, 1)
        XCTAssertFalse(window.closePromptState.isShowingDiscardConfirmation)
    }

    func testDiscardConfirmationBannerBlocksReturnAndExportShortcutsAndEscKeepsEditing() throws {
        var copyCount = 0
        var saveCount = 0
        var pinCount = 0
        var closeCount = 0
        let window = AnnotationEditorWindow(
            image: try makeTestImage(),
            screenshotOutput: ScreenshotOutputOptions(format: .png, quality: 0.85),
            screenshotFilenameTemplate: "Screenshot",
            onSave: { _ in
                saveCount += 1
                return true
            },
            onCopy: { _ in copyCount += 1 },
            onPin: { _, _ in pinCount += 1 },
            onClose: { closeCount += 1 }
        )
        defer { window.close() }

        window.document.addObject(ArrowObject(start: .zero, end: CGPoint(x: 10, y: 10)))
        window.show()
        window.contentView?.layoutSubtreeIfNeeded()

        window.requestClose()
        XCTAssertTrue(window.closePromptState.isShowingDiscardConfirmation)
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
        window.contentView?.layoutSubtreeIfNeeded()

        let blockedEvents: [(String, UInt16, NSEvent.ModifierFlags)] = [
            ("\r", 36, []),
            ("c", 8, .command),
            ("c", 8, [.command, .shift]),
            ("s", 1, .command),
            ("p", 35, .command),
        ]
        for (char, keyCode, modifiers) in blockedEvents {
            let event = try XCTUnwrap(NSEvent.keyEvent(
                with: .keyDown,
                location: .zero,
                modifierFlags: modifiers,
                timestamp: 0,
                windowNumber: window.windowNumber,
                context: nil,
                characters: char,
                charactersIgnoringModifiers: char,
                isARepeat: false,
                keyCode: keyCode
            ))
            window.sendEvent(event)
        }
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.1))

        XCTAssertEqual(copyCount, 0)
        XCTAssertEqual(saveCount, 0)
        XCTAssertEqual(pinCount, 0)
        XCTAssertEqual(closeCount, 0)
        XCTAssertTrue(window.closePromptState.isShowingDiscardConfirmation)

        let escapeEvent = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [],
            timestamp: 0,
            windowNumber: window.windowNumber,
            context: nil,
            characters: "\u{1B}",
            charactersIgnoringModifiers: "\u{1B}",
            isARepeat: false,
            keyCode: 53
        ))
        window.sendEvent(escapeEvent)
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))

        XCTAssertFalse(window.closePromptState.isShowingDiscardConfirmation)
        XCTAssertEqual(closeCount, 0)
        XCTAssertEqual(window.document.objects.count, 1)
    }

    private func findButton(in element: AnyObject, matching key: String) -> AnyObject? {
        let localized = String(localized: String.LocalizationValue(key), bundle: .main)
        if element.accessibilityRole?() == .button {
            let candidates = [
                element.accessibilityLabel?() ?? "",
                element.accessibilityTitle?() ?? "",
                element.accessibilityHelp?() ?? "",
            ]
            if candidates.contains(where: {
                $0.caseInsensitiveCompare(key) == .orderedSame
                    || $0.caseInsensitiveCompare(localized) == .orderedSame
            }) {
                return element
            }
        }
        for child in element.accessibilityChildren?() ?? [] {
            if let match = findButton(in: child as AnyObject, matching: key) {
                return match
            }
        }
        return nil
    }

    private func waitForButton(
        in window: NSWindow,
        matching key: String,
        timeout: TimeInterval = 1.0
    ) -> AnyObject? {
        let deadline = Date(timeIntervalSinceNow: timeout)
        while Date() < deadline {
            window.contentView?.layoutSubtreeIfNeeded()
            if let button = findButton(in: window, matching: key) {
                return button
            }
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.02))
        }
        window.contentView?.layoutSubtreeIfNeeded()
        return findButton(in: window, matching: key)
    }

    private func makeKeyEvent(
        character: String,
        keyCode: UInt16,
        modifiers: NSEvent.ModifierFlags = [],
        isARepeat: Bool = false,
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
            isARepeat: isARepeat,
            keyCode: keyCode
        ))
    }

    func testDiscardConfirmationBannerRemainsVisibleAndInteractiveWhileCropEditorIsActive() throws {
        var closeCount = 0
        let window = try makeWindow(onClose: { closeCount += 1 })
        defer { window.close() }

        window.document.addObject(ArrowObject(start: .zero, end: CGPoint(x: 10, y: 10)))
        window.show()
        window.contentView?.layoutSubtreeIfNeeded()

        // Enter Crop mode via the toolbar's Crop accessibility button.
        let rootView = try XCTUnwrap(window.contentView)
        let cropButton = try XCTUnwrap(
            waitForButton(in: window, matching: "Crop"),
            "Expected Crop button in AnnotationEditorWindow toolbar"
        )
        XCTAssertTrue(cropButton.accessibilityPerformPress?() == true)
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.1))
        rootView.layoutSubtreeIfNeeded()

        // Confirm CropEditorView is now active (its "Apply" button is rendered).
        XCTAssertNotNil(
            waitForButton(in: window, matching: "Apply"),
            "Expected CropEditorView to be active after pressing Crop"
        )

        // Trigger title-bar close while CropEditorView is active.
        window.requestClose()
        XCTAssertTrue(window.closePromptState.isShowingDiscardConfirmation)
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.1))
        rootView.layoutSubtreeIfNeeded()

        XCTAssertNotNil(
            waitForButton(in: window, matching: "Keep Editing"),
            "Expected Keep Editing button in discard confirmation banner while crop editor is active"
        )
        let discardButton = try XCTUnwrap(
            waitForButton(in: window, matching: "Discard"),
            "Expected Discard button in discard confirmation banner while crop editor is active"
        )
        XCTAssertEqual(closeCount, 0)

        XCTAssertTrue(discardButton.accessibilityPerformPress?() == true)
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
        XCTAssertEqual(closeCount, 1)
    }

    func testCropModeEscapeDuringDiscardConfirmationDismissesBannerWithoutExitingCrop() throws {
        var closeCount = 0
        let window = try makeWindow(onClose: { closeCount += 1 })
        defer { window.close() }

        window.document.addObject(ArrowObject(start: .zero, end: CGPoint(x: 10, y: 10)))
        window.show()
        let rootView = try XCTUnwrap(window.contentView)
        rootView.layoutSubtreeIfNeeded()

        // Enter Crop mode and make CropAreaNSView the active AppKit firstResponder.
        let cropButton = try XCTUnwrap(
            waitForButton(in: window, matching: "Crop"),
            "Expected Crop button in AnnotationEditorWindow toolbar"
        )
        XCTAssertTrue(cropButton.accessibilityPerformPress?() == true)
        XCTAssertNotNil(
            waitForButton(in: window, matching: "Apply"),
            "Expected CropEditorView to be active after pressing Crop"
        )
        rootView.layoutSubtreeIfNeeded()

        let cropView = try XCTUnwrap(
            rootView.firstSubview(of: CropAreaNSView.self),
            "Expected CropAreaNSView while CropEditorView is active"
        )
        XCTAssertTrue(window.makeFirstResponder(cropView))
        XCTAssertTrue(window.firstResponder === cropView)

        // Show discard confirmation banner while CropAreaNSView holds firstResponder.
        window.requestClose()
        XCTAssertTrue(window.closePromptState.isShowingDiscardConfirmation)
        XCTAssertFalse(
            window.firstResponder === cropView,
            "Showing discard confirmation must resign CropAreaNSView from firstResponder"
        )
        XCTAssertFalse(cropView.acceptsFirstResponder)
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.1))
        rootView.layoutSubtreeIfNeeded()

        // Repeated Esc and Return while confirmation is active must neither dismiss nor commit crop.
        window.sendEvent(try makeKeyEvent(
            character: "\u{1B}",
            keyCode: 53,
            isARepeat: true,
            windowNumber: window.windowNumber
        ))
        window.sendEvent(try makeKeyEvent(
            character: "\r",
            keyCode: 36,
            isARepeat: false,
            windowNumber: window.windowNumber
        ))
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
        XCTAssertTrue(window.closePromptState.isShowingDiscardConfirmation)
        XCTAssertNotNil(findButton(in: window, matching: "Apply"))

        // First non-repeat Esc dismisses the discard confirmation banner while keeping Crop active.
        window.sendEvent(try makeKeyEvent(
            character: "\u{1B}",
            keyCode: 53,
            isARepeat: false,
            windowNumber: window.windowNumber
        ))
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.1))
        rootView.layoutSubtreeIfNeeded()

        XCTAssertFalse(window.closePromptState.isShowingDiscardConfirmation)
        XCTAssertEqual(closeCount, 0)
        XCTAssertNotNil(
            findButton(in: window, matching: "Apply"),
            "Dismissing discard confirmation via Esc must not exit Crop mode"
        )
        XCTAssertNotNil(rootView.firstSubview(of: CropAreaNSView.self))

        // Held repeat Esc immediately after dismissing banner must not bleed into exiting Crop.
        window.sendEvent(try makeKeyEvent(
            character: "\u{1B}",
            keyCode: 53,
            isARepeat: true,
            windowNumber: window.windowNumber
        ))
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
        rootView.layoutSubtreeIfNeeded()
        XCTAssertNotNil(
            findButton(in: window, matching: "Apply"),
            "Repeat Esc after dismissing discard confirmation must not exit Crop mode"
        )

        // Subsequent deliberate Esc exits Crop mode cleanly without closing the editor window.
        window.sendEvent(try makeKeyEvent(
            character: "\u{1B}",
            keyCode: 53,
            isARepeat: false,
            windowNumber: window.windowNumber
        ))
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.1))
        rootView.layoutSubtreeIfNeeded()

        XCTAssertNil(
            findButton(in: window, matching: "Apply"),
            "Second deliberate Esc should exit Crop mode"
        )
        XCTAssertNil(rootView.firstSubview(of: CropAreaNSView.self))
        XCTAssertEqual(closeCount, 0)
    }
}
