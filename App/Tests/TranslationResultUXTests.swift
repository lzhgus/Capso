import AppKit
import SwiftUI
import OCRKit
import SharedKit
import TranslationKit
import XCTest
@testable import Capso

@MainActor
final class TranslationResultUXTests: XCTestCase {
    func testCancelledProviderRequestDoesNotProduceVisibleFailure() {
        XCTAssertNil(TranslationResultView.visibleFailureMessage(for: CancellationError()))
        XCTAssertNil(TranslationResultView.visibleFailureMessage(for: URLError(.cancelled)))
    }

    func testNonCancellationErrorProducesVisibleFailure() {
        let error = URLError(.notConnectedToInternet)

        XCTAssertEqual(
            TranslationResultView.visibleFailureMessage(for: error),
            error.localizedDescription
        )
    }

    func testStreamErrorsDoNotReportAnHTTPStatus() {
        let title = String(localized: "The translation service reported an error.")
        for message: String? in [nil, "", " \n", "原文 100% %@"] {
            let error = ProviderTranslationError.streamFailed(message)
            let visible = TranslationResultView.visibleFailureMessage(for: error)
            XCTAssertEqual(visible, message == "原文 100% %@" ? "\(title)\n原文 100% %@" : title)
        }
    }

    func testProviderErrorsKeepTheStatusAndOriginalResponse() throws {
        let response = "未授权 100% %@"
        let message = try XCTUnwrap(TranslationResultView.visibleFailureMessage(
            for: ProviderTranslationError.httpStatus(403, response)
        ))
        XCTAssertTrue(message.contains("403"))
        XCTAssertTrue(message.contains(response))
        let empty = ProviderTranslationError.httpStatus(403, "")
        let blank = ProviderTranslationError.httpStatus(403, " \n ")
        XCTAssertEqual(blank.localizedDescription, empty.localizedDescription)
        let missing = ProviderTranslationError.missingAPIKey
        let missingMessage = TranslationResultView.visibleFailureMessage(for: missing)
        XCTAssertEqual(missingMessage, String(localized: "Add an API key for the translation provider in Settings."))
    }

    func testShortTranslationUsesCompactCardHeight() {
        XCTAssertLessThan(TranslationResultWindow.preferredHeight(for: "Hello"), 400)
    }

    func testLongTranslationCapsAtScrollableCardHeight() {
        let longText = String(repeating: "A sentence that needs translation. ", count: 100)

        XCTAssertEqual(TranslationResultWindow.preferredHeight(for: longText), 520)
    }

    func testRecognizingFeedbackAppearsBeforeTranslationResult() {
        let window = makeWindow(autoDismissDelay: 1)
        defer { window.close() }

        window.showRecognizing()

        XCTAssertTrue(window.isVisible)
        XCTAssertNotNil(window.contentView)
        XCTAssertLessThan(window.frame.height, 400)
        XCTAssertTrue(window.canBecomeKey)
        XCTAssertFalse(window.isKeyWindow, "Recognizing card must float without stealing keyboard focus")
    }

    func testShowTranslationDoesNotStealFocus() {
        let suite = "TranslationFocus.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = AppSettings(defaults: defaults)
        settings.translationTargetLanguage = "ja"
        let window = TranslationResultWindow(settings: settings, anchor: nil, anchorScreen: NSScreen.main)
        let hostWindow = NSWindow(
            contentRect: NSRect(x: 100, y: 100, width: 200, height: 120),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        hostWindow.isReleasedWhenClosed = false
        defer {
            window.close()
            hostWindow.orderOut(nil)
        }

        hostWindow.makeKeyAndOrderFront(nil)
        let hostWasKey = hostWindow.isKeyWindow

        window.showRecognizing()
        XCTAssertTrue(window.isVisible)
        XCTAssertFalse(window.isKeyWindow)

        let region = TextRegion(text: "Hello world", boundingBox: .zero, confidence: 1)
        window.showTranslation(
            regions: [region],
            options: TranslationRequestOptions(settings: settings)
        )

        XCTAssertTrue(window.isVisible)
        XCTAssertTrue(window.canBecomeKey)
        XCTAssertFalse(window.isKeyWindow, "Translation result card must not steal keyboard focus")
        if hostWasKey {
            XCTAssertTrue(hostWindow.isKeyWindow)
        }
    }

    func testUnifiedTranslationPanelComposePhaseFocusesEditorAndSwitchesLanguageInPlace() throws {
        let suite = "TranslationCompose.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = AppSettings(defaults: defaults)
        settings.translationTargetLanguage = "ja"
        let coordinator = TranslationCoordinator(settings: settings)
        defer { coordinator.resultWindow?.close() }

        coordinator.translateTypedText()
        let panel = try XCTUnwrap(coordinator.resultWindow)
        RunLoop.current.run(until: Date().addingTimeInterval(0.2))

        XCTAssertTrue(panel.isVisible)
        XCTAssertEqual(panel.panelState.mode, .compose)
        XCTAssertEqual(panel.panelState.target, "ja")
        XCTAssertTrue(
            panel.firstResponder is NSTextView,
            "TranslationPanel .compose phase should focus its NSTextView on show, got \(String(describing: panel.firstResponder))"
        )

        // Choose language before submitting, pin the panel, and drag it — submitting keeps the same panel.
        panel.panelState.selectTargetLanguage("fr")
        panel.setPinned(true)
        let pinnedOrigin = NSPoint(x: panel.frame.origin.x + 25, y: panel.frame.origin.y + 15)
        panel.setFrameOrigin(pinnedOrigin)
        panel.onSubmitCompose?("Hello unified panel")

        XCTAssertTrue(coordinator.resultWindow === panel, "Compose submission must transition in-place")
        XCTAssertEqual(panel.panelState.mode, .translating)
        XCTAssertEqual(panel.panelState.target, "fr")
        XCTAssertTrue(panel.panelState.isPinned)
        XCTAssertEqual(panel.level, .screenSaver)
    }

    func testInPlaceLanguageSwitchPreservesWindowPinAndPosition() throws {
        let suite = "TranslationInPlaceSwitch.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = AppSettings(defaults: defaults)
        settings.translationTargetLanguage = "ja"
        let coordinator = TranslationCoordinator(settings: settings)
        defer { coordinator.resultWindow?.close() }

        coordinator.translate(text: "Preserve my pin and frame", anchorScreen: NSScreen.main)
        let panel = try XCTUnwrap(coordinator.resultWindow)
        panel.setPinned(true)
        let customFrame = NSRect(x: 240, y: 260, width: panel.frame.width, height: panel.frame.height)
        panel.setFrame(customFrame, display: false)
        let runBefore = panel.panelState.translationRunID

        panel.panelState.selectTargetLanguage("de")

        XCTAssertTrue(coordinator.resultWindow === panel)
        XCTAssertEqual(panel.panelState.target, "de")
        XCTAssertNotEqual(panel.panelState.translationRunID, runBefore)
        XCTAssertTrue(panel.panelState.isPinned)
        XCTAssertEqual(panel.level, .screenSaver)
        XCTAssertEqual(panel.frame.origin, customFrame.origin)
    }

    func testClickOutsideMonitorIgnoresChildPopoverWindow() {
        let window = makeWindow(autoDismissDelay: 10)
        defer { window.close() }
        let childPopover = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 200, height: 200),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        let unrelated = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 100, height: 100),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        defer {
            window.removeChildWindow(childPopover)
            childPopover.orderOut(nil)
            unrelated.orderOut(nil)
        }
        window.addChildWindow(childPopover, ordered: .above)

        XCTAssertTrue(window.ownsEventWindow(window))
        XCTAssertTrue(window.ownsEventWindow(childPopover))
        XCTAssertFalse(window.ownsEventWindow(unrelated))
    }

    func testOCREmptyAndFailedStayInsidePanelWithInlineRetryAndOpenInOCR() async throws {
        let suite = "TranslationOCRRecovery.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = AppSettings(defaults: defaults)
        let coordinator = TranslationCoordinator(settings: settings)
        defer { coordinator.resultWindow?.close() }

        let context = try XCTUnwrap(CGContext(
            data: nil, width: 16, height: 16, bitsPerComponent: 8, bytesPerRow: 64,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        let image = try XCTUnwrap(context.makeImage())

        var attempts = 0
        coordinator.recognizeText = { _ in
            attempts += 1
            if attempts == 1 { return [] }
            throw NSError(domain: "TestOCR", code: 2, userInfo: [NSLocalizedDescriptionKey: "Vision failure"])
        }
        var openedInOCR = false
        coordinator.onOpenInOCR = { img, _ in
            openedInOCR = (img === image)
        }

        coordinator.translate(image: image, anchorScreen: NSScreen.main)
        let panel = try XCTUnwrap(coordinator.resultWindow)
        for _ in 0..<50 where panel.panelState.mode != .ocrEmpty {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(panel.isVisible, "Empty OCR should stay inside TranslationPanel")
        XCTAssertEqual(panel.panelState.mode, .ocrEmpty)

        panel.onRetryOCR?()
        for _ in 0..<50 {
            if case .ocrFailed = panel.panelState.mode { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        if case .ocrFailed(let message) = panel.panelState.mode {
            XCTAssertTrue(message.contains("Vision failure"))
        } else {
            XCTFail("Expected .ocrFailed mode, got \(panel.panelState.mode)")
        }
        XCTAssertTrue(panel.isVisible, "Failed OCR should stay inside TranslationPanel")

        panel.onOpenInOCR?()
        XCTAssertTrue(openedInOCR)
        XCTAssertNil(coordinator.resultWindow)
    }

    func testAccessibilityDeniedShowsSingleInlinePanelWithoutPermissionStorm() async throws {
        let suite = "TranslationAXStorm.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = AppSettings(defaults: defaults)
        let coordinator = TranslationCoordinator(settings: settings)
        defer { coordinator.resultWindow?.close() }

        var openedSystemSettings = 0
        var openedPreferencesNotifications = 0
        let observer = NotificationCenter.default.addObserver(
            forName: .openPreferencesTab, object: nil, queue: .main
        ) { _ in
            openedPreferencesNotifications += 1
        }
        defer { NotificationCenter.default.removeObserver(observer) }

        ToastPresenter.shared.dismissCurrent()
        coordinator.isAccessibilityTrusted = { false }
        coordinator.openAccessibilitySettings = { openedSystemSettings += 1 }

        coordinator.translateSelectedText()
        for _ in 0..<50 where coordinator.resultWindow == nil {
            try await Task.sleep(for: .milliseconds(10))
        }

        let panel = try XCTUnwrap(coordinator.resultWindow)
        XCTAssertTrue(panel.isVisible)
        if case .permissionRequired(let message) = panel.panelState.mode {
            XCTAssertFalse(message.isEmpty)
        } else {
            XCTFail("Expected .permissionRequired, got \(panel.panelState.mode)")
        }
        XCTAssertEqual(openedSystemSettings, 0, "Must not auto-open System Settings in a permission storm")
        XCTAssertEqual(openedPreferencesNotifications, 0, "Must not auto-open Preferences in a permission storm")
        XCTAssertNil(ToastPresenter.shared.activeToast, "Must not spawn a redundant toast alongside the panel")

        panel.onOpenAccessibilitySettings?()
        XCTAssertEqual(openedSystemSettings, 1)
    }

    func testRememberLastCardPositionUsesRememberedOriginClampedToScreen() {
        let screen = NSScreen.main ?? NSScreen.screens.first!
        let remembered = NSPoint(x: screen.visibleFrame.minX + 120, y: screen.visibleFrame.minY + 140)
        let frame = TranslationResultWindow.positionedFrame(
            size: NSSize(width: 420, height: 240),
            anchor: nil,
            anchorScreen: screen,
            position: .rememberLast,
            rememberedOrigin: remembered
        )
        XCTAssertEqual(frame.origin, remembered)
    }

    func testLongFailureKeepsTranslationRecoveryActionsOutsideTheScroller() throws {
        let window = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 420, height: 164),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        defer { window.close() }
        var actions = [String]()
        let failure = TranslationFailureView(
            message: String(repeating: "LongPathComponent", count: 80),
            onRetry: { actions.append("retry") }, onSettings: { actions.append("settings") }
        ).environment(\.locale, Locale(identifier: "en"))
        window.installContent(NSHostingView(rootView: failure))
        window.orderFrontRegardless()
        window.contentView?.layoutSubtreeIfNeeded()
        let scroll = try XCTUnwrap(window.contentView?.firstSubview(of: NSScrollView.self))
        let frame = scroll.convert(scroll.bounds, to: nil)
        XCTAssertGreaterThan(try XCTUnwrap(scroll.documentView).bounds.height, frame.height)
        XCTAssertGreaterThanOrEqual(frame.minY, 12 + 24 + 12)
        XCTAssertGreaterThan(frame.height, 0)
        XCTAssertLessThanOrEqual(frame.maxX, window.frame.width - 16)
        for point in [NSPoint(x: 150, y: 24), NSPoint(x: 240, y: 24)] {
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                window.sendEvent(try XCTUnwrap(NSEvent.mouseEvent(
                    with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                    windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1
                )))
            }
        }
        XCTAssertEqual(actions, ["retry", "settings"])
    }

    func testAutoDismissWaitsUntilTranslationCompletes() {
        let window = makeWindow(autoDismissDelay: 0.05)
        defer { window.close() }
        var didRequestClose = false
        window.onClose = { didRequestClose = true }
        window.showRecognizing()

        RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        XCTAssertFalse(didRequestClose)

        window.translationDidComplete()
        RunLoop.current.run(until: Date().addingTimeInterval(0.1))

        XCTAssertTrue(didRequestClose)
    }

    func testPinCancelsPendingAutoDismiss() {
        let window = makeWindow(autoDismissDelay: 0.05)
        defer { window.close() }
        var didRequestClose = false
        window.onClose = { didRequestClose = true }
        window.translationDidComplete()

        window.setPinned(true)
        RunLoop.current.run(until: Date().addingTimeInterval(0.1))

        XCTAssertFalse(didRequestClose)
    }

    func testStartingNewTranslationInvalidatesPreviousRequest() {
        var generation = TranslationRequestGeneration()
        let first = generation.begin()
        let second = generation.begin()

        XCTAssertFalse(generation.isCurrent(first))
        XCTAssertTrue(generation.isCurrent(second))

        generation.invalidate()

        XCTAssertFalse(generation.isCurrent(second))
    }

    func testResultResizePreservesDraggedCardTopEdge() {
        let lastProgrammaticFrame = NSRect(x: 100, y: 100, width: 420, height: 160)
        let draggedFrame = NSRect(x: 300, y: 400, width: 420, height: 160)
        let preferredFrame = NSRect(x: 120, y: 80, width: 420, height: 360)

        let resized = TranslationResultWindow.frameAfterResize(
            currentFrame: draggedFrame,
            lastProgrammaticFrame: lastProgrammaticFrame,
            preferredFrame: preferredFrame
        )

        XCTAssertEqual(resized.minX, draggedFrame.minX)
        XCTAssertEqual(resized.maxY, draggedFrame.maxY)
        XCTAssertEqual(resized.size, preferredFrame.size)
    }

    func testResultResizeUsesPreferredFrameWhenCardWasNotDragged() {
        let currentFrame = NSRect(x: 100, y: 100, width: 420, height: 160)
        let preferredFrame = NSRect(x: 120, y: 80, width: 420, height: 360)

        XCTAssertEqual(
            TranslationResultWindow.frameAfterResize(
                currentFrame: currentFrame,
                lastProgrammaticFrame: currentFrame,
                preferredFrame: preferredFrame
            ),
            preferredFrame
        )
    }

    private func makeWindow(autoDismissDelay: TimeInterval) -> TranslationResultWindow {
        let suiteName = "TranslationResultUXTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        let settings = AppSettings(defaults: defaults)
        settings.translationAutoDismiss = .afterDelay
        settings.translationAutoDismissDelay = autoDismissDelay

        return TranslationResultWindow(
            settings: settings,
            anchor: nil,
            anchorScreen: NSScreen.main
        )
    }
}
