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
