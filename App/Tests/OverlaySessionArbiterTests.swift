import AppKit
import AnnotationKit
import CaptureKit
import SharedKit
import XCTest
@testable import Capso

@MainActor
final class OverlaySessionArbiterTests: XCTestCase {
    private func makeSettings(suitePrefix: String = "OverlaySessionArbiterTests") throws -> AppSettings {
        let suite = "\(suitePrefix).\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { UserDefaults.standard.removePersistentDomain(forName: suite) }
        let settings = AppSettings(defaults: defaults)
        settings.playShutterSound = false
        settings.screenshotShowPreview = false
        settings.screenshotAutoSave = false
        return settings
    }

    private func makeImage(width: Int = 400, height: Int = 300) -> CGImage {
        let context = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        context.setFillColor(CGColor(gray: 0.3, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return context.makeImage()!
    }

    private func waitUntil(_ predicate: () -> Bool) async throws {
        let clock = ContinuousClock()
        let deadline = clock.now + .seconds(3)
        while !predicate() && clock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(predicate())
    }

    func testArbiterPreemptsYieldingSessionAndTracksStaleReleaseTokens() {
        let arbiter = OverlaySessionArbiter()
        arbiter.isModalBlocked = { false }

        var firstPreempted = false
        let first = arbiter.acquire(
            kind: .capture,
            canYield: { true },
            onPreempt: { firstPreempted = true }
        )
        XCTAssertNotNil(first)
        XCTAssertEqual(arbiter.activeKind, .capture)

        let second = arbiter.acquire(
            kind: .ocrSelection,
            canYield: { true },
            onPreempt: {}
        )
        XCTAssertTrue(firstPreempted)
        XCTAssertNotNil(second)
        XCTAssertEqual(arbiter.activeKind, .ocrSelection)

        // Releasing a superseded handle must not disturb the current owner.
        arbiter.release(first)
        XCTAssertEqual(arbiter.activeKind, .ocrSelection)

        arbiter.release(second)
        XCTAssertNil(arbiter.activeKind)
        XCTAssertFalse(arbiter.hasActiveSession)
    }

    func testArbiterRefusesPreemptionAndSameOwnerReentryWhenModalBlocked() {
        let arbiter = OverlaySessionArbiter()
        var modalOpen = false
        arbiter.isModalBlocked = { modalOpen }

        var protectedPreempted = false
        let protectedHandle = arbiter.acquire(
            kind: .capture,
            canYield: { false },
            onPreempt: { protectedPreempted = true }
        )
        XCTAssertNotNil(protectedHandle)

        // Non-yielding session blocks replacement.
        let blocked = arbiter.acquire(kind: .translationSelection, onPreempt: {})
        XCTAssertNil(blocked)
        XCTAssertFalse(protectedPreempted)
        XCTAssertEqual(arbiter.activeKind, .capture)

        // Even same-owner re-entry MUST be refused when a modal / save panel is open.
        modalOpen = true
        XCTAssertNil(arbiter.acquire(keeping: protectedHandle, kind: .capture, onPreempt: {}))

        arbiter.release(protectedHandle)
        XCTAssertNil(arbiter.acquire(kind: .recordingPreFlight, onPreempt: {}))
        XCTAssertFalse(arbiter.hasActiveSession)
    }

    func testOCRSelectionPreemptsIdleStillStageButRespectsUnsavedAnnotations() throws {
        let screen = try XCTUnwrap(NSScreen.main)
        let settings = try makeSettings()
        let arbiter = OverlaySessionArbiter()
        arbiter.isModalBlocked = { false }

        let capture = CaptureCoordinator(settings: settings, capturePasteboard: .withUniqueName())
        capture.overlaySessionArbiter = arbiter
        let ocr = OCRCoordinator(settings: settings, captureCoordinator: capture)
        ocr.overlaySessionArbiter = arbiter
        ocr.captureArea = { _, _, _ in self.makeImage() }

        defer {
            capture.dismissAllInOneForTesting()
            ocr.frozenAreaSelector.dismiss()
            arbiter.release(arbiter.activeHandle)
        }

        // 1. Still stage with unsaved annotations MUST refuse preemption by OCR.
        let toolbar = try XCTUnwrap(capture.showAllInOneToolbarForTesting(
            selectionRect: CGRect(x: 100, y: 100, width: 300, height: 200),
            screen: screen,
            frozenImage: makeImage(width: Int(screen.frame.width), height: Int(screen.frame.height))
        ))
        let doc = try XCTUnwrap(toolbar.annotationOverlay?.annotationDocument)
        doc.addObject(RectangleObject(rect: CGRect(x: 10, y: 10, width: 40, height: 40)))
        XCTAssertEqual(arbiter.activeKind, .capture)

        ocr.startAreaOCR()
        XCTAssertEqual(arbiter.activeKind, .capture, "Unsaved still annotations must not be silently preempted")
        XCTAssertTrue(capture.isCaptureSelectionActive)

        // 2. Clean Still stage (no unsaved annotations) yields cleanly to OCR.
        capture.dismissAllInOneForTesting()
        XCTAssertFalse(arbiter.hasActiveSession)

        _ = try XCTUnwrap(capture.showAllInOneToolbarForTesting(
            selectionRect: CGRect(x: 100, y: 100, width: 300, height: 200),
            screen: screen,
            frozenImage: makeImage(width: Int(screen.frame.width), height: Int(screen.frame.height))
        ))
        XCTAssertEqual(arbiter.activeKind, .capture)

        ocr.startAreaOCR()
        XCTAssertEqual(arbiter.activeKind, .ocrSelection)
        XCTAssertFalse(capture.isCaptureSelectionActive)
    }

    func testRecordingPreFlightPreemptsEvenWhileTeleprompterIsEditingAndCancelsPendingDelay() async throws {
        let screen = try XCTUnwrap(NSScreen.main)
        let settings = try makeSettings()
        let arbiter = OverlaySessionArbiter()
        arbiter.isModalBlocked = { false }

        let translation = TranslationCoordinator(settings: settings)
        translation.overlaySessionArbiter = arbiter
        let recording = RecordingCoordinator(settings: settings)
        recording.overlaySessionArbiter = arbiter

        defer {
            recording.cancelPendingRecordingFlowForTesting()
            translation.frozenAreaSelector.dismiss()
            translation.resultWindow?.close()
            arbiter.release(arbiter.activeHandle)
        }

        // 1. Pre-flight recording preempts idle translation selection, and even while
        // teleprompter is editing, preempting recording MUST tear down the entire pre-flight flow.
        translation.startCaptureAndTranslate()
        XCTAssertEqual(arbiter.activeKind, .translationSelection)

        recording.startRecordingFlow(
            withSelectedArea: CGRect(x: 120, y: 120, width: 400, height: 300),
            screen: screen
        )
        XCTAssertEqual(arbiter.activeKind, .recordingPreFlight)
        XCTAssertNotNil(recording.toolbarWindowForTesting)

        // Open teleprompter in editing mode — normal Escape soft-exits editing, but
        // arbiter preemption MUST force-teardown toolbar + teleprompter cleanly.
        recording.toggleTeleprompter()
        let teleprompter = try XCTUnwrap(recording.teleprompterWindowForTesting)
        teleprompter.state.isEditing = true
        XCTAssertTrue(teleprompter.state.isEditing)

        // Preempting recording with translation must cleanly tear down toolbar & teleprompter.
        translation.startCaptureAndTranslate()
        XCTAssertEqual(arbiter.activeKind, .translationSelection)
        XCTAssertNil(recording.toolbarWindowForTesting)
        XCTAssertNil(recording.teleprompterWindowForTesting)

        // Non-capture translation entry point must dismiss active selection overlay and release arbiter.
        translation.translateTypedText()
        XCTAssertFalse(arbiter.hasActiveSession)
        translation.resultWindow?.close()

        // 2. Starting recording reserves the arbiter synchronously; preempting within the 0.15s
        // delay cancels the pending delayed recording presentation.
        recording.startRecordingFlow()
        XCTAssertEqual(arbiter.activeKind, .recordingPreFlight)
        translation.startCaptureAndTranslate()
        XCTAssertEqual(arbiter.activeKind, .translationSelection)
        try await Task.sleep(for: .milliseconds(220))
        XCTAssertEqual(arbiter.activeKind, .translationSelection, "Cancelled delayed recording flow must not preempt newer session")
        XCTAssertNil(recording.toolbarWindowForTesting)
    }

    func testFrozenStillCompletionReleasesArbiterForSubsequentAutomation() async throws {
        let screen = try XCTUnwrap(NSScreen.main)
        let settings = try makeSettings()
        let arbiter = OverlaySessionArbiter()
        arbiter.isModalBlocked = { false }

        let capture = CaptureCoordinator(settings: settings, capturePasteboard: .withUniqueName())
        capture.overlaySessionArbiter = arbiter

        let frozen = makeImage(width: Int(screen.frame.width), height: Int(screen.frame.height))
        let toolbar = try XCTUnwrap(capture.showAllInOneToolbarForTesting(
            selectionRect: CGRect(x: 100, y: 100, width: 240, height: 160),
            screen: screen,
            frozenImage: frozen
        ))
        XCTAssertEqual(arbiter.activeKind, .capture)

        // Trigger Copy via frozen All-in-One action path (makeOutgoingAllInOneDismissHandler) —
        // must release arbiter once dismissed.
        toolbar.onCopy?(CGRect(x: 100, y: 100, width: 240, height: 160))
        try await waitUntil { !capture.isCaptureSelectionActive && !arbiter.hasActiveSession }
        XCTAssertFalse(arbiter.hasActiveSession)
    }

    func testFrozenAreaSelectorCropsFrozenImageAndCleansUpOnPreemption() async throws {
        let screen = try XCTUnwrap(NSScreen.main)
        let settings = try makeSettings()
        let capture = CaptureCoordinator(settings: settings, capturePasteboard: .withUniqueName())
        let selector = FrozenAreaSelector()
        defer { selector.dismiss() }

        let screenImage = makeImage(width: Int(screen.frame.width), height: Int(screen.frame.height))
        selector.captureFrozenScreensForTesting = { [(screen, screenImage)] }

        var selectedImage: CGImage?
        var selectedRect: CGRect?
        var cancelledCount = 0

        selector.start(
            settings: settings,
            captureCoordinator: capture,
            onSelected: { image, rect, _ in
                selectedImage = image
                selectedRect = rect
            },
            onCancelled: {
                cancelledCount += 1
            }
        )

        try await waitUntil {
            NSApp.windows.contains { ($0 as? CaptureOverlayWindow)?.isVisible == true }
        }
        let overlay = try XCTUnwrap(
            NSApp.windows.compactMap { $0 as? CaptureOverlayWindow }.first(where: \.isVisible)
        )
        let cropTarget = CGRect(x: 100, y: 120, width: 200, height: 150)
        overlay.onAreaSelected?(cropTarget, screen)

        XCTAssertEqual(selectedRect, cropTarget)
        XCTAssertEqual(selectedImage?.width, 200)
        XCTAssertEqual(selectedImage?.height, 150)
        XCTAssertEqual(cancelledCount, 0)

        // Second session: preempt via `dismiss()` while visible and verify overlays close
        // and stale callbacks cannot fire.
        var staleSelectionFired = false
        selector.start(
            settings: settings,
            captureCoordinator: capture,
            onSelected: { _, _, _ in staleSelectionFired = true },
            onCancelled: { cancelledCount += 1 }
        )
        try await waitUntil {
            NSApp.windows.contains { ($0 as? CaptureOverlayWindow)?.isVisible == true }
        }
        let preemptedOverlay = try XCTUnwrap(
            NSApp.windows.compactMap { $0 as? CaptureOverlayWindow }.first(where: \.isVisible)
        )
        selector.dismiss()
        XCTAssertFalse(preemptedOverlay.isVisible)
        preemptedOverlay.onAreaSelected?(cropTarget, screen)
        XCTAssertFalse(staleSelectionFired)
        XCTAssertEqual(cancelledCount, 0)
    }
}
