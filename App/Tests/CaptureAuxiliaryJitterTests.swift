import AppKit
import CaptureKit
import RecordingKit
import SharedKit
import XCTest

@testable import Capso

@MainActor
final class CaptureAuxiliaryJitterTests: XCTestCase {
    // MARK: - C4: PinnedScreenshotWindow & Controller

    func testPinnedScreenshotLayoutDividesRetinaPixelsAndHonorsAnchorRect() {
        let visibleFrame = CGRect(x: 0, y: 50, width: 1440, height: 825)
        let anchorRect = CGRect(x: 120, y: 210, width: 400, height: 300)

        let layout = PinnedScreenshotWindow.computeInitialLayout(
            imagePixelSize: CGSize(width: 800, height: 600),
            backingScaleFactor: 2.0,
            anchorRect: anchorRect,
            visibleFrame: visibleFrame
        )

        XCTAssertEqual(layout.frame.width, 400, accuracy: 0.01)
        XCTAssertEqual(layout.frame.height, 300, accuracy: 0.01)
        XCTAssertEqual(layout.frame.origin.x, 120, accuracy: 0.01)
        XCTAssertEqual(layout.frame.origin.y, 210, accuracy: 0.01)
        XCTAssertEqual(layout.baseDisplayWidth, 400, accuracy: 0.01)
        XCTAssertEqual(layout.minWidth, 100, accuracy: 0.01)
    }

    func testPinnedScreenshotLayoutClampsAnchorIntoVisibleFrame() {
        let visibleFrame = CGRect(x: 0, y: 50, width: 1440, height: 825)
        let offscreenAnchor = CGRect(x: -80, y: 10, width: 400, height: 300)

        let layout = PinnedScreenshotWindow.computeInitialLayout(
            imagePixelSize: CGSize(width: 800, height: 600),
            backingScaleFactor: 2.0,
            anchorRect: offscreenAnchor,
            visibleFrame: visibleFrame
        )

        XCTAssertEqual(layout.frame.minX, visibleFrame.minX, accuracy: 0.01)
        XCTAssertEqual(layout.frame.minY, visibleFrame.minY, accuracy: 0.01)
        XCTAssertTrue(visibleFrame.contains(layout.frame))
    }

    func testPinnedScreenshotLayoutCentersWhenAnchorIsNil() {
        let visibleFrame = CGRect(x: 0, y: 50, width: 1440, height: 825)

        let layout = PinnedScreenshotWindow.computeInitialLayout(
            imagePixelSize: CGSize(width: 800, height: 600),
            backingScaleFactor: 2.0,
            anchorRect: nil,
            visibleFrame: visibleFrame
        )

        XCTAssertEqual(layout.frame.midX, visibleFrame.midX, accuracy: 0.01)
        XCTAssertEqual(layout.frame.midY, visibleFrame.midY, accuracy: 0.01)
    }

    func testPinnedScreenshotSmallImageZoomDoesNotJumpTo160() throws {
        let screen = try XCTUnwrap(NSScreen.main ?? NSScreen.screens.first)
        let scale = max(screen.backingScaleFactor, 1.0)
        // Create an image whose logical point size is 120x90 (between 100 and 160).
        let image = try makeImage(
            width: Int(120 * scale),
            height: Int(90 * scale)
        )
        let anchor = CGRect(
            x: screen.visibleFrame.minX + 100,
            y: screen.visibleFrame.minY + 100,
            width: 120,
            height: 90
        )

        let window = PinnedScreenshotWindow(
            image: image,
            anchorRect: anchor,
            activatesApp: false,
            onCopy: {},
            onSave: {},
            onDidClose: { _ in }
        )
        defer { window.close() }

        XCTAssertEqual(window.animationBehavior, .none)
        XCTAssertEqual(window.frame.width, 120, accuracy: 1.0)
        XCTAssertEqual(window.baseDisplayWidth, 120, accuracy: 1.0)

        var reportedPercent: Int?
        window.onScaleChanged = { reportedPercent = $0 }

        window.adjustScale(by: 1.1, animate: false)

        // Previously this jumped to 160pt (+33%) because of hardcoded 160 clamp.
        XCTAssertEqual(window.frame.width, 132, accuracy: 1.5)
        XCTAssertEqual(reportedPercent, 110)

        // Shrinking smoothly reaches minWidth (100pt) without jumping upward.
        window.adjustScale(by: 0.5, animate: false)
        XCTAssertEqual(window.frame.width, 100, accuracy: 1.5)
    }

    func testPinnedScreenshotAnimatedZoomNotifiesChromeSynchronously() throws {
        let image = try makeImage(width: 400, height: 300)
        let window = PinnedScreenshotWindow(
            image: image,
            anchorRect: nil,
            activatesApp: false,
            onCopy: {},
            onSave: {},
            onDidClose: { _ in }
        )
        let chrome = PinnedScreenshotChromeWindow(frame: window.frame, activatesApp: false)
        defer {
            chrome.close()
            window.close()
        }

        XCTAssertEqual(chrome.animationBehavior, .none)

        var animatedTargetFrame: CGRect?
        window.onAnimateFrame = { target in
            animatedTargetFrame = target
            chrome.sync(to: target, animated: true)
        }

        let initialWidth = window.frame.width
        window.adjustScale(by: 1.1, animate: true)

        let target = try XCTUnwrap(animatedTargetFrame)
        XCTAssertEqual(target.width, initialWidth * 1.1, accuracy: 1.0)
    }

    // MARK: - C6: ScrollCaptureOverlay

    func testScrollCaptureControlsResizesAndStaysCenteredOnStateChange() throws {
        let screen = try XCTUnwrap(NSScreen.main ?? NSScreen.screens.first)
        let overlay = ScrollCaptureOverlay()
        defer { overlay.close() }

        let selection = CGRect(x: 200, y: 200, width: 500, height: 320)
        overlay.show(selectionRect: selection, screen: screen)

        let startFrame = try XCTUnwrap(overlay.controlsFrameForTesting)
        let screenSelectionMidX = screen.frame.origin.x + selection.midX

        // Initial frame should fit Start Capture tightly (not hardcoded 300pt) and stay centered.
        XCTAssertNotEqual(startFrame.width, 300)
        XCTAssertEqual(startFrame.midX, screenSelectionMidX, accuracy: 1.5)

        overlay.setCapturing(true)

        let doneFrame = try XCTUnwrap(overlay.controlsFrameForTesting)
        // Switching "Start Capture" -> "Done" shrinks the controls window and keeps it centered.
        XCTAssertLessThan(doneFrame.width, startFrame.width)
        XCTAssertEqual(doneFrame.midX, screenSelectionMidX, accuracy: 1.5)
        XCTAssertEqual(doneFrame.origin.y, startFrame.origin.y, accuracy: 1.0)

        // Border stroke rect must not overlap inside selectionRect.
        let borderFrame = try XCTUnwrap(overlay.borderFrameForTesting)
        let strokeRect = try XCTUnwrap(overlay.borderStrokeRectForTesting)
        let halfStroke = ScrollCaptureBorderView.strokeLineWidth / 2
        let innerEdgeInScreen = strokeRect
            .insetBy(dx: halfStroke, dy: halfStroke)
            .offsetBy(dx: borderFrame.minX, dy: borderFrame.minY)
        let expectedScreenSelection = selection.offsetBy(dx: screen.frame.origin.x, dy: screen.frame.origin.y)
        XCTAssertEqual(innerEdgeInScreen.minX, expectedScreenSelection.minX, accuracy: 0.01)
        XCTAssertEqual(innerEdgeInScreen.minY, expectedScreenSelection.minY, accuracy: 0.01)
        XCTAssertEqual(innerEdgeInScreen.width, expectedScreenSelection.width, accuracy: 0.01)
        XCTAssertEqual(innerEdgeInScreen.height, expectedScreenSelection.height, accuracy: 0.01)
    }

    // MARK: - C6: SelfTimerHUD

    func testSelfTimerHUDUsesNoWindowAnimationBehavior() throws {
        let screen = try XCTUnwrap(NSScreen.main ?? NSScreen.screens.first)
        let hud = SelfTimerHUD()
        defer { hud.dismiss() }

        hud.show(
            on: screen,
            selectionRect: CGRect(x: 100, y: 100, width: 200, height: 150),
            duration: 5,
            playTickSound: false,
            savedPosition: nil,
            persistPosition: { _ in },
            onComplete: {},
            onCancel: {}
        )

        XCTAssertEqual(hud.panelAnimationBehaviorForTesting, NSWindow.AnimationBehavior.none)
        XCTAssertEqual(hud.borderPanelAnimationBehaviorForTesting, NSWindow.AnimationBehavior.none)
    }

    // MARK: - C6: DesktopIconsCover

    func testDesktopIconsCoverKeepsAlphaZeroWhenWallpaperIsNil() async {
        let cover = DesktopIconsCover(wallpaperProvider: { screens in
            screens.map { _ in nil }
        })
        defer { cover.setHiddenForRecording(false) }

        await cover.setHiddenForRecordingAndWait(true)

        XCTAssertFalse(cover.windowsForTesting.isEmpty)
        for window in cover.windowsForTesting {
            XCTAssertEqual(window.alphaValue, 0, accuracy: 0.001)
        }
    }

    func testDesktopIconsCoverPreservesOldWindowsUntilReplacementWallpaperIsReady() async throws {
        let firstImage = try makeImage(width: 64, height: 64)
        let secondImage = try makeImage(width: 64, height: 64)

        var callCount = 0
        var resumeSecondCapture: CheckedContinuation<Void, Never>?

        let cover = DesktopIconsCover(wallpaperProvider: { screens in
            callCount += 1
            if callCount == 1 {
                return screens.map { _ in firstImage }
            }
            await withCheckedContinuation { continuation in
                resumeSecondCapture = continuation
            }
            return screens.map { _ in secondImage }
        })
        defer { cover.setHiddenForRecording(false) }

        await cover.setHiddenForRecordingAndWait(true)

        let initialWindows = cover.windowsForTesting
        XCTAssertFalse(initialWindows.isEmpty)
        XCTAssertTrue(initialWindows.allSatisfy { $0.alphaValue == 1 && $0.isVisible })

        let rebuildTask = try XCTUnwrap(cover.rebuildWindowsNowForTesting())
        // Yield so rebuild starts and suspends inside wallpaperProvider.
        await Task.yield()
        try await Task.sleep(for: .milliseconds(20))

        // Old windows MUST remain visible while replacement wallpapers are being captured.
        XCTAssertEqual(cover.windowsForTesting, initialWindows)
        XCTAssertTrue(initialWindows.allSatisfy { $0.isVisible && $0.alphaValue == 1 })

        // Release second wallpaper capture and verify atomic swap.
        resumeSecondCapture?.resume()
        await rebuildTask.value

        let replacementWindows = cover.windowsForTesting
        XCTAssertEqual(replacementWindows.count, initialWindows.count)
        XCTAssertNotEqual(replacementWindows, initialWindows)
        XCTAssertTrue(replacementWindows.allSatisfy { $0.alphaValue == 1 && $0.isVisible })
        XCTAssertTrue(initialWindows.allSatisfy { !$0.isVisible })
    }

    func testRecordingFlowGuardedWhileAwaitingDesktopIconsCoverAndRestoredOnFailure() async throws {
        let suiteName = "CaptureAuxiliaryJitterTests.\(UUID().uuidString)"
        let screen = try XCTUnwrap(NSScreen.main ?? NSScreen.screens.first)
        let settings = AppSettings(defaults: try XCTUnwrap(UserDefaults(suiteName: suiteName)))
        settings.hideDesktopIconsWhileRecording = true
        settings.showCountdown = false
        settings.warnAboutLowDiskSpace = false
        settings.showKeyPressesWhileRecording = false
        settings.highlightClicks = false

        var resumeWallpaperCapture: CheckedContinuation<Void, Never>?
        let cover = DesktopIconsCover(wallpaperProvider: { screens in
            await withCheckedContinuation { continuation in
                resumeWallpaperCapture = continuation
            }
            return screens.map { _ in nil }
        })

        let coordinator = RecordingCoordinator(settings: settings)
        coordinator.desktopIconsCover = cover
        defer {
            resumeWallpaperCapture?.resume()
            coordinator.cancelPendingRecordingFlowForTesting()
            coordinator.hideRecordingUIForTesting()
            cover.setHiddenForRecording(false)
            UserDefaults.standard.removePersistentDomain(forName: suiteName)
        }

        var recorderStartCount = 0
        coordinator.startRecorderForTesting = { _, _ in
            recorderStartCount += 1
            throw RecordingError.writerFailedToStart
        }

        let rect = CGRect(x: 80, y: 80, width: 320, height: 240)
        coordinator.startRecordingFlow(withSelectedArea: rect, screen: screen)
        XCTAssertFalse(coordinator.canStartRecordingFlow)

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

        // Immediately after dismissing the toolbar and before the Task even yields,
        // startup must already be marked pending so a second shortcut cannot open a setup flow.
        XCTAssertTrue(coordinator.isStartingRecording)
        XCTAssertEqual(coordinator.recorder.state, .idle)
        XCTAssertFalse(coordinator.canStartRecordingFlow)

        let startupTask = try XCTUnwrap(coordinator.recordingStartupTaskForTesting)
        for _ in 0..<20 where resumeWallpaperCapture == nil {
            await Task.yield()
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertNotNil(resumeWallpaperCapture)

        // While suspended awaiting wallpaper capture, duplicate flow starts must be rejected.
        XCTAssertTrue(coordinator.isStartingRecording)
        XCTAssertFalse(coordinator.canStartRecordingFlow)
        coordinator.startRecordingFlow(withSelectedArea: rect, screen: screen)
        XCTAssertFalse(NSApp.windows.contains { $0 is RecordingToolbarWindow && $0.isVisible })

        let continuation = resumeWallpaperCapture
        resumeWallpaperCapture = nil
        continuation?.resume()
        await startupTask.value

        XCTAssertEqual(recorderStartCount, 1)
        XCTAssertFalse(coordinator.isStartingRecording)
        XCTAssertTrue(coordinator.canStartRecordingFlow)
        XCTAssertFalse(cover.areIconsHidden)
    }

    func testCancellingPendingRecordingStartupRestoresFlowGuardWithoutStartingRecorder() async throws {
        let suiteName = "CaptureAuxiliaryJitterTests.\(UUID().uuidString)"
        let screen = try XCTUnwrap(NSScreen.main ?? NSScreen.screens.first)
        let settings = AppSettings(defaults: try XCTUnwrap(UserDefaults(suiteName: suiteName)))
        settings.hideDesktopIconsWhileRecording = true
        settings.showCountdown = false
        settings.warnAboutLowDiskSpace = false
        settings.showKeyPressesWhileRecording = false
        settings.highlightClicks = false

        var resumeWallpaperCapture: CheckedContinuation<Void, Never>?
        let cover = DesktopIconsCover(wallpaperProvider: { screens in
            await withCheckedContinuation { continuation in
                resumeWallpaperCapture = continuation
            }
            return screens.map { _ in nil }
        })

        let coordinator = RecordingCoordinator(settings: settings)
        coordinator.desktopIconsCover = cover
        defer {
            resumeWallpaperCapture?.resume()
            coordinator.cancelPendingRecordingFlowForTesting()
            coordinator.hideRecordingUIForTesting()
            cover.setHiddenForRecording(false)
            UserDefaults.standard.removePersistentDomain(forName: suiteName)
        }

        var recorderStartCount = 0
        coordinator.startRecorderForTesting = { _, _ in
            recorderStartCount += 1
        }

        let rect = CGRect(x: 80, y: 80, width: 320, height: 240)
        coordinator.startRecordingFlow(withSelectedArea: rect, screen: screen)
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

        let startupTask = try XCTUnwrap(coordinator.recordingStartupTaskForTesting)
        for _ in 0..<20 where resumeWallpaperCapture == nil {
            await Task.yield()
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertNotNil(resumeWallpaperCapture)
        XCTAssertFalse(coordinator.canStartRecordingFlow)

        // Cancel while wallpaper capture is still pending.
        coordinator.cancelPendingRecordingFlowForTesting()

        let continuation = resumeWallpaperCapture
        resumeWallpaperCapture = nil
        continuation?.resume()
        await startupTask.value

        XCTAssertEqual(recorderStartCount, 0)
        XCTAssertFalse(coordinator.isStartingRecording)
        XCTAssertTrue(coordinator.canStartRecordingFlow)
        XCTAssertFalse(cover.areIconsHidden)
    }

    func testRecordingStartupClearsPendingFlagOnCompletion() async throws {
        let suiteName = "CaptureAuxiliaryJitterTests.\(UUID().uuidString)"
        let screen = try XCTUnwrap(NSScreen.main ?? NSScreen.screens.first)
        let settings = AppSettings(defaults: try XCTUnwrap(UserDefaults(suiteName: suiteName)))
        settings.hideDesktopIconsWhileRecording = true
        settings.showCountdown = false
        settings.warnAboutLowDiskSpace = false
        settings.showKeyPressesWhileRecording = false
        settings.highlightClicks = false

        var resumeWallpaperCapture: CheckedContinuation<Void, Never>?
        let cover = DesktopIconsCover(wallpaperProvider: { screens in
            await withCheckedContinuation { continuation in
                resumeWallpaperCapture = continuation
            }
            return screens.map { _ in nil }
        })

        let coordinator = RecordingCoordinator(settings: settings)
        coordinator.desktopIconsCover = cover
        defer {
            resumeWallpaperCapture?.resume()
            coordinator.cancelPendingRecordingFlowForTesting()
            coordinator.hideRecordingUIForTesting()
            cover.setHiddenForRecording(false)
            UserDefaults.standard.removePersistentDomain(forName: suiteName)
        }

        var recorderStartCount = 0
        coordinator.startRecorderForTesting = { _, _ in
            recorderStartCount += 1
        }

        let rect = CGRect(x: 80, y: 80, width: 320, height: 240)
        coordinator.startRecordingFlow(withSelectedArea: rect, screen: screen)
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

        let startupTask = try XCTUnwrap(coordinator.recordingStartupTaskForTesting)
        for _ in 0..<20 where resumeWallpaperCapture == nil {
            await Task.yield()
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertNotNil(resumeWallpaperCapture)
        XCTAssertTrue(coordinator.isStartingRecording)
        XCTAssertFalse(coordinator.canStartRecordingFlow)

        let continuation = resumeWallpaperCapture
        resumeWallpaperCapture = nil
        continuation?.resume()
        await startupTask.value

        XCTAssertEqual(recorderStartCount, 1)
        XCTAssertFalse(coordinator.isStartingRecording)
        XCTAssertTrue(coordinator.canStartRecordingFlow)
    }

    // MARK: - Helpers

    private func makeImage(width: Int, height: Int) throws -> CGImage {
        let context = try XCTUnwrap(CGContext(
            data: nil,
            width: max(1, width),
            height: max(1, height),
            bitsPerComponent: 8,
            bytesPerRow: max(1, width) * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        return try XCTUnwrap(context.makeImage())
    }
}
