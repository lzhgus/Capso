import AppKit
import CaptureKit
import SharedKit
import XCTest
@testable import Capso

@MainActor
final class CaptureStageTests: XCTestCase {
    private let initialRect = CGRect(x: 180, y: 160, width: 420, height: 240)

    private func makeImage(width: Int, height: Int, shade: CGFloat = 0.25) -> CGImage {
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

    private func makeCoordinator() throws -> CaptureCoordinator {
        let suite = "CaptureStageTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { UserDefaults.standard.removePersistentDomain(forName: suite) }
        let settings = AppSettings(defaults: defaults)
        settings.playShutterSound = false
        settings.screenshotShowPreview = false
        settings.screenshotAutoSave = false
        settings.openEditorAfterCapture = false
        return CaptureCoordinator(settings: settings, capturePasteboard: .withUniqueName())
    }

    private func waitUntil(_ predicate: () -> Bool) async throws {
        let clock = ContinuousClock()
        let deadline = clock.now + .seconds(3)
        while !predicate() && clock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(predicate())
    }

    func testLongCaptureDocksLockModeAtTheSameLeadingEdgeWhenCaptureStarts() async throws {
        let screen = try XCTUnwrap(NSScreen.main)
        let image = makeImage(width: Int(initialRect.width), height: Int(initialRect.height))
        let source = SubtitleSource(duration: nil, frameInterval: 0) { _ in image }
        let session = try await SubtitleSession(source: source, firstFrame: image)
        let subtitles = SubtitleCaptureController(session: session)
        let selection = initialRect.offsetBy(dx: screen.frame.minX, dy: screen.frame.minY)

        for overlay in [LongCaptureOverlay(), LongCaptureOverlay(subtitles: subtitles)] {
            defer { overlay.close() }
            let model = overlay.model
            model.onSwitchMode = { _ in XCTFail("Capture must lock mode switching") }
            overlay.show(selectionRect: initialRect, screen: screen)
            let ready = try XCTUnwrap(overlay.controlsFrameForTesting)
            XCTAssertEqual(ready.minX, selection.minX)
            XCTAssertEqual(ready.maxY, selection.minY - ScrollCaptureOverlayPlacement.defaultControlsGap)
            XCTAssertTrue(model.showsLeadingModeSlot)
            XCTAssertTrue(model.canSwitchMode)
            XCTAssertNil(model.liveStatus)

            model.start()
            let capturing = try XCTUnwrap(overlay.controlsFrameForTesting)
            XCTAssertEqual(capturing.minX, ready.minX)
            XCTAssertEqual(capturing.maxY, ready.maxY)
            XCTAssertEqual(capturing.height, 44)
            XCTAssertTrue(model.showsLeadingModeSlot)
            XCTAssertFalse(model.canSwitchMode)
            XCTAssertNotNil(model.liveStatus)
            model.switchMode(.still)
        }
    }

    func testStillScrollAndSubtitlesShareExactLeadingEdgeAndSingleRowHeight() async throws {
        let screen = try XCTUnwrap(NSScreen.main)
        let selection = CGRect(
            x: 180,
            y: max(180, screen.visibleFrame.minY - screen.frame.minY + 120),
            width: 520,
            height: 280
        )
        let globalSelection = selection.offsetBy(dx: screen.frame.minX, dy: screen.frame.minY)
        let frozenDisplay = makeImage(width: Int(screen.frame.width), height: Int(screen.frame.height), shade: 0.3)

        let toolbar = CaptureAllInOneToolbarWindow(
            selectionRect: selection,
            screen: screen,
            presets: [.freeform],
            activePreset: .freeform,
            frozenImage: frozenDisplay
        )
        toolbar.onScrolling = { _ in }
        toolbar.onSubtitles = { _ in }
        defer { toolbar.close() }
        toolbar.show()

        let stillPanel = try XCTUnwrap(toolbar.annotationOverlay?.toolbarWindow)
        let stillVisualMinX = stillPanel.frame.minX + CaptureAllInOneAnnotationOverlay.shadowPadding.width
        let stillVisualHeight = stillPanel.frame.height - CaptureAllInOneAnnotationOverlay.shadowPadding.height * 2
        let stillVisualMaxY = stillPanel.frame.maxY - CaptureAllInOneAnnotationOverlay.shadowPadding.height

        let scrollOverlay = LongCaptureOverlay()
        scrollOverlay.model.onSwitchMode = { _ in }
        defer { scrollOverlay.close() }
        scrollOverlay.show(selectionRect: selection, screen: screen)
        let scrollReady = try XCTUnwrap(scrollOverlay.controlsFrameForTesting)

        let cropped = makeImage(width: Int(selection.width), height: Int(selection.height), shade: 0.4)
        let source = SubtitleSource(duration: nil, frameInterval: 0) { _ in cropped }
        let session = try await SubtitleSession(source: source, firstFrame: cropped)
        let subtitlesOverlay = LongCaptureOverlay(subtitles: SubtitleCaptureController(session: session))
        subtitlesOverlay.model.onSwitchMode = { _ in }
        defer { subtitlesOverlay.close() }
        subtitlesOverlay.show(selectionRect: selection, screen: screen)
        let subtitlesReady = try XCTUnwrap(subtitlesOverlay.controlsFrameForTesting)
        subtitlesOverlay.model.start()
        let subtitlesCapturing = try XCTUnwrap(subtitlesOverlay.controlsFrameForTesting)

        XCTAssertEqual(stillVisualMinX, globalSelection.minX, accuracy: 1.0)
        XCTAssertEqual(scrollReady.minX, stillVisualMinX, accuracy: 1.0)
        XCTAssertEqual(subtitlesReady.minX, stillVisualMinX, accuracy: 1.0)
        XCTAssertEqual(subtitlesCapturing.minX, stillVisualMinX, accuracy: 1.0)
        XCTAssertEqual(stillVisualHeight, 44, accuracy: 0.5)
        XCTAssertEqual(scrollReady.height, 44, accuracy: 0.5)
        XCTAssertEqual(subtitlesReady.height, 44, accuracy: 0.5)
        XCTAssertEqual(subtitlesCapturing.height, 44, accuracy: 0.5)
        XCTAssertEqual(scrollReady.maxY, stillVisualMaxY, accuracy: 1.0)
        XCTAssertEqual(subtitlesReady.maxY, stillVisualMaxY, accuracy: 1.0)
        XCTAssertEqual(subtitlesCapturing.maxY, stillVisualMaxY, accuracy: 1.0)
    }

    func testScrollToStillReturnsToEditableAllInOneWithFreshLiveSnapshot() async throws {
        let screen = try XCTUnwrap(NSScreen.main)
        let coordinator = try makeCoordinator()
        defer {
            coordinator.longCaptureOverlay?.close()
            coordinator.dismissAllInOneForTesting()
        }

        let initialDisplay = makeImage(width: Int(screen.frame.width), height: Int(screen.frame.height), shade: 0.2)
        let freshDisplay = makeImage(width: Int(screen.frame.width), height: Int(screen.frame.height), shade: 0.8)
        var snapshotCalls = 0
        coordinator.captureLiveDisplaySnapshot = { _ in
            snapshotCalls += 1
            return freshDisplay
        }

        let toolbar = try XCTUnwrap(coordinator.showAllInOneToolbarForTesting(
            selectionRect: initialRect,
            screen: screen,
            frozenImage: initialDisplay
        ))
        toolbar.startLongCapture(.scrolling)
        let scrollOverlay = try XCTUnwrap(coordinator.longCaptureOverlay)
        XCTAssertTrue(scrollOverlay.isSelectionInteractiveForTesting)

        // Resize the selection while in Scroll staging.
        let resized = CGRect(x: 200, y: 180, width: 500, height: 300)
        scrollOverlay.applySelectionRectForTesting(resized, isFinal: true)
        XCTAssertEqual(coordinator.captureStageController?.selectionRect, resized)

        // Switch back to Still: must NOT auto-capture/save; must reopen editable All-in-One with fresh snapshot.
        scrollOverlay.model.switchMode(.still)
        try await waitUntil {
            coordinator.longCaptureOverlay == nil && coordinator.captureStageController?.mode == .still
        }

        XCTAssertEqual(snapshotCalls, NSScreen.screens.count)
        XCTAssertNil(coordinator.lastCaptureMetadata, "Returning to Still must enter editable staging, not save immediately")
        XCTAssertTrue(coordinator.isCaptureSelectionActive)
        XCTAssertEqual(coordinator.captureStageController?.selectionRect.width ?? 0, resized.width, accuracy: 1.0)
        XCTAssertEqual(coordinator.captureStageController?.selectionRect.height ?? 0, resized.height, accuracy: 1.0)
    }

    func testScrollResizeUpdatesScrollCaptureConfigAndTransitionsFrameToMarchingAnts() async throws {
        let screen = try XCTUnwrap(NSScreen.main)
        let coordinator = try makeCoordinator()
        defer {
            coordinator.longCaptureOverlay?.close()
            coordinator.dismissAllInOneForTesting()
        }

        var capturedConfig: ScrollCaptureConfig?
        let sample = makeImage(width: 480, height: 280)
        coordinator.makeScrollCaptureController = { config in
            capturedConfig = config
            return ScrollCaptureController(config: config, frameProvider: { sample })
        }

        let toolbar = try XCTUnwrap(coordinator.showAllInOneToolbarForTesting(
            selectionRect: initialRect,
            screen: screen,
            frozenImage: makeImage(width: Int(screen.frame.width), height: Int(screen.frame.height))
        ))
        toolbar.startLongCapture(.scrolling)
        let scrollOverlay = try XCTUnwrap(coordinator.longCaptureOverlay)
        XCTAssertTrue(scrollOverlay.isSelectionInteractiveForTesting)

        let resized = CGRect(x: 240, y: 200, width: 480, height: 280)
        scrollOverlay.applySelectionRectForTesting(resized, isFinal: true)
        scrollOverlay.model.start()

        try await waitUntil { capturedConfig != nil }
        XCTAssertFalse(scrollOverlay.isSelectionInteractiveForTesting)
        let expectedTopLeft = ScrollCaptureGeometry.topLeftCaptureRect(
            screenLocalSelection: resized,
            screenHeight: screen.frame.height
        )
        XCTAssertEqual(capturedConfig?.captureRect, expectedTopLeft)
    }

    func testScrollToSubtitlesAndSubtitlesResizeAndReturnToStill() async throws {
        let screen = try XCTUnwrap(NSScreen.main)
        let coordinator = try makeCoordinator()
        defer {
            coordinator.longCaptureOverlay?.close()
            coordinator.dismissAllInOneForTesting()
        }

        let liveDisplay = makeImage(width: Int(screen.frame.width), height: Int(screen.frame.height), shade: 0.6)
        var snapshotCalls = 0
        coordinator.captureLiveDisplaySnapshot = { _ in
            snapshotCalls += 1
            return liveDisplay
        }

        let toolbar = try XCTUnwrap(coordinator.showAllInOneToolbarForTesting(
            selectionRect: initialRect,
            screen: screen,
            frozenImage: makeImage(width: Int(screen.frame.width), height: Int(screen.frame.height), shade: 0.2)
        ))
        toolbar.startLongCapture(.scrolling)
        let scrollOverlay = try XCTUnwrap(coordinator.longCaptureOverlay)

        // Scroll -> Subtitles captures fresh display snapshot so firstFrame is populated immediately.
        scrollOverlay.model.switchMode(.subtitles)
        try await waitUntil { coordinator.subtitleController != nil && coordinator.longCaptureOverlay?.model.captureMode == .subtitles }

        let subtitlesOverlay = try XCTUnwrap(coordinator.longCaptureOverlay)
        let subtitleController = try XCTUnwrap(coordinator.subtitleController)
        XCTAssertEqual(snapshotCalls, 1)
        XCTAssertTrue(subtitlesOverlay.isSelectionInteractiveForTesting)
        XCTAssertTrue(subtitlesOverlay.panelSharingTypesForTesting.allSatisfy { $0 == .none })

        // Resize in Subtitles staging refreshes firstFrame and scales SubtitleBand proportionally.
        subtitleController.session.band = SubtitleBand(
            frameHeight: subtitleController.session.stack.firstFrame.height,
            normalizedRange: 0.75...0.95
        )
        let resized = CGRect(x: 200, y: 180, width: 520, height: 320)
        subtitlesOverlay.applySelectionRectForTesting(resized, isFinal: true)
        try await waitUntil {
            !subtitlesOverlay.model.isTransitioning
                && subtitleController.session.stack.firstFrame.width == Int(resized.width)
                && subtitleController.session.stack.firstFrame.height == Int(resized.height)
        }
        XCTAssertEqual(subtitleController.session.band.normalizedRange.lowerBound, 0.75, accuracy: 0.02)
        XCTAssertEqual(subtitleController.session.band.normalizedRange.upperBound, 0.95, accuracy: 0.02)

        // Subtitles -> Still returns to editable Still staging with a fresh snapshot.
        subtitlesOverlay.model.switchMode(.still)
        try await waitUntil {
            coordinator.subtitleController == nil
                && coordinator.longCaptureOverlay == nil
                && coordinator.captureStageController?.mode == .still
        }
        XCTAssertNil(coordinator.lastCaptureMetadata)
        XCTAssertTrue(coordinator.isCaptureSelectionActive)
        XCTAssertGreaterThanOrEqual(snapshotCalls, 3)
    }

    func testSubtitlesStartCaptureLocksStageAndInvalidatesPendingTransitionToken() async throws {
        let screen = try XCTUnwrap(NSScreen.main)
        let coordinator = try makeCoordinator()
        defer {
            coordinator.longCaptureOverlay?.close()
            coordinator.dismissAllInOneForTesting()
        }

        let displayImage = makeImage(width: Int(screen.frame.width), height: Int(screen.frame.height))
        let toolbar = try XCTUnwrap(coordinator.showAllInOneToolbarForTesting(
            selectionRect: initialRect,
            screen: screen,
            frozenImage: displayImage
        ))
        toolbar.startLongCapture(.subtitles)
        try await waitUntil { coordinator.longCaptureOverlay?.model.captureMode == .subtitles }

        let overlay = try XCTUnwrap(coordinator.longCaptureOverlay)
        let stage = try XCTUnwrap(coordinator.captureStageController)
        let preStartToken = stage.nextTransitionToken()
        XCTAssertTrue(stage.isCurrent(token: preStartToken))

        overlay.model.start()
        XCTAssertEqual(stage.state.phase, .capturing)
        XCTAssertFalse(stage.isCurrent(token: preStartToken), "Starting capture must invalidate any pre-start transition token")
        XCTAssertFalse(overlay.isSelectionInteractiveForTesting)
    }

    func testCancellingScrollDuringPendingTransitionClosesStageCleanly() async throws {
        let screen = try XCTUnwrap(NSScreen.main)
        let coordinator = try makeCoordinator()
        defer {
            coordinator.longCaptureOverlay?.close()
            coordinator.dismissAllInOneForTesting()
        }

        let displayImage = makeImage(width: Int(screen.frame.width), height: Int(screen.frame.height))
        coordinator.captureLiveDisplaySnapshot = { _ in displayImage }

        let toolbar = try XCTUnwrap(coordinator.showAllInOneToolbarForTesting(
            selectionRect: initialRect,
            screen: screen,
            frozenImage: displayImage
        ))
        toolbar.startLongCapture(.scrolling)
        let scrollOverlay = try XCTUnwrap(coordinator.longCaptureOverlay)

        // Start async Scroll -> Still transition, then cancel immediately before completion.
        scrollOverlay.model.switchMode(.still)
        XCTAssertTrue(scrollOverlay.model.isTransitioning)
        XCTAssertFalse(scrollOverlay.model.canSwitchMode)
        scrollOverlay.model.cancel()

        // Allow any cancelled task to settle; stage must remain closed and no Still toolbar may resurrect.
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertNil(coordinator.longCaptureOverlay)
        XCTAssertNil(coordinator.captureStageController)
        XCTAssertFalse(coordinator.isCaptureSelectionActive)
    }

    func testStillToScrollOutsideVisibleFramePreservesStillSession() throws {
        let screen = try XCTUnwrap(NSScreen.main)
        // Skip only if screen has no menu-bar or dock inset outside visibleFrame.
        let topMenuHeight = screen.frame.maxY - screen.visibleFrame.maxY
        guard topMenuHeight >= 10 else { return }

        let coordinator = try makeCoordinator()
        defer { coordinator.dismissAllInOneForTesting() }

        let menuBarRect = CGRect(
            x: 100,
            y: screen.frame.height - topMenuHeight + 2,
            width: 120,
            height: max(4, topMenuHeight - 4)
        )
        let toolbar = try XCTUnwrap(coordinator.showAllInOneToolbarForTesting(
            selectionRect: menuBarRect,
            screen: screen,
            frozenImage: makeImage(width: Int(screen.frame.width), height: Int(screen.frame.height))
        ))
        toolbar.startLongCapture(.scrolling)

        XCTAssertNil(coordinator.longCaptureOverlay)
        XCTAssertEqual(coordinator.captureStageController?.mode, .still)
        XCTAssertTrue(coordinator.isCaptureSelectionActive)
    }

    func testStageSelectionFrameWindowNeverStealsKeyFocusAndUsesSharingTypeNone() throws {
        let screen = try XCTUnwrap(NSScreen.main)
        let frameWindow = StageSelectionFrameWindow(screen: screen)
        defer { frameWindow.close() }

        XCTAssertEqual(frameWindow.sharingType, .none)
        XCTAssertFalse(frameWindow.canBecomeKey)
        XCTAssertFalse(frameWindow.canBecomeMain)
        XCTAssertFalse(frameWindow.hidesOnDeactivate)
        XCTAssertEqual(frameWindow.animationBehavior, .none)

        let globalRect = initialRect.offsetBy(dx: screen.frame.minX, dy: screen.frame.minY)
        frameWindow.apply(.liveInteractive(selectionRect: globalRect))
        XCTAssertFalse(frameWindow.ignoresMouseEvents)

        frameWindow.apply(.marchingAntsPassive(selectionRect: globalRect))
        XCTAssertTrue(frameWindow.ignoresMouseEvents)
        XCTAssertGreaterThan(frameWindow.strokeRectForTesting.width, 0)
    }

    func testStillChangeAreaRestoresWindowSnapCandidatesAndCoversAllScreens() throws {
        let screen = try XCTUnwrap(NSScreen.main)
        let coordinator = try makeCoordinator()
        defer { coordinator.dismissAllInOneForTesting() }

        let mockCandidate = WindowInfo(
            id: 777_123,
            title: "Mock Snappable Window",
            appName: "MockApp",
            frame: CGRect(x: 80, y: 80, width: 320, height: 220),
            isOnScreen: true
        )
        coordinator.snapshotWindowSnapCandidates = { [mockCandidate] }

        let displayImage = makeImage(width: Int(screen.frame.width), height: Int(screen.frame.height))
        let toolbar = try XCTUnwrap(coordinator.showAllInOneToolbarForTesting(
            selectionRect: initialRect,
            screen: screen,
            frozenImage: displayImage
        ))

        toolbar.onArea?(initialRect)

        let overlays = coordinator.overlayWindowsForTesting
        XCTAssertEqual(overlays.count, NSScreen.screens.count)
        for overlay in overlays {
            XCTAssertTrue(
                overlay.windowSnapCandidatesForTesting.contains(where: { $0.id == mockCandidate.id }),
                "Replacement selection overlay must receive filtered window snap candidates after Change Area"
            )
            overlay.onCancelled?()
        }
    }
}
