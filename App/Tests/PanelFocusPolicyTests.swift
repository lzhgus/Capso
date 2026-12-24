import AppKit
import CameraKit
import EffectsKit
import OCRKit
import RecordingKit
import SharedKit
import SwiftUI
import TranslationKit
import XCTest
@testable import Capso

@MainActor
final class PanelFocusPolicyTests: XCTestCase {
    func testNonActivatingPassiveOverlaysDoNotBecomeKeyOrMain() throws {
        let context = try makeTestContext()
        defer { context.cleanUp() }

        let panels: [(String, NSPanel)] = [
            ("RecordingControlsWindow", makeRecordingControlsWindow(context)),
            ("RecordingBorderWindow", RecordingBorderWindow(frame: context.sampleRect, screen: context.screen)),
            ("RecordingWarningPanel", RecordingWarningPanel(message: "Warning", actions: [], above: context.sampleRect, screen: context.screen)),
            ("CountdownWindow", CountdownWindow(selectionRect: context.sampleRect, screen: context.screen)),
            ("SelectionBorderWindow", SelectionBorderWindow(selectionRect: context.sampleRect, screen: context.screen)),
            ("CameraPiPWindow", makeCameraPiPWindow(context)),
            ("ToastWindow", ToastWindow(message: "Copied", screen: context.screen)),
            ("ClickHighlightWindow", ClickHighlightWindow(displayID: context.screen.displayID)),
        ]

        for (name, panel) in panels {
            defer { panel.orderOut(nil) }
            XCTAssertFalse(panel.hidesOnDeactivate, "\(name) must set hidesOnDeactivate = false")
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
            preview.orderOut(nil)
            cameraPiP.orderOut(nil)
            toast.orderOut(nil)
        }

        controls.show()
        selectionBorder.show()
        countdown.runCountdown {}
        XCTAssertTrue(preview.canBecomeKey, "Explicit focus enables the same shortcuts as screenshot previews")
        XCTAssertTrue(preview.styleMask.contains(.nonactivatingPanel))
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
            ("OCRWindow", OCRWindow(image: try makeCGImage(), anchorScreen: context.screen)),
            ("CaptureGuideWindow", CaptureGuideWindow(guide: .recognition(.area), onContinue: {})),
        ]

        for (name, panel) in panels {
            defer { panel.orderOut(nil) }
            XCTAssertFalse(panel.hidesOnDeactivate, "\(name) should stay visible when Capso deactivates")
            XCTAssertTrue(panel.styleMask.contains(.titled), "\(name) should remain a titled panel")
            XCTAssertTrue(panel.canBecomeKey, "\(name) should be able to become key")
        }
    }

    func testOCRWindowCentersItsWholeFrameOnTheCaptureDisplayAndResizes() throws {
        let secondary = NSRect(x: -1680, y: 264, width: 1680, height: 1024)
        XCTAssertEqual(OCRWindow.initialFrame(in: secondary), NSRect(x: -1290, y: 501, width: 900, height: 550))
        let image = try makeCGImage()
        for screen in NSScreen.screens {
            let window = OCRWindow(image: image, anchorScreen: screen)
            defer { window.close() }
            window.show()
            window.contentView?.layoutSubtreeIfNeeded()
            XCTAssertEqual(window.screen, screen)
            XCTAssertEqual(window.frame.midX, screen.visibleFrame.midX, accuracy: 1)
            XCTAssertEqual(window.frame.midY, screen.visibleFrame.midY, accuracy: 1)
            XCTAssertEqual(window.frame.width, min(900, screen.visibleFrame.width), accuracy: 1)
            XCTAssertEqual(window.frame.height, min(550, screen.visibleFrame.height), accuracy: 1)
            XCTAssertEqual(window.level, .floating)
            XCTAssertTrue(window.collectionBehavior.contains(.fullScreenAuxiliary))
            XCTAssertTrue(window.isMovable)
            XCTAssertTrue(window.styleMask.contains(.resizable))
            XCTAssertEqual(window.minSize, NSSize(width: 600, height: 400))
            window.setFrame(NSRect(origin: window.frame.origin, size: window.minSize), display: true)
            XCTAssertEqual(window.frame.size, window.minSize)
        }
    }

    func testGuideMatchesInputProviderShortcutAndCopyPolicy() {
        for provider in TranslationProviderKind.allCases {
            let connection = TranslationConnection(provider, endpoint: "")
            let manual = CaptureGuide.translation(.capture, connection: connection, autoCopy: false, shortcut: nil)
            let auto = CaptureGuide.translation(.selection, connection: connection, autoCopy: true, shortcut: "⇧⌘7")
            let image = CaptureGuide.translation(.image, connection: connection, autoCopy: false, shortcut: "⇧⌘7")
            XCTAssertNil(manual.shortcut)
            XCTAssertEqual(manual.menuItem, String(localized: "Capture & Translate"))
            XCTAssertNil(auto.menuItem)
            XCTAssertNil(image.menuItem)
            XCTAssertEqual(auto.shortcut, "⇧⌘7")
            XCTAssertNil(image.shortcut)
            XCTAssertNotEqual(manual.steps[0], image.steps[0])
            XCTAssertNotEqual(manual.steps[0], auto.steps[0])
            XCTAssertEqual(manual.steps[1].title, provider.captureDisplayName)
            XCTAssertEqual(manual.steps[1].symbol, provider == .apple ? "cpu" : provider == .custom ? "network" : "cloud")
            XCTAssertEqual(manual.steps[1], auto.steps[1])
            XCTAssertNotEqual(manual.steps[2].detail, auto.steps[2].detail)
            if provider != .apple {
                XCTAssertNotEqual(manual.steps[1].detail, String(localized: "Translation runs on this Mac."))
            }
        }
        let area = CaptureGuide.recognition(.area, shortcut: "⌘8")
        let screenshot = CaptureGuide.recognition(.image, shortcut: "⌘8")
        XCTAssertEqual(area.shortcut, "⌘8")
        XCTAssertNil(area.menuItem)
        XCTAssertNil(screenshot.menuItem)
        XCTAssertEqual(CaptureGuide.recognition(.area).menuItem, String(localized: "Capture Text (OCR)"))
        let selection = CaptureGuide.translation(
            .selection, connection: TranslationConnection(.apple, endpoint: ""), autoCopy: false, shortcut: nil
        )
        XCTAssertEqual(selection.menuItem, String(localized: "Translate Selected Text"))
        XCTAssertNil(screenshot.shortcut)
        XCTAssertNotEqual(area.steps[0], screenshot.steps[0])
        XCTAssertEqual(area.steps.dropFirst(), screenshot.steps.dropFirst())
        XCTAssertEqual(area.steps[2].title, String(localized: "Review & Copy"))
        XCTAssertEqual(area.steps[2].detail, String(localized: "Review and edit the text, then click Copy."))
    }

    func testOverriddenProviderRouteMatchesTheRequestWithoutRevealingCredentials() throws {
        let endpoint = "  https://user:private@relay.example.test/hidden?token=not-for-display  "
        XCTAssertFalse(TranslationConnection(.apple, endpoint: endpoint).usesCustomEndpoint)
        for provider in TranslationProviderKind.allCases where provider.supportsEndpoint {
            let standard = TranslationConnection(provider, endpoint: "   ")
            XCTAssertEqual(standard.usesCustomEndpoint, provider == .custom)
            XCTAssertEqual(standard, TranslationConnection(provider, endpoint: provider.defaultEndpoint))

            let route = TranslationConnection(provider, endpoint: endpoint)
            let request = try ProviderTranslationService.makeRequest(
                text: "Sample", target: "fr", provider: provider,
                config: .init(apiKey: "fixture", endpoint: endpoint, model: "")
            )
            let guide = CaptureGuide.translation(.image, connection: route, autoCopy: false, shortcut: nil)
            XCTAssertEqual(guide.steps[1].symbol, "network")
            XCTAssertEqual(guide.steps[1].title, route.displayName)
            XCTAssertTrue(route.displayName.contains(try XCTUnwrap(request.url?.host)))
            XCTAssertTrue(route.displayName.contains(TranslationProviderKind.custom.captureDisplayName))
            XCTAssertTrue(route.summary.hasPrefix("Configured endpoint"))
            for hidden in ["user", "private", "hidden", "not-for-display"] {
                XCTAssertFalse(route.displayName.contains(hidden))
            }
        }
    }

    func testChangingTheConfiguredRouteRequiresAnotherGuideConfirmation() throws {
        let context = try makeTestContext()
        defer { context.cleanUp() }
        let settings = context.settings
        settings.translationOnboardingShown = false
        settings.translationProvider = .openAICompatible
        settings.translationProviderEndpoint = "https://one.example.test/path"
        let coordinator = TranslationCoordinator(settings: settings)
        defer { coordinator.onboardingWindow?.close() }
        coordinator.translate(image: try makeCGImage())

        func guide() throws -> CaptureGuideView {
            try XCTUnwrap((coordinator.onboardingWindow?.contentView as? NSHostingView<CaptureGuideView>)?.rootView)
        }
        let first = try guide()
        settings.translationProviderEndpoint = "https://two.example.test/path"
        first.onContinue()
        let second = try guide()
        XCTAssertNotEqual(first.guide.steps[1], second.guide.steps[1])
        let secondPanel = coordinator.onboardingWindow
        settings.translationProviderEndpoint = "https://two.example.test/different-path"
        second.onContinue()
        XCTAssertNotNil(coordinator.onboardingWindow)
        XCTAssertFalse(coordinator.onboardingWindow === secondPanel)
        XCTAssertFalse(settings.translationOnboardingShown)
        XCTAssertNil(coordinator.resultWindow)
    }

    func testImageTranslationKeepsTheAcceptedProviderAndCopyPolicyDuringOCR() async throws {
        let context = try makeTestContext()
        defer { context.cleanUp() }
        let settings = context.settings
        settings.translationOnboardingShown = true
        settings.translationProvider = .apple
        settings.translationTargetLanguage = "ja"
        settings.translationAutoCopy = false
        let coordinator = TranslationCoordinator(settings: settings)
        defer { coordinator.resultWindow?.close() }
        coordinator.recognizeText = { _ in
            settings.translationProvider = .custom
            settings.translationProviderEndpoint = "invalid"
            settings.translationTargetLanguage = "fr"
            settings.translationAutoCopy = true
            return [TextRegion(text: "Sample", boundingBox: .zero, confidence: 1)]
        }
        coordinator.translate(image: try makeCGImage(), anchorScreen: context.screen)
        for _ in 0..<100 {
            if let host = coordinator.resultWindow?.contentView as? NSHostingView<TranslationResultView> {
                XCTAssertEqual(settings.translationProvider, .custom)
                XCTAssertEqual(host.rootView.provider, .apple)
                XCTAssertEqual(host.rootView.target, "ja")
                XCTAssertFalse(host.rootView.autoCopy)
                return
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("Missing translation result")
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
