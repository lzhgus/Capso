import AppKit
import CaptureKit
import HistoryKit
import os
import SharedKit
import SwiftUI
import XCTest
@testable import Capso

@MainActor
final class QuickAccessWindowPresentationTests: XCTestCase {
    func testLargeCaptureUsesBoundedThumbnailAndPreservesOriginalImage() throws {
        let original = try makeImage(width: 4096, height: 2048)
        let (window, suiteName) = try makeWindow(autoClose: false, image: original)
        defer { UserDefaults.standard.removePersistentDomain(forName: suiteName) }
        let view = try XCTUnwrap(window.contentView as? NSHostingView<QuickAccessView>).rootView
        let thumbnail = try XCTUnwrap(view.thumbnail.cgImage(forProposedRect: nil, context: nil, hints: nil))
        let scale = max(2, window.targetScreen.backingScaleFactor)
        XCTAssertLessThanOrEqual(thumbnail.width, Int(268 * scale))
        XCTAssertLessThanOrEqual(thumbnail.height, Int(142 * scale))
        XCTAssertEqual(view.captureImage.width, 4096)
        XCTAssertEqual(view.captureImage.height, 2048)
    }

    func testPanoramicAndPortraitThumbnailsCropBeforeDownsampling() throws {
        for (width, height) in [(4096, 64), (64, 4096)] {
            let original = try makeImage(width: width, height: height)
            let (window, suiteName) = try makeWindow(autoClose: false, image: original)
            defer { UserDefaults.standard.removePersistentDomain(forName: suiteName) }
            let view = try XCTUnwrap(window.contentView as? NSHostingView<QuickAccessView>).rootView
            // The display texture must match the card, rather than stretching
            // a downsampled panorama's few remaining rows to fill its height.
            XCTAssertEqual(view.thumbnail.size.width / view.thumbnail.size.height, 268.0 / 142.0, accuracy: 0.04)
            XCTAssertEqual(view.captureImage.width, width)
            XCTAssertEqual(view.captureImage.height, height)
        }
    }

    func testWindowUsesNonactivatingCrossSpaceOverlayConfiguration() throws {
        let (window, defaultsSuiteName) = try makeWindow(autoClose: false)
        defer {
            window.orderOut(nil)
            UserDefaults.standard.removePersistentDomain(forName: defaultsSuiteName)
        }

        XCTAssertTrue(window.styleMask.contains(.nonactivatingPanel))
        XCTAssertEqual(window.level, .floating)
        XCTAssertFalse(window.hidesOnDeactivate)
        XCTAssertTrue(window.collectionBehavior.contains(.canJoinAllSpaces))
        XCTAssertTrue(window.collectionBehavior.contains(.fullScreenAuxiliary))
    }

    func testShowPresentsVisibleWindowWithoutStealingFocus() throws {
        let (window, defaultsSuiteName) = try makeWindow(autoClose: false)
        let hostWindow = NSWindow(
            contentRect: NSRect(x: 100, y: 100, width: 200, height: 120),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        hostWindow.isReleasedWhenClosed = false
        defer {
            window.orderOut(nil)
            hostWindow.orderOut(nil)
            UserDefaults.standard.removePersistentDomain(forName: defaultsSuiteName)
        }

        hostWindow.makeKeyAndOrderFront(nil)
        let hostWasKey = hostWindow.isKeyWindow

        window.show()
        settleRunLoop(for: 0.4)

        XCTAssertTrue(window.isVisible)
        XCTAssertTrue(window.canBecomeKey)
        XCTAssertFalse(window.isKeyWindow, "Quick Access must not steal keyboard focus when appearing")
        if hostWasKey {
            XCTAssertTrue(hostWindow.isKeyWindow, "Existing key window should keep focus")
        }

        // Explicit focus (e.g. clicking the card) still allows key status for shortcuts.
        window.makeKey()
        XCTAssertTrue(window.isKeyWindow)
        settleRunLoop(for: 0.3)
        XCTAssertTrue(window.isVisible)
    }

    func testShowFromSourceFrameDoesNotStealFocus() throws {
        let (window, defaultsSuiteName) = try makeWindow(autoClose: false)
        defer {
            window.orderOut(nil)
            UserDefaults.standard.removePersistentDomain(forName: defaultsSuiteName)
        }

        window.show(from: NSRect(x: 100, y: 100, width: 400, height: 300))
        settleRunLoop(for: 0.7)

        XCTAssertTrue(window.isVisible)
        XCTAssertTrue(window.canBecomeKey)
        XCTAssertFalse(window.isKeyWindow, "Animated Quick Access entrance must not steal keyboard focus")
    }

    func testFollowingWaitsForEntranceAndSavePanel() throws {
        let (window, defaultsSuiteName) = try makeWindow(autoClose: false)
        defer {
            window.orderOut(nil)
            UserDefaults.standard.removePersistentDomain(forName: defaultsSuiteName)
        }

        window.show()
        XCTAssertFalse(window.canFollowPointer)
        settleRunLoop(for: 0.6)
        XCTAssertTrue(window.canFollowPointer)

        window.suspendAutoDismiss()
        XCTAssertFalse(window.canFollowPointer)
        window.resumeAutoDismiss()
        XCTAssertTrue(window.canFollowPointer)

        window.orderOut(nil)
        XCTAssertFalse(window.canFollowPointer)
    }

    func testNewQuickAccessStartsOnPointerDisplayWhenEnabled() throws {
        let screens = NSScreen.screens
        try XCTSkipUnless(screens.count >= 2, "Requires two displays.")
        let source = screens[0]
        let destination = screens[1]
        let suiteName = "QuickAccessDisplayTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        let settings = AppSettings(defaults: defaults)
        var pointer = NSPoint(x: destination.frame.midX, y: destination.frame.midY)
        let coordinator = CaptureCoordinator(settings: settings, pointerLocation: { pointer })
        defer {
            coordinator.closeAllQuickAccess()
            settleRunLoop(for: 0.4)
            defaults.removePersistentDomain(forName: suiteName)
        }

        let result = CaptureResult(
            image: try makeImage(),
            mode: .area,
            captureRect: CGRect(x: 100, y: 100, width: 640, height: 480),
            displayID: source.displayID
        )
        let animationSourceFrame = source.frame.insetBy(dx: source.frame.width / 4, dy: source.frame.height / 4)
        let stationary = coordinator.showQuickAccess(
            for: result, entryID: UUID(), autoUpload: false, animationSourceFrame: animationSourceFrame
        )
        XCTAssertEqual(stationary.targetScreen.displayID, source.displayID)
        coordinator.closeAllQuickAccess()

        settings.quickAccessFollowsPointer = true
        let following = coordinator.showQuickAccess(
            for: result, entryID: UUID(), autoUpload: false, animationSourceFrame: animationSourceFrame
        )
        XCTAssertEqual(following.targetScreen.displayID, destination.displayID)
        XCTAssertTrue(following.isVisible)
        XCTAssertTrue(destination.frame.contains(following.frame))
        coordinator.closeAllQuickAccess()

        pointer.x = try XCTUnwrap(screens.map(\.frame.minX).min()) - 1
        let fallback = coordinator.showQuickAccess(
            for: result, entryID: UUID(), autoUpload: false, animationSourceFrame: animationSourceFrame
        )
        XCTAssertEqual(fallback.targetScreen.displayID, source.displayID)
    }

    func testQuickAccessStackFollowsPointerBetweenDisplays() throws {
        let screens = NSScreen.screens
        try XCTSkipUnless(screens.count >= 2, "Requires two displays.")
        let source = screens[0]
        let destination = screens[1]
        let suiteName = "QuickAccessDisplayTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        let settings = AppSettings(defaults: defaults)
        settings.quickAccessAutoClose = false

        var pointer = NSPoint(x: source.frame.midX, y: source.frame.midY)
        let coordinator = CaptureCoordinator(settings: settings, pointerLocation: { pointer })
        defer {
            coordinator.closeAllQuickAccess()
            settleRunLoop(for: 0.4)
            defaults.removePersistentDomain(forName: suiteName)
        }

        let result = CaptureResult(
            image: try makeImage(),
            mode: .area,
            captureRect: CGRect(x: 100, y: 100, width: 640, height: 480),
            displayID: source.displayID
        )
        let first = coordinator.showQuickAccess(for: result, entryID: UUID(), autoUpload: false)
        let second = coordinator.showQuickAccess(for: result, entryID: UUID(), autoUpload: false)
        pointer = NSPoint(x: destination.frame.midX, y: destination.frame.midY)
        settleRunLoop(for: 0.7)
        XCTAssertEqual(first.targetScreen.displayID, source.displayID)
        XCTAssertEqual(second.targetScreen.displayID, source.displayID)

        settings.quickAccessFollowsPointer = true
        settleRunLoop(for: 0.7)
        XCTAssertEqual(first.targetScreen.displayID, destination.displayID)
        XCTAssertEqual(second.targetScreen.displayID, destination.displayID)
        XCTAssertTrue(destination.frame.contains(first.frame.origin))
        XCTAssertTrue(destination.frame.contains(second.frame.origin))
        XCTAssertLessThan(first.frame.minY, second.frame.minY)

        pointer = NSPoint(x: source.frame.midX, y: source.frame.midY)
        settleRunLoop(for: 0.7)
        XCTAssertEqual(first.targetScreen.displayID, source.displayID)
        XCTAssertEqual(second.targetScreen.displayID, source.displayID)

        settings.quickAccessFollowsPointer = false
        pointer = NSPoint(x: destination.frame.midX, y: destination.frame.midY)
        settleRunLoop(for: 0.7)
        XCTAssertEqual(first.targetScreen.displayID, source.displayID)
        XCTAssertEqual(second.targetScreen.displayID, source.displayID)
    }

    func testAutoCloseCallbackFiresOnlyAfterConfiguredInterval() throws {
        let (window, defaultsSuiteName) = try makeWindow(autoClose: true, interval: 1)
        defer {
            window.orderOut(nil)
            UserDefaults.standard.removePersistentDomain(forName: defaultsSuiteName)
        }
        var closeCount = 0
        window.onClose = { closeCount += 1 }

        window.show()
        settleRunLoop(for: 0.4)

        XCTAssertTrue(window.isVisible)
        XCTAssertEqual(closeCount, 0)

        settleRunLoop(for: 0.8)

        XCTAssertEqual(closeCount, 1)
    }

    func testSuspendedAutoDismissWaitsUntilSaveAsReturns() throws {
        let (window, defaultsSuiteName) = try makeWindow(autoClose: true, interval: 1)
        defer {
            window.orderOut(nil)
            UserDefaults.standard.removePersistentDomain(forName: defaultsSuiteName)
        }
        var closeCount = 0
        window.onClose = { closeCount += 1 }
        window.pointerLocation = { NSPoint(x: -10_000, y: -10_000) }

        window.show()
        settleRunLoop(for: 0.4)
        window.suspendAutoDismiss()
        settleRunLoop(for: 1.2)

        XCTAssertEqual(closeCount, 0)
        XCTAssertTrue(window.isVisible)

        window.resumeAutoDismiss()
        settleRunLoop(for: 1.2)
        XCTAssertEqual(closeCount, 1)
    }

    func testResumeAutoDismissWaitsWhilePointerIsOverTheCard() throws {
        let (window, defaultsSuiteName) = try makeWindow(autoClose: true, interval: 1)
        defer {
            window.orderOut(nil)
            UserDefaults.standard.removePersistentDomain(forName: defaultsSuiteName)
        }
        var closeCount = 0
        window.onClose = { closeCount += 1 }

        window.show()
        settleRunLoop(for: 0.4)
        window.suspendAutoDismiss()
        window.pointerLocation = { [unowned window] in NSPoint(x: window.frame.midX, y: window.frame.midY) }
        window.resumeAutoDismiss()
        settleRunLoop(for: 1.2)

        XCTAssertEqual(closeCount, 0)
        XCTAssertTrue(window.isVisible)
    }

    func testEvictionDuringEntranceStaysHiddenAndDoesNotRestartAutoClose() throws {
        let (window, defaultsSuiteName) = try makeWindow(autoClose: true, interval: 1)
        defer {
            window.orderOut(nil)
            UserDefaults.standard.removePersistentDomain(forName: defaultsSuiteName)
        }
        var closeCount = 0
        window.onClose = { closeCount += 1 }

        window.show(from: NSRect(x: 100, y: 100, width: 640, height: 480))
        window.slideOffLeftAndClose()
        settleRunLoop(for: 0.8)

        XCTAssertFalse(window.isVisible)
        settleRunLoop(for: 1.2)
        XCTAssertFalse(window.isVisible)
        XCTAssertEqual(closeCount, 0)
    }

    func testRapidCapturesKeepOnlyFiveVisibleAndDismissiblePreviews() throws {
        let suiteName = "QuickAccessWindowPresentationTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        let settings = AppSettings(defaults: defaults)
        settings.quickAccessAutoClose = false
        let coordinator = CaptureCoordinator(settings: settings)
        let result = CaptureResult(
            image: try makeImage(),
            mode: .area,
            captureRect: CGRect(x: 100, y: 100, width: 640, height: 480)
        )
        var windows: [QuickAccessWindow] = []
        defer {
            windows.forEach { $0.orderOut(nil) }
            defaults.removePersistentDomain(forName: suiteName)
        }

        for _ in 0..<6 {
            windows.append(coordinator.showQuickAccess(
                for: result,
                entryID: UUID(),
                autoUpload: false,
                animationSourceFrame: result.captureRect
            ))
        }
        settleRunLoop(for: 0.8)

        XCTAssertFalse(windows[0].isVisible)
        XCTAssertEqual(windows.filter(\.isVisible).count, 5)

        windows.forEach { $0.onClose?() }
        settleRunLoop(for: 0.8)
        XCTAssertTrue(windows.allSatisfy { !$0.isVisible })
    }

    func testCloseAllDuringEntranceStaysClosed() throws {
        let suiteName = "QuickAccessWindowPresentationTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        let settings = AppSettings(defaults: defaults)
        settings.quickAccessAutoClose = false
        let coordinator = CaptureCoordinator(settings: settings)
        defer {
            coordinator.closeAllQuickAccess()
            settleRunLoop(for: 0.4)
            defaults.removePersistentDomain(forName: suiteName)
        }
        let result = CaptureResult(
            image: try makeImage(), mode: .area,
            captureRect: CGRect(x: 100, y: 100, width: 640, height: 480)
        )
        let window = coordinator.showQuickAccess(
            for: result, entryID: UUID(), autoUpload: false,
            animationSourceFrame: result.captureRect
        )

        coordinator.closeAllQuickAccess()
        settleRunLoop(for: 0.8)
        XCTAssertFalse(window.isVisible)
        XCTAssertFalse(coordinator.hasQuickAccess)
    }

    func testReopenDuringCloseAnimationKeepsTheNewPreview() throws {
        let suiteName = "QuickAccessWindowPresentationTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        let settings = AppSettings(defaults: defaults)
        settings.quickAccessAutoClose = false
        let coordinator = CaptureCoordinator(settings: settings)
        defer {
            coordinator.closeAllQuickAccess()
            settleRunLoop(for: 0.4)
            defaults.removePersistentDomain(forName: suiteName)
        }
        let result = CaptureResult(
            image: try makeImage(), mode: .area,
            captureRect: CGRect(x: 100, y: 100, width: 640, height: 480)
        )
        let window = coordinator.showQuickAccess(
            for: result, entryID: UUID(), autoUpload: false,
            animationSourceFrame: result.captureRect
        )

        window.onClose?()
        XCTAssertTrue(coordinator.canReopenQuickAccess)
        coordinator.reopenQuickAccess()
        settleRunLoop(for: 0.8)

        XCTAssertTrue(coordinator.hasQuickAccess)
        XCTAssertFalse(window.isVisible, "The cancelled entrance must not restore the old card")
    }

    func testDragEndingAfterCloseDoesNotRestorePanelOrRestartAutoDismiss() throws {
        let (window, suiteName) = try makeWindow(autoClose: true, interval: 1)
        defer { UserDefaults.standard.removePersistentDomain(forName: suiteName) }
        window.show()
        settleRunLoop(for: 0.6)
        var closeCount = 0
        window.onClose = { closeCount += 1 }
        let hostingView = try XCTUnwrap(window.contentView as? NSHostingView<QuickAccessView>)
        hostingView.rootView.onDragStarted()
        window.close()
        hostingView.rootView.onDragEnded(false)
        hostingView.rootView.onDragEnded(true)
        settleRunLoop(for: 1.2)

        XCTAssertFalse(window.isVisible)
        XCTAssertEqual(window.alphaValue, 0)
        XCTAssertTrue(window.ignoresMouseEvents)
        XCTAssertEqual(closeCount, 0)
    }

    func testDroppedFileOutlivesTheCardThatClosesAfterTheDrop() throws {
        let fileURL = try dragFileURLAfterCardCloses { dragSource, _ in
            dragSource.onDragStarted()
            dragSource.onDragEnded(true)
        }
        defer { try? FileManager.default.removeItem(at: fileURL) }

        XCTAssertTrue(
            FileManager.default.fileExists(atPath: fileURL.path),
            "The receiving app reads the dropped file after the drag ends"
        )
    }

    func testUndroppedFileIsRemovedWhenTheCardCloses() throws {
        let fileURL = try dragFileURLAfterCardCloses { dragSource, window in
            dragSource.onDragStarted()
            dragSource.onDragEnded(false)
            window.onClose?()
        }
        defer { try? FileManager.default.removeItem(at: fileURL) }

        XCTAssertFalse(FileManager.default.fileExists(atPath: fileURL.path))
    }

    func testClosingDuringEntranceDoesNotReappearAtAnimationCompletion() throws {
        let (window, suiteName) = try makeWindow(autoClose: false)
        defer { UserDefaults.standard.removePersistentDomain(forName: suiteName) }
        window.show(from: NSRect(x: 100, y: 100, width: 800, height: 600))
        window.close()
        settleRunLoop(for: 0.7)
        XCTAssertFalse(window.isVisible)
    }

    func testCloseScalesTowardAnchoredEdgeWithoutLeavingTargetScreen() throws {
        for position in QuickAccessPosition.allCases {
            let (window, suiteName) = try makeWindow(autoClose: false, position: position)
            defer {
                window.orderOut(nil)
                UserDefaults.standard.removePersistentDomain(forName: suiteName)
            }

            window.show()
            settleRunLoop(for: 0.6)
            let startFrame = window.frame
            let screenFrame = window.targetScreen.frame
            let contentLayer = try XCTUnwrap(window.contentView?.layer)

            window.close()
            settleRunLoop(for: 0.5)

            XCTAssertFalse(window.isVisible)
            XCTAssertGreaterThanOrEqual(window.frame.minX, screenFrame.minX)
            XCTAssertLessThanOrEqual(window.frame.maxX, screenFrame.maxX)
            XCTAssertGreaterThanOrEqual(window.frame.minY, screenFrame.minY)
            XCTAssertLessThanOrEqual(window.frame.maxY, screenFrame.maxY)
            switch position {
            case .bottomLeft:
                XCTAssertLessThan(window.frame.minX, startFrame.minX)
                XCTAssertLessThan(window.frame.maxX, startFrame.maxX)
                XCTAssertLessThan(contentLayer.transform.m11, 1)
                XCTAssertEqual(window.frame.minY, startFrame.minY)
            case .bottomRight:
                XCTAssertGreaterThan(window.frame.minX, startFrame.minX)
                XCTAssertGreaterThan(window.frame.maxX, startFrame.maxX)
                XCTAssertLessThan(contentLayer.transform.m11, 1)
                XCTAssertEqual(window.frame.minY, startFrame.minY)
            case .centerScreen:
                XCTAssertLessThan(window.frame.minY, startFrame.minY)
                XCTAssertLessThan(window.frame.maxY, startFrame.maxY)
                XCTAssertLessThan(contentLayer.transform.m22, 1)
                XCTAssertEqual(window.frame.minX, startFrame.minX)
            }
        }
    }

    func testCloseReturnsDraggedCardEntirelyToTargetScreen() throws {
        for position in QuickAccessPosition.allCases {
            let (window, suiteName) = try makeWindow(autoClose: false, position: position)
            defer {
                window.orderOut(nil)
                UserDefaults.standard.removePersistentDomain(forName: suiteName)
            }

            window.show()
            settleRunLoop(for: 0.6)
            let screenFrame = window.targetScreen.frame
            let draggedFrame = NSRect(
                x: screenFrame.maxX - window.frame.width / 2,
                y: screenFrame.maxY - window.frame.height / 2,
                width: window.frame.width,
                height: window.frame.height
            )
            window.setFrame(draggedFrame, display: false)

            window.close()
            settleRunLoop(for: 0.5)

            XCTAssertGreaterThanOrEqual(window.frame.minX, screenFrame.minX)
            XCTAssertLessThanOrEqual(window.frame.maxX, screenFrame.maxX)
            XCTAssertGreaterThanOrEqual(window.frame.minY, screenFrame.minY)
            XCTAssertLessThanOrEqual(window.frame.maxY, screenFrame.maxY)
        }
    }

    func testCaptureTemporarilyHidesAndRestoresQuickAccessCard() async throws {
        let suiteName = "CaptureQuickAccessVisibilityTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        let settings = AppSettings(defaults: defaults)
        settings.quickAccessAutoClose = false
        let coordinator = CaptureCoordinator(settings: settings)
        let preview = coordinator.showQuickAccess(
            for: CaptureResult(
                image: try makeImage(),
                mode: .area,
                captureRect: CGRect(x: 0, y: 0, width: 8, height: 6)
            ),
            entryID: UUID(),
            autoUpload: false
        )
        defer {
            coordinator.closeAllQuickAccess()
            defaults.removePersistentDomain(forName: suiteName)
        }
        settleRunLoop(for: 0.5)
        XCTAssertTrue(preview.isVisible)

        let wasVisibleDuringCapture = await coordinator.withQuickAccessHidden {
            preview.isVisible
        }

        XCTAssertFalse(wasVisibleDuringCapture)
        XCTAssertTrue(preview.isVisible, "The preview should return after capture sampling")
    }

    func testPrecomputedThumbnailIsUsedDirectlyWithoutMainThreadScaling() throws {
        let suiteName = "QuickAccessWindowPresentationTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let settings = AppSettings(defaults: defaults)
        settings.quickAccessAutoClose = false

        let original = try makeImage(width: 4096, height: 2048)
        let precomputed = try makeImage(width: 268, height: 142)
        let window = QuickAccessWindow(
            result: CaptureResult(
                image: original,
                mode: .area,
                captureRect: CGRect(x: 0, y: 0, width: 640, height: 480)
            ),
            settings: settings,
            screen: try XCTUnwrap(NSScreen.main),
            shareCoordinator: nil,
            autoUpload: false,
            precomputedThumbnail: precomputed
        )
        defer { window.orderOut(nil) }

        let view = try XCTUnwrap(window.contentView as? NSHostingView<QuickAccessView>).rootView
        let thumbnailCG = try XCTUnwrap(view.thumbnail.cgImage(forProposedRect: nil, context: nil, hints: nil))
        XCTAssertEqual(thumbnailCG.width, 268)
        XCTAssertEqual(thumbnailCG.height, 142)
        XCTAssertEqual(view.captureImage.width, 4096)
        XCTAssertEqual(view.captureImage.height, 2048)
    }

    func testDragImageProviderUsesBoundedThumbnailInsteadOfFullResolutionCapture() throws {
        let original = try makeImage(width: 4096, height: 2048)
        let (window, suiteName) = try makeWindow(autoClose: false, image: original)
        defer {
            window.orderOut(nil)
            UserDefaults.standard.removePersistentDomain(forName: suiteName)
        }
        window.show()
        settleRunLoop(for: 0.5)

        let dragSource = try XCTUnwrap(dragSourceView(in: window))
        let dragImage = try XCTUnwrap(dragSource.dragImageProvider())
        let dragCG = try XCTUnwrap(dragImage.cgImage(forProposedRect: nil, context: nil, hints: nil))
        let scale = max(2, window.targetScreen.backingScaleFactor)
        XCTAssertLessThanOrEqual(dragCG.width, Int(268 * scale))
        XCTAssertLessThanOrEqual(dragCG.height, Int(142 * scale))
    }

    func testQuickAccessDragReusesMatchingPreferredFileWithoutReencodingOrDeletingIt() throws {
        let suiteName = "QuickAccessWindowPresentationTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let settings = AppSettings(defaults: defaults)
        settings.quickAccessAutoClose = false
        settings.screenshotOutputFormat = .png

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("QuickAccessPreferredDrag-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let autoSavedURL = tempDir.appendingPathComponent("autosaved.png")
        try Data([0x89, 0x50, 0x4E, 0x47]).write(to: autoSavedURL)

        let encodeCalls = OSAllocatedUnfairLock(initialState: 0)
        let guardedStore = QuickAccessDragFileStore(directory: tempDir.appendingPathComponent("drag", isDirectory: true)) { _ in
            encodeCalls.withLock { $0 += 1 }
            return nil
        }

        do {
            let window = QuickAccessWindow(
                result: CaptureResult(
                    image: try makeImage(width: 64, height: 64),
                    mode: .area,
                    captureRect: CGRect(x: 0, y: 0, width: 64, height: 64)
                ),
                settings: settings,
                screen: try XCTUnwrap(NSScreen.main),
                shareCoordinator: nil,
                autoUpload: false,
                preferredFileURL: autoSavedURL,
                dragFileStore: guardedStore
            )
            window.show()
            settleRunLoop(for: 0.5)

            let dragSource = try XCTUnwrap(dragSourceView(in: window))
            let providedURL = try XCTUnwrap(dragSource.fileURLProvider())
            XCTAssertEqual(providedURL.standardizedFileURL, autoSavedURL.standardizedFileURL)
            XCTAssertEqual(encodeCalls.withLock { $0 }, 0, "Matching preferredFileURL must be reused without re-encoding")

            dragSource.onDragStarted()
            dragSource.onDragEnded(false)
            window.close()
        }
        settleRunLoop(for: 0.6)

        XCTAssertTrue(
            FileManager.default.fileExists(atPath: autoSavedURL.path),
            "Closing an undropped card must never delete the user's Auto-Save file"
        )
    }

    func testDragSourcePreviewCacheHitsSameImageAndInvalidatesOnReplacementOrResize() throws {
        let firstImage = NSImage(cgImage: try makeImage(width: 64, height: 32), size: NSSize(width: 64, height: 32))
        let secondImage = NSImage(cgImage: try makeImage(width: 64, height: 32), size: NSSize(width: 64, height: 32))
        let dragView = DragSourceNSView(
            thumbnail: firstImage,
            dragImageSize: CGSize(width: 268, height: 142),
            fileURLProvider: { nil },
            dragImageProvider: { nil },
            onDragStarted: {},
            onDragEnded: { _ in }
        )

        let renderedFirst = dragView.dragImage(previewImage: firstImage)
        let cachedFirst = dragView.dragImage(previewImage: firstImage)
        XCTAssertTrue(renderedFirst === cachedFirst, "Repeated drag with the same preview image and scale should hit cache")

        let renderedSecond = dragView.dragImage(previewImage: secondImage)
        XCTAssertFalse(renderedSecond === renderedFirst, "Different NSImage instance must invalidate drag preview cache")

        dragView.dragImageSize = CGSize(width: 200, height: 100)
        let resizedSecond = dragView.dragImage(previewImage: secondImage)
        XCTAssertFalse(resizedSecond === renderedSecond, "Changing dragImageSize must invalidate drag preview cache")
    }

    func testAsyncCaptureDoesNotRestoreQuickAccessCardClosedDuringCapture() async throws {
        let suiteName = "CaptureQuickAccessVisibilityTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        let settings = AppSettings(defaults: defaults)
        settings.quickAccessAutoClose = false
        let coordinator = CaptureCoordinator(settings: settings)
        let preview = coordinator.showQuickAccess(
            for: CaptureResult(
                image: try makeImage(),
                mode: .area,
                captureRect: CGRect(x: 0, y: 0, width: 8, height: 6)
            ),
            entryID: UUID(),
            autoUpload: false
        )
        defer {
            coordinator.closeAllQuickAccess()
            defaults.removePersistentDomain(forName: suiteName)
        }
        settleRunLoop(for: 0.5)
        XCTAssertTrue(preview.isVisible)

        try await coordinator.withQuickAccessHidden {
            await Task.yield()
            preview.onClose?()
        }

        XCTAssertFalse(coordinator.hasQuickAccess)
        XCTAssertFalse(preview.isVisible, "A card closed during async capture must not be restored")
    }

    func testOverlappingWithQuickAccessHiddenKeepsCardsHiddenUntilAllCapturesFinish() async throws {
        let suiteName = "CaptureQuickAccessOverlapTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        let settings = AppSettings(defaults: defaults)
        settings.quickAccessAutoClose = false
        let coordinator = CaptureCoordinator(settings: settings)
        let preview = coordinator.showQuickAccess(
            for: CaptureResult(
                image: try makeImage(),
                mode: .area,
                captureRect: CGRect(x: 0, y: 0, width: 8, height: 6)
            ),
            entryID: UUID(),
            autoUpload: false
        )
        defer {
            coordinator.closeAllQuickAccess()
            defaults.removePersistentDomain(forName: suiteName)
        }
        settleRunLoop(for: 0.5)
        XCTAssertTrue(preview.isVisible)

        var releaseFirst: CheckedContinuation<Void, Never>?
        var releaseSecond: CheckedContinuation<Void, Never>?
        var firstEntered: CheckedContinuation<Void, Never>?
        var secondEntered: CheckedContinuation<Void, Never>?

        let firstTask = Task { @MainActor in
            await coordinator.withQuickAccessHidden {
                firstEntered?.resume()
                firstEntered = nil
                await withCheckedContinuation { continuation in
                    releaseFirst = continuation
                }
            }
        }

        await withCheckedContinuation { continuation in
            if releaseFirst != nil {
                continuation.resume()
            } else {
                firstEntered = continuation
            }
        }
        XCTAssertFalse(preview.isVisible, "First capture must hide Quick Access")

        let secondTask = Task { @MainActor in
            await coordinator.withQuickAccessHidden {
                secondEntered?.resume()
                secondEntered = nil
                await withCheckedContinuation { continuation in
                    releaseSecond = continuation
                }
                return preview.isVisible
            }
        }

        await withCheckedContinuation { continuation in
            if releaseSecond != nil {
                continuation.resume()
            } else {
                secondEntered = continuation
            }
        }

        // Complete the first capture while the second capture is still sampling.
        releaseFirst?.resume()
        releaseFirst = nil
        await firstTask.value

        XCTAssertFalse(
            preview.isVisible,
            "Quick Access must stay hidden while an overlapping capture is still active"
        )

        // Now finish the second capture; Quick Access should be restored.
        releaseSecond?.resume()
        releaseSecond = nil
        let wasVisibleAtEndOfSecond = await secondTask.value
        XCTAssertFalse(wasVisibleAtEndOfSecond)
        XCTAssertTrue(preview.isVisible, "Quick Access should return once all overlapping captures finish")
    }

    func testNewQuickAccessCardCreatedDuringCaptureStaysHiddenUntilCaptureFinishes() async throws {
        let suiteName = "CaptureQuickAccessDeferredShowTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        let settings = AppSettings(defaults: defaults)
        settings.quickAccessAutoClose = false
        let coordinator = CaptureCoordinator(settings: settings)
        defer {
            coordinator.closeAllQuickAccess()
            defaults.removePersistentDomain(forName: suiteName)
        }

        let image = try makeImage()
        let (createdWindow, wasVisibleDuringCapture): (QuickAccessWindow, Bool) = await coordinator.withQuickAccessHidden {
            let window = coordinator.showQuickAccess(
                for: CaptureResult(
                    image: image,
                    mode: .area,
                    captureRect: CGRect(x: 0, y: 0, width: 8, height: 6)
                ),
                entryID: UUID(),
                autoUpload: false
            )
            return (window, window.isVisible)
        }

        XCTAssertFalse(
            wasVisibleDuringCapture,
            "A Quick Access card created while another capture is sampling must stay hidden"
        )
        settleRunLoop(for: 0.5)
        XCTAssertTrue(
            createdWindow.isVisible,
            "Deferred Quick Access card should appear once the active capture finishes"
        )
    }

    private func makeWindow(
        autoClose: Bool,
        interval: Int = 5,
        position: QuickAccessPosition = .bottomRight,
        image: CGImage? = nil
    ) throws -> (QuickAccessWindow, String) {
        let suiteName = "QuickAccessWindowPresentationTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        let settings = AppSettings(defaults: defaults)
        settings.quickAccessAutoClose = autoClose
        settings.quickAccessAutoCloseInterval = interval
        settings.quickAccessPosition = position

        return (QuickAccessWindow(
            result: CaptureResult(
                image: try image ?? makeImage(),
                mode: .area,
                captureRect: CGRect(x: 0, y: 0, width: 8, height: 6)
            ),
            settings: settings,
            screen: try XCTUnwrap(NSScreen.main),
            shareCoordinator: nil,
            autoUpload: false
        ), suiteName)
    }

    private func makeImage(width: Int = 8, height: Int = 6) throws -> CGImage {
        let context = try XCTUnwrap(CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.setFillColor(CGColor(gray: 0.5, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return try XCTUnwrap(context.makeImage())
    }

    /// Shows a card the way the app does, so closing it releases the window and tears down its view.
    private func dragFileURLAfterCardCloses(
        _ interact: (DragSourceNSView, QuickAccessWindow) -> Void
    ) throws -> URL {
        let suiteName = "QuickAccessWindowPresentationTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let settings = AppSettings(defaults: defaults)
        settings.quickAccessAutoClose = false
        let coordinator = CaptureCoordinator(settings: settings)
        let result = CaptureResult(
            image: try makeImage(),
            mode: .area,
            captureRect: CGRect(x: 100, y: 100, width: 640, height: 480)
        )
        weak var closedWindow: QuickAccessWindow?

        let fileURL = try autoreleasepool {
            let window = coordinator.showQuickAccess(for: result, entryID: UUID(), autoUpload: false)
            closedWindow = window
            settleRunLoop(for: 0.8)
            let dragSource = try XCTUnwrap(dragSourceView(in: window))
            let fileURL = try XCTUnwrap(dragSource.fileURLProvider())
            XCTAssertTrue(FileManager.default.fileExists(atPath: fileURL.path))
            interact(dragSource, window)
            return fileURL
        }
        settleRunLoop(for: 1.2)

        XCTAssertFalse(coordinator.hasQuickAccess)
        XCTAssertNil(closedWindow)
        return fileURL
    }

    private func dragSourceView(in window: NSWindow) -> DragSourceNSView? {
        var pending = window.contentView.map { [$0] } ?? []
        while let view = pending.popLast() {
            if let dragSource = view as? DragSourceNSView { return dragSource }
            pending.append(contentsOf: view.subviews)
        }
        return nil
    }

    private func settleRunLoop(for interval: TimeInterval) {
        RunLoop.current.run(until: Date().addingTimeInterval(interval))
    }
}

@MainActor
final class HistoryWindowShortcutToggleTests: XCTestCase {
    func testToggleShowsHidesAndShowsTheSameHistoryWindow() throws {
        let suiteName = "HistoryWindowShortcutToggleTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        let coordinator = HistoryCoordinator(settings: AppSettings(defaults: defaults))
        defer {
            if coordinator.isWindowVisibleForTesting {
                coordinator.toggleWindow()
            }
            defaults.removePersistentDomain(forName: suiteName)
        }

        coordinator.toggleWindow()
        XCTAssertTrue(coordinator.isWindowVisibleForTesting)

        coordinator.toggleWindow()
        XCTAssertFalse(coordinator.isWindowVisibleForTesting)

        coordinator.toggleWindow()
        XCTAssertTrue(coordinator.isWindowVisibleForTesting)
    }

    func testHistoryViewFocusesGridOnAppearForImmediateKeyboardNavigation() throws {
        let fixture = try makeHistoryFixture(suitePrefix: "HistoryInitialFocusTests")
        defer { fixture.cleanUp() }

        var quickLookURLs: [URL] = []
        let window = presentHistoryWindow(coordinator: fixture.coordinator) { urls in
            quickLookURLs = urls
        }
        defer { window.orderOut(nil) }

        try sendKeyDown(
            characters: String(UnicodeScalar(NSRightArrowFunctionKey)!),
            keyCode: 124,
            to: window
        )
        try sendKeyDown(characters: " ", keyCode: 49, to: window)

        XCTAssertEqual(quickLookURLs, [try XCTUnwrap(fixture.coordinator.fullImageURL(for: fixture.entry))])
    }

    func testHistoryCollectionDetailViewFocusesGridOnAppearForImmediateEscape() throws {
        let fixture = try makeHistoryFixture(suitePrefix: "HistoryCollectionFocusTests")
        defer { fixture.cleanUp() }

        fixture.coordinator.loadEntries()
        let collection = HistoryCollection(title: "Deck")
        try fixture.store.createCollection(collection)
        fixture.coordinator.addEntries([fixture.entry], toCollection: collection.id)
        fixture.coordinator.openCollection(collection.id)
        XCTAssertNotNil(fixture.coordinator.activeCollection)

        let window = presentHistoryWindow(coordinator: fixture.coordinator)
        defer { window.orderOut(nil) }

        try sendKeyDown(characters: "\u{1B}", keyCode: 53, to: window)

        XCTAssertNil(
            fixture.coordinator.activeCollection,
            "Pressing Escape should exit the collection immediately without clicking first"
        )
    }

    private struct HistoryFixture {
        let dir: URL
        let suiteName: String
        let defaults: UserDefaults
        let store: HistoryStore
        let entry: HistoryEntry
        let coordinator: HistoryCoordinator

        func cleanUp() {
            try? FileManager.default.removeItem(at: dir)
            defaults.removePersistentDomain(forName: suiteName)
        }
    }

    private func makeHistoryFixture(suitePrefix: String) throws -> HistoryFixture {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let suiteName = "\(suitePrefix).\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        do {
            let store = try HistoryStore(directory: dir.appendingPathComponent("store", isDirectory: true))
            let entry = try insertTestScreenshot(into: store)
            let coordinator = HistoryCoordinator(settings: AppSettings(defaults: defaults), store: store)
            return HistoryFixture(
                dir: dir,
                suiteName: suiteName,
                defaults: defaults,
                store: store,
                entry: entry,
                coordinator: coordinator
            )
        } catch {
            try? FileManager.default.removeItem(at: dir)
            defaults.removePersistentDomain(forName: suiteName)
            throw error
        }
    }

    private func presentHistoryWindow(
        coordinator: HistoryCoordinator,
        onQuickLook: @escaping ([URL]) -> Void = { _ in }
    ) -> NSWindow {
        let window = NSWindow(
            contentRect: NSRect(x: 120, y: 120, width: 760, height: 560),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: HistoryView(coordinator: coordinator, onQuickLook: onQuickLook))
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        RunLoop.current.run(until: Date().addingTimeInterval(0.3))
        return window
    }

    private func sendKeyDown(characters: String, keyCode: UInt16, to window: NSWindow) throws {
        let event = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber,
            context: nil,
            characters: characters,
            charactersIgnoringModifiers: characters,
            isARepeat: false,
            keyCode: keyCode
        ))
        window.sendEvent(event)
        RunLoop.current.run(until: Date().addingTimeInterval(0.1))
    }

    private func insertTestScreenshot(into store: HistoryStore) throws -> HistoryEntry {
        let context = try XCTUnwrap(CGContext(
            data: nil,
            width: 16,
            height: 12,
            bitsPerComponent: 8,
            bytesPerRow: 16 * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.setFillColor(CGColor(gray: 0.5, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 16, height: 12))
        let image = try XCTUnwrap(context.makeImage())
        let data = try XCTUnwrap(ImageUtilities.pngData(from: image))
        let entryID = UUID()
        let entryDir = store.entriesDirectory.appendingPathComponent(entryID.uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: entryDir, withIntermediateDirectories: true)
        try data.write(to: entryDir.appendingPathComponent("capture.png"))
        let entry = HistoryEntry(
            id: entryID,
            captureMode: .area,
            imageWidth: 16,
            imageHeight: 12,
            sourceAppName: "Xcode",
            thumbnailFileName: "thumbnail.jpg",
            fullImageFileName: "capture.png",
            fileSize: Int64(data.count)
        )
        try store.insert(entry)
        return entry
    }
}
