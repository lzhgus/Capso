import AppKit
import CaptureKit
import OCRKit
import SharedKit
import TranslationKit
import XCTest
@testable import Capso

@MainActor
final class PhaseDPostCaptureContinuityTests: XCTestCase {
    private func makeSettings(suitePrefix: String = "PhaseDPostCaptureContinuityTests") throws -> AppSettings {
        let suite = "\(suitePrefix).\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { UserDefaults.standard.removePersistentDomain(forName: suite) }
        let settings = AppSettings(defaults: defaults)
        settings.playShutterSound = false
        settings.screenshotShowPreview = false
        settings.screenshotAutoSave = false
        settings.openEditorAfterCapture = false
        return settings
    }

    private func makeImage(width: Int = 200, height: Int = 140, shade: CGFloat = 0.4) -> CGImage {
        let context = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        context.setFillColor(CGColor(gray: shade, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return context.makeImage()!
    }

    private func waitUntil(_ predicate: () -> Bool) async throws {
        let clock = ContinuousClock()
        let deadline = clock.now + .seconds(3)
        while !predicate() && clock.now < deadline {
            try await Task.sleep(for: .milliseconds(15))
        }
        XCTAssertTrue(predicate())
    }

    private func closeOpenAnnotationEditors() {
        for window in NSApp.windows where window is AnnotationEditorWindow {
            window.close()
        }
    }

    // MARK: - 1. Persistent Open in OCR on TranslationPanel

    func testImageTranslationRetainsSourceImageSupportsOpenInOCRAndClearsClosuresOnClose() async throws {
        let settings = try makeSettings()
        let coordinator = TranslationCoordinator(settings: settings)
        let ocr = OCRCoordinator(settings: settings)
        ocr.recognize = { _, _ in [TextRegion(text: "OCR text", boundingBox: .zero, confidence: 1)] }
        coordinator.ocrCoordinator = ocr
        defer {
            coordinator.resultWindow?.close()
            ocr.window?.close()
        }

        let image = makeImage(width: 240, height: 160)
        let (stream, continuation) = AsyncStream<[TextRegion]>.makeStream()
        defer { continuation.finish() }
        coordinator.recognizeText = { _ in
            var iterator = stream.makeAsyncIterator()
            return await iterator.next() ?? []
        }

        coordinator.translate(image: image, anchorScreen: NSScreen.main)
        let panel = try XCTUnwrap(coordinator.resultWindow)
        XCTAssertEqual(panel.panelState.mode, .recognizing)
        XCTAssertTrue(panel.panelState.sourceImage === image)
        XCTAssertTrue(panel.panelState.showsHeaderOpenInOCR)
        XCTAssertNotNil(panel.onOpenInOCR)
        XCTAssertNotNil(panel.onRetryOCR)

        // Transition to .translating — sourceImage and header Open in OCR must persist.
        continuation.yield([TextRegion(text: "Hello world", boundingBox: .zero, confidence: 1)])
        try await waitUntil { panel.panelState.mode == .translating }
        XCTAssertTrue(panel.panelState.sourceImage === image)
        XCTAssertTrue(panel.panelState.showsHeaderOpenInOCR)

        // Clicking Open in OCR closes TranslationPanel, clears sourceImage + closures, and opens OCRWindow.
        panel.onOpenInOCR?()
        XCTAssertNil(coordinator.resultWindow)
        XCTAssertNil(panel.panelState.sourceImage)
        XCTAssertNil(panel.onOpenInOCR)
        XCTAssertNil(panel.onRetryOCR)
        let ocrWindow = try XCTUnwrap(ocr.window)
        XCTAssertTrue(ocrWindow.isVisible)
        ocrWindow.close()

        // Non-image flows (compose / text-only) must never retain sourceImage or expose header Open in OCR.
        coordinator.translateTypedText()
        let composePanel = try XCTUnwrap(coordinator.resultWindow)
        XCTAssertNil(composePanel.panelState.sourceImage)
        XCTAssertNil(composePanel.onOpenInOCR)
        XCTAssertNil(composePanel.onRetryOCR)
        XCTAssertFalse(composePanel.panelState.showsHeaderOpenInOCR)

        coordinator.translate(text: "Direct text only", anchorScreen: NSScreen.main)
        let textPanel = try XCTUnwrap(coordinator.resultWindow)
        XCTAssertNil(textPanel.panelState.sourceImage)
        XCTAssertNil(textPanel.onOpenInOCR)
        XCTAssertFalse(textPanel.panelState.showsHeaderOpenInOCR)
    }

    // MARK: - 2. Paired Side-by-Side OCRWindow (⌘T) ↔ TranslationResultWindow

    func testPairedSideBySidePlacementFits13And14InchDisplaysAndFallsBackOnNarrowDisplays() {
        let panelSize = NSSize(width: 420, height: 280)

        // 13" MacBook (1440pt visible): centered 900x550 OCRWindow shifts left so both fit side-by-side.
        let visible13 = NSRect(x: 0, y: 0, width: 1440, height: 875)
        let centeredOCR13 = OCRWindow.initialFrame(in: visible13)
        let placement13 = TranslationResultWindow.pairedSideBySidePlacement(
            companionFrame: centeredOCR13,
            panelSize: panelSize,
            visibleFrame: visible13
        )
        XCTAssertLessThan(placement13.companionFrame.minX, centeredOCR13.minX)
        XCTAssertEqual(placement13.panelFrame.minX, placement13.companionFrame.maxX + 12, accuracy: 0.5)
        XCTAssertGreaterThanOrEqual(placement13.companionFrame.minX, visible13.minX + 12)
        XCTAssertLessThanOrEqual(placement13.panelFrame.maxX, visible13.maxX - 12)
        XCTAssertFalse(placement13.companionFrame.intersects(placement13.panelFrame))

        // 14" MacBook (1512pt visible): shifts gently and avoids overlap.
        let visible14 = NSRect(x: 0, y: 0, width: 1512, height: 944)
        let centeredOCR14 = OCRWindow.initialFrame(in: visible14)
        let placement14 = TranslationResultWindow.pairedSideBySidePlacement(
            companionFrame: centeredOCR14,
            panelSize: panelSize,
            visibleFrame: visible14
        )
        XCTAssertEqual(placement14.panelFrame.minX, placement14.companionFrame.maxX + 12, accuracy: 0.5)
        XCTAssertFalse(placement14.companionFrame.intersects(placement14.panelFrame))

        // Wide display (2560pt): OCRWindow stays stationary and Translation docks to its right.
        let visibleWide = NSRect(x: 0, y: 0, width: 2560, height: 1400)
        let centeredOCRWide = OCRWindow.initialFrame(in: visibleWide)
        let placementWide = TranslationResultWindow.pairedSideBySidePlacement(
            companionFrame: centeredOCRWide,
            panelSize: panelSize,
            visibleFrame: visibleWide
        )
        XCTAssertEqual(placementWide.companionFrame, centeredOCRWide)
        XCTAssertEqual(placementWide.panelFrame.minX, centeredOCRWide.maxX + 12, accuracy: 0.5)

        // Companion parked near right edge on wide display: Translation docks to its left without moving companion.
        let rightOCR = NSRect(x: 1620, y: 400, width: 900, height: 550)
        let placementLeft = TranslationResultWindow.pairedSideBySidePlacement(
            companionFrame: rightOCR,
            panelSize: panelSize,
            visibleFrame: visibleWide
        )
        XCTAssertEqual(placementLeft.companionFrame, rightOCR)
        XCTAssertEqual(placementLeft.panelFrame.maxX, rightOCR.minX - 12, accuracy: 0.5)

        // Narrow display (< 900 + 12 + 420 + 24): leaves companion untouched and clamps panel inside visibleFrame.
        let visibleNarrow = NSRect(x: 0, y: 0, width: 1200, height: 800)
        let centeredOCRNarrow = OCRWindow.initialFrame(in: visibleNarrow)
        let placementNarrow = TranslationResultWindow.pairedSideBySidePlacement(
            companionFrame: centeredOCRNarrow,
            panelSize: panelSize,
            visibleFrame: visibleNarrow
        )
        XCTAssertEqual(placementNarrow.companionFrame, centeredOCRNarrow)
        XCTAssertLessThanOrEqual(placementNarrow.panelFrame.maxX, visibleNarrow.maxX - 12)
        XCTAssertGreaterThanOrEqual(placementNarrow.panelFrame.minX, visibleNarrow.minX + 12)
    }

    func testOCRCommandTPairsSideBySideExemptsCompanionReusesOnMoveAndPreservesDraggedOrigin() async throws {
        let settings = try makeSettings()
        settings.translationAutoDismiss = .clickOutside
        settings.translationTargetLanguage = "ja"

        let ocr = OCRCoordinator(settings: settings)
        let translator = TranslationCoordinator(settings: settings)
        ocr.translationCoordinator = translator
        ocr.recognize = { _, _ in
            [TextRegion(text: "First pass", boundingBox: .zero, confidence: 1)]
        }
        defer {
            ocr.window?.close()
            translator.resultWindow?.close()
        }

        ocr.startOCR(image: makeImage())
        let ocrWindow = try XCTUnwrap(ocr.window)
        try await waitUntil { ocrWindow.session.canTranslate }

        ocrWindow.session.translate()
        let panel = try XCTUnwrap(translator.resultWindow)
        XCTAssertTrue(panel.companionWindow === ocrWindow)
        XCTAssertTrue(panel.ownsEventWindow(ocrWindow))

        let ocrChild = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 120, height: 80),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        let unrelated = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 120, height: 80),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        defer {
            ocrWindow.removeChildWindow(ocrChild)
            ocrChild.orderOut(nil)
            unrelated.orderOut(nil)
        }
        ocrWindow.addChildWindow(ocrChild, ordered: .above)
        XCTAssertTrue(panel.ownsEventWindow(ocrChild), "Child popovers of companion OCRWindow must not trigger clickOutside")
        XCTAssertFalse(panel.ownsEventWindow(unrelated))

        // Move OCRWindow back to center of visibleFrame (while panel has NOT been dragged),
        // then press ⌘T again: paired layout must re-align without overlap when space allows.
        if let screen = ocrWindow.screen ?? NSScreen.main {
            let visible = screen.visibleFrame
            let centered = OCRWindow.initialFrame(in: visible)
            ocrWindow.setFrame(centered, display: true)
            ocrWindow.session.text = "Re-aligned after companion move"
            ocrWindow.session.translate()
            XCTAssertTrue(translator.resultWindow === panel)
            if visible.width >= ocrWindow.frame.width + 12 + panel.frame.width + 24 {
                XCTAssertFalse(
                    ocrWindow.frame.intersects(panel.frame),
                    "Repeated ⌘T after moving OCRWindow must keep companion and translation side-by-side"
                )
            }
        }

        // User picks French, pins the paired card, and drags it; pressing ⌘T again must reuse
        // the same panel and preserve target, pin state, and dragged minX/maxY.
        panel.panelState.selectTargetLanguage("fr")
        panel.setPinned(true)
        let draggedOrigin = NSPoint(x: panel.frame.origin.x + 28, y: panel.frame.origin.y - 24)
        panel.setFrameOrigin(draggedOrigin)
        let draggedMinX = panel.frame.minX
        let draggedMaxY = panel.frame.maxY

        ocrWindow.session.text = "Second pass edited\nWith an extra line\nAnd another line"
        ocrWindow.session.translate()

        XCTAssertTrue(translator.resultWindow === panel, "Repeated ⌘T must reuse paired TranslationPanel")
        XCTAssertEqual(panel.panelState.target, "fr")
        XCTAssertTrue(panel.panelState.isPinned)
        XCTAssertEqual(panel.panelState.composedSourceText, "Second pass edited\nWith an extra line\nAnd another line")
        XCTAssertEqual(panel.frame.minX, draggedMinX, accuracy: 1.0)
        XCTAssertEqual(panel.frame.maxY, draggedMaxY, accuracy: 1.0)

        // Closing OCRWindow ends companion exemption.
        ocrWindow.close()
        XCTAssertFalse(panel.ownsEventWindow(ocrWindow))
    }

    // MARK: - 3. Subtitle .done PostCaptureAction alignment & explicit Annotate

    private func verifySubtitleFinish(
        suitePrefix: String,
        openEditorAfterCapture: Bool,
        output: SubtitleCaptureController.Output,
        movie: URL
    ) async throws {
        let settings = try makeSettings(suitePrefix: suitePrefix)
        settings.openEditorAfterCapture = openEditorAfterCapture
        let coordinator = CaptureCoordinator(settings: settings, capturePasteboard: .withUniqueName())
        coordinator.openPanelURLsProvider = { [movie] }
        coordinator.openSubtitleVideo()
        try await waitUntil { coordinator.subtitleController != nil }
        let controller = try XCTUnwrap(coordinator.subtitleController)
        controller.capture()
        await controller.operation?.value

        let editorsBefore = Set(NSApp.windows.compactMap { $0 as? AnnotationEditorWindow }.map(ObjectIdentifier.init))
        controller.finish(output)
        await controller.operation?.value
        try await waitUntil {
            NSApp.windows.compactMap { $0 as? AnnotationEditorWindow }
                .contains { !editorsBefore.contains(ObjectIdentifier($0)) && $0.isVisible }
        }
        XCTAssertNil(coordinator.subtitleController)
        closeOpenAnnotationEditors()
    }

    func testSubtitleDoneRespectsOpenEditorAfterCaptureAndExplicitAnnotateOpensEditor() async throws {
        let movie = try EditorVideoFixture.make()
        defer {
            closeOpenAnnotationEditors()
            try? FileManager.default.removeItem(at: movie)
        }

        // openEditorAfterCapture == true -> Subtitle .done opens AnnotationEditorWindow.
        try await verifySubtitleFinish(
            suitePrefix: "PhaseDSubtitleDoneEditor",
            openEditorAfterCapture: true,
            output: .done,
            movie: movie
        )

        // openEditorAfterCapture == false -> Explicit .annotate still opens AnnotationEditorWindow.
        try await verifySubtitleFinish(
            suitePrefix: "PhaseDSubtitleAnnotate",
            openEditorAfterCapture: false,
            output: .annotate,
            movie: movie
        )
    }

    func testScrollCaptureExplicitAnnotateOpensAnnotationEditorEvenWhenOpenEditorAfterCaptureIsFalse() async throws {
        let screen = try XCTUnwrap(NSScreen.main)
        let settings = try makeSettings(suitePrefix: "PhaseDScrollAnnotate")
        settings.openEditorAfterCapture = false
        let coordinator = CaptureCoordinator(settings: settings, capturePasteboard: .withUniqueName())
        let scrollImage = makeImage(width: 420, height: 240)
        coordinator.makeScrollCaptureController = { config in
            ScrollCaptureController(config: config, frameProvider: { scrollImage })
        }
        defer {
            coordinator.longCaptureOverlay?.model.cancel()
            coordinator.annotationWindow?.close()
            coordinator.dismissAllInOneForTesting()
            closeOpenAnnotationEditors()
        }

        let toolbar = try XCTUnwrap(coordinator.showAllInOneToolbarForTesting(
            selectionRect: CGRect(x: 220, y: 180, width: 420, height: 240),
            screen: screen,
            frozenImage: nil
        ))
        toolbar.startLongCapture(.scrolling)
        let overlay = try XCTUnwrap(coordinator.longCaptureOverlay)

        // Before capture starts (0 frames), Annotate must be gated off.
        overlay.model.perform(.annotate)
        XCTAssertEqual(overlay.model.phase, .ready)

        overlay.model.start()
        try await waitUntil { overlay.model.frameCount >= 1 }

        overlay.model.perform(.annotate)
        try await waitUntil { coordinator.annotationWindow?.isVisible == true }
        XCTAssertNil(coordinator.longCaptureOverlay)
        XCTAssertEqual(coordinator.lastCaptureMetadata?.mode, .scrolling)
    }

    func testLiveScreenSubtitleModelAnnotateStopsCaptureAndRoutesAnnotateOutput() async throws {
        let first = makeImage(width: 320, height: 180, shade: 0.2)
        let next = makeImage(width: 320, height: 180, shade: 0.8)
        let source = SubtitleSource(duration: nil, frameInterval: 0) { _ in next }
        let controller = try await SubtitleCaptureController(
            session: SubtitleSession(source: source, firstFrame: first)
        )
        var receivedOutputs: [SubtitleCaptureController.Output] = []
        controller.onOutput = { _, output in
            receivedOutputs.append(output)
        }
        let model = LongCaptureModel(subtitles: controller)
        defer { model.close() }

        model.start()
        model.perform(.annotate)
        await controller.operation?.value

        XCTAssertEqual(receivedOutputs.count, 1)
        if case .annotate = receivedOutputs.first {
            // Expected
        } else {
            XCTFail("Expected .annotate output, got \(String(describing: receivedOutputs.first))")
        }
    }
}
