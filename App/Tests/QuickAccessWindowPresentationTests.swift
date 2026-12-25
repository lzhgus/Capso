import AppKit
import CaptureKit
import os
import RecordingKit
import SharedKit
import ShareKit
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
        XCTAssertEqual(window.frame.size, CGSize(width: 288, height: 200))
        XCTAssertEqual(view.cardSize.thumbnailSize, CGSize(width: 268, height: 142))
        XCTAssertLessThanOrEqual(thumbnail.width, Int(268 * scale))
        XCTAssertLessThanOrEqual(thumbnail.height, Int(142 * scale))
        XCTAssertEqual(view.captureImage.width, 4096)
        XCTAssertEqual(view.captureImage.height, 2048)
    }

    func testWidescreenThumbnailPreservesTheWholeFrame() throws {
        let image = try makeImage(width: 1920, height: 1080)
        let preview = QuickAccessWindow.makeThumbnail(from: image, displayScale: 2)
        XCTAssertEqual(CGFloat(preview.width) / CGFloat(preview.height), 16.0 / 9.0, accuracy: 0.01)
        XCTAssertEqual(preview.height, 284)
    }

    func testSmallStackKeepsItsSizeUntilEmptyAtEveryPosition() throws {
        let screen = try XCTUnwrap(NSScreen.main)
        let result = CaptureResult(
            image: try makeImage(width: 2048, height: 1024),
            mode: .area,
            captureRect: CGRect(x: 0, y: 0, width: 1024, height: 512),
            displayID: screen.displayID
        )
        for position in QuickAccessPosition.allCases {
            let suite = "QuickAccessWindowPresentationTests.\(UUID().uuidString)"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            let settings = AppSettings(defaults: defaults)
            settings.quickAccessAutoClose = false
            settings.quickAccessPosition = position
            settings.quickAccessCardSize = .small
            let coordinator = CaptureCoordinator(settings: settings)
            defer {
                coordinator.closeAllQuickAccess()
                defaults.removePersistentDomain(forName: suite)
            }

            let first = coordinator.showQuickAccess(for: result, captureID: UUID(), autoUpload: false)
            settings.quickAccessCardSize = .default
            let second = coordinator.showQuickAccess(for: result, captureID: UUID(), autoUpload: false)
            settleRunLoop(for: 0.6)

            let size = CGSize(width: 180, height: 101)
            for (index, window) in [first, second].enumerated() {
                let expected = QuickAccessStackGeometry.frame(
                    position: position,
                    screenFrame: screen.frame,
                    visibleFrame: screen.visibleFrame,
                    windowSize: size,
                    stackIndex: index,
                    stackCount: 2
                )
                XCTAssertEqual(window.frame.size, size)
                XCTAssertEqual(window.frame.minX, expected.minX, accuracy: 1)
                XCTAssertEqual(window.frame.minY, expected.minY, accuracy: 1)
            }
            XCTAssertEqual(second.frame.minY - first.frame.maxY, 12, accuracy: 1)
            let view = try XCTUnwrap(second.contentView as? NSHostingView<QuickAccessView>).rootView
            XCTAssertEqual(view.cardSize.thumbnailSize, CGSize(width: 160, height: 85))
            let scale = max(2, screen.backingScaleFactor)
            XCTAssertEqual(view.thumbnail.size.width, 160 * scale, accuracy: 1)
            XCTAssertEqual(view.thumbnail.size.height, 80 * scale, accuracy: 1)
            XCTAssertEqual(view.captureImage.width, result.image.width)

            coordinator.closeAllQuickAccess()
            let fresh = coordinator.showQuickAccess(for: result, captureID: UUID(), autoUpload: false)
            settleRunLoop(for: 0.6)
            XCTAssertEqual(fresh.frame.size, CGSize(width: 288, height: 200))
        }
    }

    func testRapidBackToBackCapturesDoNotSquishFirstCard() throws {
        let screen = try XCTUnwrap(NSScreen.main)
        let result = CaptureResult(
            image: try makeImage(width: 640, height: 360),
            mode: .area,
            captureRect: CGRect(x: 0, y: 0, width: 640, height: 360),
            displayID: screen.displayID
        )

        for cardSize in QuickAccessCardSize.allCases {
            for position in QuickAccessPosition.allCases {
                let suite = "QuickAccessWindowPresentationTests.\(UUID().uuidString)"
                let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
                let settings = AppSettings(defaults: defaults)
                settings.quickAccessAutoClose = false
                settings.quickAccessPosition = position
                settings.quickAccessCardSize = cardSize
                let coordinator = CaptureCoordinator(settings: settings)
                defer {
                    coordinator.closeAllQuickAccess()
                    defaults.removePersistentDomain(forName: suite)
                }

                // Trigger two captures back-to-back with no delay so the first card
                // is restacked while its entrance scaling animation is still in flight.
                let first = coordinator.showQuickAccess(for: result, captureID: UUID(), autoUpload: false)
                let second = coordinator.showQuickAccess(for: result, captureID: UUID(), autoUpload: false)
                settleRunLoop(for: 0.6)

                for (index, window) in [first, second].enumerated() {
                    let expected = QuickAccessWindow.integralOriginFrame(QuickAccessStackGeometry.frame(
                        position: position,
                        screenFrame: screen.frame,
                        visibleFrame: screen.visibleFrame,
                        windowSize: cardSize.panelSize,
                        stackIndex: index,
                        stackCount: 2
                    ))
                    XCTAssertTrue(window.isVisible, "Card \(index) should be visible for \(cardSize)/\(position)")
                    XCTAssertEqual(window.alphaValue, 1, accuracy: 0.01)
                    XCTAssertTrue(
                        window.canFollowPointer,
                        "Entrance animation state should settle for \(cardSize)/\(position)"
                    )
                    XCTAssertEqual(
                        window.frame.size,
                        cardSize.panelSize,
                        "Card \(index) size squished for \(cardSize)/\(position)"
                    )
                    XCTAssertEqual(window.frame.minX, floor(window.frame.minX))
                    XCTAssertEqual(window.frame.minY, floor(window.frame.minY))
                    XCTAssertEqual(window.frame.minX, expected.minX, accuracy: 1)
                    XCTAssertEqual(window.frame.minY, expected.minY, accuracy: 1)
                }
                XCTAssertEqual(second.frame.minY - first.frame.maxY, 12, accuracy: 1)
            }
        }
    }

    func testIntegralOriginFrameRoundsFractionalOriginsWithoutExpandingHeight() {
        let screenFrame = CGRect(x: 0, y: 0, width: 1280, height: 720)
        let smallSize = QuickAccessCardSize.small.panelSize // (180, 101) — odd height

        let rawSingle = QuickAccessStackGeometry.frame(
            position: .centerScreen,
            screenFrame: screenFrame,
            visibleFrame: screenFrame,
            windowSize: smallSize,
            stackIndex: 0,
            stackCount: 1
        )
        // Centering an odd height (101) inside an even visible height (720) produces a .5 origin.y.
        XCTAssertEqual(rawSingle.origin.y.truncatingRemainder(dividingBy: 1), 0.5, accuracy: 0.001)

        let alignedSingle = QuickAccessWindow.integralOriginFrame(rawSingle)
        XCTAssertEqual(alignedSingle.origin.x, rawSingle.origin.x.rounded())
        XCTAssertEqual(alignedSingle.origin.y, rawSingle.origin.y.rounded())
        XCTAssertEqual(alignedSingle.size, smallSize)

        let oddHeightVisibleFrame = CGRect(x: 0, y: 0, width: 1280, height: 721)
        let alignedFirst = QuickAccessWindow.integralOriginFrame(QuickAccessStackGeometry.frame(
            position: .centerScreen,
            screenFrame: oddHeightVisibleFrame,
            visibleFrame: oddHeightVisibleFrame,
            windowSize: smallSize,
            stackIndex: 0,
            stackCount: 2
        ))
        let alignedSecond = QuickAccessWindow.integralOriginFrame(QuickAccessStackGeometry.frame(
            position: .centerScreen,
            screenFrame: oddHeightVisibleFrame,
            visibleFrame: oddHeightVisibleFrame,
            windowSize: smallSize,
            stackIndex: 1,
            stackCount: 2
        ))
        XCTAssertEqual(alignedFirst.size, smallSize)
        XCTAssertEqual(alignedSecond.size, smallSize)
        XCTAssertEqual(alignedFirst.minY, floor(alignedFirst.minY))
        XCTAssertEqual(alignedSecond.minY, floor(alignedSecond.minY))
        XCTAssertEqual(alignedSecond.minY - alignedFirst.maxY, 12)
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
        XCTAssertTrue(window.collectionBehavior.contains(.stationary))
        XCTAssertFalse(window.collectionBehavior.contains(.transient))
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
    }

    func testExplicitFocusMakesPreviewKeyForShortcuts() throws {
        let control = KeyablePanel(
            contentRect: NSRect(x: 100, y: 100, width: 200, height: 120),
            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false
        )
        defer { control.orderOut(nil) }
        control.makeKeyAndOrderFront(nil)
        try XCTSkipUnless(control.isKeyWindow, "The desktop cannot give a nonactivating panel focus.")

        let (window, suite) = try makeWindow(autoClose: false)
        defer {
            window.orderOut(nil)
            UserDefaults.standard.removePersistentDomain(forName: suite)
        }
        window.show()
        settleRunLoop(for: 0.4)
        XCTAssertTrue(control.isKeyWindow)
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
            for: result, captureID: UUID(), autoUpload: false, animationSourceFrame: animationSourceFrame
        )
        XCTAssertEqual(stationary.targetScreen.displayID, source.displayID)
        coordinator.closeAllQuickAccess()

        settings.quickAccessFollowsPointer = true
        let following = coordinator.showQuickAccess(
            for: result, captureID: UUID(), autoUpload: false, animationSourceFrame: animationSourceFrame
        )
        XCTAssertEqual(following.targetScreen.displayID, destination.displayID)
        XCTAssertTrue(following.isVisible)
        XCTAssertTrue(destination.frame.contains(following.frame))
        coordinator.closeAllQuickAccess()

        pointer.x = try XCTUnwrap(screens.map(\.frame.minX).min()) - 1
        let fallback = coordinator.showQuickAccess(
            for: result, captureID: UUID(), autoUpload: false, animationSourceFrame: animationSourceFrame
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
        let first = coordinator.showQuickAccess(for: result, captureID: UUID(), autoUpload: false)
        let second = coordinator.showQuickAccess(for: result, captureID: UUID(), autoUpload: false)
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

    func testContextMenuGroupsAndActions() throws {
        let (window, suite) = try makeWindow(autoClose: false)
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        let menu = try XCTUnwrap(window.contentView?.menu)
        XCTAssertTrue(menu.delegate === window)
        var calls: [String] = []
        window.onCopy = { calls.append("copy") }
        window.onSave = { calls.append("save") }
        window.onSaveAs = { calls.append("saveAs") }
        window.onAnnotate = { calls.append("annotate") }
        window.onOCR = { calls.append("ocr") }
        window.onTranslate = { calls.append("translate") }
        window.onPin = { calls.append("pin") }
        window.onClose = { calls.append("close") }

        let groups: [String?] = [
            String(localized: "Copy"), String(localized: "Save"), String(localized: "Save As…"), nil,
            String(localized: "Annotate"), String(localized: "Extract Text"), String(localized: "Translate"),
            String(localized: "Pin to Screen"), nil
        ]
        let close = String(localized: "Close")
        func titles() -> [String?] { menu.items.map { $0.isSeparatorItem ? nil : $0.title } }
        XCTAssertEqual(titles(), groups + [close])
        window.onShowInFinder = { calls.append("finder") }
        XCTAssertEqual(titles(), groups + [String(localized: "Show in Finder"), nil, close])
        XCTAssertEqual(menu.item(withTitle: String(localized: "Copy"))?.keyEquivalent, "c")
        XCTAssertEqual(menu.item(withTitle: String(localized: "Save As…"))?.keyEquivalent, "s")
        for (index, item) in menu.items.enumerated() {
            if !item.isSeparatorItem { menu.performActionForItem(at: index) }
        }
        XCTAssertEqual(calls, ["copy", "save", "saveAs", "annotate", "ocr", "translate", "pin", "finder", "close"])
        window.onShowInFinder = nil
        XCTAssertEqual(titles(), groups + [close])

        // Shared action model excludes the redundant Drag button, omits duplicate Upload from
        // overflow when Upload is already on the toolbar, and keeps Upload in context menu.
        XCTAssertFalse(QuickAccessMenuAction.visibleToolbarActions(sharingAvailable: true).contains(.drag))
        XCTAssertFalse(QuickAccessMenuAction.visibleToolbarActions(sharingAvailable: false).contains(.drag))
        let overflowDefault = QuickAccessMenuAction.overflowMenuSections(sharingAvailable: true, canShowInFinder: true).flatMap { $0 }
        let overflowWithUpload = QuickAccessMenuAction.overflowMenuSections(sharingAvailable: true, canShowInFinder: true, includeUpload: true).flatMap { $0 }
        let contextWithShare = QuickAccessMenuAction.contextMenuSections(sharingAvailable: true, canShowInFinder: true).flatMap { $0 }
        XCTAssertFalse(overflowDefault.contains(.upload), "Upload must not be duplicated in overflow when already in the toolbar")
        XCTAssertTrue(overflowWithUpload.contains(.upload))
        XCTAssertTrue(overflowDefault.contains(.showInFinder))
        XCTAssertTrue(contextWithShare.contains(.upload))
        XCTAssertTrue(contextWithShare.contains(.showInFinder))
    }

    func testUploadHoldPreventsAutoDismissDuringUploadingAndFailureAndResumesOnClear() throws {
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
        window.setUploadAutoDismissHeld(true)
        XCTAssertFalse(window.canFollowPointer)
        settleRunLoop(for: 1.2)
        XCTAssertEqual(closeCount, 0, "Auto-dismiss must stay suspended during upload/failure")
        XCTAssertTrue(window.isVisible)

        window.setUploadAutoDismissHeld(false)
        settleRunLoop(for: 1.2)
        XCTAssertEqual(closeCount, 1, "Auto-dismiss must resume cleanly once upload completes or error is dismissed")
    }

    func testContextClickAnywhereOnTheCardOpensTheMenu() throws {
        let (window, suite) = try makeWindow(autoClose: false)
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        var opened: [NSMenu] = []
        window.popUpContextMenu = { menu, _, _ in opened.append(menu) }
        let size = window.frame.size
        for location in [NSPoint(x: 4, y: size.height / 2), NSPoint(x: size.width - 60, y: size.height - 80)] {
            for (type, flags) in [(NSEvent.EventType.rightMouseDown, NSEvent.ModifierFlags()), (.leftMouseDown, .control), (.leftMouseDown, [])] {
                window.sendEvent(try XCTUnwrap(NSEvent.mouseEvent(
                    with: type, location: location, modifierFlags: flags,
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                    context: nil, eventNumber: 0, clickCount: 1, pressure: 1
                )))
            }
        }
        XCTAssertEqual(opened.count, 4)
        XCTAssertTrue(opened.allSatisfy { $0 === window.contentView?.menu })
    }

    func testContextMenuHoldsAutoCloseAndRefreshesPointerOnClose() throws {
        let (window, suite) = try makeWindow(autoClose: true, interval: 1)
        defer {
            window.orderOut(nil)
            UserDefaults.standard.removePersistentDomain(forName: suite)
        }
        let hosting = try XCTUnwrap(window.contentView as? NSHostingView<QuickAccessView>)
        let menu = try XCTUnwrap(hosting.menu)
        var closeCount = 0
        window.onClose = { closeCount += 1 }
        window.orderFrontRegardless()
        XCTAssertTrue(window.canFollowPointer)
        hosting.rootView.onHoverChanged(false)
        window.menuWillOpen(menu)
        hosting.rootView.onHoverChanged(true)
        hosting.rootView.onHoverChanged(false)
        XCTAssertFalse(window.canFollowPointer)
        settleRunLoop(for: 1.2)
        XCTAssertEqual(closeCount, 0)

        let inside = NSPoint(x: window.frame.midX, y: window.frame.midY)
        window.pointerLocation = { inside }
        window.menuDidClose(menu)
        XCTAssertTrue(window.canFollowPointer)
        settleRunLoop(for: 1.2)
        XCTAssertEqual(closeCount, 0)

        window.menuWillOpen(menu)
        window.pointerLocation = { NSPoint(x: -10_000, y: -10_000) }
        window.menuDidClose(menu)
        settleRunLoop(for: 0.4)
        XCTAssertEqual(closeCount, 0)
        settleRunLoop(for: 0.8)
        XCTAssertEqual(closeCount, 1)
    }

    func testClosingContextMenuDoesNotResumeAutoCloseDuringSaveAs() throws {
        let (window, suite) = try makeWindow(autoClose: true, interval: 1)
        defer {
            window.orderOut(nil)
            UserDefaults.standard.removePersistentDomain(forName: suite)
        }
        let menu = try XCTUnwrap(window.contentView?.menu)
        window.pointerLocation = { NSPoint(x: -10_000, y: -10_000) }
        window.onSaveAs = { [weak window] in window?.suspendAutoDismiss() }
        window.onClose = { XCTFail("Auto-close fired during Save As") }
        window.orderFrontRegardless()
        window.menuWillOpen(menu)
        let index = try XCTUnwrap(menu.items.firstIndex { $0.title == String(localized: "Save As…") })
        menu.performActionForItem(at: index)
        window.menuDidClose(menu)
        settleRunLoop(for: 1.2)
        XCTAssertFalse(window.canFollowPointer)
    }

    func testContextClicksDoNotStartFileDrag() throws {
        let size = NSSize(width: 20, height: 20)
        let source = DragSourceNSView(
            thumbnail: NSImage(size: size), dragImageSize: size,
            fileURLProvider: { XCTFail("Context click requested a drag file"); return nil },
            dragImageProvider: { nil },
            onDragStarted: { XCTFail("Context click started a drag") },
            onDragEnded: { _ in }
        )
        func event(_ type: NSEvent.EventType, flags: NSEvent.ModifierFlags = [], x: CGFloat = 0) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(
                with: type, location: NSPoint(x: x, y: 0), modifierFlags: flags,
                timestamp: 0, windowNumber: 0, context: nil, eventNumber: 0, clickCount: 1, pressure: 1
            ))
        }
        source.rightMouseDown(with: try event(.rightMouseDown))
        source.mouseDragged(with: try event(.leftMouseDragged, x: 12))
        source.mouseDown(with: try event(.leftMouseDown, flags: .control))
        source.mouseDragged(with: try event(.leftMouseDragged, flags: .control, x: 12))
    }

    func testThumbnailDragsTheFileAndOpensThePreviewWhileTheBorderStillMovesTheCard() throws {
        for cardSize in [QuickAccessCardSize.default, .small] {
            let (window, suiteName) = try makeWindow(autoClose: false, cardSize: cardSize)
            defer {
                window.orderOut(nil)
                UserDefaults.standard.removePersistentDomain(forName: suiteName)
            }
            var previewCount = 0
            window.onPreview = { previewCount += 1 }
            window.show()
            settleRunLoop(for: 0.6)

            let contentView = try XCTUnwrap(window.contentView)
            let size = contentView.bounds.size
            let imagePoint = NSPoint(x: size.width - 60, y: size.height - 80)
            let source = try XCTUnwrap(contentView.hitTest(imagePoint) as? DragSourceNSView, "\(cardSize)")
            XCTAssertEqual(source.bounds.size, cardSize.thumbnailSize)
            XCTAssertNotNil(source.fileURLProvider())

            for clickCount in 1...2 {
                for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                    window.sendEvent(try XCTUnwrap(NSEvent.mouseEvent(
                        with: type, location: imagePoint, modifierFlags: [],
                        timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                        context: nil, eventNumber: 0, clickCount: clickCount, pressure: 1
                    )))
                }
            }
            XCTAssertEqual(previewCount, 1, "\(cardSize)")

            let border = try XCTUnwrap(contentView.hitTest(NSPoint(x: 4, y: size.height / 2)))
            XCTAssertFalse(border is DragSourceNSView)
            XCTAssertTrue(border.mouseDownCanMoveWindow)
        }
    }

    func testShowInFinderRevealsOnlyReadableSavedCapturesAndDismissesCard() throws {
        let suite = "QuickAccessFinderTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let settings = AppSettings(defaults: defaults)
        settings.quickAccessAutoClose = false
        let coordinator = CaptureCoordinator(settings: settings)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer {
            coordinator.closeAllQuickAccess()
            try? FileManager.default.removeItem(at: url)
            defaults.removePersistentDomain(forName: suite)
        }
        var revealed: [URL] = []
        coordinator.revealInFinder = { revealed.append($0) }
        let result = CaptureResult(image: try makeImage(), mode: .area, captureRect: .zero)
        let title = String(localized: "Show in Finder")
        try Data([1]).write(to: url)
        let saved = coordinator.showQuickAccess(for: result, captureID: UUID(), autoUpload: false, preferredFileURL: url)
        let menu = try XCTUnwrap(saved.contentView?.menu)
        let index = try XCTUnwrap(menu.items.firstIndex { $0.title == title })
        menu.performActionForItem(at: index)
        XCTAssertEqual(revealed, [url])
        XCTAssertFalse(coordinator.hasQuickAccess)

        let deleted = coordinator.showQuickAccess(for: result, captureID: UUID(), autoUpload: false, preferredFileURL: url)
        try FileManager.default.removeItem(at: url)
        let deletedMenu = try XCTUnwrap(deleted.contentView?.menu)
        deleted.menuNeedsUpdate(deletedMenu)
        XCTAssertNil(deletedMenu.item(withTitle: title))
        deleted.onShowInFinder?()
        XCTAssertEqual(revealed, [url])
        for preferredURL in [url, nil] {
            let card = coordinator.showQuickAccess(
                for: result, captureID: UUID(), autoUpload: false, preferredFileURL: preferredURL
            )
            let cardMenu = try XCTUnwrap(card.contentView?.menu)
            XCTAssertNil(cardMenu.item(withTitle: title))
        }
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
        let coordinator = CaptureCoordinator(settings: settings, shouldReduceMotion: { false })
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
                captureID: UUID(),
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
        let coordinator = CaptureCoordinator(settings: settings, shouldReduceMotion: { false })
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
            for: result, captureID: UUID(), autoUpload: false,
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
        let coordinator = CaptureCoordinator(settings: settings, shouldReduceMotion: { false })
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
            for: result, captureID: UUID(), autoUpload: false,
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

    func testReduceMotionPresentsAndClosesImmediatelyWithoutTransitionWindow() throws {
        let (window, suiteName) = try makeWindow(autoClose: false, reduceMotion: true)
        defer {
            window.orderOut(nil)
            UserDefaults.standard.removePersistentDomain(forName: suiteName)
        }

        let startFrame = window.frame
        let contentLayer = try XCTUnwrap(window.contentView?.layer)

        window.show(from: NSRect(x: 100, y: 100, width: 400, height: 300))
        XCTAssertNil(window.activeTransitionWindow)
        XCTAssertTrue(window.isVisible)
        XCTAssertTrue(window.canFollowPointer)

        window.close()
        XCTAssertFalse(window.isVisible)
        XCTAssertEqual(window.frame, startFrame)
        XCTAssertEqual(contentLayer.transform.m11, 1)
        XCTAssertEqual(contentLayer.transform.m22, 1)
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
            captureID: UUID(),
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
            captureID: UUID(),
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
            captureID: UUID(),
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
                captureID: UUID(),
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

    func testMixedResultsSharePositionsAndCaptureExclusionButOnlyScreenshotsAreClosedInBulk() async throws {
        let suite = "MixedPreview.\(UUID().uuidString)"
        let settings = AppSettings(defaults: try XCTUnwrap(UserDefaults(suiteName: suite)))
        settings.quickAccessAutoClose = false
        settings.recordingAutoCopy = false
        settings.cloudShareAutoUploadEnabled = false
        let source = try EditorVideoFixture.make(timescale: 24)
        defer {
            UserDefaults.standard.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: source)
        }
        let capture = CaptureCoordinator(settings: settings)
        let recording = RecordingCoordinator(settings: settings, previewStack: capture.previewStack)
        let result = RecordingResult(fileURL: source, duration: 0.25, format: .video, size: CGSize(width: 160, height: 120))
        _ = await recording.finishRecording(result, cursorTelemetryURL: nil, completion: .preview)
        let video = try XCTUnwrap(recording.recordingPreviewWindow)
        let shot = capture.showQuickAccess(
            for: CaptureResult(image: try makeImage(), mode: .area, captureRect: .zero),
            captureID: UUID(), autoUpload: false
        )
        try await Task.sleep(for: .milliseconds(650))
        XCTAssertEqual(video.frame.size, shot.frame.size)
        XCTAssertFalse(video.frame.intersects(shot.frame))
        XCTAssertEqual(capture.previewStack.panels.count, 2)
        await capture.withQuickAccessHidden {
            XCTAssertFalse(video.isVisible)
            XCTAssertFalse(shot.isVisible)
        }
        XCTAssertTrue(video.isVisible)
        XCTAssertTrue(shot.isVisible)
        capture.closeAllQuickAccess()
        XCTAssertFalse(capture.hasQuickAccess)
        XCTAssertTrue(video.isVisible)
        XCTAssertTrue(FileManager.default.fileExists(atPath: source.path))
        video.requestClose()
        video.onDiscard?()
        XCTAssertTrue(capture.previewStack.panels.isEmpty)
    }

    func testCompactUploadErrorKeepsCopySaveAndMoreActions() async throws {
        let suite = "QuickAccessWindowPresentationTests.\(UUID().uuidString)"
        let settings = AppSettings(defaults: try XCTUnwrap(UserDefaults(suiteName: suite)))
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        settings.quickAccessAutoClose = false
        let share = ShareCoordinator(destination: TestBucketShareDestination(bucket: "offline"),
                                     networkPolicy: NetworkPolicy(isOffline: true))
        let window = QuickAccessWindow(
            result: CaptureResult(image: try makeImage(), mode: .area, captureRect: .zero),
            settings: settings, stackCardSize: .small, screen: NSScreen.main, shareCoordinator: share, autoUpload: true
        )
        window.shouldReduceMotion = { true }
        var actions = [String]()
        window.onCopy = { actions.append("copy") }
        window.onSave = { actions.append("save") }
        window.onAnnotate = { actions.append("edit") }
        window.onPin = { actions.append("pin") }
        window.onClose = { actions.append("close") }
        window.show()
        defer { window.close() }
        try await waitUntil { window.frame.height > QuickAccessCardSize.small.panelSize.height }

        // While DeliveryFailureBar is active on a Compact card, the compact hover action
        // overlay is suppressed so hovering never overlaps the failure bar.
        XCTAssertNil(window.contentView?.firstSubview(of: NSPopUpButton.self))

        // Dismiss the upload error via the trailing close button in `[Retry] [×]`.
        let dismiss = NSPoint(x: window.frame.width - 10 - 8 - 12, y: 8 + 6 + 12)
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            window.sendEvent(try XCTUnwrap(NSEvent.mouseEvent(
                with: type, location: dismiss, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1
            )))
        }
        try await waitUntil { window.frame.size == QuickAccessCardSize.small.panelSize }
        XCTAssertTrue(window.isVisible)
        XCTAssertFalse(actions.contains("close"))

        // Once the upload error is dismissed, compact actions and shortcuts are restored.
        window.makeKey()
        func command(_ key: String, code: UInt16) throws {
            let event = try XCTUnwrap(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: .command,
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, characters: key, charactersIgnoringModifiers: key, isARepeat: false, keyCode: code
            ))
            XCTAssertTrue(window.performKeyEquivalent(with: event), key)
        }
        try command("c", code: 8)
        try command("s", code: 1)
        try command("e", code: 14)
        try command("p", code: 35)
        XCTAssertEqual(actions, ["copy", "save", "edit", "pin"])
        let more = try XCTUnwrap(window.contentView?.firstSubview(of: NSPopUpButton.self))
        XCTAssertTrue(more.isEnabled)
    }

    func testQuickAccessUploadInProgressGuardsCloseAnnotateAndSwipe() throws {
        let suite = "QuickAccessUploadGuardTests.\(UUID().uuidString)"
        let settings = AppSettings(defaults: try XCTUnwrap(UserDefaults(suiteName: suite)))
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        settings.quickAccessAutoClose = false
        let share = ShareCoordinator(destination: TestBucketShareDestination(bucket: "live"))
        let window = QuickAccessWindow(
            result: CaptureResult(image: try makeImage(), mode: .area, captureRect: .zero),
            settings: settings,
            screen: NSScreen.main,
            shareCoordinator: share,
            autoUpload: false
        )
        defer { window.orderOut(nil) }

        var fired: [String] = []
        window.onCopy = { fired.append("copy") }
        window.onSave = { fired.append("save") }
        window.onSaveAs = { fired.append("saveAs") }
        window.onAnnotate = { fired.append("annotate") }
        window.onOCR = { fired.append("ocr") }
        window.onTranslate = { fired.append("translate") }
        window.onPin = { fired.append("pin") }
        window.onShowInFinder = { fired.append("finder") }
        window.onClose = { fired.append("close") }

        window.setUploading(true)
        XCTAssertTrue(window.isUploading)
        XCTAssertFalse(window.canDismissBySwipe)

        window.requestClose()
        window.performClose(nil)
        window.requestAnnotate()
        XCTAssertTrue(fired.isEmpty, "Close and Annotate must be guarded while upload is in progress")

        let menu = try XCTUnwrap(window.contentView?.menu)
        let guardedTitles = [
            String(localized: "Copy"),
            String(localized: "Save"),
            String(localized: "Save As…"),
            String(localized: "Upload to Cloud"),
            String(localized: "Annotate"),
            String(localized: "Extract Text"),
            String(localized: "Translate"),
            String(localized: "Pin to Screen"),
            String(localized: "Show in Finder"),
            String(localized: "Close"),
        ]
        for title in guardedTitles {
            let item = try XCTUnwrap(menu.item(withTitle: title), "Missing menu item \(title)")
            XCTAssertFalse(item.isEnabled, "\(title) must be disabled while upload is in progress")
        }

        window.setUploading(false)
        XCTAssertFalse(window.isUploading)
        XCTAssertTrue(window.canDismissBySwipe)
        for title in guardedTitles {
            let item = try XCTUnwrap(menu.item(withTitle: title), "Missing menu item \(title)")
            XCTAssertTrue(item.isEnabled, "\(title) must re-enable once upload finishes")
        }

        window.requestAnnotate()
        window.requestClose()
        XCTAssertEqual(fired, ["annotate", "close"])
    }

    func testCaptureCoordinatorGuardsQuickAccessDismissalDuringUpload() throws {
        let suite = "QuickAccessCoordinatorUploadGuardTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = AppSettings(defaults: defaults)
        settings.quickAccessAutoClose = false
        let coordinator = CaptureCoordinator(settings: settings)
        let tempFile = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data([1]).write(to: tempFile)
        var revealed: [URL] = []
        coordinator.revealInFinder = { revealed.append($0) }

        let window = coordinator.showQuickAccess(
            for: CaptureResult(image: try makeImage(), mode: .area, captureRect: .zero),
            captureID: UUID(),
            autoUpload: false,
            preferredFileURL: tempFile
        )
        defer {
            window.setUploading(false)
            coordinator.closeAllQuickAccess()
            try? FileManager.default.removeItem(at: tempFile)
        }

        window.setUploading(true)
        window.onCopy?()
        window.onSave?()
        window.onSaveAs?()
        window.onAnnotate?()
        window.onPin?()
        window.onOCR?()
        window.onTranslate?()
        window.onShowInFinder?()
        window.onClose?()
        coordinator.closeAllQuickAccess()

        XCTAssertTrue(coordinator.hasQuickAccess, "Uploading Quick Access card must not be dismissed mid-upload")
        XCTAssertFalse(window.delivery.isBusy)
        XCTAssertTrue(revealed.isEmpty)

        window.setUploading(false)
        coordinator.closeAllQuickAccess()
        XCTAssertFalse(coordinator.hasQuickAccess)
    }

    func testSmallRecordingPreviewDiscardPromptShowsActionsAndSaveAsIsAvailableNormally() async throws {
        let suite = "SmallRecordingPreviewTests.\(UUID().uuidString)"
        let settings = AppSettings(defaults: try XCTUnwrap(UserDefaults(suiteName: suite)))
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        settings.quickAccessCardSize = .small

        let state = RecordingPreviewState()
        let window = RecordingPreviewWindow(
            thumbnail: nil,
            videoURL: nil,
            duration: "00:08",
            fileSize: "2.4 MB",
            state: state,
            settings: settings,
            screen: NSScreen.main,
            supportsUpload: true
        )
        window.shouldReduceMotion = { true }
        defer { window.close() }

        var saveAsCount = 0
        var uploadCount = 0
        window.onSaveAs = { saveAsCount += 1 }
        window.onUpload = { uploadCount += 1 }
        window.show()

        // Save As… is exposed normally in the context menu even before any failure.
        let menu = try XCTUnwrap(window.contentView?.menu)
        window.menuNeedsUpdate(menu)
        let saveAsItem = try XCTUnwrap(menu.item(withTitle: String(localized: "Save As…")))
        XCTAssertTrue(saveAsItem.isEnabled)
        menu.performActionForItem(at: menu.index(of: saveAsItem))
        XCTAssertEqual(saveAsCount, 1)

        // While uploading, Save and Save As… are disabled in the context menu (matching RecordingCoordinator).
        state.uploadState = .uploading
        window.menuNeedsUpdate(menu)
        XCTAssertEqual(menu.item(withTitle: String(localized: "Save"))?.isEnabled, false)
        XCTAssertEqual(menu.item(withTitle: String(localized: "Save As…"))?.isEnabled, false)
        XCTAssertEqual(menu.item(withTitle: String(localized: "Copy"))?.isEnabled, true)

        // After upload succeeds, Upload to Cloud is disabled and cannot re-trigger upload.
        state.uploadState = .succeeded
        window.menuNeedsUpdate(menu)
        XCTAssertEqual(menu.item(withTitle: String(localized: "Save"))?.isEnabled, true)
        XCTAssertEqual(menu.item(withTitle: String(localized: "Save As…"))?.isEnabled, true)
        let uploadItem = try XCTUnwrap(menu.item(withTitle: String(localized: "Upload to Cloud")))
        XCTAssertFalse(uploadItem.isEnabled)
        menu.performActionForItem(at: menu.index(of: uploadItem))
        XCTAssertEqual(uploadCount, 0)

        // Requesting close in .small mode expands the card to render Discard / Keep / Save controls.
        state.uploadState = .idle
        let baseHeight = QuickAccessCardSize.small.panelSize.height
        window.requestClose()
        XCTAssertTrue(state.isConfirmingDiscard)
        try await waitUntil { window.frame.height > baseHeight }

        func findAccessibilityButton(_ title: String, in element: AnyObject) -> AnyObject? {
            if element.accessibilityRole?() == .button,
               (element.accessibilityTitle?() == title || element.accessibilityLabel?() == title) {
                return element
            }
            for child in element.accessibilityChildren?() ?? [] {
                if let match = findAccessibilityButton(title, in: child as AnyObject) {
                    return match
                }
            }
            return nil
        }

        try await waitUntil { findAccessibilityButton(String(localized: "Discard"), in: window) != nil }
        XCTAssertNotNil(findAccessibilityButton(String(localized: "Keep"), in: window))
        XCTAssertNotNil(findAccessibilityButton(String(localized: "Save"), in: window))

        let keepButton = try XCTUnwrap(findAccessibilityButton(String(localized: "Keep"), in: window))
        _ = keepButton.accessibilityPerformPress?()
        try await waitUntil { !state.isConfirmingDiscard }
        try await waitUntil { abs(window.frame.height - baseHeight) <= 1 }
    }

    func testCompactFailureResizesStackAndRestoresAfterRecovery() async throws {
        let (shot, suite) = try makeWindow(autoClose: false, cardSize: .small, reduceMotion: true)
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        let settings = AppSettings(defaults: try XCTUnwrap(UserDefaults(suiteName: suite)))
        let other = CaptureResultPanel(settings: settings, screen: shot.targetScreen, allowsAutoDismiss: false, cardSize: .small)
        other.shouldReduceMotion = { true }
        let stack = CaptureResultStack(settings: settings)
        stack.present(shot)
        stack.present(other)
        defer {
            for panel in stack.panels {
                stack.remove(panel)
                panel.close()
            }
        }
        let original = shot.frame
        let neighbor = other.frame
        shot.delivery.begin(.save)
        shot.delivery.fail("/Volumes/" + String(repeating: "LongPath", count: 80))
        try await waitUntil { shot.frame.height > original.height }
        let scroll = try XCTUnwrap(shot.contentView?.firstSubview(of: NSScrollView.self))
        XCTAssertGreaterThan(try XCTUnwrap(scroll.documentView).bounds.height, scroll.contentSize.height)
        XCTAssertFalse(shot.frame.intersects(other.frame))
        XCTAssertEqual(other.frame.size, neighbor.size)
        XCTAssertEqual(shot.frame.width, original.width)

        stack.setCollapsed(true)
        stack.setCollapsed(false)
        XCTAssertGreaterThan(shot.frame.height, original.height)
        XCTAssertFalse(shot.frame.intersects(other.frame))
        shot.delivery.clearFailure()
        try await waitUntil { shot.frame == original && other.frame == neighbor }
    }

    func testExpandingFailureKeepsOlderPreviewVisibleWhenPageCapacityChanges() throws {
        let screen = try XCTUnwrap(NSScreen.main)
        let size = CaptureResultMetrics.panelSize
        let tall = CGSize(width: size.width, height: screen.visibleFrame.height / 2)
        let capacity = QuickAccessStackGeometry.pageCapacity(visibleFrame: screen.visibleFrame, windowSize: tall)
        try XCTSkipUnless(capacity < QuickAccessStackGeometry.pageCapacity(visibleFrame: screen.visibleFrame, windowSize: size),
                          "The display must fit two rows of regular previews.")
        let suite = "ResizingPreview.\(UUID().uuidString)"
        let settings = AppSettings(defaults: try XCTUnwrap(UserDefaults(suiteName: suite)))
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        let stack = CaptureResultStack(settings: settings)
        let cards = (0...capacity).map { _ in
            CaptureResultPanel(settings: settings, screen: screen, allowsAutoDismiss: false)
        }
        defer { cards.forEach { $0.orderOut(nil) } }
        for card in cards {
            card.shouldReduceMotion = { true }
            stack.present(card)
        }
        XCTAssertTrue(cards.allSatisfy(\.isVisible))
        let oldest = cards[0]
        oldest.page.onHeightChange?(tall.height)
        XCTAssertEqual(oldest.page.index, 1)
        XCTAssertEqual(oldest.page.count, 2)
        XCTAssertTrue(oldest.isVisible)
        XCTAssertFalse(cards[capacity].isVisible)
        oldest.page.onHeightChange?(size.height)
        XCTAssertEqual(oldest.page.index, 0)
        XCTAssertTrue(cards.allSatisfy(\.isVisible))
    }

    func testOverflowPagesRemainReachableWithoutLeakingIntoCaptures() throws {
        let screen = try XCTUnwrap(NSScreen.main)
        let suite = "OverflowPreview.\(UUID().uuidString)"
        let settings = AppSettings(defaults: try XCTUnwrap(UserDefaults(suiteName: suite)))
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        let stack = CaptureResultStack(settings: settings)
        let capacity = QuickAccessStackGeometry.pageCapacity(
            visibleFrame: screen.visibleFrame, windowSize: CaptureResultMetrics.panelSize
        )
        let cards = (0...capacity).map { _ in
            CaptureResultPanel(settings: settings, screen: screen, allowsAutoDismiss: false)
        }
        defer { cards.forEach { $0.orderOut(nil) } }
        for panel in cards { stack.present(panel) }
        XCTAssertEqual(stack.panels.count, capacity + 1)
        XCTAssertFalse(cards[0].isVisible)
        XCTAssertEqual(cards[1].page.count, 2)
        cards[1].page.select?(1)
        XCTAssertTrue(cards[0].isVisible)
        XCTAssertEqual(cards.filter(\.isVisible).count, 1)
        XCTAssertTrue(stack.beginCapture())
        XCTAssertFalse(stack.beginCapture())
        cards[0].page.select?(0)
        XCTAssertFalse(stack.endCapture())
        XCTAssertFalse(cards.contains(where: \.isVisible))
        XCTAssertTrue(stack.endCapture())
        XCTAssertFalse(cards[0].isVisible)
        XCTAssertEqual(cards.filter(\.isVisible).count, capacity)
        cards[1].page.select?(1)
        XCTAssertTrue(stack.remove(cards[0]))
        cards[0].orderOut(nil)
        XCTAssertEqual(cards[1].page.count, 1)
        XCTAssertEqual(cards.filter(\.isVisible).count, capacity)
    }

    func testProgressFromPreviousAttemptCannotOverwriteRetry() throws {
        let delivery = CaptureDelivery()
        let first = try XCTUnwrap(delivery.begin(.save))
        XCTAssertNil(delivery.begin(.copy))
        delivery.fail()
        XCTAssertEqual(delivery.failed, .save)
        let second = try XCTUnwrap(delivery.begin(.copy))
        delivery.update(0.25, for: second)
        delivery.update(0.1, for: second)
        delivery.update(1, for: first)
        XCTAssertNil(delivery.failed)
        XCTAssertEqual(delivery.progress, 0.25)
        XCTAssertEqual(delivery.active, .copy)
    }

    func testJustCapturedNeverShowsFutureRelativeTime() {
        let now = Date()
        for offset in [-5.0, -1.24, -0.98, -0.5, 0.0, 0.1] {
            XCTAssertEqual(QuickAccessView.relativeTime(for: now.addingTimeInterval(offset), now: now), String(localized: "Just now"))
        }
    }

    func testQuickAccessDragSourceProvidesNonBlockingReadyAndAsyncProviders() async throws {
        let suiteName = "QuickAccessAsyncDragTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let settings = AppSettings(defaults: defaults)
        settings.quickAccessAutoClose = false

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("QuickAccessAsyncDrag-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let store = QuickAccessDragFileStore(directory: tempDir)
        let window = QuickAccessWindow(
            result: CaptureResult(
                image: try makeImage(width: 16, height: 16),
                mode: .area,
                captureRect: CGRect(x: 0, y: 0, width: 16, height: 16)
            ),
            settings: settings,
            screen: try XCTUnwrap(NSScreen.main),
            shareCoordinator: nil,
            autoUpload: false,
            dragFileStore: store
        )
        defer { window.orderOut(nil) }
        window.show()
        settleRunLoop(for: 0.4)

        let dragSource = try XCTUnwrap(dragSourceView(in: window))
        let readyProvider = try XCTUnwrap(dragSource.readyFileURLProvider)
        let asyncProvider = try XCTUnwrap(dragSource.asyncFileURLProvider)

        XCTAssertNil(readyProvider(), "Cold card must not block synchronously in readyFileURLProvider")
        let resolvedURL = await asyncProvider()
        let preparedURL = try XCTUnwrap(resolvedURL)
        XCTAssertTrue(FileManager.default.isReadableFile(atPath: preparedURL.path))
        XCTAssertEqual(readyProvider()?.standardizedFileURL, preparedURL.standardizedFileURL)
    }

    func testSelectedTextReaderRestoresClipboardAndProtectsPromisedOrConcurrentWrites() async {
        let pasteboard = NSPasteboard(name: NSPasteboard.Name("SelectedTextReaderTests.\(UUID().uuidString)"))
        pasteboard.clearContents()
        pasteboard.setString("original-clipboard", forType: .string)

        // Normal simulated copy restores original clipboard.
        let copied = await SelectedTextReader.copySelectedText(
            pasteboard: pasteboard,
            postCopy: {
                pasteboard.clearContents()
                pasteboard.setString("selected-phrase", forType: .string)
            },
            pollInterval: .milliseconds(5),
            maxWait: .milliseconds(80)
        )
        XCTAssertEqual(copied, "selected-phrase")
        XCTAssertEqual(pasteboard.string(forType: .string), "original-clipboard")

        // Promised file payload must abort safely without clearing clipboard.
        let promisedItem = NSPasteboardItem()
        promisedItem.setData(Data("meta".utf8), forType: NSPasteboard.PasteboardType("com.apple.NSFilePromiseItemMetaData"))
        promisedItem.setString("keep-promised", forType: .string)
        pasteboard.clearContents()
        pasteboard.writeObjects([promisedItem])

        var copyTriggered = false
        let promisedResult = await SelectedTextReader.copySelectedText(
            pasteboard: pasteboard,
            postCopy: { copyTriggered = true },
            pollInterval: .milliseconds(5),
            maxWait: .milliseconds(40)
        )
        XCTAssertNil(promisedResult)
        XCTAssertFalse(copyTriggered, "Promised clipboard content must abort before clearing or posting Cmd+C")
        XCTAssertEqual(pasteboard.string(forType: .string), "keep-promised")

        // Concurrent external write during wait must not be clobbered by stale restore,
        // and must never be returned as the user's selected text.
        pasteboard.clearContents()
        pasteboard.setString("before-external", forType: .string)
        let doubleWriteResult = await SelectedTextReader.copySelectedText(
            pasteboard: pasteboard,
            postCopy: {
                // Simulate our Cmd+C followed by an immediate user copy (2 changeCount bumps).
                pasteboard.clearContents()
                pasteboard.setString("cmd-c-text", forType: .string)
                pasteboard.clearContents()
                pasteboard.setString("user-new-copy", forType: .string)
            },
            pollInterval: .milliseconds(5),
            maxWait: .milliseconds(80)
        )
        XCTAssertNil(doubleWriteResult, "A double clipboard write must never be treated as selected text")
        XCTAssertEqual(pasteboard.string(forType: .string), "user-new-copy")
    }

    func testSelectedTextReaderPostCopyCancellationWaitsBoundedInsideGateWithoutCrossContamination() async {
        let pasteboard = NSPasteboard(name: NSPasteboard.Name("SelectedTextReaderCancelTests.\(UUID().uuidString)"))
        pasteboard.clearContents()
        pasteboard.setString("original-clipboard", forType: .string)

        let postCopyFired = expectation(description: "first postCopy fired")
        let firstTask = Task { @MainActor in
            await SelectedTextReader.copySelectedText(
                pasteboard: pasteboard,
                postCopy: {
                    postCopyFired.fulfill()
                    // Simulate delayed Cmd+C arrival 50ms after posting.
                    DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(50)) {
                        pasteboard.clearContents()
                        pasteboard.setString("first-delayed-copy", forType: .string)
                    }
                },
                pollInterval: .milliseconds(10),
                maxWait: .milliseconds(150)
            )
        }

        await fulfillment(of: [postCopyFired], timeout: 1.0)
        // Cancel after Cmd+C was already posted, then immediately launch a second request.
        firstTask.cancel()

        let secondTask = Task { @MainActor in
            await SelectedTextReader.copySelectedText(
                pasteboard: pasteboard,
                postCopy: {
                    pasteboard.clearContents()
                    pasteboard.setString("second-selection", forType: .string)
                },
                pollInterval: .milliseconds(5),
                maxWait: .milliseconds(120)
            )
        }

        let firstResult = await firstTask.value
        let secondResult = await secondTask.value

        XCTAssertNil(firstResult, "Cancelled transaction must discard delayed copy")
        XCTAssertEqual(secondResult, "second-selection", "Second translation must not receive first request's delayed copy")
        XCTAssertEqual(pasteboard.string(forType: .string), "original-clipboard")
    }

    func testSelectedTextReaderAbortsWhenPasteboardBackupCannotReadAllRepresentations() async {
        let pasteboard = NSPasteboard(name: NSPasteboard.Name("SelectedTextReaderIncompleteBackup.\(UUID().uuidString)"))
        let unreadableType = NSPasteboard.PasteboardType("com.capso.test.unreadable")
        let failingProvider = FailingPasteboardDataProvider()
        let item = NSPasteboardItem()
        item.setString("keep-intact", forType: .string)
        item.setDataProvider(failingProvider, forTypes: [unreadableType])

        pasteboard.clearContents()
        pasteboard.writeObjects([item])
        let changeCountBefore = pasteboard.changeCount

        var copyPosted = false
        let result = await SelectedTextReader.copySelectedText(
            pasteboard: pasteboard,
            postCopy: { copyPosted = true },
            pollInterval: .milliseconds(5),
            maxWait: .milliseconds(40)
        )

        XCTAssertNil(result)
        XCTAssertFalse(copyPosted, "Incomplete pasteboard backup must abort before clearing or posting Cmd+C")
        XCTAssertEqual(pasteboard.changeCount, changeCountBefore)
        XCTAssertEqual(pasteboard.string(forType: .string), "keep-intact")
        XCTAssertTrue((pasteboard.types ?? []).contains(unreadableType))
    }

    func testQuickAccessDragRecoversWhenPreparedTempFileOrPreferredAutoSaveDisappears() async throws {
        let suiteName = "QuickAccessDragRecoveryTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let settings = AppSettings(defaults: defaults)
        settings.quickAccessAutoClose = false
        settings.screenshotOutputFormat = .png

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("QuickAccessDragRecovery-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        // Scenario 1: Prepared temp drag file disappears externally.
        let store = QuickAccessDragFileStore(directory: tempDir.appendingPathComponent("store", isDirectory: true))
        let window1 = QuickAccessWindow(
            result: CaptureResult(
                image: try makeImage(width: 24, height: 18),
                mode: .area,
                captureRect: CGRect(x: 0, y: 0, width: 24, height: 18)
            ),
            settings: settings,
            screen: try XCTUnwrap(NSScreen.main),
            shareCoordinator: nil,
            autoUpload: false,
            dragFileStore: store
        )
        defer { window1.orderOut(nil) }
        window1.show()
        settleRunLoop(for: 0.4)

        let dragSource1 = try XCTUnwrap(dragSourceView(in: window1))
        let ready1 = try XCTUnwrap(dragSource1.readyFileURLProvider)
        let async1 = try XCTUnwrap(dragSource1.asyncFileURLProvider)

        let initialResolved = await async1()
        let initialTempURL = try XCTUnwrap(initialResolved)
        XCTAssertTrue(FileManager.default.isReadableFile(atPath: initialTempURL.path))

        // Delete the prepared temp file externally.
        try FileManager.default.removeItem(at: initialTempURL)
        XCTAssertNil(ready1(), "Missing prepared temp file must clear stale URL")

        let regeneratedResolved = await async1()
        let regeneratedTempURL = try XCTUnwrap(regeneratedResolved)
        XCTAssertTrue(FileManager.default.isReadableFile(atPath: regeneratedTempURL.path))
        XCTAssertEqual(ready1()?.standardizedFileURL, regeneratedTempURL.standardizedFileURL)

        // Scenario 2: Reused preferred Auto-Save file is moved/deleted externally.
        let autoSavedURL = tempDir.appendingPathComponent("autosave.png")
        try Data([0x89, 0x50, 0x4E, 0x47]).write(to: autoSavedURL)
        let window2 = QuickAccessWindow(
            result: CaptureResult(
                image: try makeImage(width: 24, height: 18),
                mode: .area,
                captureRect: CGRect(x: 0, y: 0, width: 24, height: 18)
            ),
            settings: settings,
            screen: try XCTUnwrap(NSScreen.main),
            shareCoordinator: nil,
            autoUpload: false,
            preferredFileURL: autoSavedURL,
            dragFileStore: store
        )
        defer { window2.orderOut(nil) }
        window2.show()
        settleRunLoop(for: 0.4)

        let dragSource2 = try XCTUnwrap(dragSourceView(in: window2))
        let ready2 = try XCTUnwrap(dragSource2.readyFileURLProvider)
        let async2 = try XCTUnwrap(dragSource2.asyncFileURLProvider)

        XCTAssertEqual(ready2()?.standardizedFileURL, autoSavedURL.standardizedFileURL)
        try FileManager.default.removeItem(at: autoSavedURL)
        XCTAssertNil(ready2(), "Moved/deleted Auto-Save file must clear stale URL")

        let fallbackResolved = await async2()
        let fallbackTempURL = try XCTUnwrap(fallbackResolved)
        XCTAssertTrue(FileManager.default.isReadableFile(atPath: fallbackTempURL.path))
        XCTAssertNotEqual(fallbackTempURL.standardizedFileURL, autoSavedURL.standardizedFileURL)
    }

    func testQuickAccessCloseCleanupDoesNotDeleteReplacementFileWithSameTemplate() async throws {
        let suiteName = "QuickAccessSameNameCleanupTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let settings = AppSettings(defaults: defaults)
        settings.quickAccessAutoClose = false
        settings.screenshotFilenameTemplate = "FixedDragName"

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("QuickAccessSameName-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let store = QuickAccessDragFileStore(directory: tempDir)
        let fixedDate = Date(timeIntervalSince1970: 1_800)

        let firstURL: URL
        do {
            let firstWindow = QuickAccessWindow(
                result: CaptureResult(
                    image: try makeImage(width: 16, height: 16),
                    mode: .area,
                    captureRect: CGRect(x: 0, y: 0, width: 16, height: 16),
                    timestamp: fixedDate
                ),
                settings: settings,
                screen: try XCTUnwrap(NSScreen.main),
                shareCoordinator: nil,
                autoUpload: false,
                dragFileStore: store
            )
            firstWindow.show()
            settleRunLoop(for: 0.4)
            let dragSource = try XCTUnwrap(dragSourceView(in: firstWindow))
            let firstResolved = await dragSource.asyncFileURLProvider?()
            firstURL = try XCTUnwrap(firstResolved)
            XCTAssertEqual(firstURL.lastPathComponent, "FixedDragName.png")
            firstWindow.close()
        }

        // Wait briefly for card 1's serialized store removal to enqueue, then immediately
        // prepare a second card using the identical template in the same store.
        let secondWindow = QuickAccessWindow(
            result: CaptureResult(
                image: try makeImage(width: 20, height: 20),
                mode: .area,
                captureRect: CGRect(x: 0, y: 0, width: 20, height: 20),
                timestamp: fixedDate
            ),
            settings: settings,
            screen: try XCTUnwrap(NSScreen.main),
            shareCoordinator: nil,
            autoUpload: false,
            dragFileStore: store
        )
        defer { secondWindow.orderOut(nil) }
        secondWindow.show()
        settleRunLoop(for: 0.5)

        let secondDragSource = try XCTUnwrap(dragSourceView(in: secondWindow))
        let secondResolved = await secondDragSource.asyncFileURLProvider?()
        let secondURL = try XCTUnwrap(secondResolved)
        settleRunLoop(for: 0.3)

        XCTAssertTrue(
            FileManager.default.isReadableFile(atPath: secondURL.path),
            "Card 1 cleanup must never delete card 2's replacement file"
        )
    }

    func testAppDelegateRefreshShareCoordinatorIsolatesOldTargetWhileLoadingAndDeduplicatesWaiter() async throws {
        let suiteName = "AppDelegateShareIsolationTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let settings = AppSettings(defaults: defaults)
        settings.cloudShareProvider = ShareProvider.r2.rawValue
        settings.cloudShareURLPrefix = "https://cdn-a.example.com"
        settings.cloudShareBucket = "bucket-a"
        settings.cloudShareAccountID = "account-123"

        let appDelegate = AppDelegate(settings: settings)
        let capture = CaptureCoordinator(settings: settings)
        let recording = RecordingCoordinator(settings: settings)
        appDelegate.setCoordinatorsForTesting(capture: capture, recording: recording)

        let gate = GatedShareDestinationLoader()
        appDelegate.shareDestinationLoader = { snapshot in
            await gate.load(bucket: snapshot.bucket)
        }

        var capturedBuckets: [String?] = []
        appDelegate.captureAreaAndShareAction = { [weak appDelegate] in
            let url = appDelegate?.shareCoordinator?.destination.publicURL(for: "shot.png").absoluteString
            capturedBuckets.append(url)
        }

        // Load initial config A -> ready.
        appDelegate.refreshShareCoordinator()
        XCTAssertEqual(appDelegate.shareCoordinatorState, .loading)
        await gate.waitUntilRequested(bucket: "bucket-a")
        await gate.resolve(bucket: "bucket-a", destination: TestBucketShareDestination(bucket: "bucket-a"))
        try await waitUntil { appDelegate.shareCoordinatorState == .ready }
        XCTAssertNotNil(appDelegate.shareCoordinator)
        XCTAssertNotNil(capture.shareCoordinator)
        XCTAssertNotNil(recording.shareCoordinator)

        // Reconfigure A -> B: entering .loading must immediately clear old A targets.
        settings.cloudShareBucket = "bucket-b"
        appDelegate.refreshShareCoordinator()
        XCTAssertEqual(appDelegate.shareCoordinatorState, .loading)
        XCTAssertNil(appDelegate.shareCoordinator, "Old shareCoordinator must be cleared immediately on .loading")
        XCTAssertNil(capture.shareCoordinator, "CaptureCoordinator must not retain stale share target while .loading")
        XCTAssertNil(recording.shareCoordinator, "RecordingCoordinator must not retain stale share target while .loading")
        await gate.waitUntilRequested(bucket: "bucket-b")

        // Press capture-and-share twice while loading B (must deduplicate to a single waiter).
        appDelegate.performCaptureAreaAndShare()
        appDelegate.performCaptureAreaAndShare()

        // Switch B -> C before B finishes; resolving stale B must not complete or trigger capture.
        settings.cloudShareBucket = "bucket-c"
        appDelegate.refreshShareCoordinator()
        XCTAssertEqual(appDelegate.shareCoordinatorState, .loading)
        await gate.waitUntilRequested(bucket: "bucket-c")

        await gate.resolve(bucket: "bucket-b", destination: TestBucketShareDestination(bucket: "bucket-b"))
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertEqual(appDelegate.shareCoordinatorState, .loading)
        XCTAssertTrue(capturedBuckets.isEmpty, "Stale cancelled load B must not trigger capture-and-share")

        // Resolving latest C triggers capture-and-share exactly once with C's destination.
        await gate.resolve(bucket: "bucket-c", destination: TestBucketShareDestination(bucket: "bucket-c"))
        try await waitUntil { !capturedBuckets.isEmpty }
        try await Task.sleep(for: .milliseconds(30))

        XCTAssertEqual(appDelegate.shareCoordinatorState, .ready)
        XCTAssertEqual(capturedBuckets, ["https://bucket-c.example.com/shot.png"])
        XCTAssertEqual(
            capture.shareCoordinator?.destination.publicURL(for: "shot.png").absoluteString,
            "https://bucket-c.example.com/shot.png"
        )
        XCTAssertEqual(
            recording.shareCoordinator?.destination.publicURL(for: "shot.png").absoluteString,
            "https://bucket-c.example.com/shot.png"
        )
    }

    func testDeliveryFailureBarWrapsCleanlyAcrossCompactAndVerboseLocales() throws {
        let localeFixtures: [(locale: String, title: String, saveAs: String, retry: String, back: String)] = [
            ("en", "Save failed", "Save As…", "Retry", "Back"),
            ("de", "Sichern fehlgeschlagen", "Sichern unter …", "Erneut versuchen", "Zurück"),
            ("fr", "Échec de l’enregistrement", "Enregistrer sous…", "Réessayer", "Retour"),
            ("pt-BR", "Falha ao salvar", "Salvar como…", "Tentar Novamente", "Voltar"),
            ("ru", "Ошибка сохранения", "Сохранить как…", "Повторить", "Назад"),
        ]

        // Baseline single-row height at a generous width where all 3 English buttons fit on 1 row.
        let wideEnglish = makeDeliveryFailureBarHosting(
            width: 320,
            title: "Save failed",
            saveAs: "Save As…",
            retry: "Retry",
            back: "Back"
        )
        let singleRowHeight = wideEnglish.fittingSize.height

        for fixture in localeFixtures {
            for cardSize in [QuickAccessCardSize.default, .small] {
                let targetWidth = cardSize.thumbnailSize.width
                let hosting = makeDeliveryFailureBarHosting(
                    width: targetWidth,
                    title: fixture.title,
                    saveAs: fixture.saveAs,
                    retry: fixture.retry,
                    back: fixture.back
                )
                let size = hosting.fittingSize
                XCTAssertLessThanOrEqual(
                    size.width,
                    targetWidth + 0.5,
                    "DeliveryFailureBar overflowed width for \(fixture.locale) in \(cardSize)"
                )
                if cardSize == .small {
                    XCTAssertGreaterThan(
                        size.height,
                        singleRowHeight + 10,
                        "Compact DeliveryFailureBar must wrap onto multiple rows for \(fixture.locale)"
                    )
                }

                // Verify button order is [Save As…] [Retry] [Back] in reading order
                // and every button stays within bounds without overlapping siblings.
                hosting.frame = NSRect(origin: .zero, size: CGSize(width: targetWidth, height: size.height))
                hosting.layoutSubtreeIfNeeded()
                let buttons = collectButtons(in: hosting)
                if buttons.count == 3 {
                    let ordered = buttons.sorted { lhs, rhs in
                        let lf = lhs.convert(lhs.bounds, to: hosting)
                        let rf = rhs.convert(rhs.bounds, to: hosting)
                        if abs(lf.maxY - rf.maxY) > 4 {
                            return lf.maxY > rf.maxY // AppKit unflipped: higher Y is top row
                        }
                        return lf.minX < rf.minX
                    }
                    let titles = ordered.map(\.title)
                    XCTAssertEqual(
                        titles,
                        [fixture.saveAs, fixture.retry, fixture.back],
                        "Button order must be [Save As…] [Retry] [Back] for \(fixture.locale) in \(cardSize)"
                    )
                    let frames = ordered.map { $0.convert($0.bounds, to: hosting) }
                    for frame in frames {
                        XCTAssertGreaterThanOrEqual(frame.minX, -0.5)
                        XCTAssertLessThanOrEqual(frame.maxX, targetWidth + 0.5)
                    }
                    for i in 0..<frames.count {
                        for j in (i + 1)..<frames.count {
                            XCTAssertFalse(
                                frames[i].insetBy(dx: 1, dy: 1).intersects(frames[j].insetBy(dx: 1, dy: 1)),
                                "Buttons must not overlap for \(fixture.locale) in \(cardSize)"
                            )
                        }
                    }
                }
            }
        }

        // Verify a Compact QuickAccessWindow expands vertically when DeliveryFailureBar appears.
        let (compactWindow, suiteName) = try makeWindow(autoClose: false, cardSize: .small, reduceMotion: true)
        defer {
            compactWindow.orderOut(nil)
            UserDefaults.standard.removePersistentDomain(forName: suiteName)
        }
        compactWindow.show()
        settleRunLoop(for: 0.2)
        let baseHeight = compactWindow.frame.height
        XCTAssertEqual(baseHeight, QuickAccessCardSize.small.panelSize.height, accuracy: 1)

        compactWindow.delivery.begin(.save)
        compactWindow.delivery.fail("Disk full")
        settleRunLoop(for: 0.3)
        XCTAssertGreaterThan(
            compactWindow.frame.height,
            baseHeight + 40,
            "Compact QuickAccessWindow must grow naturally to accommodate wrapped DeliveryFailureBar"
        )
    }

    func testCompactCaptureResultCardSuppressesHoverActionsWhenAnyFailureIsActive() {
        func hasActionsProbe(
            delivery: CaptureDelivery,
            uploadFailure: UploadFailureToast?
        ) -> Bool {
            let card = CaptureResultCard(
                cardSize: .small,
                delivery: delivery,
                uploadFailure: uploadFailure,
                onSaveAs: {},
                onCopy: {},
                onSave: {},
                onClose: {},
                media: { Color.black },
                caption: { EmptyView() },
                actions: { CompactActionsProbeView() }
            )
            let hosting = NSHostingView(rootView: card)
            hosting.frame = NSRect(origin: .zero, size: CGSize(width: 180, height: 220))
            hosting.layoutSubtreeIfNeeded()
            return containsView(ofType: CompactActionsProbeNSView.self, in: hosting)
        }

        // 1. Idle compact card mounts the hover actions overlay.
        XCTAssertTrue(
            hasActionsProbe(delivery: CaptureDelivery(), uploadFailure: nil),
            "Idle compact card must render its hover actions overlay"
        )

        // 2. Active upload failure must hide the compact hover actions overlay so it never overlaps DeliveryFailureBar.
        let uploadFailure = UploadFailureToast(message: "Upload failed", onRetry: {}, onDismiss: {})
        XCTAssertFalse(
            hasActionsProbe(delivery: CaptureDelivery(), uploadFailure: uploadFailure),
            "Compact hover actions must be suppressed while uploadFailure is active"
        )

        // 3. Active save/copy delivery failure must also suppress compact hover actions.
        let failedDelivery = CaptureDelivery()
        failedDelivery.begin(.save)
        failedDelivery.fail("Permission denied")
        XCTAssertFalse(
            hasActionsProbe(delivery: failedDelivery, uploadFailure: nil),
            "Compact hover actions must be suppressed while delivery.failed is active"
        )
    }

    func testQuickAccessEvictionProtectsUploadingAndUploadFailedCards() throws {
        let suiteName = "QuickAccessEvictionUploadProtection.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        let settings = AppSettings(defaults: defaults)
        settings.quickAccessAutoClose = false
        let coordinator = CaptureCoordinator(settings: settings, shouldReduceMotion: { true })
        let result = CaptureResult(
            image: try makeImage(),
            mode: .area,
            captureRect: CGRect(x: 100, y: 100, width: 640, height: 480)
        )
        var windows: [QuickAccessWindow] = []
        defer {
            coordinator.closeAllQuickAccess()
            windows.forEach { $0.orderOut(nil) }
            defaults.removePersistentDomain(forName: suiteName)
        }

        for _ in 0..<5 {
            windows.append(coordinator.showQuickAccess(for: result, captureID: UUID(), autoUpload: false))
        }
        settleRunLoop(for: 0.2)

        // Protect oldest card (#0) as actively uploading, and #1 as displaying an unresolved upload failure.
        windows[0].setUploading(true)
        windows[0].setUploadAutoDismissHeld(true)
        windows[1].setUploadAutoDismissHeld(true)

        XCTAssertTrue(windows[0].isProtectedFromEviction)
        XCTAssertTrue(windows[1].isProtectedFromEviction)
        XCTAssertFalse(windows[2].isProtectedFromEviction)

        // 6th capture must skip #0 and #1 and evict #2 instead.
        let sixth = coordinator.showQuickAccess(for: result, captureID: UUID(), autoUpload: false)
        windows.append(sixth)
        settleRunLoop(for: 0.2)

        XCTAssertTrue(windows[0].isVisible, "Actively uploading card must be protected from queue eviction")
        XCTAssertTrue(windows[1].isVisible, "Card with unresolved upload failure must be protected from queue eviction")
        XCTAssertFalse(windows[2].isVisible, "Oldest unprotected card (#2) should be evicted instead")
        XCTAssertTrue(sixth.isVisible)

        // Once upload failure on #1 is dismissed, #1 becomes eligible for eviction on the next capture while #0 stays protected.
        windows[1].setUploadAutoDismissHeld(false)
        XCTAssertFalse(windows[1].isProtectedFromEviction)

        let seventh = coordinator.showQuickAccess(for: result, captureID: UUID(), autoUpload: false)
        windows.append(seventh)
        settleRunLoop(for: 0.2)

        XCTAssertTrue(windows[0].isVisible, "Actively uploading card (#0) must remain protected")
        XCTAssertFalse(windows[1].isVisible, "Cleared upload-failure card (#1) should now be evicted")
        XCTAssertTrue(seventh.isVisible)
    }

    private func makeDeliveryFailureBarHosting(
        width: CGFloat,
        title: String,
        saveAs: String,
        retry: String,
        back: String
    ) -> NSHostingView<AnyView> {
        let model = DeliveryFailureBar.Model(
            title: title,
            reason: nil,
            secondaryTitle: saveAs,
            onSecondary: {},
            onRetry: {},
            dismissLabel: back,
            usesCloseIconForDismiss: false,
            onDismiss: {},
            retryLabel: retry
        )
        let view = AnyView(
            DeliveryFailureBar(model: model)
                .frame(width: width)
                .fixedSize(horizontal: false, vertical: true)
        )
        let hosting = NSHostingView(rootView: view)
        hosting.layoutSubtreeIfNeeded()
        return hosting
    }

    private func collectButtons(in root: NSView) -> [NSButton] {
        var result: [NSButton] = []
        var stack: [NSView] = [root]
        while let current = stack.popLast() {
            if let button = current as? NSButton {
                result.append(button)
            }
            stack.append(contentsOf: current.subviews)
        }
        return result
    }

    private func containsView<T: NSView>(ofType type: T.Type, in root: NSView) -> Bool {
        var stack: [NSView] = [root]
        while let current = stack.popLast() {
            if current is T { return true }
            stack.append(contentsOf: current.subviews)
        }
        return false
    }

    private func waitUntil(
        timeout: Duration = .seconds(2),
        condition: @MainActor () -> Bool
    ) async throws {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("Timed out waiting for condition")
    }

    private func makeWindow(
        autoClose: Bool,
        interval: Int = 5,
        position: QuickAccessPosition = .bottomRight,
        cardSize: QuickAccessCardSize = .default,
        image: CGImage? = nil,
        reduceMotion: Bool = false
    ) throws -> (QuickAccessWindow, String) {
        let suiteName = "QuickAccessWindowPresentationTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        let settings = AppSettings(defaults: defaults)
        settings.quickAccessAutoClose = autoClose
        settings.quickAccessAutoCloseInterval = interval
        settings.quickAccessPosition = position
        settings.quickAccessCardSize = cardSize

        let window = QuickAccessWindow(
            result: CaptureResult(
                image: try image ?? makeImage(),
                mode: .area,
                captureRect: CGRect(x: 0, y: 0, width: 8, height: 6)
            ),
            settings: settings,
            screen: try XCTUnwrap(NSScreen.main),
            shareCoordinator: nil,
            autoUpload: false
        )
        window.shouldReduceMotion = { reduceMotion }
        return (window, suiteName)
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
            let window = coordinator.showQuickAccess(for: result, captureID: UUID(), autoUpload: false)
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

private final class CompactActionsProbeNSView: NSView {}

private struct CompactActionsProbeView: NSViewRepresentable {
    func makeNSView(context: Context) -> CompactActionsProbeNSView { CompactActionsProbeNSView() }
    func updateNSView(_ nsView: CompactActionsProbeNSView, context: Context) {}
}

private final class FailingPasteboardDataProvider: NSObject, NSPasteboardItemDataProvider {
    func pasteboard(_ pasteboard: NSPasteboard?, item: NSPasteboardItem, provideDataForType type: NSPasteboard.PasteboardType) {
        // Intentionally fail to supply data so `item.data(forType:)` returns nil.
    }
}

private struct TestBucketShareDestination: ShareDestination {
    let bucket: String

    func upload(file: URL, key: String, contentType: String) async throws -> URL {
        publicURL(for: key)
    }

    func delete(key: String) async throws {}
    func validateConfig() async throws {}

    func publicURL(for key: String) -> URL {
        URL(string: "https://\(bucket).example.com/\(key)")!
    }
}

private actor GatedShareDestinationLoader {
    private var requestedBuckets: Set<String> = []
    private var requestWaiters: [String: [CheckedContinuation<Void, Never>]] = [:]
    private var loadContinuations: [String: CheckedContinuation<(any ShareDestination)?, Never>] = [:]

    func load(bucket: String) async -> (any ShareDestination)? {
        requestedBuckets.insert(bucket)
        if let waiters = requestWaiters.removeValue(forKey: bucket) {
            for waiter in waiters {
                waiter.resume()
            }
        }
        return await withCheckedContinuation { continuation in
            loadContinuations[bucket] = continuation
        }
    }

    func waitUntilRequested(bucket: String) async {
        if requestedBuckets.contains(bucket) { return }
        await withCheckedContinuation { continuation in
            requestWaiters[bucket, default: []].append(continuation)
        }
    }

    func resolve(bucket: String, destination: (any ShareDestination)?) {
        loadContinuations.removeValue(forKey: bucket)?.resume(returning: destination)
    }
}
