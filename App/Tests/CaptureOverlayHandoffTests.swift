import AppKit
import CaptureKit
import QuartzCore
import ShareKit
import SharedKit
import Synchronization
import XCTest
@testable import Capso

@MainActor
final class CaptureOverlayHandoffTests: XCTestCase {
    // MARK: - A2 / A5 / C6: Pixel alignment & dimension rounding

    func testSelectionRectAndBorderFramesAlignToBackingPixels() throws {
        let (settings, suiteName) = makeSettings()
        defer { UserDefaults.standard.removePersistentDomain(forName: suiteName) }

        let view = makeAreaOverlayView(settings: settings)
        let scale = max(view.window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0, 1.0)
        var completedRect: CGRect?
        view.onSelectionComplete = { completedRect = $0 }

        // Fractional coordinates that would otherwise expand under `.integral` crop
        // and shimmer along the 1.5pt border.
        view.mouseDown(with: try makeMouseEvent(.leftMouseDown, at: NSPoint(x: 100.2, y: 120.7)))
        view.mouseDragged(with: try makeMouseEvent(.leftMouseDragged, at: NSPoint(x: 300.6, y: 270.3)))

        let liveRect = view.selectionRect
        assertPixelAligned(liveRect, scale: scale)
        assertPixelAligned(view.selectionFrameLayer.frame, scale: scale)
        assertPixelAligned(view.selectionInnerBorderLayer.frame, scale: scale)

        view.mouseUp(with: try makeMouseEvent(.leftMouseUp, at: NSPoint(x: 300.6, y: 270.3)))
        let emitted = try XCTUnwrap(completedRect)
        XCTAssertEqual(emitted, liveRect)
        assertPixelAligned(emitted, scale: scale)
    }

    func testDimensionLabelUsesRoundedDimensionsMatchingAllInOne() throws {
        let (settings, suiteName) = makeSettings()
        defer { UserDefaults.standard.removePersistentDomain(forName: suiteName) }

        let view = makeAreaOverlayView(settings: settings)
        let scale = max(view.window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0, 1.0)
        try XCTSkipUnless(scale >= 2.0, "Requires Retina backing scale for 0.5pt sub-integer widths")

        view.mouseDown(with: try makeMouseEvent(.leftMouseDown, at: NSPoint(x: 100, y: 100)))
        // Width 100.0 -> rounds to 100
        view.mouseDragged(with: try makeMouseEvent(.leftMouseDragged, at: NSPoint(x: 200.0, y: 200.0)))
        let rendersAt100 = view.dimensionLabelRenderCount

        // Width 100.5 -> Int(100.5.rounded()) == 101 (whereas truncation Int(100.5) stayed 100)
        view.mouseDragged(with: try makeMouseEvent(.leftMouseDragged, at: NSPoint(x: 200.5, y: 200.0)))
        XCTAssertEqual(
            view.dimensionLabelRenderCount,
            rendersAt100 + 1,
            "100.5pt width must round to 101 and re-render the dimension label"
        )
    }

    // MARK: - A6: CaptureOverlayWindow.activate primes layers before orderFront

    func testActivateSetsNoWindowAnimationAndKeepsBackdropVisibleInFixedSizeMode() throws {
        let (settings, suiteName) = makeSettings()
        defer { UserDefaults.standard.removePersistentDomain(forName: suiteName) }
        settings.capturePreset = .fixedSize(width: 240, height: 160, name: "Card")

        let screen = try XCTUnwrap(NSScreen.main)
        let window = CaptureOverlayWindow(
            screen: screen,
            settings: settings,
            handlesGlobalKeyEvents: false
        )
        defer { window.deactivate() }

        XCTAssertEqual(window.animationBehavior, .none)
        window.activate(mode: .area, makeKey: false)

        let view = try XCTUnwrap(window.contentView as? CaptureOverlayView)
        XCTAssertFalse(view.backdropLayer.isHidden, "Backdrop must never flash transparent on frame 1")
    }

    // MARK: - A7: Smart window click-snap preserves highlight until drag exceeds threshold

    func testSmartWindowClickPreservesHighlightDuringPressUntilDragExceedsThreshold() throws {
        let (settings, suiteName) = makeSettings()
        defer { UserDefaults.standard.removePersistentDomain(forName: suiteName) }

        let screen = try XCTUnwrap(NSScreen.main)
        let displayBounds = CGDisplayBounds(screen.displayID)
        let candidate = WindowInfo(
            id: 77,
            title: "Editor",
            appName: "Capso",
            frame: CGRect(
                x: displayBounds.minX + 100,
                y: displayBounds.maxY - 340,
                width: 300,
                height: 200
            )
        )

        let window = CaptureOverlayWindow(
            screen: screen,
            settings: settings,
            handlesGlobalKeyEvents: false,
            smartSelection: .screenshot
        )
        defer { window.deactivate() }
        let view = try XCTUnwrap(window.contentView as? CaptureOverlayView)
        window.setWindowSnapCandidates([candidate])

        let pressPoint = NSPoint(x: 200, y: 220)
        view.mouseMoved(with: try makeMouseEvent(.mouseMoved, at: pressPoint, windowNumber: window.windowNumber))
        XCTAssertFalse(view.windowHighlightsContainerLayer.isHidden)
        XCTAssertFalse(view.windowLabelLayer.isHidden)

        // mouseDown on a hovered window must NOT flash dark or show a 0 x 0 pill.
        view.mouseDown(with: try makeMouseEvent(.leftMouseDown, at: pressPoint, windowNumber: window.windowNumber))
        XCTAssertFalse(view.windowHighlightsContainerLayer.isHidden)
        XCTAssertFalse(view.windowLabelLayer.isHidden)
        XCTAssertTrue(view.selectionFrameLayer.isHidden)
        XCTAssertTrue(view.dimensionLabelLayer.isHidden)
        XCTAssertFalse(
            view.isBackdropDimmed(at: pressPoint),
            "Hovered window cutout must stay punched out during mouseDown before threshold"
        )

        // Tiny sub-threshold jitter (<= 3pt) keeps the window highlight steady.
        view.mouseDragged(with: try makeMouseEvent(.leftMouseDragged, at: NSPoint(x: 201.5, y: 221), windowNumber: window.windowNumber))
        XCTAssertFalse(view.windowHighlightsContainerLayer.isHidden)
        XCTAssertTrue(view.dimensionLabelLayer.isHidden)

        // Exceeding 3pt switches cleanly into area drag mode.
        view.mouseDragged(with: try makeMouseEvent(.leftMouseDragged, at: NSPoint(x: 260, y: 280), windowNumber: window.windowNumber))
        XCTAssertTrue(view.windowHighlightsContainerLayer.isHidden)
        XCTAssertFalse(view.selectionFrameLayer.isHidden)
        XCTAssertFalse(view.dimensionLabelLayer.isHidden)
    }

    // MARK: - A8: Fixed-size preset clamping near screen edges

    func testFixedSizePresetClampsPreviewAndClickRectInsideViewBounds() throws {
        let (settings, suiteName) = makeSettings()
        defer { UserDefaults.standard.removePersistentDomain(forName: suiteName) }
        settings.capturePreset = .fixedSize(width: 240, height: 160, name: "Card")

        let view = makeAreaOverlayView(settings: settings)
        var selectedRects: [CGRect] = []
        view.onSelectionComplete = { selectedRects.append($0) }

        // Near bottom-left edge: (10, 10) must clamp to (0, 0, 240, 160).
        let bottomLeftClick = NSPoint(x: 10, y: 10)
        view.mouseMoved(with: try makeMouseEvent(.mouseMoved, at: bottomLeftClick))
        XCTAssertFalse(view.isBackdropDimmed(at: CGPoint(x: 230, y: 150)))
        XCTAssertTrue(view.isBackdropDimmed(at: CGPoint(x: 250, y: 170)))

        view.mouseDown(with: try makeMouseEvent(.leftMouseDown, at: bottomLeftClick))
        XCTAssertEqual(selectedRects.last, CGRect(x: 0, y: 0, width: 240, height: 160))

        // Near top-right edge on 800x600 bounds: (790, 590) must clamp to (560, 440, 240, 160).
        let topRightClick = NSPoint(x: 790, y: 590)
        view.mouseMoved(with: try makeMouseEvent(.mouseMoved, at: topRightClick))
        view.mouseDown(with: try makeMouseEvent(.leftMouseDown, at: topRightClick))
        XCTAssertEqual(selectedRects.last, CGRect(x: 560, y: 440, width: 240, height: 160))
    }

    // MARK: - C6: Shift+C mouseUp updates lastRawEnd

    func testShiftPlusCenterLockMouseUpUsesFinalPointerLocation() throws {
        let (settings, suiteName) = makeSettings()
        defer { UserDefaults.standard.removePersistentDomain(forName: suiteName) }

        let view = makeAreaOverlayView(settings: settings)
        var completedRect: CGRect?
        view.onSelectionComplete = { completedRect = $0 }

        view.mouseDown(with: try makeMouseEvent(.leftMouseDown, at: NSPoint(x: 200, y: 200)))
        view.mouseDragged(with: try makeMouseEvent(.leftMouseDragged, at: NSPoint(x: 260, y: 220), modifierFlags: .shift))
        view.handleFlagsChanged(try makeFlagsChangedEvent(modifierFlags: .shift))
        view.handleCenterLockKeyEvent(try makeKeyEvent(keyCode: 8, characters: "c", modifierFlags: .shift))
        XCTAssertEqual(view.selectionRect, CGRect(x: 140, y: 140, width: 120, height: 120))

        // Pointer moves to (300, 220) right on mouseUp without another mouseDragged.
        view.mouseUp(with: try makeMouseEvent(.leftMouseUp, at: NSPoint(x: 300, y: 220), modifierFlags: .shift))
        XCTAssertEqual(completedRect, CGRect(x: 100, y: 100, width: 200, height: 200))
    }

    // MARK: - C6: anchorRect secondary monitor origin subtraction

    func testAnchorRectSubtractsDisplayBoundsOriginOnSecondaryMonitor() throws {
        let image = try makeTestImage(width: 400, height: 300)
        // Secondary display to the right of a 1440x900 primary display.
        let screenFrame = CGRect(x: 1440, y: 0, width: 1920, height: 1080)
        let displayBounds = CGRect(x: 1440, y: -180, width: 1920, height: 1080)

        // Window at display-local top-left (100, 50, 400, 300) -> global top-left (1540, -130, 400, 300)
        let windowResult = CaptureResult(
            image: image,
            mode: .window,
            captureRect: CGRect(x: 1540, y: -130, width: 400, height: 300),
            displayID: 2
        )
        let windowAnchor = CaptureCoordinator.anchorRect(
            for: windowResult,
            screenFrame: screenFrame,
            displayBounds: displayBounds
        )
        // Display-local bottom-left Y = 1080 - 50 - 300 = 730 -> AppKit global (1540, 730, 400, 300)
        XCTAssertEqual(windowAnchor, CGRect(x: 1540, y: 730, width: 400, height: 300))

        let fullscreenResult = CaptureResult(
            image: image,
            mode: .fullscreen,
            captureRect: displayBounds,
            displayID: 2
        )
        let fullscreenAnchor = CaptureCoordinator.anchorRect(
            for: fullscreenResult,
            screenFrame: screenFrame,
            displayBounds: displayBounds
        )
        XCTAssertEqual(fullscreenAnchor, screenFrame)
    }

    // MARK: - C1: QuickAccessWindow transition shadow, animationBehavior, retarget & capture hiding

    func testQuickAccessTransitionMatchesShadowAndBehaviorAndHidesDuringCapture() async throws {
        let (settings, suiteName) = makeSettings()
        defer { UserDefaults.standard.removePersistentDomain(forName: suiteName) }
        settings.quickAccessAutoClose = false

        let coordinator = CaptureCoordinator(settings: settings, shouldReduceMotion: { false })
        defer {
            coordinator.closeAllQuickAccess()
            for window in NSApp.windows where window is PinnedScreenshotWindow {
                window.close()
            }
        }

        let image = try makeTestImage(width: 64, height: 48)
        let result = CaptureResult(
            image: image,
            mode: .area,
            captureRect: CGRect(x: 100, y: 100, width: 400, height: 300)
        )
        let card = coordinator.showQuickAccess(
            for: result,
            captureID: UUID(),
            autoUpload: false,
            animationSourceFrame: NSRect(x: 100, y: 100, width: 400, height: 300)
        )

        XCTAssertEqual(card.animationBehavior, .none)
        XCTAssertFalse(card.hasShadow)

        let transition = try XCTUnwrap(card.activeTransitionWindow)
        XCTAssertEqual(transition.animationBehavior, .none)
        XCTAssertFalse(transition.hasShadow)
        XCTAssertTrue(card.isVisibleOrTransitioning)

        let (visibleDuringCapture, transitionDuringCapture) = await coordinator.withQuickAccessHidden {
            (card.isVisibleOrTransitioning, card.activeTransitionWindow)
        }
        XCTAssertFalse(visibleDuringCapture, "In-flight transitionWindow must be hidden during capture")
        XCTAssertNil(transitionDuringCapture)
        XCTAssertTrue(card.isVisible, "Card should restore cleanly after capture finishes")
    }

    func testRepositionForStackDuringFlightLandsAtNewSlotWithoutTeleporting() throws {
        let (settings, suiteName) = makeSettings()
        defer { UserDefaults.standard.removePersistentDomain(forName: suiteName) }
        settings.quickAccessAutoClose = false
        settings.quickAccessPosition = .bottomLeft

        let screen = try XCTUnwrap(NSScreen.main)
        let image = try makeTestImage(width: 64, height: 48)
        let card = QuickAccessWindow(
            result: CaptureResult(
                image: image,
                mode: .area,
                captureRect: CGRect(x: 100, y: 100, width: 400, height: 300)
            ),
            settings: settings,
            screen: screen,
            shareCoordinator: nil,
            autoUpload: false
        )
        defer { card.orderOut(nil) }
        card.shouldReduceMotion = { false }

        card.show(from: NSRect(x: 100, y: 100, width: 400, height: 300))
        XCTAssertNotNil(card.activeTransitionWindow)

        let expectedFrame = QuickAccessStackGeometry.frame(
            position: .bottomLeft,
            screenFrame: screen.frame,
            visibleFrame: screen.visibleFrame,
            windowSize: card.frame.size,
            stackIndex: 1,
            stackCount: 2
        )
        card.repositionForStack(index: 1, count: 2, animated: true)
        XCTAssertEqual(card.frame, expectedFrame)

        RunLoop.current.run(until: Date().addingTimeInterval(0.6))
        XCTAssertTrue(card.isVisible)
        XCTAssertNil(card.activeTransitionWindow)
        XCTAssertEqual(card.frame, expectedFrame)
    }

    // MARK: - C3: Deferred dismissal across async image transforms

    func testDeliverCaptureResultAsyncDefersDismissalUntilAsyncTransformPresentsPin() async throws {
        let (settings, suiteName) = makeSettings()
        defer { UserDefaults.standard.removePersistentDomain(forName: suiteName) }
        settings.playShutterSound = false
        settings.screenshotTimestampEnabled = true

        let coordinator = CaptureCoordinator(settings: settings)
        defer {
            for window in NSApp.windows where window is PinnedScreenshotWindow {
                window.close()
            }
        }
        let screen = try XCTUnwrap(NSScreen.main)
        let result = CaptureResult(
            image: try makeTestImage(width: 120, height: 80),
            mode: .area,
            captureRect: CGRect(x: 40, y: 40, width: 120, height: 80),
            displayID: screen.displayID
        )

        var dismissedBeforePin = false
        var dismissedCount = 0
        let task = coordinator.deliverCaptureResultAsync(
            result,
            action: .pin,
            onDestinationPresented: {
                if !coordinator.hasPins {
                    dismissedBeforePin = true
                }
                dismissedCount += 1
            }
        )

        // Must NOT dismiss synchronously before async timestamp transform + pin presentation.
        XCTAssertEqual(dismissedCount, 0)
        await task.value
        XCTAssertEqual(dismissedCount, 1)
        XCTAssertFalse(dismissedBeforePin, "Outgoing freeze/overlays must stay up until pin window is presented")
        XCTAssertTrue(coordinator.hasPins)
    }

    func testDefaultActionWithQuickAccessDismissesOutgoingImmediatelyWithoutDeferring() async throws {
        let (settings, suiteName) = makeSettings()
        defer { UserDefaults.standard.removePersistentDomain(forName: suiteName) }
        settings.playShutterSound = false
        settings.screenshotShowPreview = true
        settings.screenshotAutoSave = false
        settings.quickAccessAutoClose = false

        XCTAssertFalse(
            CaptureCoordinator.shouldDeferDismissalUntilDestinationPresented(
                for: .default,
                showPreview: true
            )
        )

        let coordinator = CaptureCoordinator(settings: settings)
        defer { coordinator.closeAllQuickAccess() }
        let screen = try XCTUnwrap(NSScreen.main)
        let result = CaptureResult(
            image: try makeTestImage(width: 120, height: 80),
            mode: .area,
            captureRect: CGRect(x: 40, y: 40, width: 120, height: 80),
            displayID: screen.displayID
        )

        var dismissedCount = 0
        let task = coordinator.deliverCaptureResultAsync(
            result,
            action: .default,
            onDestinationPresented: {
                dismissedCount += 1
            }
        )

        // Default Area capture with Quick Access must dismiss the dimmed selection
        // overlay immediately instead of keeping it up during thumbnail generation.
        XCTAssertEqual(dismissedCount, 1)
        await task.value
        XCTAssertEqual(dismissedCount, 1)
    }

    func testCaptureOverlayKeepsSelectionCutoutFrozenWithoutCrosshairDuringDeferredHandoff() throws {
        let (settings, suiteName) = makeSettings()
        defer { UserDefaults.standard.removePersistentDomain(forName: suiteName) }

        let screen = try XCTUnwrap(NSScreen.main)
        let window = CaptureOverlayWindow(
            screen: screen,
            settings: settings,
            handlesGlobalKeyEvents: false
        )
        defer { window.deactivate() }
        window.activate(mode: .area, makeKey: false)

        let view = try XCTUnwrap(window.contentView as? CaptureOverlayView)
        var capturedRect: CGRect?
        window.onAreaSelected = { rect, _ in
            capturedRect = rect
            // Simulate deferred handoff (e.g. .inlineAnnotate with Timestamp):
            // outgoing window is locked but NOT yet dismissed.
            window.lockForHandoff()
        }

        view.mouseDown(with: try makeMouseEvent(.leftMouseDown, at: NSPoint(x: 120, y: 120), windowNumber: window.windowNumber))
        view.mouseDragged(with: try makeMouseEvent(.leftMouseDragged, at: NSPoint(x: 320, y: 260), windowNumber: window.windowNumber))
        view.mouseUp(with: try makeMouseEvent(.leftMouseUp, at: NSPoint(x: 320, y: 260), windowNumber: window.windowNumber))

        XCTAssertNotNil(capturedRect)
        XCTAssertTrue(window.ignoresMouseEvents, "Outgoing overlay must ignore clicks while handoff is in flight")
        XCTAssertFalse(view.selectionFrameLayer.isHidden, "Selection border must stay frozen instead of flashing dark idle")
        XCTAssertTrue(view.reticleLayer.isHidden, "Crosshair reticle must stay hidden during deferred handoff")
        XCTAssertFalse(
            view.isBackdropDimmed(at: CGPoint(x: 220, y: 190)),
            "Selection cutout must stay punched out while awaiting destination presentation"
        )
    }

    func testAllInOneInFlightTransformLocksInteractionAndIgnoresDuplicatePinDispatch() async throws {
        let (settings, suiteName) = makeSettings()
        defer { UserDefaults.standard.removePersistentDomain(forName: suiteName) }
        settings.playShutterSound = false
        settings.screenshotTimestampEnabled = true

        let coordinator = CaptureCoordinator(settings: settings)
        defer {
            coordinator.dismissAllInOneForTesting()
            for window in NSApp.windows where window is PinnedScreenshotWindow {
                window.close()
            }
        }
        let screen = try XCTUnwrap(NSScreen.main)
        let frozenImage = try makeTestImage(width: Int(screen.frame.width), height: Int(screen.frame.height))
        let selection = CGRect(x: 100, y: 100, width: 200, height: 150)

        let toolbar = try XCTUnwrap(
            coordinator.showAllInOneToolbarForTesting(
                selectionRect: selection,
                screen: screen,
                frozenImage: frozenImage
            )
        )

        // Dispatch Pin twice back-to-back while Timestamp transform is running asynchronously.
        toolbar.onPin?(selection)
        XCTAssertTrue(
            toolbar.annotationOverlay?.toolbarWindow?.ignoresMouseEvents ?? false,
            "All-in-One toolbar must disable pointer interaction while async handoff is in flight"
        )
        toolbar.onPin?(selection)

        // Wait for async Timestamp transform + pin presentation to settle.
        let deadline = Date().addingTimeInterval(2.0)
        while !coordinator.hasPins && Date() < deadline {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        try await Task.sleep(nanoseconds: 100_000_000)

        let pinWindows = NSApp.windows.filter { $0 is PinnedScreenshotWindow && $0.isVisible }
        XCTAssertEqual(pinWindows.count, 1, "Duplicate click during in-flight transform must not spawn a second pin")
    }

    func testOCRAndTranslateSkipTimestampRenderingEvenWhenTimestampEnabled() async throws {
        let (settings, suiteName) = makeSettings()
        defer { UserDefaults.standard.removePersistentDomain(forName: suiteName) }
        settings.playShutterSound = false
        settings.screenshotTimestampEnabled = true

        let options = settings.screenshotTimestampOptions
        XCTAssertFalse(CaptureCoordinator.shouldApplyTimestamp(for: .ocr, options: options))
        XCTAssertFalse(CaptureCoordinator.shouldApplyTimestamp(for: .translate, options: options))
        XCTAssertTrue(CaptureCoordinator.shouldApplyTimestamp(for: .pin, options: options))
        XCTAssertTrue(CaptureCoordinator.shouldApplyTimestamp(for: .default, options: options))
        XCTAssertTrue(CaptureCoordinator.shouldApplyTimestamp(for: .save, options: options))

        let coordinator = CaptureCoordinator(settings: settings)
        defer {
            for window in NSApp.windows where window is PinnedScreenshotWindow {
                window.close()
            }
        }
        let screen = try XCTUnwrap(NSScreen.main)
        let result = CaptureResult(
            image: try makeTestImage(width: 120, height: 80),
            mode: .area,
            captureRect: CGRect(x: 40, y: 40, width: 120, height: 80),
            displayID: screen.displayID
        )

        let timestampRenderCount = Mutex(0)
        let renderSpy: @Sendable (CaptureResult, ScreenshotTimestampOptions) -> CaptureResult = { res, _ in
            timestampRenderCount.withLock { $0 += 1 }
            return res
        }

        let ocrTask = coordinator.deliverCaptureResultAsync(
            result,
            action: .ocr,
            renderTimestamp: renderSpy
        )
        await ocrTask.value
        let translateTask = coordinator.deliverCaptureResultAsync(
            result,
            action: .translate,
            renderTimestamp: renderSpy
        )
        await translateTask.value
        XCTAssertEqual(
            timestampRenderCount.withLock { $0 },
            0,
            "OCR and Translate must skip timestamp rendering"
        )

        let pinTask = coordinator.deliverCaptureResultAsync(
            result,
            action: .pin,
            renderTimestamp: renderSpy
        )
        await pinTask.value
        XCTAssertEqual(
            timestampRenderCount.withLock { $0 },
            1,
            "Pin must continue applying timestamp rendering when enabled"
        )
    }

    // MARK: - Window enumeration timeout race

    func testAwaitWindowEnumerationTimesOutWithoutWaitingForSlowTaskAndPreservesLatePickup() async throws {
        let expected = WindowInfo(
            id: 42,
            title: "Slow Window",
            appName: "Capso",
            frame: CGRect(x: 10, y: 20, width: 300, height: 200)
        )
        let slowTask = Task.detached(priority: .userInitiated) { () throws -> [WindowInfo] in
            try await Task.sleep(for: .milliseconds(1_000))
            return [expected]
        }
        defer { slowTask.cancel() }

        let clock = ContinuousClock()
        let start = clock.now
        let result = await CaptureCoordinator.awaitWindowEnumeration(slowTask, budgetMilliseconds: 50)
        let elapsed = start.duration(to: clock.now)

        guard case .timedOut = result else {
            XCTFail("Expected .timedOut for slow enumeration, got \(result)")
            return
        }
        XCTAssertLessThan(
            elapsed,
            .milliseconds(400),
            "Timeout helper must return promptly without waiting for the 1.0s enumeration task"
        )
        XCTAssertFalse(slowTask.isCancelled, "Timed-out enumeration task must remain uncancelled for late-candidate pickup")

        let lateWindows = try await slowTask.value
        XCTAssertEqual(lateWindows.map(\.id), [expected.id])
        XCTAssertEqual(lateWindows.first?.title, expected.title)
        XCTAssertEqual(lateWindows.first?.appName, expected.appName)
        XCTAssertEqual(lateWindows.first?.frame, expected.frame)
    }

    func testAwaitWindowEnumerationReturnsCompletedPromptlyBeforeTimeout() async {
        let expected = WindowInfo(
            id: 99,
            title: "Fast Window",
            appName: "Capso",
            frame: CGRect(x: 50, y: 60, width: 400, height: 240)
        )
        let fastTask = Task.detached(priority: .userInitiated) { () throws -> [WindowInfo] in
            [expected]
        }

        let clock = ContinuousClock()
        let start = clock.now
        let result = await CaptureCoordinator.awaitWindowEnumeration(fastTask, budgetMilliseconds: 2_000)
        let elapsed = start.duration(to: clock.now)

        guard case .completed(let windows) = result else {
            XCTFail("Expected .completed for fast enumeration, got \(result)")
            return
        }
        XCTAssertEqual(windows.map(\.id), [expected.id])
        XCTAssertLessThan(
            elapsed,
            .milliseconds(400),
            "Completed enumeration must return immediately without waiting for timeout"
        )
    }

    func testAwaitWindowEnumerationReturnsFailedPromptlyBeforeTimeout() async {
        struct EnumerationError: Error {}
        let failingTask = Task.detached(priority: .userInitiated) { () throws -> [WindowInfo] in
            throw EnumerationError()
        }

        let clock = ContinuousClock()
        let start = clock.now
        let result = await CaptureCoordinator.awaitWindowEnumeration(failingTask, budgetMilliseconds: 2_000)
        let elapsed = start.duration(to: clock.now)

        guard case .failed = result else {
            XCTFail("Expected .failed for failing enumeration, got \(result)")
            return
        }
        XCTAssertLessThan(
            elapsed,
            .milliseconds(400),
            "Failed enumeration must return immediately without waiting for timeout"
        )
    }

    func testAwaitWindowEnumerationReturnsPromptlyWhenCallerCancels() async throws {
        let slowTask = Task.detached(priority: .userInitiated) { () throws -> [WindowInfo] in
            try await Task.sleep(for: .milliseconds(2_000))
            return []
        }
        defer { slowTask.cancel() }

        let clock = ContinuousClock()
        let start = clock.now
        let waiter = Task {
            await CaptureCoordinator.awaitWindowEnumeration(slowTask, budgetMilliseconds: 2_000)
        }
        try await Task.sleep(for: .milliseconds(30))
        waiter.cancel()
        let result = await waiter.value
        let elapsed = start.duration(to: clock.now)

        guard case .timedOut = result else {
            XCTFail("Expected .timedOut on caller cancellation, got \(result)")
            return
        }
        XCTAssertLessThan(
            elapsed,
            .milliseconds(400),
            "Caller cancellation must resume promptly without waiting for timeout or slow task"
        )
        XCTAssertFalse(slowTask.isCancelled, "Helper itself must not cancel the underlying enumeration task")
    }

    // MARK: - Helpers

    private func assertPixelAligned(
        _ rect: CGRect,
        scale: CGFloat,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        XCTAssertEqual(rect.minX * scale, (rect.minX * scale).rounded(), accuracy: 1e-6, file: file, line: line)
        XCTAssertEqual(rect.minY * scale, (rect.minY * scale).rounded(), accuracy: 1e-6, file: file, line: line)
        XCTAssertEqual(rect.maxX * scale, (rect.maxX * scale).rounded(), accuracy: 1e-6, file: file, line: line)
        XCTAssertEqual(rect.maxY * scale, (rect.maxY * scale).rounded(), accuracy: 1e-6, file: file, line: line)
    }

    private func makeSettings() -> (AppSettings, String) {
        let suiteName = "CaptureOverlayHandoffTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        return (AppSettings(defaults: defaults), suiteName)
    }

    private func makeAreaOverlayView(settings: AppSettings) -> CaptureOverlayView {
        let frame = NSRect(x: 0, y: 0, width: 800, height: 600)
        let view = CaptureOverlayView(
            frame: frame,
            settings: settings,
            safeAreaTopInset: 0
        )
        let hostWindow = NSWindow(
            contentRect: frame,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        hostWindow.contentView = view
        view.setMode(.area)
        return view
    }

    private func makeMouseEvent(
        _ type: NSEvent.EventType,
        at location: NSPoint,
        modifierFlags: NSEvent.ModifierFlags = [],
        windowNumber: Int = 0
    ) throws -> NSEvent {
        try XCTUnwrap(NSEvent.mouseEvent(
            with: type,
            location: location,
            modifierFlags: modifierFlags,
            timestamp: 0,
            windowNumber: windowNumber,
            context: nil,
            eventNumber: 0,
            clickCount: 1,
            pressure: 1
        ))
    }

    private func makeFlagsChangedEvent(
        modifierFlags: NSEvent.ModifierFlags,
        keyCode: UInt16 = 56
    ) throws -> NSEvent {
        try XCTUnwrap(NSEvent.keyEvent(
            with: .flagsChanged,
            location: .zero,
            modifierFlags: modifierFlags,
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            characters: "",
            charactersIgnoringModifiers: "",
            isARepeat: false,
            keyCode: keyCode
        ))
    }

    private func makeKeyEvent(
        type: NSEvent.EventType = .keyDown,
        keyCode: UInt16,
        characters: String,
        modifierFlags: NSEvent.ModifierFlags
    ) throws -> NSEvent {
        try XCTUnwrap(NSEvent.keyEvent(
            with: type,
            location: .zero,
            modifierFlags: modifierFlags,
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            characters: characters,
            charactersIgnoringModifiers: characters,
            isARepeat: false,
            keyCode: keyCode
        ))
    }

    private func makeTestImage(width: Int, height: Int) throws -> CGImage {
        let context = try XCTUnwrap(CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.setFillColor(CGColor(gray: 0.4, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return try XCTUnwrap(context.makeImage())
    }

    // MARK: - STD-1 & SPEC-12: Frozen ShareCoordinator snapshot & no retained 5K image in metadata

    private final class RecordingShareDestination: ShareDestination, @unchecked Sendable {
        let name: String
        private let uploadedKeys = Mutex<[String]>([])

        init(name: String) {
            self.name = name
        }

        var uploadCount: Int {
            uploadedKeys.withLock { $0.count }
        }

        func upload(file: URL, key: String, contentType: String) async throws -> URL {
            uploadedKeys.withLock { $0.append(key) }
            return publicURL(for: key)
        }

        nonisolated func publicURL(for key: String) -> URL {
            URL(string: "https://\(name).example.com/\(key)")!
        }

        func delete(key: String) async throws {}
        func validateConfig() async throws {}
    }

    func testDeliverCaptureResultAsyncFreezesShareCoordinatorSnapshotAndDoesNotRetainImage() async throws {
        let (settings, suiteName) = makeSettings()
        defer { UserDefaults.standard.removePersistentDomain(forName: suiteName) }
        settings.playShutterSound = false
        settings.screenshotShowPreview = false
        settings.screenshotAutoSave = false
        settings.cloudShareAutoUploadEnabled = true

        let destA = RecordingShareDestination(name: "bucket-a")
        let destB = RecordingShareDestination(name: "bucket-b")
        let shareA = ShareCoordinator(destination: destA)
        let shareB = ShareCoordinator(destination: destB)

        let coordinator = CaptureCoordinator(settings: settings)
        coordinator.shareCoordinator = shareA

        let screen = try XCTUnwrap(NSScreen.main)
        let entered = Mutex(false)
        let gateRelease = DispatchSemaphore(value: 0)

        let task: Task<Void, Never>
        weak var weakImage: CGImage?
        do {
            let image = try makeTestImage(width: 120, height: 80)
            weakImage = image
            let result = CaptureResult(
                image: image,
                mode: .area,
                captureRect: CGRect(x: 10, y: 20, width: 120, height: 80),
                displayID: screen.displayID
            )
            task = coordinator.deliverCaptureResultAsync(
                result,
                action: .share,
                imagePreparation: { input in
                    entered.withLock { $0 = true }
                    _ = gateRelease.wait(timeout: .now() + 2)
                    return input
                }
            )
        }

        // Wait asynchronously (without blocking @MainActor) until Task.detached runs.
        for _ in 0..<100 where !entered.withLock({ $0 }) {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(entered.withLock { $0 }, "Detached imagePreparation task should have started")
        coordinator.shareCoordinator = shareB
        gateRelease.signal()

        await task.value

        XCTAssertEqual(destA.uploadCount, 1, "In-flight share must upload to the snapshot frozen before await")
        XCTAssertEqual(destB.uploadCount, 0, "Swapping live shareCoordinator during await must not redirect an in-flight capture")
        XCTAssertEqual(coordinator.lastCaptureMetadata?.mode, .area)
        XCTAssertEqual(coordinator.lastCaptureMetadata?.pixelSize, CGSize(width: 120, height: 80))

        // CaptureCoordinator must not keep the captured CGImage alive via lastCaptureMetadata.
        let imageStillAlive = weakImage != nil
        XCTAssertFalse(imageStillAlive, "CaptureCoordinator must not retain the last captured CGImage")
    }

    // MARK: - Share error humanization contract (Rule 3)

    func testHumanizeShareErrorPreservesVerbatimUnknownAndExactWording() {
        let verbatimDiagnostic = "HTTP 502 %@ %1$d 100% failed\nline two: " + String(repeating: "x", count: 240)
        XCTAssertEqual(
            CaptureCoordinator.humanizeShareError(.unknown(verbatimDiagnostic)),
            verbatimDiagnostic,
            ".unknown(detail) must return external diagnostics verbatim without localization prefix or format interpolation"
        )
        XCTAssertEqual(
            CaptureCoordinator.humanizeShareError(.notConfigured),
            String(localized: "Cloud Share is not configured.")
        )
        XCTAssertEqual(
            CaptureCoordinator.humanizeShareError(.invalidCredentials),
            String(localized: "Cloud credentials are invalid.")
        )
        XCTAssertEqual(
            CaptureCoordinator.humanizeShareError(.quotaExceeded),
            String(localized: "Cloud quota exceeded.")
        )
        XCTAssertEqual(
            CaptureCoordinator.humanizeShareError(.publicAccessUnreachable),
            String(localized: "Upload OK but public URL unreachable.")
        )
        XCTAssertEqual(
            CaptureCoordinator.humanizeShareError(.offline),
            String(localized: "Cloud Share is disabled in Offline Mode.")
        )
        XCTAssertEqual(
            CaptureCoordinator.humanizeShareError(.network(underlying: "timeout %@ 50%")),
            String(localized: "Network error: \("timeout %@ 50%")")
        )
        XCTAssertEqual(
            CaptureCoordinator.humanizeShareError(.invalidURLPrefix(reason: "missing https %@")),
            String(localized: "Invalid URL prefix: \("missing https %@")")
        )
    }

    // MARK: - Constrained drag & pixel alignment edge cases

    func testConstrainedDragEndUsesControllingAxisFor16By9PresetAndPreservesShiftAxisDirections() throws {
        let (settings, suiteName) = makeSettings()
        defer { UserDefaults.standard.removePersistentDomain(forName: suiteName) }

        settings.capturePresetsEnabled = true
        let ratio16x9 = try XCTUnwrap(
            settings.visiblePresetChoices.first {
                guard let ratio = $0.preset.ratio else { return false }
                return abs(ratio - (16.0 / 9.0)) < 1e-6
            }
        )
        settings.capturePresetChoice = ratio16x9

        let ratioView = makeAreaOverlayView(settings: settings)
        // Larger horizontal delta controls: dx=160 >= dy=120 -> width=160, height=160/(16/9)=90.
        ratioView.mouseDown(with: try makeMouseEvent(.leftMouseDown, at: NSPoint(x: 100, y: 100)))
        ratioView.mouseDragged(with: try makeMouseEvent(.leftMouseDragged, at: NSPoint(x: 260, y: 220)))
        XCTAssertEqual(ratioView.selectionRect, CGRect(x: 100, y: 100, width: 160, height: 90))

        // Larger vertical delta controls: dy=180 > dx=80 -> height=180, width=180*(16/9)=320.
        ratioView.mouseDragged(with: try makeMouseEvent(.leftMouseDragged, at: NSPoint(x: 180, y: 280)))
        XCTAssertEqual(ratioView.selectionRect, CGRect(x: 100, y: 100, width: 320, height: 180))

        // Horizontal Shift drag (dy == 0) expands upward (+constrainedH) and clamps at bounds.maxY.
        settings.capturePresetChoice = .freeform
        let freeformView = makeAreaOverlayView(settings: settings)
        freeformView.mouseDown(with: try makeMouseEvent(.leftMouseDown, at: NSPoint(x: 100, y: 560)))
        freeformView.mouseDragged(with: try makeMouseEvent(
            .leftMouseDragged,
            at: NSPoint(x: 300, y: 560),
            modifierFlags: .shift
        ))
        XCTAssertEqual(freeformView.selectionRect, CGRect(x: 100, y: 560, width: 40, height: 40))

        // Vertical Shift drag (dx == 0) expands right (+constrainedW) and clamps at bounds.maxX.
        freeformView.mouseDown(with: try makeMouseEvent(.leftMouseDown, at: NSPoint(x: 760, y: 100)))
        freeformView.mouseDragged(with: try makeMouseEvent(
            .leftMouseDragged,
            at: NSPoint(x: 760, y: 300),
            modifierFlags: .shift
        ))
        XCTAssertEqual(freeformView.selectionRect, CGRect(x: 760, y: 100, width: 40, height: 40))
    }

    func testSelectionRectCollapsesSubpixelZeroAxisAndDisplayEdgeOverflowDrags() throws {
        let bounds = CGRect(x: 0, y: 0, width: 800, height: 600)

        // Subpixel rect (< half a backing pixel at 2x) collapses to zero width/height.
        let subpixel = CaptureOverlayView.pixelAlignedRect(
            CGRect(x: 100.0, y: 100.0, width: 0.2, height: 0.2),
            scale: 2.0,
            clampedTo: bounds
        )
        XCTAssertEqual(subpixel, CGRect(x: 100, y: 100, width: 0, height: 0))

        // Display-edge overflow rect outside bounds collapses to zero on the clamped edge.
        let leftOverflow = CaptureOverlayView.pixelAlignedRect(
            CGRect(x: -50, y: 200, width: 50, height: 50),
            scale: 2.0,
            clampedTo: bounds
        )
        XCTAssertEqual(leftOverflow, CGRect(x: 0, y: 200, width: 0, height: 50))

        let rightOverflow = CaptureOverlayView.pixelAlignedRect(
            CGRect(x: 800, y: 200, width: 50, height: 50),
            scale: 2.0,
            clampedTo: bounds
        )
        XCTAssertEqual(rightOverflow, CGRect(x: 800, y: 200, width: 0, height: 50))

        let (settings, suiteName) = makeSettings()
        defer { UserDefaults.standard.removePersistentDomain(forName: suiteName) }

        let view = makeAreaOverlayView(settings: settings)
        let scale = max(view.window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0, 1.0)

        // Live subpixel drag collapses to zero size.
        view.mouseDown(with: try makeMouseEvent(.leftMouseDown, at: NSPoint(x: 100.0, y: 100.0)))
        view.mouseDragged(with: try makeMouseEvent(.leftMouseDragged, at: NSPoint(x: 100.1, y: 100.1)))
        XCTAssertEqual(view.selectionRect.width, 0)
        XCTAssertEqual(view.selectionRect.height, 0)

        // Live zero-axis horizontal drag preserves zero height while aligning Y to backing pixels.
        view.mouseDown(with: try makeMouseEvent(.leftMouseDown, at: NSPoint(x: 100.0, y: 120.2)))
        view.mouseDragged(with: try makeMouseEvent(.leftMouseDragged, at: NSPoint(x: 250.0, y: 120.2)))
        let zeroHeight = view.selectionRect
        XCTAssertEqual(zeroHeight.width, 150)
        XCTAssertEqual(zeroHeight.height, 0)
        assertPixelAligned(zeroHeight, scale: scale)

        // Live drag starting on the left display edge extending negative collapses to zero width at x = 0.
        view.mouseDown(with: try makeMouseEvent(.leftMouseDown, at: NSPoint(x: 0, y: 200)))
        view.mouseDragged(with: try makeMouseEvent(.leftMouseDragged, at: NSPoint(x: -50, y: 250)))
        XCTAssertEqual(view.selectionRect, CGRect(x: 0, y: 200, width: 0, height: 50))
    }
}
