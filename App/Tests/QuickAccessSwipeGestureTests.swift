import AppKit
import CaptureKit
import SharedKit
import SwiftUI
import XCTest
@testable import Capso

@MainActor
final class QuickAccessSwipeGestureTests: XCTestCase {
    private var suiteNames: [String] = []
    private var openWindows: [NSWindow] = []

    override func tearDown() async throws {
        await MainActor.run {
            openWindows.forEach { $0.orderOut(nil) }
            openWindows = []
            suiteNames.forEach { UserDefaults.standard.removePersistentDomain(forName: $0) }
            suiteNames = []
        }
    }

    func testSwipeTowardsAnchoredEdgeDiscardsLikeTheCloseButton() throws {
        for (position, dx) in [
            (QuickAccessPosition.bottomRight, CGFloat(14)),
            (.bottomLeft, -14),
            (.centerScreen, 14),
            (.centerScreen, -14),
        ] {
            let window = try makeShownWindow(position: position)
            var closeCount = 0
            window.onClose = {
                closeCount += 1
                window.close()
            }

            swipe(window, fingerDx: dx, steps: 10)
            settleRunLoop(for: 0.5)

            XCTAssertEqual(closeCount, 1, "\(position) \(dx)")
            XCTAssertFalse(window.isVisible, "\(position) \(dx)")
            let screenFrame = window.targetScreen.frame
            XCTAssertGreaterThanOrEqual(window.frame.minX, screenFrame.minX)
            XCTAssertLessThanOrEqual(window.frame.maxX, screenFrame.maxX)
        }
    }

    func testSwipeAwayFromAnchoredEdgeSettlesBack() throws {
        for (position, dx) in [(QuickAccessPosition.bottomRight, CGFloat(-14)), (.bottomLeft, 14)] {
            let window = try makeShownWindow(position: position)
            let restingFrame = window.frame
            var closeCount = 0
            window.onClose = { closeCount += 1 }

            swipe(window, fingerDx: dx, steps: 10)
            settleRunLoop(for: 0.5)

            XCTAssertEqual(closeCount, 0)
            XCTAssertTrue(window.isVisible)
            XCTAssertEqual(window.frame, restingFrame)
            XCTAssertEqual(window.alphaValue, 1)
            XCTAssertEqual(window.contentView?.layer?.transform.m41 ?? 1, 0)
        }
    }

    func testShortSlowSwipeSettlesBack() throws {
        let window = try makeShownWindow(position: .bottomRight)
        let restingFrame = window.frame
        var closeCount = 0
        window.onClose = { closeCount += 1 }

        swipe(window, fingerDx: 4, steps: 8, interval: 0.05)
        settleRunLoop(for: 0.5)

        XCTAssertEqual(closeCount, 0)
        XCTAssertEqual(window.frame, restingFrame)
    }

    func testMouseWheelDoesNotMoveTheCard() throws {
        let window = try makeShownWindow(position: .bottomRight)
        let restingFrame = window.frame
        var closeCount = 0
        window.onClose = { closeCount += 1 }

        for _ in 0..<10 {
            window.sendEvent(try scrollEvent(window: window, fingerDx: 20, fingerDy: 0, phase: nil))
        }
        settleRunLoop(for: 0.3)

        XCTAssertEqual(closeCount, 0)
        XCTAssertEqual(window.frame, restingFrame)
    }

    func testSwipeDownAsksToCollapseAndSwipeUpAsksToExpand() throws {
        let window = try makeShownWindow(position: .bottomRight)
        var requests: [String] = []
        window.onCollapseRequested = { requests.append("collapse") }
        window.onExpandRequested = { requests.append("expand") }

        swipe(window, fingerDy: -10, steps: 8)
        swipe(window, fingerDy: 10, steps: 8)

        XCTAssertEqual(requests, ["collapse"], "An expanded card only collapses")
    }

    func testCollapsedStackTucksIntoBottomStripAndComesBack() throws {
        let (coordinator, settings) = try makeCoordinator(autoCloseInterval: nil)
        let windows = (0..<3).map { _ in showCard(coordinator) }
        settleRunLoop(for: 0.8)
        let expandedFrames = windows.map(\.frame)

        swipe(windows[1], fingerDy: -10, steps: 8)
        settleRunLoop(for: 0.5)

        let screen = windows[0].targetScreen
        let strip = QuickAccessStackGeometry.collapsedFrame(
            position: settings.quickAccessPosition,
            screenFrame: screen.frame,
            visibleFrame: screen.visibleFrame,
            windowSize: CGSize(width: 288, height: 200),
            peekHeight: QuickAccessWindow.collapsedPeekHeight
        )
        XCTAssertTrue(coordinator.isQuickAccessCollapsed)
        for window in windows {
            XCTAssertTrue(window.isCollapsed)
            XCTAssertTrue(window.isVisible)
            XCTAssertEqual(window.frame, strip)
            // The card keeps its size; the window only clips it.
            XCTAssertEqual(window.cardHostingView.frame.size, CGSize(width: 288, height: 200))
            XCTAssertEqual(window.cardHostingView.frame.maxY, window.contentView?.bounds.maxY)
        }

        swipe(windows[2], fingerDy: 10, steps: 8)
        settleRunLoop(for: 0.5)

        XCTAssertFalse(coordinator.isQuickAccessCollapsed)
        XCTAssertEqual(windows.map(\.frame), expandedFrames)
        XCTAssertTrue(windows.allSatisfy { !$0.isCollapsed })
    }

    func testClickOnCollapsedCardExpandsTheStack() throws {
        let (coordinator, _) = try makeCoordinator(autoCloseInterval: nil)
        let window = showCard(coordinator)
        settleRunLoop(for: 0.8)
        let expandedFrame = window.frame
        coordinator.setQuickAccessStackCollapsed(true, on: window.targetScreen)
        settleRunLoop(for: 0.5)

        window.sendEvent(try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseDown,
            location: NSPoint(x: 140, y: 10),
            modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber,
            context: nil,
            eventNumber: 0,
            clickCount: 1,
            pressure: 1
        )))
        settleRunLoop(for: 0.5)

        XCTAssertFalse(coordinator.isQuickAccessCollapsed)
        XCTAssertEqual(window.frame, expandedFrame)
    }

    func testNewCaptureExpandsCollapsedStack() throws {
        let (coordinator, _) = try makeCoordinator(autoCloseInterval: nil)
        let first = showCard(coordinator)
        settleRunLoop(for: 0.8)
        coordinator.setQuickAccessStackCollapsed(true, on: first.targetScreen)
        settleRunLoop(for: 0.5)

        let second = showCard(coordinator)
        settleRunLoop(for: 0.8)

        XCTAssertFalse(coordinator.isQuickAccessCollapsed)
        XCTAssertFalse(first.isCollapsed)
        XCTAssertEqual(first.frame.height, 200)
        XCTAssertEqual(second.frame.height, 200)
    }

    func testCollapsedCardWaitsForAutoCloseUntilExpanded() throws {
        let (coordinator, _) = try makeCoordinator(autoCloseInterval: 1)
        let window = showCard(coordinator)
        settleRunLoop(for: 0.6)
        coordinator.setQuickAccessStackCollapsed(true, on: window.targetScreen)

        settleRunLoop(for: 1.6)
        XCTAssertTrue(window.isVisible, "A collapsed card stays until brought back")

        coordinator.setQuickAccessStackCollapsed(false, on: window.targetScreen)
        settleRunLoop(for: 1.8)
        XCTAssertFalse(window.isVisible, "Auto-close resumes once the card is back")
    }

    func testSwipeOnlyDiscardsTheCardItLandsOn() throws {
        let (coordinator, _) = try makeCoordinator(autoCloseInterval: nil)
        let windows = (0..<3).map { _ in showCard(coordinator) }
        settleRunLoop(for: 0.8)

        swipe(windows[1], fingerDx: 14, steps: 10)
        settleRunLoop(for: 0.8)

        XCTAssertEqual(windows.map(\.isVisible), [true, false, true])
        XCTAssertTrue(coordinator.canReopenQuickAccess, "A swiped-away card can be reopened like a closed one")
    }

    func testThumbnailIsADragSourceThatStillOpensThePreviewOnDoubleClick() throws {
        let window = try makeShownWindow(position: .bottomRight)
        window.contentView?.layoutSubtreeIfNeeded()
        let dragSources = allSubviews(of: window.contentView).compactMap { $0 as? DragSourceNSView }
        XCTAssertEqual(dragSources.count, 2, "The drag button and the thumbnail")
        let thumbnailSource = try XCTUnwrap(dragSources.first { $0.bounds.width > 200 })
        XCTAssertEqual(thumbnailSource.bounds.size, CGSize(width: 268, height: 142))
        XCTAssertNotNil(thumbnailSource.fileURLProvider())

        var previewCount = 0
        thumbnailSource.onDoubleClick = { previewCount += 1 }
        let center = thumbnailSource.convert(
            NSPoint(x: thumbnailSource.bounds.midX, y: thumbnailSource.bounds.midY),
            to: nil
        )
        for clickCount in 1...2 {
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                let event = try XCTUnwrap(NSEvent.mouseEvent(
                    with: type,
                    location: center,
                    modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime,
                    windowNumber: window.windowNumber,
                    context: nil,
                    eventNumber: 0,
                    clickCount: clickCount,
                    pressure: 1
                ))
                type == .leftMouseDown ? thumbnailSource.mouseDown(with: event) : thumbnailSource.mouseUp(with: event)
            }
        }
        XCTAssertEqual(previewCount, 1)
    }

    // MARK: - Helpers

    private func makeShownWindow(position: QuickAccessPosition) throws -> QuickAccessWindow {
        let settings = try makeSettings(autoCloseInterval: nil)
        settings.quickAccessPosition = position
        let window = QuickAccessWindow(
            result: CaptureResult(
                image: try makeImage(),
                mode: .area,
                captureRect: CGRect(x: 0, y: 0, width: 8, height: 6)
            ),
            settings: settings,
            screen: try XCTUnwrap(NSScreen.main),
            shareCoordinator: nil,
            autoUpload: false
        )
        openWindows.append(window)
        window.show()
        settleRunLoop(for: 0.6)
        return window
    }

    private func makeCoordinator(autoCloseInterval: Int?) throws -> (CaptureCoordinator, AppSettings) {
        let settings = try makeSettings(autoCloseInterval: autoCloseInterval)
        return (CaptureCoordinator(settings: settings), settings)
    }

    private func makeSettings(autoCloseInterval: Int?) throws -> AppSettings {
        let suiteName = "QuickAccessSwipeGestureTests.\(UUID().uuidString)"
        suiteNames.append(suiteName)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        let settings = AppSettings(defaults: defaults)
        settings.quickAccessAutoClose = autoCloseInterval != nil
        if let autoCloseInterval { settings.quickAccessAutoCloseInterval = autoCloseInterval }
        settings.quickAccessPosition = .bottomRight
        return settings
    }

    private func showCard(_ coordinator: CaptureCoordinator) -> QuickAccessWindow {
        let window = coordinator.showQuickAccess(
            for: CaptureResult(
                image: try! makeImage(),
                mode: .area,
                captureRect: CGRect(x: 100, y: 100, width: 640, height: 480)
            ),
            entryID: UUID(),
            autoUpload: false
        )
        openWindows.append(window)
        return window
    }

    /// Sends a trackpad swipe: began, `steps` changes of the given finger
    /// movement, then ended.
    private func swipe(
        _ window: NSWindow,
        fingerDx: CGFloat = 0,
        fingerDy: CGFloat = 0,
        steps: Int,
        interval: TimeInterval = 0.008
    ) {
        do {
            window.sendEvent(try scrollEvent(window: window, fingerDx: 0, fingerDy: 0, phase: .began))
            for _ in 0..<steps {
                window.sendEvent(try scrollEvent(window: window, fingerDx: fingerDx, fingerDy: fingerDy, phase: .changed))
                settleRunLoop(for: interval)
            }
            window.sendEvent(try scrollEvent(window: window, fingerDx: 0, fingerDy: 0, phase: .ended))
        } catch {
            XCTFail("Could not synthesize scroll event: \(error)")
        }
    }

    private func scrollEvent(
        window: NSWindow,
        fingerDx: CGFloat,
        fingerDy: CGFloat,
        phase: CGScrollPhase?
    ) throws -> NSEvent {
        func make(dx: CGFloat, dy: CGFloat) throws -> NSEvent {
            let cgEvent = try XCTUnwrap(CGEvent(
                scrollWheelEvent2Source: nil,
                units: .pixel,
                wheelCount: 2,
                wheel1: Int32(dy),
                wheel2: Int32(dx),
                wheel3: 0
            ))
            if let phase {
                cgEvent.setIntegerValueField(.scrollWheelEventScrollPhase, value: Int64(phase.rawValue))
            }
            cgEvent.location = CGPoint(x: window.frame.midX, y: window.frame.midY)
            // Synthesized events carry no time; the flick detection needs it.
            cgEvent.timestamp = CGEventTimestamp(ProcessInfo.processInfo.systemUptime * 1e9)
            return try XCTUnwrap(NSEvent(cgEvent: cgEvent))
        }

        // Ask the event which way its deltas move the fingers (that follows
        // the natural scrolling setting), then build the requested movement.
        let probe = try make(dx: 1, dy: 1)
        let unit = QuickAccessSwipeTracker.fingerDelta(
            scrollingDeltaX: probe.scrollingDeltaX,
            scrollingDeltaY: probe.scrollingDeltaY,
            isDirectionInvertedFromDevice: probe.isDirectionInvertedFromDevice
        )
        return try make(dx: fingerDx * unit.dx, dy: fingerDy * unit.dy)
    }

    private func allSubviews(of view: NSView?) -> [NSView] {
        guard let view else { return [] }
        return view.subviews + view.subviews.flatMap { allSubviews(of: $0) }
    }

    private func makeImage() throws -> CGImage {
        let context = try XCTUnwrap(CGContext(
            data: nil,
            width: 8,
            height: 6,
            bitsPerComponent: 8,
            bytesPerRow: 32,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.setFillColor(CGColor(gray: 0.5, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 8, height: 6))
        return try XCTUnwrap(context.makeImage())
    }

    private func settleRunLoop(for interval: TimeInterval) {
        RunLoop.current.run(until: Date().addingTimeInterval(interval))
    }
}
