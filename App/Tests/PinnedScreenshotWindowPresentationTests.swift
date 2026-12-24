import AppKit
import SharedKit
import XCTest

@testable import Capso

@MainActor
final class PinnedScreenshotWindowPresentationTests: XCTestCase {
    func testClipboardPinUsesNonactivatingPanel() throws {
        let window = PinnedScreenshotWindow(
            image: try makeImage(),
            anchorRect: nil,
            activatesApp: false,
            onCopy: {},
            onSave: {},
            onDidClose: { _ in }
        )
        defer { window.close() }

        XCTAssertTrue(window.styleMask.contains(.nonactivatingPanel))
        XCTAssertFalse(window.activatesAppWhenShown)
    }

    func testExistingPinDefaultsToActivatingWindow() throws {
        let window = PinnedScreenshotWindow(
            image: try makeImage(),
            anchorRect: nil,
            onCopy: {},
            onSave: {},
            onDidClose: { _ in }
        )
        defer { window.close() }

        XCTAssertFalse(window.styleMask.contains(.nonactivatingPanel))
        XCTAssertTrue(window.activatesAppWhenShown)
    }

    func testCoordinatorRoutesClipboardContentToANonactivatingPin() async throws {
        let suiteName = "PinnedScreenshotWindowPresentationTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { UserDefaults.standard.removePersistentDomain(forName: suiteName) }
        let coordinator = CaptureCoordinator(settings: AppSettings(defaults: defaults))
        let pasteboard = NSPasteboard(
            name: NSPasteboard.Name("PinnedScreenshotWindowPresentationTests.\(UUID().uuidString)")
        )
        pasteboard.clearContents()
        pasteboard.setString("Pinned clipboard text", forType: .string)
        let existingWindows = Set(NSApp.windows.map(ObjectIdentifier.init))

        coordinator.pinFromClipboard(pasteboard: pasteboard)
        await coordinator.waitForClipboardTasksForTesting()

        let window = try XCTUnwrap(NSApp.windows.first {
            $0 is PinnedScreenshotWindow && !existingWindows.contains(ObjectIdentifier($0))
        } as? PinnedScreenshotWindow)
        defer { window.close() }
        XCTAssertTrue(window.isVisible)
        XCTAssertTrue(window.styleMask.contains(.nonactivatingPanel))
        XCTAssertFalse(window.activatesAppWhenShown)
    }

    func testCoordinatorEditClipboardImageDecodesAsynchronously() async throws {
        let suiteName = "PinnedScreenshotWindowPresentationTests.Edit.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { UserDefaults.standard.removePersistentDomain(forName: suiteName) }
        let coordinator = CaptureCoordinator(settings: AppSettings(defaults: defaults))
        let pasteboard = NSPasteboard(
            name: NSPasteboard.Name("PinnedScreenshotWindowPresentationTests.Edit.\(UUID().uuidString)")
        )
        pasteboard.clearContents()
        let rep = NSBitmapImageRep(cgImage: try makeImage())
        let pngData = try XCTUnwrap(rep.representation(using: .png, properties: [:]))
        pasteboard.setData(pngData, forType: .png)

        coordinator.editClipboardImage(pasteboard: pasteboard)
        await coordinator.waitForClipboardTasksForTesting()

        let editorWindow = try XCTUnwrap(coordinator.annotationWindow)
        defer { editorWindow.close() }
        XCTAssertTrue(editorWindow.isVisible)
    }

    func testPinLockAnnouncesTheNextActionAndCurrentState() throws {
        let before = Set(NSApp.windows.map(ObjectIdentifier.init))
        let pin = PinnedScreenshotController(image: try makeImage(), anchorRect: nil, activatesApp: false,
                                             onCopy: {}, onSave: {}, onDidClose: { _ in })
        pin.show()
        let chrome = try XCTUnwrap(NSApp.windows.compactMap { $0 as? PinnedScreenshotChromeWindow }
            .first { !before.contains(ObjectIdentifier($0)) })
        defer { withExtendedLifetime(pin) { chrome.chromeView.closeButton.performClick(nil) } }
        let button = chrome.chromeView.lockButton
        let close = chrome.chromeView.closeButton
        XCTAssertEqual(button.frame.size, NSSize(width: 32, height: 32))
        XCTAssertEqual(button.frame.minX, 12)
        XCTAssertEqual(close.frame.size, button.frame.size)
        XCTAssertEqual(close.frame.maxX, chrome.chromeView.bounds.width - 12)
        let unlockedTint = button.contentTintColor
        XCTAssertEqual(button.accessibilityLabel(), String(localized: "Lock"))
        XCTAssertEqual(button.accessibilityValue() as? String, String(localized: "Unlocked"))
        _ = button.accessibilityPerformPress()
        XCTAssertTrue(chrome.chromeView.isLocked)
        XCTAssertEqual(button.contentTintColor, .systemBlue)
        XCTAssertEqual(button.accessibilityLabel(), String(localized: "Unlock"))
        XCTAssertEqual(button.accessibilityValue() as? String, String(localized: "Locked"))
        _ = button.accessibilityPerformPress()
        XCTAssertFalse(chrome.chromeView.isLocked)
        XCTAssertEqual(button.contentTintColor, unlockedTint)
    }

    func testLockedPinPausesHoverTimerWhileHiddenAndResumesOnUnhide() throws {
        let before = Set(NSApp.windows.map(ObjectIdentifier.init))
        let pin = PinnedScreenshotController(
            image: try makeImage(),
            anchorRect: nil,
            activatesApp: false,
            onCopy: {},
            onSave: {},
            onDidClose: { _ in }
        )
        pin.show()
        let chrome = try XCTUnwrap(NSApp.windows.compactMap { $0 as? PinnedScreenshotChromeWindow }
            .first { !before.contains(ObjectIdentifier($0)) })
        defer { withExtendedLifetime(pin) { chrome.chromeView.closeButton.performClick(nil) } }

        // Unlocked -> timer inactive.
        XCTAssertFalse(pin.isHoverTimerActiveForTesting)

        // Lock -> timer active.
        _ = chrome.chromeView.lockButton.accessibilityPerformPress()
        XCTAssertTrue(chrome.chromeView.isLocked)
        XCTAssertTrue(pin.isHoverTimerActiveForTesting)

        // Hide -> timer paused immediately.
        pin.setHidden(true)
        XCTAssertTrue(pin.isHidden)
        XCTAssertFalse(pin.isHoverTimerActiveForTesting)

        // Unhide -> timer resumes cleanly.
        pin.setHidden(false)
        XCTAssertFalse(pin.isHidden)
        XCTAssertTrue(pin.isHoverTimerActiveForTesting)

        // Repeated unhide keeps single valid timer.
        pin.setHidden(false)
        XCTAssertTrue(pin.isHoverTimerActiveForTesting)

        // Unlock -> timer stopped.
        _ = chrome.chromeView.lockButton.accessibilityPerformPress()
        XCTAssertFalse(chrome.chromeView.isLocked)
        XCTAssertFalse(pin.isHoverTimerActiveForTesting)

        // Lock then close -> timer stopped.
        _ = chrome.chromeView.lockButton.accessibilityPerformPress()
        XCTAssertTrue(pin.isHoverTimerActiveForTesting)
        chrome.chromeView.closeButton.performClick(nil)
        XCTAssertFalse(pin.isHoverTimerActiveForTesting)
    }

    func testPinControlsTakeFocusOnlyOnRequestAndRespondToTabAndSpace() throws {
        let previousKey = NSApp.keyWindow
        let before = Set(NSApp.windows.map(ObjectIdentifier.init))
        var closes = 0
        let pin = PinnedScreenshotController(image: try makeImage(), anchorRect: nil, activatesApp: false,
                                             onCopy: {}, onSave: {}, onDidClose: { _ in closes += 1 })
        pin.show()
        let chrome = try XCTUnwrap(NSApp.windows.compactMap { $0 as? PinnedScreenshotChromeWindow }
            .first { !before.contains(ObjectIdentifier($0)) })
        let content = try XCTUnwrap(chrome.parent as? PinnedScreenshotWindow)
        defer { withExtendedLifetime(pin) { if closes == 0 { content.close() } } }
        XCTAssertTrue(NSApp.keyWindow === previousKey)
        XCTAssertTrue(chrome.styleMask.contains(.nonactivatingPanel))
        XCTAssertTrue(chrome.canBecomeKey)
        let lock = chrome.chromeView.lockButton
        let close = chrome.chromeView.closeButton
        XCTAssertEqual(lock.focusRingType, .exterior)
        XCTAssertEqual(close.focusRingType, lock.focusRingType)

        func press(_ key: String, code: UInt16, in window: NSWindow, modifiers: NSEvent.ModifierFlags = []) throws {
            for type in [NSEvent.EventType.keyDown, .keyUp] {
                window.sendEvent(try XCTUnwrap(NSEvent.keyEvent(
                    with: type, location: .zero, modifierFlags: modifiers, timestamp: ProcessInfo.processInfo.systemUptime,
                    windowNumber: window.windowNumber, context: nil, characters: key, charactersIgnoringModifiers: key,
                    isARepeat: false, keyCode: code
                )))
            }
        }

        content.makeKey()
        let desktopAllowsFocus = content.isKeyWindow
        try press("\t", code: 48, in: content)
        if desktopAllowsFocus { XCTAssertTrue(chrome.isKeyWindow) }
        XCTAssertTrue(chrome.firstResponder === lock)
        try press("\t", code: 48, in: chrome)
        XCTAssertTrue(chrome.firstResponder === close)
        try press("\u{19}", code: 48, in: chrome, modifiers: .shift)
        XCTAssertTrue(chrome.firstResponder === lock)
        try press(" ", code: 49, in: chrome)
        XCTAssertTrue(content.ignoresMouseEvents)
        XCTAssertTrue(chrome.chromeView.isLocked)
        try press("\t", code: 48, in: chrome)
        try press(" ", code: 49, in: chrome)
        XCTAssertEqual(closes, 1)
        XCTAssertFalse(content.isVisible)
    }

    func testUserOpacityPersistsAcrossLockUnlockAndShowsCheckmarksInMenu() throws {
        let pin = PinnedScreenshotController(
            image: try makeImage(),
            anchorRect: nil,
            activatesApp: false,
            onCopy: {},
            onSave: {},
            onDidClose: { _ in }
        )
        pin.show()
        defer { pin.close() }

        let content = pin.contentWindowForTesting
        let chrome = pin.chromeWindowForTesting

        // Select 50% opacity via the Opacity submenu and verify checkmarks.
        let menu = try XCTUnwrap(content.contentView?.menu)
        let opacityParent = try XCTUnwrap(menu.item(withTitle: String(localized: "Opacity")))
        let opacityMenu = try XCTUnwrap(opacityParent.submenu)
        content.menuNeedsUpdate(opacityMenu)
        XCTAssertEqual(opacityMenu.item(withTitle: "100%")?.state, .on)
        XCTAssertEqual(opacityMenu.item(withTitle: "50%")?.state, .off)

        let fiftyIndex = try XCTUnwrap(opacityMenu.items.firstIndex { $0.title == "50%" })
        opacityMenu.performActionForItem(at: fiftyIndex)
        XCTAssertEqual(content.userOpacity, 0.5, accuracy: 0.001)
        XCTAssertEqual(content.alphaValue, 0.5, accuracy: 0.001)
        content.menuNeedsUpdate(opacityMenu)
        XCTAssertEqual(opacityMenu.item(withTitle: "50%")?.state, .on)
        XCTAssertEqual(opacityMenu.item(withTitle: "100%")?.state, .off)

        // Lock then unlock — custom 50% opacity must be preserved instead of reset to 100%.
        _ = chrome.chromeView.lockButton.accessibilityPerformPress()
        XCTAssertTrue(chrome.chromeView.isLocked)
        XCTAssertLessThanOrEqual(content.alphaValue, 0.5 + 0.001)

        _ = chrome.chromeView.lockButton.accessibilityPerformPress()
        XCTAssertFalse(chrome.chromeView.isLocked)
        XCTAssertEqual(content.alphaValue, 0.5, accuracy: 0.001)
        XCTAssertEqual(content.userOpacity, 0.5, accuracy: 0.001)
    }

    func testUnpinnedInspectionStateAndQuickAccessPreviewRedirect() throws {
        let preview = QuickAccessPreviewWindow(image: try makeImage(), anchorScreen: NSScreen.main)
        preview.show()
        defer { preview.close() }

        let controller = try XCTUnwrap(preview.floatingControllerForTesting)
        let content = controller.contentWindowForTesting
        let chrome = controller.chromeWindowForTesting

        XCTAssertFalse(controller.isPinned)
        XCTAssertEqual(content.level, .normal)
        XCTAssertEqual(chrome.level, .normal)
        XCTAssertTrue(chrome.chromeView.lockButton.isHidden)

        // Toggling Pin upgrades the inspection window to an always-on-top pin.
        controller.togglePin()
        XCTAssertTrue(controller.isPinned)
        XCTAssertEqual(content.level, .floating)
        XCTAssertEqual(chrome.level, .floating)
        XCTAssertFalse(chrome.chromeView.lockButton.isHidden)

        // Locking and then unpinning must automatically unlock so clicks aren't trapped.
        _ = chrome.chromeView.lockButton.accessibilityPerformPress()
        XCTAssertTrue(content.ignoresMouseEvents)
        controller.togglePin()
        XCTAssertFalse(controller.isPinned)
        XCTAssertFalse(content.ignoresMouseEvents)
        XCTAssertEqual(content.level, .normal)
    }

    func testFloatingChromeButtonAdaptsToDarkMode() {
        let button = FloatingChromeButton(frame: NSRect(x: 0, y: 0, width: 32, height: 32))
        button.appearance = NSAppearance(named: .aqua)
        button.updateAppearanceColors()
        let lightBG = button.layer?.backgroundColor

        button.appearance = NSAppearance(named: .darkAqua)
        button.updateAppearanceColors()
        let darkBG = button.layer?.backgroundColor

        XCTAssertNotNil(lightBG)
        XCTAssertNotNil(darkBG)
        XCTAssertNotEqual(lightBG, darkBG, "Floating chrome must adapt between light and dark appearances")
    }

    private func makeImage() throws -> CGImage {
        let context = try XCTUnwrap(CGContext(
            data: nil,
            width: 12,
            height: 8,
            bitsPerComponent: 8,
            bytesPerRow: 48,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        return try XCTUnwrap(context.makeImage())
    }
}
