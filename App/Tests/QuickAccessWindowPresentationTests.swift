import AppKit
import CaptureKit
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
        XCTAssertEqual(window.frame.size, CGSize(width: 288, height: 200))
        XCTAssertEqual(view.cardSize.thumbnailSize, CGSize(width: 268, height: 142))
        XCTAssertLessThanOrEqual(thumbnail.width, Int(268 * scale))
        XCTAssertLessThanOrEqual(thumbnail.height, Int(142 * scale))
        XCTAssertEqual(view.captureImage.width, 4096)
        XCTAssertEqual(view.captureImage.height, 2048)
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

            let first = coordinator.showQuickAccess(for: result, entryID: UUID(), autoUpload: false)
            settings.quickAccessCardSize = .default
            let second = coordinator.showQuickAccess(for: result, entryID: UUID(), autoUpload: false)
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
            XCTAssertEqual(view.thumbnail.size.height, 85 * scale, accuracy: 1)
            XCTAssertEqual(view.captureImage.width, result.image.width)

            coordinator.closeAllQuickAccess()
            let fresh = coordinator.showQuickAccess(for: result, entryID: UUID(), autoUpload: false)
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
                let first = coordinator.showQuickAccess(for: result, entryID: UUID(), autoUpload: false)
                let second = coordinator.showQuickAccess(for: result, entryID: UUID(), autoUpload: false)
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

    func testShowPresentsVisibleKeyWindow() throws {
        let (window, defaultsSuiteName) = try makeWindow(autoClose: false)
        defer {
            window.orderOut(nil)
            UserDefaults.standard.removePersistentDomain(forName: defaultsSuiteName)
        }

        window.show()
        settleRunLoop(for: 0.4)

        XCTAssertTrue(window.isVisible)
        XCTAssertTrue(window.isKeyWindow)
        settleRunLoop(for: 0.3)
        XCTAssertTrue(window.isVisible)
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
        for (index, item) in menu.items.enumerated() {
            XCTAssertEqual(item.keyEquivalent, "")
            if !item.isSeparatorItem { menu.performActionForItem(at: index) }
        }
        XCTAssertEqual(calls, ["copy", "save", "saveAs", "annotate", "ocr", "translate", "pin", "finder", "close"])
        window.onShowInFinder = nil
        XCTAssertEqual(titles(), groups + [close])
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
        let saved = coordinator.showQuickAccess(for: result, entryID: UUID(), autoUpload: false, preferredFileURL: url)
        let menu = try XCTUnwrap(saved.contentView?.menu)
        let index = try XCTUnwrap(menu.items.firstIndex { $0.title == title })
        menu.performActionForItem(at: index)
        XCTAssertEqual(revealed, [url])
        XCTAssertFalse(coordinator.hasQuickAccess)

        let deleted = coordinator.showQuickAccess(for: result, entryID: UUID(), autoUpload: false, preferredFileURL: url)
        try FileManager.default.removeItem(at: url)
        let deletedMenu = try XCTUnwrap(deleted.contentView?.menu)
        deleted.menuNeedsUpdate(deletedMenu)
        XCTAssertNil(deletedMenu.item(withTitle: title))
        deleted.onShowInFinder?()
        XCTAssertEqual(revealed, [url])
        for preferredURL in [url, nil] {
            let card = coordinator.showQuickAccess(
                for: result, entryID: UUID(), autoUpload: false, preferredFileURL: preferredURL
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

    func testCaptureTemporarilyHidesAndRestoresQuickAccessCard() throws {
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

        let wasVisibleDuringCapture = coordinator.withQuickAccessHidden {
            preview.isVisible
        }

        XCTAssertFalse(wasVisibleDuringCapture)
        XCTAssertTrue(preview.isVisible, "The preview should return after capture sampling")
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

    private func makeWindow(
        autoClose: Bool,
        interval: Int = 5,
        position: QuickAccessPosition = .bottomRight,
        cardSize: QuickAccessCardSize = .default,
        image: CGImage? = nil
    ) throws -> (QuickAccessWindow, String) {
        let suiteName = "QuickAccessWindowPresentationTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        let settings = AppSettings(defaults: defaults)
        settings.quickAccessAutoClose = autoClose
        settings.quickAccessAutoCloseInterval = interval
        settings.quickAccessPosition = position
        settings.quickAccessCardSize = cardSize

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
}
