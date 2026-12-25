import AppKit
import CameraKit
import CaptureKit
import RecordingKit
import SharedKit
import XCTest
@testable import Capso

@MainActor
final class PhaseCRecordingCountdownTests: XCTestCase {
    private func makeSettings(suitePrefix: String = "PhaseCRecordingCountdownTests") throws -> AppSettings {
        let suite = "\(suitePrefix).\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { UserDefaults.standard.removePersistentDomain(forName: suite) }
        let settings = AppSettings(defaults: defaults)
        settings.playShutterSound = false
        settings.screenshotShowPreview = false
        settings.screenshotAutoSave = false
        settings.selfTimerPlayTickSound = false
        settings.selfTimerDurationSeconds = 5
        settings.hideDesktopIconsWhileRecording = false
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
        context.setFillColor(CGColor(gray: 0.25, alpha: 1))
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

    func testRecordingCountdownReusesBorderInPlaceDrawsOutsideSelectionAndClosesOnCancelOrPreflightFailure() throws {
        let screen = try XCTUnwrap(NSScreen.main)
        let settings = try makeSettings()
        settings.showCountdown = true

        let coordinator = RecordingCoordinator(settings: settings)
        coordinator.preflightLowDiskConfirmationForTesting = { true }
        coordinator.preflightKeyPressPermissionForTesting = { .continueWithoutOverlay }
        defer { coordinator.cancelPendingRecordingFlowForTesting() }

        let viewRect = CGRect(x: 100, y: 120, width: 420, height: 280)
        coordinator.startRecordingFlow(withSelectedArea: viewRect, screen: screen)

        let stagingBorder = try XCTUnwrap(coordinator.selectionBorderWindowForTesting)
        let expectedGlobalRect = CGRect(
            x: screen.frame.origin.x + viewRect.origin.x,
            y: screen.frame.origin.y + viewRect.origin.y,
            width: viewRect.width,
            height: viewRect.height
        )
        XCTAssertEqual(stagingBorder.presentation, .liveInteractive(selectionRect: expectedGlobalRect))
        XCTAssertEqual(stagingBorder.sharingType, .none)

        let request = RecordingRequest(
            profile: settings.recordingProfile(for: .mp4),
            completion: .preview,
            cameraEnabled: false,
            cameraDeviceID: nil,
            micEnabled: false,
            microphoneDeviceID: nil,
            systemAudioEnabled: false
        )
        coordinator.startRecordingForTesting(request)

        let countdownBorder = try XCTUnwrap(coordinator.selectionBorderWindowForTesting)
        XCTAssertTrue(stagingBorder === countdownBorder, "Recording countdown must reuse StageSelectionFrameWindow in place")
        XCTAssertTrue(countdownBorder.isVisible)
        XCTAssertTrue(countdownBorder.ignoresMouseEvents)
        XCTAssertEqual(countdownBorder.sharingType, .none)
        XCTAssertEqual(countdownBorder.level, OverlayWindowLevel.recordingBorder)
        XCTAssertGreaterThan(countdownBorder.level.rawValue, CameraPiPWindow.presentationWindowLevel.rawValue)
        XCTAssertLessThan(countdownBorder.level.rawValue, OverlayWindowLevel.countdownHUD.rawValue)
        XCTAssertEqual(countdownBorder.presentation, .countdownPassive(selectionRect: expectedGlobalRect))

        // Verify countdown stroke geometry sits strictly outside `expectedGlobalRect`.
        let halfStroke = StageSelectionFrameWindow.countdownLineWidth / 2
        let strokeGlobal = countdownBorder.strokeRectForTesting.offsetBy(
            dx: countdownBorder.frame.origin.x,
            dy: countdownBorder.frame.origin.y
        )
        let strokeInnerEdge = strokeGlobal.insetBy(dx: halfStroke, dy: halfStroke)
        XCTAssertEqual(strokeInnerEdge.minX, expectedGlobalRect.minX, accuracy: 0.5)
        XCTAssertEqual(strokeInnerEdge.minY, expectedGlobalRect.minY, accuracy: 0.5)
        XCTAssertEqual(strokeInnerEdge.maxX, expectedGlobalRect.maxX, accuracy: 0.5)
        XCTAssertEqual(strokeInnerEdge.maxY, expectedGlobalRect.maxY, accuracy: 0.5)

        coordinator.cancelPendingRecordingFlowForTesting()
        XCTAssertNil(coordinator.selectionBorderWindowForTesting)

        // Preflight rejection must also tear down the retained selection border cleanly.
        coordinator.preflightLowDiskConfirmationForTesting = { false }
        coordinator.startRecordingFlow(withSelectedArea: viewRect, screen: screen)
        XCTAssertNotNil(coordinator.selectionBorderWindowForTesting)
        coordinator.startRecordingForTesting(request)
        XCTAssertNil(coordinator.selectionBorderWindowForTesting)
    }

    func testRecordingStartupAtomicallySwapsCountdownBorderToRecordingBorderAndCleansUpOnThrow() async throws {
        let screen = try XCTUnwrap(NSScreen.main)
        let settings = try makeSettings()
        settings.showCountdown = false

        let coordinator = RecordingCoordinator(settings: settings)
        coordinator.preflightLowDiskConfirmationForTesting = { true }
        coordinator.preflightKeyPressPermissionForTesting = { .continueWithoutOverlay }
        var didStartRecorder = false
        coordinator.startRecorderForTesting = { _, _ in
            didStartRecorder = true
        }
        defer {
            coordinator.cancelPendingRecordingFlowForTesting()
            coordinator.hideRecordingUIForTesting()
        }

        let viewRect = CGRect(x: 120, y: 140, width: 480, height: 320)
        coordinator.startRecordingFlow(withSelectedArea: viewRect, screen: screen)

        let request = RecordingRequest(
            profile: settings.recordingProfile(for: .mp4),
            completion: .preview,
            cameraEnabled: false,
            cameraDeviceID: nil,
            micEnabled: false,
            microphoneDeviceID: nil,
            systemAudioEnabled: false
        )
        coordinator.startRecordingForTesting(request)
        try await waitUntil { didStartRecorder && coordinator.recordingStartupTaskForTesting == nil }

        XCTAssertNotNil(coordinator.borderWindowForTesting)
        XCTAssertEqual(coordinator.borderWindowForTesting?.level, OverlayWindowLevel.recordingBorder)
        XCTAssertNil(coordinator.selectionBorderWindowForTesting)
        coordinator.hideRecordingUIForTesting()

        // Startup error must close both passive selection border and recording border.
        struct MockStartError: Error {}
        var didAttemptThrow = false
        coordinator.startRecorderForTesting = { _, _ in
            didAttemptThrow = true
            throw MockStartError()
        }
        coordinator.startRecordingFlow(withSelectedArea: viewRect, screen: screen)
        coordinator.startRecordingForTesting(request)
        try await waitUntil { didAttemptThrow && coordinator.recordingStartupTaskForTesting == nil }
        XCTAssertNil(coordinator.selectionBorderWindowForTesting)
        XCTAssertNil(coordinator.borderWindowForTesting)
    }

    func testInPlaceAreaWindowSwitchReusesOverlayWindowsAndPreservesPointerOverPanel() throws {
        let settings = try makeSettings()
        let coordinator = RecordingCoordinator(settings: settings)
        defer { coordinator.cancelPendingRecordingFlowForTesting() }

        coordinator.showAreaSelectionOverlayForTesting()
        let initialOverlays = coordinator.overlayWindowsForTesting
        let initialModeWindow = try XCTUnwrap(coordinator.selectionModeWindowForTesting)
        XCTAssertFalse(initialOverlays.isEmpty)
        XCTAssertEqual(initialModeWindow.level, OverlayWindowLevel.stageCanvas)
        XCTAssertEqual(initialModeWindow.sharingType, .none)

        // Simulate pointer resting over the floating mode rail before switching modes.
        initialOverlays.forEach { $0.setPointerOverPanel(true) }
        XCTAssertTrue(initialOverlays.allSatisfy(\.isPointerOverPanelForTesting))
        XCTAssertTrue(initialOverlays.allSatisfy { !$0.isCursorHiddenForTesting })

        let fakeWindow = WindowInfo(
            id: 99999,
            title: "Mock Window",
            appName: "MockApp",
            frame: CGRect(x: 100, y: 100, width: 400, height: 300),
            isOnScreen: true
        )
        coordinator.showWindowSelectionOverlayForTesting(windows: [fakeWindow])
        let windowModeOverlays = coordinator.overlayWindowsForTesting
        XCTAssertEqual(windowModeOverlays.count, initialOverlays.count)
        for (before, after) in zip(initialOverlays, windowModeOverlays) {
            XCTAssertTrue(before === after, "Area -> Window switch must reuse CaptureOverlayWindow in place")
            XCTAssertTrue(after.isPointerOverPanelForTesting)
        }
        XCTAssertTrue(coordinator.selectionModeWindowForTesting === initialModeWindow)

        coordinator.showAreaSelectionOverlayForTesting()
        let backToAreaOverlays = coordinator.overlayWindowsForTesting
        XCTAssertEqual(backToAreaOverlays.count, initialOverlays.count)
        for (before, after) in zip(initialOverlays, backToAreaOverlays) {
            XCTAssertTrue(before === after, "Window -> Area switch must reuse CaptureOverlayWindow in place")
            XCTAssertTrue(after.isPointerOverPanelForTesting)
            XCTAssertFalse(after.isCursorHiddenForTesting, "Cursor must stay visible while pointer remains over the mode rail")
        }
    }

    func testRecordingChangeAreaPreservesLiveCameraPiPAcrossModesAndYieldsEscape() throws {
        let screen = try XCTUnwrap(NSScreen.main)
        let settings = try makeSettings()
        let coordinator = RecordingCoordinator(settings: settings)
        defer { coordinator.cancelPendingRecordingFlowForTesting() }

        let initialRect = CGRect(x: 80, y: 80, width: 400, height: 300)
        coordinator.startRecordingFlow(withSelectedArea: initialRect, screen: screen)

        let pip = CameraPiPWindow(
            cameraManager: coordinator.cameraManager,
            settings: settings,
            recordingFrame: CGRect(
                x: screen.frame.origin.x + initialRect.origin.x,
                y: screen.frame.origin.y + initialRect.origin.y,
                width: initialRect.width,
                height: initialRect.height
            )
        )
        coordinator.installExcludedCameraPiPForTesting(pip)
        pip.show()

        // Change Area must keep Camera PiP alive while entering area selection,
        // and CameraPiP presentation Escape must yield while selection overlays are active.
        coordinator.triggerChangeAreaForTesting()
        XCTAssertTrue(coordinator.cameraPiPWindowForTesting === pip)
        XCTAssertNil(coordinator.toolbarWindowForTesting)
        XCTAssertFalse(coordinator.overlayWindowsForTesting.isEmpty)
        XCTAssertFalse(coordinator.shouldAllowCameraPiPPresentationEscape())

        // Selecting a new area re-mounts the toolbar with cameraEnabled synced to true
        // and updates the retained PiP frame without recreating the window.
        let updatedRect = CGRect(x: 200, y: 180, width: 520, height: 340)
        let overlay = try XCTUnwrap(coordinator.overlayWindowsForTesting.first)
        overlay.onAreaSelected?(updatedRect, screen)

        XCTAssertTrue(coordinator.cameraPiPWindowForTesting === pip)
        let toolbar = try XCTUnwrap(coordinator.toolbarWindowForTesting)
        XCTAssertTrue(toolbar.toolbarState.cameraEnabled)
        XCTAssertEqual(toolbar.level, OverlayWindowLevel.stageCanvas)
        XCTAssertEqual(toolbar.sharingType, .none)

        // Switching to Full Screen during Change Area must also preserve retained Camera PiP.
        coordinator.triggerChangeAreaForTesting()
        let fullScreenOverlay = try XCTUnwrap(coordinator.overlayWindowsForTesting.first)
        fullScreenOverlay.onShortcutAction?(.selectFullScreen)
        XCTAssertTrue(coordinator.cameraPiPWindowForTesting === pip)
        XCTAssertEqual(coordinator.toolbarWindowForTesting?.toolbarState.cameraEnabled, true)

        // Entering Change Area again and cancelling via overlay must tear down retained PiP cleanly.
        coordinator.triggerChangeAreaForTesting()
        let secondOverlay = try XCTUnwrap(coordinator.overlayWindowsForTesting.first)
        secondOverlay.onCancelled?()
        XCTAssertNil(coordinator.cameraPiPWindowForTesting)
        XCTAssertNil(coordinator.toolbarWindowForTesting)
    }

    func testRecordingToolbarInitialCameraEnabledDoesNotRetriggerOnCameraToggledAndPiPUpdateAvoidsCornerSnap() throws {
        let screen = try XCTUnwrap(NSScreen.main)
        let settings = try makeSettings()

        var toggleCount = 0
        let toolbar = RecordingToolbarWindow(
            selectionRect: CGRect(x: screen.frame.origin.x + 120, y: screen.frame.origin.y + 120, width: 400, height: 300),
            screen: screen,
            settings: settings,
            initialCameraEnabled: true,
            initialCameraDeviceID: "mock-cam",
            onRecord: { _ in },
            onCameraToggled: { _, _ in
                toggleCount += 1
                return true
            },
            onChangeArea: {},
            onCancel: {},
            onCameraSettingsChanged: {}
        )
        defer { toolbar.close() }
        toolbar.show()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertTrue(toolbar.toolbarState.cameraEnabled)
        XCTAssertEqual(toolbar.toolbarState.selectedCameraID, "mock-cam")
        XCTAssertEqual(toggleCount, 0, "Mounting toolbar with initialCameraEnabled must not fire onCameraToggled")

        // Repositioning PiP near the bottom-left edge (within 60pt corner-snap radius) must honor
        // CameraPiPPlacement rather than being hijacked by handleWindowMoved corner snapping.
        let cameraManager = CameraManager()
        let initialArea = CGRect(
            x: screen.visibleFrame.midX - 200,
            y: screen.visibleFrame.midY - 150,
            width: 400,
            height: 300
        )
        let pip = CameraPiPWindow(
            cameraManager: cameraManager,
            settings: settings,
            recordingFrame: initialArea
        )
        defer { pip.close() }
        pip.show()

        let nearCornerArea = CGRect(
            x: screen.visibleFrame.minX + 36,
            y: screen.visibleFrame.minY + 18,
            width: 220,
            height: 220
        )
        let expected = CameraPiPPlacement.frame(
            restoredFrame: nil,
            defaultSize: pip.frame.size,
            recordingFrame: nearCornerArea,
            visibleFrame: screen.visibleFrame
        )
        pip.updateRecordingFrame(nearCornerArea, reposition: true)
        XCTAssertEqual(pip.frame.origin.x, expected.origin.x, accuracy: 1.0)
        XCTAssertEqual(pip.frame.origin.y, expected.origin.y, accuracy: 1.0)
    }

    func testSelfTimerHUDUsesSharedCountdownFrameWithSharingTypeNoneAndSafeZOrder() throws {
        let screen = try XCTUnwrap(NSScreen.main)
        let hud = SelfTimerHUD()
        defer { hud.dismiss() }

        let rect = CGRect(x: 150, y: 150, width: 320, height: 220)
        hud.show(
            on: screen,
            selectionRect: rect,
            duration: 5,
            playTickSound: false,
            savedPosition: nil,
            persistPosition: { _ in },
            onComplete: {},
            onCancel: {}
        )

        let expectedGlobalRect = CGRect(
            x: screen.frame.origin.x + rect.origin.x,
            y: screen.frame.origin.y + rect.origin.y,
            width: rect.width,
            height: rect.height
        )
        let border = try XCTUnwrap(hud.borderWindowForTesting)
        XCTAssertEqual(hud.panelSharingTypeForTesting, NSWindow.SharingType.none)
        XCTAssertEqual(hud.panelLevelForTesting, OverlayWindowLevel.countdownHUD)
        XCTAssertEqual(hud.borderPanelAnimationBehaviorForTesting, NSWindow.AnimationBehavior.none)
        XCTAssertEqual(hud.borderPresentationForTesting, .countdownPassive(selectionRect: expectedGlobalRect))
        XCTAssertEqual(border.level, OverlayWindowLevel.recordingBorder)
        XCTAssertTrue(border.ignoresMouseEvents)
        XCTAssertEqual(border.sharingType, NSWindow.SharingType.none)
        XCTAssertGreaterThan(border.level.rawValue, CameraPiPWindow.presentationWindowLevel.rawValue)
        XCTAssertLessThan(border.level.rawValue, OverlayWindowLevel.countdownHUD.rawValue)
    }

    func testAllInOneSelfTimerCancelReturnsToStillStageAndRespectsModalGuard() async throws {
        let screen = try XCTUnwrap(NSScreen.main)
        let settings = try makeSettings()
        let arbiter = OverlaySessionArbiter()
        var modalBlocked = false
        arbiter.isModalBlocked = { modalBlocked }

        let capture = CaptureCoordinator(settings: settings, capturePasteboard: .withUniqueName())
        capture.overlaySessionArbiter = arbiter
        var snapshotCalls = 0
        capture.captureLiveDisplaySnapshot = { targetScreen in
            snapshotCalls += 1
            return self.makeImage(width: Int(targetScreen.frame.width), height: Int(targetScreen.frame.height))
        }
        defer {
            capture.selfTimerHUDForTesting?.dismiss()
            capture.dismissAllInOneForTesting()
            arbiter.release(arbiter.activeHandle)
        }

        let rect = CGRect(x: 120, y: 120, width: 300, height: 200)
        let initialToolbar = try XCTUnwrap(capture.showAllInOneToolbarForTesting(
            selectionRect: rect,
            screen: screen,
            frozenImage: makeImage(width: Int(screen.frame.width), height: Int(screen.frame.height))
        ))

        initialToolbar.onTimer?(rect)
        XCTAssertNil(capture.allInOneToolbarWindowForTesting)
        let hud = try XCTUnwrap(capture.selfTimerHUDForTesting)
        XCTAssertEqual(arbiter.activeKind, .capture)

        let esc = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [],
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            characters: "\u{1B}",
            charactersIgnoringModifiers: "\u{1B}",
            isARepeat: false,
            keyCode: 53
        ))
        _ = hud.handleLocalKeyEvent(esc)

        try await waitUntil { capture.allInOneToolbarWindowForTesting != nil }
        XCTAssertEqual(
            snapshotCalls,
            NSScreen.screens.count,
            "Cancelling Still-stage Self-Timer must capture fresh live snapshots across connected displays"
        )
        XCTAssertNil(capture.selfTimerHUDForTesting)
        XCTAssertEqual(arbiter.activeKind, .capture)

        // If a modal opens before the cancel fade finishes, returnToStillAfterSelfTimerCancel must NOT
        // mount freeze/toolbar over the modal and must release the arbiter cleanly.
        let secondToolbar = try XCTUnwrap(capture.allInOneToolbarWindowForTesting)
        secondToolbar.onTimer?(rect)
        let secondHUD = try XCTUnwrap(capture.selfTimerHUDForTesting)
        modalBlocked = true
        _ = secondHUD.handleLocalKeyEvent(esc)
        try await waitUntil { !capture.isCaptureSelectionActive && !arbiter.hasActiveSession }
        XCTAssertNil(capture.allInOneToolbarWindowForTesting)
        XCTAssertFalse(arbiter.hasActiveSession)
    }

    func testAllInOneOnRecordingHandsOffAtomicallyAndPreservesStillWhenModalBlocked() throws {
        let screen = try XCTUnwrap(NSScreen.main)
        let settings = try makeSettings()
        let arbiter = OverlaySessionArbiter()
        var modalBlocked = false
        arbiter.isModalBlocked = { modalBlocked }

        let capture = CaptureCoordinator(settings: settings, capturePasteboard: .withUniqueName())
        let recording = RecordingCoordinator(settings: settings)
        capture.overlaySessionArbiter = arbiter
        recording.overlaySessionArbiter = arbiter
        capture.recordingCoordinator = recording
        defer {
            capture.dismissAllInOneForTesting()
            recording.cancelPendingRecordingFlowForTesting()
            arbiter.release(arbiter.activeHandle)
        }

        let rect = CGRect(x: 100, y: 100, width: 360, height: 240)
        let toolbar = try XCTUnwrap(capture.showAllInOneToolbarForTesting(
            selectionRect: rect,
            screen: screen,
            frozenImage: makeImage(width: Int(screen.frame.width), height: Int(screen.frame.height))
        ))
        XCTAssertEqual(arbiter.activeKind, .capture)

        // When modal-blocked, Recording rejects handoff and Still staging stays intact
        // while preserving Capture's arbiter lease.
        modalBlocked = true
        toolbar.onRecording?(rect)
        XCTAssertNotNil(capture.allInOneToolbarWindowForTesting)
        XCTAssertNil(recording.toolbarWindowForTesting)
        XCTAssertEqual(arbiter.activeKind, .capture)

        // When unblocked, handoff transfers atomically from Capture to Recording.
        modalBlocked = false
        toolbar.onRecording?(rect)
        XCTAssertNil(capture.allInOneToolbarWindowForTesting)
        XCTAssertNotNil(recording.toolbarWindowForTesting)
        XCTAssertNotNil(recording.selectionBorderWindowForTesting)
        XCTAssertEqual(arbiter.activeKind, .recordingPreFlight)
    }

    func testCameraPiPApplySettingsClampsFrameToVisibleScreenAndShowToolbarPreservesInBoundsPosition() throws {
        let screen = try XCTUnwrap(NSScreen.main)
        let visible = screen.visibleFrame
        let settings = try makeSettings(suitePrefix: "PhaseCCameraPiPClamp")
        settings.cameraShape = .circle
        settings.cameraSize = .small
        settings.cameraCustomSizePt = 0

        let coordinator = RecordingCoordinator(settings: settings)
        defer { coordinator.cancelPendingRecordingFlowForTesting() }

        let initialRect = CGRect(x: 80, y: 80, width: 420, height: 300)
        coordinator.startRecordingFlow(withSelectedArea: initialRect, screen: screen)

        let pip = CameraPiPWindow(
            cameraManager: coordinator.cameraManager,
            settings: settings,
            recordingFrame: CGRect(
                x: screen.frame.origin.x + initialRect.origin.x,
                y: screen.frame.origin.y + initialRect.origin.y,
                width: initialRect.width,
                height: initialRect.height
            )
        )
        coordinator.installExcludedCameraPiPForTesting(pip)
        pip.show()

        // 1. Place small circle flush against the bottom-right visible edge, then expand to large
        // landscape and portrait via applySettings(): frame must stay clamped inside visibleFrame.
        let smallSize = CameraPiPWindow.windowSize(shape: .circle, settings: settings)
        let bottomRightOrigin = NSPoint(
            x: visible.maxX - smallSize.width - 8,
            y: visible.minY + 8
        )
        pip.setFrameOrigin(bottomRightOrigin)

        settings.cameraShape = .landscape
        settings.cameraSize = .large
        pip.applySettings()
        XCTAssertTrue(
            visible.insetBy(dx: CameraPiPPlacement.visibleMargin - 1, dy: CameraPiPPlacement.visibleMargin - 1)
                .contains(pip.frame),
            "applySettings() must clamp expanded landscape PiP inside visibleFrame (got \(pip.frame), visible \(visible))"
        )

        settings.cameraShape = .portrait
        settings.cameraSize = .large
        pip.applySettings()
        XCTAssertTrue(
            visible.insetBy(dx: CameraPiPPlacement.visibleMargin - 1, dy: CameraPiPPlacement.visibleMargin - 1)
                .contains(pip.frame),
            "applySettings() must clamp expanded portrait PiP inside visibleFrame (got \(pip.frame), visible \(visible))"
        )

        // 2. Custom in-bounds position must be preserved across Change Area / showToolbar rebuild.
        settings.cameraShape = .circle
        settings.cameraSize = .small
        pip.applySettings()
        let customOrigin = NSPoint(
            x: visible.minX + 120,
            y: visible.maxY - pip.frame.height - 90
        )
        pip.setFrameOrigin(customOrigin)
        let savedFrame = pip.frame
        XCTAssertTrue(visible.contains(savedFrame))

        coordinator.triggerChangeAreaForTesting()
        let overlay = try XCTUnwrap(coordinator.overlayWindowsForTesting.first)
        overlay.onAreaSelected?(CGRect(x: 240, y: 200, width: 460, height: 320), screen)

        XCTAssertEqual(pip.frame.origin.x, savedFrame.origin.x, accuracy: 1.0)
        XCTAssertEqual(pip.frame.origin.y, savedFrame.origin.y, accuracy: 1.0)

        // 3. Out-of-bounds PiP frame must still be repositioned back inside visibleFrame by showToolbar.
        let offscreenOrigin = NSPoint(x: visible.maxX + 400, y: visible.maxY + 400)
        pip.setFrameOrigin(offscreenOrigin)
        if !visible.contains(pip.frame) {
            coordinator.triggerChangeAreaForTesting()
            let secondOverlay = try XCTUnwrap(coordinator.overlayWindowsForTesting.first)
            secondOverlay.onAreaSelected?(CGRect(x: 180, y: 160, width: 440, height: 300), screen)
            XCTAssertTrue(visible.contains(pip.frame))
        }
    }

    func testCountdownWindowClampsToVisibleFrameNotFullScreenFrame() throws {
        let screenFrame = CGRect(x: 0, y: 0, width: 1440, height: 900)
        // Simulate 37pt top menu bar / notch, 70pt bottom Dock, and 60pt left Dock inset.
        let visibleFrame = CGRect(x: 60, y: 70, width: 1380, height: 793)
        let hudSize = CountdownView.size

        // Full-screen selection: HUD placed above selection would exceed top of screen/menu bar.
        let topClamped = CountdownWindow.targetFrame(
            forSelectionRect: CGRect(x: 0, y: 0, width: 1440, height: 900),
            screenFrame: screenFrame,
            visibleFrame: visibleFrame,
            size: hudSize
        )
        XCTAssertLessThanOrEqual(topClamped.maxY, visibleFrame.maxY - 8)
        XCTAssertGreaterThanOrEqual(topClamped.minY, visibleFrame.minY + 8)
        XCTAssertTrue(visibleFrame.contains(topClamped))

        // Bottom-left selection: HUD must clear both bottom Dock and left Dock.
        let bottomLeftClamped = CountdownWindow.targetFrame(
            forSelectionRect: CGRect(x: 0, y: 860, width: 60, height: 40),
            screenFrame: screenFrame,
            visibleFrame: visibleFrame,
            size: hudSize
        )
        XCTAssertGreaterThanOrEqual(bottomLeftClamped.minX, visibleFrame.minX + 8)
        XCTAssertGreaterThanOrEqual(bottomLeftClamped.minY, visibleFrame.minY + 8)
        XCTAssertTrue(visibleFrame.contains(bottomLeftClamped))

        // Right-edge selection: HUD must stay inside right visible edge.
        let rightClamped = CountdownWindow.targetFrame(
            forSelectionRect: CGRect(x: 1390, y: 400, width: 50, height: 100),
            screenFrame: screenFrame,
            visibleFrame: visibleFrame,
            size: hudSize
        )
        XCTAssertLessThanOrEqual(rightClamped.maxX, visibleFrame.maxX - 8)
        XCTAssertTrue(visibleFrame.contains(rightClamped))

        // Live CountdownWindow instantiation on NSScreen.main stays strictly within screen.visibleFrame.
        let screen = try XCTUnwrap(NSScreen.main)
        let countdown = CountdownWindow(
            selectionRect: CGRect(origin: .zero, size: screen.frame.size),
            screen: screen
        )
        defer { countdown.cancel() }
        XCTAssertTrue(screen.visibleFrame.contains(countdown.frame))
    }
}
