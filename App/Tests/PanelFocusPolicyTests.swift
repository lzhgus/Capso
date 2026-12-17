import AppKit
import CameraKit
import EffectsKit
import OCRKit
import RecordingKit
import SharedKit
import XCTest
@testable import Capso

@MainActor
final class PanelFocusPolicyTests: XCTestCase {
    func testAllPanelsDisableHidesOnDeactivate() throws {
        let context = try makeTestContext()
        defer { context.cleanUp() }

        let panels: [(String, NSPanel)] = [
            ("RecordingControlsWindow", makeRecordingControlsWindow(context)),
            ("RecordingBorderWindow", RecordingBorderWindow(frame: context.sampleRect, screen: context.screen)),
            ("RecordingWarningPanel", RecordingWarningPanel(message: "Warning", actions: [], above: context.sampleRect, screen: context.screen)),
            ("CountdownWindow", CountdownWindow(selectionRect: context.sampleRect, screen: context.screen)),
            ("SelectionBorderWindow", SelectionBorderWindow(selectionRect: context.sampleRect, screen: context.screen)),
            ("RecordingToolbarWindow", makeRecordingToolbarWindow(context)),
            ("RecordingPreviewWindow", makeRecordingPreviewWindow(context)),
            ("CameraPiPWindow", makeCameraPiPWindow(context)),
            ("ToastWindow", ToastWindow(message: "Copied", screen: context.screen)),
            ("OCROverlayWindow", OCROverlayWindow(image: try makeCGImage(), regions: [], anchorScreen: context.screen)),
            ("OCROnboardingWindow", OCROnboardingWindow(onDismiss: {})),
            ("TranslationOnboardingWindow", TranslationOnboardingWindow(onDismiss: {})),
            ("ClickHighlightWindow", ClickHighlightWindow(displayID: context.screen.displayID)),
        ]

        for (name, panel) in panels {
            defer { panel.orderOut(nil) }
            XCTAssertFalse(panel.hidesOnDeactivate, "\(name) must set hidesOnDeactivate = false")
        }
    }

    func testNonActivatingPassiveOverlaysDoNotBecomeKeyOrMain() throws {
        let context = try makeTestContext()
        defer { context.cleanUp() }

        let panels: [(String, NSPanel)] = [
            ("RecordingControlsWindow", makeRecordingControlsWindow(context)),
            ("RecordingBorderWindow", RecordingBorderWindow(frame: context.sampleRect, screen: context.screen)),
            ("RecordingWarningPanel", RecordingWarningPanel(message: "Warning", actions: [], above: context.sampleRect, screen: context.screen)),
            ("CountdownWindow", CountdownWindow(selectionRect: context.sampleRect, screen: context.screen)),
            ("SelectionBorderWindow", SelectionBorderWindow(selectionRect: context.sampleRect, screen: context.screen)),
            ("RecordingPreviewWindow", makeRecordingPreviewWindow(context)),
            ("CameraPiPWindow", makeCameraPiPWindow(context)),
            ("ToastWindow", ToastWindow(message: "Copied", screen: context.screen)),
            ("ClickHighlightWindow", ClickHighlightWindow(displayID: context.screen.displayID)),
        ]

        for (name, panel) in panels {
            defer { panel.orderOut(nil) }
            XCTAssertTrue(panel.styleMask.contains(.nonactivatingPanel), "\(name) should be a nonactivatingPanel")
            XCTAssertFalse(panel.canBecomeKey, "\(name) should not become key")
            XCTAssertFalse(panel.canBecomeMain, "\(name) should not become main")
        }
    }

    func testNonActivatingOverlayShowOrdersFrontWithoutStealingKeyFocus() throws {
        let context = try makeTestContext()
        defer { context.cleanUp() }

        let hostWindow = NSWindow(
            contentRect: NSRect(x: 120, y: 120, width: 320, height: 200),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        hostWindow.isReleasedWhenClosed = false
        defer { hostWindow.orderOut(nil) }
        NSApp.activate(ignoringOtherApps: true)
        hostWindow.makeKeyAndOrderFront(nil)
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        let keyWindowBefore = NSApp.keyWindow

        let controls = makeRecordingControlsWindow(context)
        let selectionBorder = SelectionBorderWindow(selectionRect: context.sampleRect, screen: context.screen)
        let countdown = CountdownWindow(selectionRect: context.sampleRect, screen: context.screen)
        let preview = makeRecordingPreviewWindow(context)
        let cameraPiP = makeCameraPiPWindow(context)
        let toast = ToastWindow(message: "Saved", screen: context.screen)
        defer {
            controls.orderOut(nil)
            selectionBorder.orderOut(nil)
            countdown.cancel()
            preview.cancelAutoDismissForSave()
            preview.orderOut(nil)
            cameraPiP.orderOut(nil)
            toast.orderOut(nil)
        }

        controls.show()
        selectionBorder.show()
        countdown.runCountdown {}
        preview.show()
        cameraPiP.show()
        toast.show(autoDismissAfter: 60)

        let overlays: [(String, NSPanel)] = [
            ("RecordingControlsWindow", controls),
            ("SelectionBorderWindow", selectionBorder),
            ("CountdownWindow", countdown),
            ("RecordingPreviewWindow", preview),
            ("CameraPiPWindow", cameraPiP),
            ("ToastWindow", toast),
        ]

        for (name, overlay) in overlays {
            XCTAssertTrue(overlay.isVisible, "\(name) should be visible after show()")
            XCTAssertFalse(overlay.isKeyWindow, "\(name) must not steal key focus when shown")
        }
        XCTAssertTrue(NSApp.keyWindow === keyWindowBefore, "Showing non-activating overlays must not alter NSApp.keyWindow")

        // Let entrance animations on preview/toast settle while panels are still alive.
        RunLoop.main.run(until: Date().addingTimeInterval(0.45))
    }

    func testRecordingToolbarWindowIsNonActivatingKeyableFloatingPanel() throws {
        let context = try makeTestContext()
        defer { context.cleanUp() }

        var cancelled = false
        var recordedFormats: [SharedKit.RecordingFormat] = []
        let toolbar = RecordingToolbarWindow(
            selectionRect: context.sampleRect,
            screen: context.screen,
            settings: context.settings,
            onRecord: { recordedFormats.append($0.profile.format) },
            onCameraToggled: { _, _ in true },
            onChangeArea: {},
            onCancel: { cancelled = true },
            onCameraSettingsChanged: {}
        )
        defer { toolbar.close() }

        XCTAssertTrue(toolbar.styleMask.contains(.nonactivatingPanel))
        XCTAssertFalse(toolbar.hidesOnDeactivate)
        XCTAssertTrue(toolbar.canBecomeKey)
        XCTAssertFalse(toolbar.canBecomeMain)

        toolbar.show()
        XCTAssertTrue(toolbar.isVisible)
        XCTAssertTrue(toolbar.firstResponder === toolbar.contentView)

        let escEvent = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [],
            timestamp: 0,
            windowNumber: toolbar.windowNumber,
            context: nil,
            characters: "\u{1B}",
            charactersIgnoringModifiers: "\u{1B}",
            isARepeat: false,
            keyCode: 53
        ))
        NSApp.sendEvent(escEvent)
        XCTAssertTrue(cancelled)
        XCTAssertTrue(recordedFormats.isEmpty)
    }

    func testTitledInteractivePanelsRemainKeyableAndVisibleOnDeactivate() throws {
        let context = try makeTestContext()
        defer { context.cleanUp() }

        let panels: [(String, NSPanel)] = [
            ("OCROverlayWindow", OCROverlayWindow(image: try makeCGImage(), regions: [], anchorScreen: context.screen)),
            ("OCROnboardingWindow", OCROnboardingWindow(onDismiss: {})),
            ("TranslationOnboardingWindow", TranslationOnboardingWindow(onDismiss: {})),
        ]

        for (name, panel) in panels {
            defer { panel.orderOut(nil) }
            XCTAssertFalse(panel.hidesOnDeactivate, "\(name) should stay visible when Capso deactivates")
            XCTAssertTrue(panel.styleMask.contains(.titled), "\(name) should remain a titled panel")
            XCTAssertTrue(panel.canBecomeKey, "\(name) should be able to become key")
        }
    }

    // MARK: - Helpers

    private struct TestContext {
        let screen: NSScreen
        let suiteName: String
        let settings: AppSettings
        let sampleRect: CGRect

        func cleanUp() {
            UserDefaults.standard.removePersistentDomain(forName: suiteName)
        }
    }

    private func makeTestContext() throws -> TestContext {
        let screen = try XCTUnwrap(NSScreen.main ?? NSScreen.screens.first)
        let suiteName = "PanelFocusPolicyTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        let settings = AppSettings(defaults: defaults)
        settings.quickAccessAutoClose = false
        let sampleRect = CGRect(
            x: screen.visibleFrame.minX + 100,
            y: screen.visibleFrame.minY + 100,
            width: 480,
            height: 320
        )
        return TestContext(screen: screen, suiteName: suiteName, settings: settings, sampleRect: sampleRect)
    }

    private func makeRecordingControlsWindow(_ context: TestContext) -> RecordingControlsWindow {
        RecordingControlsWindow(
            recordingFrame: context.sampleRect,
            screen: context.screen,
            recorder: ScreenRecorder(),
            onStop: {},
            onRestart: {},
            onDelete: {}
        )
    }

    private func makeRecordingToolbarWindow(_ context: TestContext) -> RecordingToolbarWindow {
        RecordingToolbarWindow(
            selectionRect: context.sampleRect,
            screen: context.screen,
            settings: context.settings,
            onRecord: { _ in },
            onCameraToggled: { _, _ in true },
            onChangeArea: {},
            onCancel: {},
            onCameraSettingsChanged: {}
        )
    }

    private func makeRecordingPreviewWindow(_ context: TestContext) -> RecordingPreviewWindow {
        RecordingPreviewWindow(
            thumbnail: nil,
            duration: "00:05",
            fileSize: "1.2 MB",
            state: RecordingPreviewState(),
            settings: context.settings
        )
    }

    private func makeCameraPiPWindow(_ context: TestContext) -> CameraPiPWindow {
        CameraPiPWindow(
            cameraManager: CameraManager(),
            settings: context.settings,
            recordingFrame: context.sampleRect
        )
    }

    private func makeCGImage() throws -> CGImage {
        let context = try XCTUnwrap(CGContext(
            data: nil,
            width: 16,
            height: 16,
            bitsPerComponent: 8,
            bytesPerRow: 64,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        return try XCTUnwrap(context.makeImage())
    }
}
