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

    func testSwipingAgainBeforeTheCardSettlesKeepsItsPlace() throws {
        for position in [QuickAccessPosition.bottomRight, .centerScreen] {
            let window = try makeShownWindow(position: position)
            let restingFrame = window.frame

            swipe(window, fingerDx: 10, steps: 6, interval: 0.03)
            settleRunLoop(for: 0.05)
            swipe(window, fingerDx: 10, steps: 6, interval: 0.03)
            settleRunLoop(for: 0.6)

            XCTAssertTrue(window.isVisible)
            XCTAssertEqual(window.frame, restingFrame, "\(position)")
            XCTAssertEqual(window.alphaValue, 1)
            XCTAssertEqual(window.contentView?.layer?.transform.m41 ?? 1, 0)
        }
    }

    func testSwipeDoesNothingWhenTurnedOff() throws {
        let window = try makeShownWindow(position: .bottomRight, swipeGestures: false)
        let restingFrame = window.frame
        window.onClose = { XCTFail("A swipe closed the card") }

        swipe(window, fingerDx: 14, steps: 10)
        settleRunLoop(for: 0.3)

        XCTAssertEqual(window.frame, restingFrame)
    }

    func testAutoCloseWaitsWhileTheCardIsHeldBySwipe() throws {
        let (coordinator, _) = try makeCoordinator(autoCloseInterval: 1)
        let window = showCard(coordinator)
        settleRunLoop(for: 0.6)
        XCTAssertTrue(window.canFollowPointer)
        window.sendEvent(try scrollEvent(window: window, fingerDx: 0, fingerDy: 0, phase: .began))
        window.sendEvent(try scrollEvent(window: window, fingerDx: 30, fingerDy: 0, phase: .changed))

        settleRunLoop(for: 1.3)
        XCTAssertTrue(window.isVisible)
        XCTAssertFalse(window.canFollowPointer)

        window.pointerLocation = { NSPoint(x: -99_999, y: -99_999) }
        window.sendEvent(try scrollEvent(window: window, fingerDx: 0, fingerDy: 0, phase: .cancelled))
        settleRunLoop(for: 1.8)
        XCTAssertFalse(window.isVisible, "Auto-close resumes after the swipe")
    }

    func testSwipeThatNeverEndsPutsTheCardBack() throws {
        let window = try makeShownWindow(position: .bottomLeft)
        let restingFrame = window.frame
        func startSwipe() throws {
            window.sendEvent(try scrollEvent(window: window, fingerDx: 0, fingerDy: 0, phase: .began))
            window.sendEvent(try scrollEvent(window: window, fingerDx: -65, fingerDy: 0, phase: .changed))
            XCTAssertLessThan(window.alphaValue, 1)
        }

        try startSwipe()
        settleRunLoop(for: 0.1)
        window.sendEvent(try scrollEvent(window: window, fingerDx: 0, fingerDy: 0, phase: .began))
        window.sendEvent(try scrollEvent(window: window, fingerDx: 0, fingerDy: 0, phase: .ended))
        settleRunLoop(for: 0.4)
        XCTAssertEqual(window.frame, restingFrame, "The next swipe cleans up the lost one")
        XCTAssertEqual(window.alphaValue, 1)
        XCTAssertEqual(window.contentView?.layer?.transform.m41 ?? 1, 0)

        try startSwipe()
        settleRunLoop(for: 2.5)
        XCTAssertEqual(window.frame, restingFrame, "The card comes back on its own")
        XCTAssertEqual(window.alphaValue, 1)
        XCTAssertEqual(window.contentView?.layer?.transform.m41 ?? 1, 0)
        XCTAssertTrue(window.canFollowPointer)
    }

    func testDragCancelledWhileTheCardSettlesLeavesItOpaque() throws {
        let window = try makeShownWindow(position: .bottomRight)
        let restingFrame = window.frame
        let view = try XCTUnwrap(window.contentView as? NSHostingView<QuickAccessView>).rootView

        swipe(window, fingerDx: 10, steps: 7, interval: 0.03)
        settleRunLoop(for: 0.05)
        view.onDragStarted()
        settleRunLoop(for: 0.4)
        XCTAssertEqual(window.alphaValue, 0, "The card stays hidden while its file is dragged")
        view.onDragEnded(false)
        settleRunLoop(for: 0.3)

        XCTAssertEqual(window.alphaValue, 1)
        XCTAssertEqual(window.frame, restingFrame)
    }

    func testTrackpadScrollOnUploadErrorScrollsOnlyItsReason() throws {
        try checkScrollingUploadError(String(repeating: "Folder/", count: 100))
    }

    func testNarrowMultilineUploadErrorStillScrollsBelowClose() throws {
        try checkScrollingUploadError("Upload failed: E: x" + String(repeating: "\nx", count: 20))
    }

    private func checkScrollingUploadError(_ message: String) throws {
        let settings = try makeSettings(autoCloseInterval: nil)
        settings.quickAccessSwipeGestures = true
        let panel = CaptureResultPanel(settings: settings, screen: NSScreen.main, allowsAutoDismiss: false)
        panel.shouldReduceMotion = { true }
        let toast = UploadFailureToast(message: message, onRetry: {}, onDismiss: {})
        panel.host(CaptureResultCard(delivery: CaptureDelivery(), page: panel.page, uploadFailure: toast,
                                     onCopy: {}, onSave: {}, onClose: {}) {
            Color.gray
        } caption: { Text("Preview") } actions: { EmptyView() })
        let stack = CaptureResultStack(settings: settings)
        stack.present(panel)
        defer {
            stack.remove(panel)
            panel.close()
        }
        settleRunLoop(for: 0.1)

        let scroll = try XCTUnwrap(panel.contentView?.firstSubview(of: NSScrollView.self))
        let frame = scroll.convert(scroll.bounds, to: nil)
        XCTAssertLessThanOrEqual(frame.maxY, panel.frame.height - 8 - 40)
        XCTAssertGreaterThanOrEqual(frame.minY, 8 + 34 + 8 + 8 + 24)
        let restingFrame = panel.frame
        let screenHeight = try XCTUnwrap(NSScreen.screens.first).frame.height
        // These synthetic events have no window, so supply the local point in Quartz coordinates.
        let point = CGPoint(x: frame.midX, y: screenHeight - frame.midY)
        for phase in [CGScrollPhase.began, .changed, .changed, .changed, .ended] {
            panel.sendEvent(try wheelEvent(at: point, dx: 0, dy: phase == .changed ? -20 : 0, phase: phase))
            settleRunLoop(for: 0.01)
        }
        XCTAssertGreaterThan(scroll.contentView.bounds.minY, 0)
        XCTAssertFalse(stack.isCollapsed)
        XCTAssertEqual(panel.frame, restingFrame)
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

    func testSwipeOnlyDiscardsTheCardItLandsOn() throws {
        let (coordinator, _) = try makeCoordinator(autoCloseInterval: nil)
        let windows = (0..<3).map { _ in showCard(coordinator) }
        settleRunLoop(for: 0.8)

        swipe(windows[1], fingerDx: 14, steps: 10)
        settleRunLoop(for: 0.8)

        XCTAssertEqual(windows.map(\.isVisible), [true, false, true])
        XCTAssertTrue(coordinator.canReopenQuickAccess, "A swiped-away card can be reopened like a closed one")
    }

    func testCollapsedStackTucksIntoBottomStripAndComesBack() throws {
        let (coordinator, settings) = try makeCoordinator(autoCloseInterval: nil)
        let windows = (0..<3).map { _ in showCard(coordinator) }
        settleRunLoop(for: 0.8)
        let expandedFrames = windows.map(\.frame)

        swipe(windows[1], fingerDy: 10, steps: 8)
        XCTAssertFalse(windows[1].isCollapsed, "Swiping up on an expanded card does nothing")
        swipe(windows[1], fingerDy: -10, steps: 8)
        settleRunLoop(for: 0.5)

        let screen = windows[0].targetScreen
        let strip = QuickAccessStackGeometry.collapsedFrame(
            position: settings.quickAccessPosition,
            screenFrame: screen.frame,
            visibleFrame: screen.visibleFrame,
            windowSize: windows[0].cardSize.panelSize,
            peekHeight: QuickAccessWindow.collapsedPeekHeight
        )
        for window in windows {
            XCTAssertTrue(window.isCollapsed)
            XCTAssertTrue(window.isVisible)
            XCTAssertEqual(window.frame, QuickAccessWindow.integralOriginFrame(strip))
            XCTAssertFalse(window.isKeyWindow, "Keys must not reach a card that is tucked away")
            XCTAssertFalse(window.canBecomeKey)
            XCTAssertFalse(window.canFollowPointer)
        }

        swipe(windows[2], fingerDx: 14, steps: 10)
        XCTAssertTrue(windows[2].isVisible, "A sideways swipe does not discard a tucked-away card")
        swipe(windows[2], fingerDy: 10, steps: 8)
        settleRunLoop(for: 0.5)

        XCTAssertEqual(windows.map(\.frame), expandedFrames)
        XCTAssertTrue(windows.allSatisfy { !$0.isCollapsed && $0.canBecomeKey })
        coordinator.closeAllQuickAccess()
    }

    func testClickOnCollapsedCardExpandsTheStack() throws {
        let (coordinator, _) = try makeCoordinator(autoCloseInterval: nil)
        let window = showCard(coordinator)
        settleRunLoop(for: 0.8)
        let expandedFrame = window.frame
        swipe(window, fingerDy: -10, steps: 8)
        settleRunLoop(for: 0.5)
        XCTAssertTrue(window.isCollapsed)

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

        XCTAssertFalse(window.isCollapsed)
        XCTAssertEqual(window.frame, expandedFrame)
        coordinator.closeAllQuickAccess()
    }

    func testNewCaptureExpandsCollapsedStack() throws {
        let (coordinator, _) = try makeCoordinator(autoCloseInterval: nil)
        let first = showCard(coordinator)
        settleRunLoop(for: 0.8)
        swipe(first, fingerDy: -10, steps: 8)
        settleRunLoop(for: 0.5)
        XCTAssertTrue(first.isCollapsed)

        let second = showCard(coordinator)
        settleRunLoop(for: 0.8)

        XCTAssertFalse(first.isCollapsed)
        XCTAssertEqual(first.frame.size, first.cardSize.panelSize)
        XCTAssertEqual(second.frame.size, second.cardSize.panelSize)
        coordinator.closeAllQuickAccess()
    }

    func testCollapsedCardWaitsForAutoCloseUntilExpanded() throws {
        let (coordinator, _) = try makeCoordinator(autoCloseInterval: 1)
        let window = showCard(coordinator)
        window.pointerLocation = { NSPoint(x: -99_999, y: -99_999) }
        settleRunLoop(for: 0.6)
        swipe(window, fingerDy: -10, steps: 8)

        settleRunLoop(for: 1.6)
        XCTAssertTrue(window.isVisible, "A collapsed card stays until brought back")

        swipe(window, fingerDy: 10, steps: 8)
        settleRunLoop(for: 1.8)
        XCTAssertFalse(window.isVisible, "Auto-close resumes once the card is back")
    }

    func testSwipeRestoresCardWhenCloseIsDeclined() throws {
        let window = try makeShownWindow(position: .bottomRight)
        let restingFrame = window.frame
        var closeRequests = 0
        window.onClose = {
            closeRequests += 1
            // Simulate declining dismissal (e.g. unsaved recording confirmation or busy delivery).
        }

        swipe(window, fingerDx: 20, steps: 10)
        settleRunLoop(for: 0.5)

        XCTAssertEqual(closeRequests, 1)
        XCTAssertTrue(window.isVisible)
        XCTAssertFalse(window.isClosing)
        XCTAssertEqual(window.frame, restingFrame)
        XCTAssertEqual(window.alphaValue, 1, accuracy: 0.01)
        XCTAssertEqual(window.contentView?.layer?.transform.m41 ?? 1, 0, accuracy: 0.01)
    }

    // MARK: - Helpers

    private func makeShownWindow(position: QuickAccessPosition, swipeGestures: Bool = true) throws -> QuickAccessWindow {
        let settings = try makeSettings(autoCloseInterval: nil)
        settings.quickAccessPosition = position
        settings.quickAccessSwipeGestures = swipeGestures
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
            captureID: UUID(),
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
        // Ask the event which way its deltas move the fingers (that follows
        // the natural scrolling setting), then build the requested movement.
        let point = CGPoint(x: window.frame.midX, y: window.frame.midY)
        let probe = try wheelEvent(at: point, dx: 1, dy: 1, phase: phase)
        let unit = QuickAccessSwipeTracker.fingerDelta(
            scrollingDeltaX: probe.scrollingDeltaX,
            scrollingDeltaY: probe.scrollingDeltaY,
            isDirectionInvertedFromDevice: probe.isDirectionInvertedFromDevice
        )
        return try wheelEvent(at: point, dx: fingerDx * unit.dx, dy: fingerDy * unit.dy, phase: phase)
    }

    private func wheelEvent(at point: CGPoint, dx: CGFloat, dy: CGFloat, phase: CGScrollPhase?) throws -> NSEvent {
        let event = try XCTUnwrap(CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2,
                                          wheel1: Int32(dy), wheel2: Int32(dx), wheel3: 0))
        if let phase {
            event.setIntegerValueField(.scrollWheelEventScrollPhase, value: Int64(phase.rawValue))
        }
        event.location = point
        // Synthesized events carry no time; the flick detection needs it.
        event.timestamp = CGEventTimestamp(ProcessInfo.processInfo.systemUptime * 1e9)
        return try XCTUnwrap(NSEvent(cgEvent: event))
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
