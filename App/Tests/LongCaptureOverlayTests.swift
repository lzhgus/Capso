import AppKit
import CaptureKit
import KeyboardShortcuts
import SharedKit
import SwiftUI
import Synchronization
import XCTest
@testable import Capso

@MainActor
final class LongCaptureOverlayTests: XCTestCase {
    private let rect = CGRect(x: 220, y: 180, width: 420, height: 240)

    private func frame(width: Int = 420, height: Int = 240, shade: CGFloat = 0.2) -> CGImage {
        let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        context.setFillColor(CGColor(gray: shade, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return context.makeImage()!
    }

    private func liveWindow() async throws -> SubtitleCaptureController {
        let first = frame()
        let next = frame(shade: 0.8)
        let source = SubtitleSource(duration: nil, frameInterval: 0) { _ in next }
        return try await SubtitleCaptureController(session: SubtitleSession(source: source, firstFrame: first))
    }

    private func coordinator(openEditorAfterCapture: Bool = false) throws -> CaptureCoordinator {
        let name = "LongCaptureOverlayTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        addTeardownBlock { UserDefaults.standard.removePersistentDomain(forName: name) }
        let settings = AppSettings(defaults: defaults)
        settings.playShutterSound = false
        settings.screenshotShowPreview = false
        settings.screenshotAutoSave = false
        settings.openEditorAfterCapture = openEditorAfterCapture
        return CaptureCoordinator(settings: settings, capturePasteboard: .withUniqueName())
    }

    private func waitUntil(_ predicate: () -> Bool) async throws {
        let clock = ContinuousClock()
        let timeout = clock.now + .seconds(3)
        while !predicate() && clock.now < timeout {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(predicate())
    }

    private func key(
        _ code: UInt16, down: Bool = true, repeat isRepeat: Bool = false, flags: NSEvent.ModifierFlags = []
    ) throws -> NSEvent {
        try XCTUnwrap(NSEvent.keyEvent(
            with: down ? .keyDown : .keyUp, location: .zero, modifierFlags: flags, timestamp: 0,
            windowNumber: 0, context: nil, characters: "", charactersIgnoringModifiers: "",
            isARepeat: isRepeat, keyCode: code
        ))
    }

    func testSubtitleDockStays44ptAcrossReadyCapturingAndAdjusting() async throws {
        let locale = Locale(identifier: "fr")
        for width: CGFloat in [560, 840, 1200] {
            let model = LongCaptureModel(subtitles: try await liveWindow())
            defer { model.close() }
            model.onSwitchMode = { _ in }
            func measuredSize() -> CGSize {
                NSHostingView(rootView:
                    LongCaptureControls(model: model, availableWidth: width, onSizeChange: { _ in })
                        .environment(\.locale, locale)
                ).fittingSize
            }
            let ready = measuredSize()
            model.start()
            XCTAssertEqual(model.phase, .capturing)
            let capturing = measuredSize()
            model.adjustBand()
            let adjusting = measuredSize()

            XCTAssertLessThanOrEqual(ready.width, width)
            XCTAssertLessThanOrEqual(capturing.width, width)
            XCTAssertLessThanOrEqual(adjusting.width, width)
            XCTAssertEqual(ready.height, 44, accuracy: 0.5)
            XCTAssertEqual(capturing.height, 44, accuracy: 0.5)
            XCTAssertEqual(adjusting.height, 44, accuracy: 0.5)
        }
    }

    func testWrappedSubtitleErrorReservesSpaceAboveTheButtons() async throws {
        struct SampleError: LocalizedError {
            let errorDescription: String?
        }
        let locale = Locale(identifier: "fr")
        let twoLines = NSHostingView(rootView: Text(verbatim: "A\nB").font(.callout)).fittingSize.height
        for width: CGFloat in [420, 840] {
            let first = frame()
            let source = SubtitleSource(duration: nil, frameInterval: 0) { _ in
                throw SampleError(
                    errorDescription: "Impossible de capturer le sous-titre pour le moment. Veuillez réessayer après avoir vérifié la zone."
                )
            }
            let controller = try await SubtitleCaptureController(session: SubtitleSession(source: source, firstFrame: first))
            let model = LongCaptureModel(subtitles: controller)
            defer { model.close() }
            model.onSwitchMode = { _ in }
            func measuredSize() -> CGSize {
                NSHostingView(rootView:
                    LongCaptureControls(model: model, availableWidth: width, onSizeChange: { _ in })
                        .environment(\.locale, locale)
                ).fittingSize
            }
            let baseline = measuredSize()
            controller.capture()
            await controller.operation?.value
            XCTAssertNotNil(controller.message)
            let withError = measuredSize()
            XCTAssertLessThanOrEqual(withError.width, width)
            XCTAssertGreaterThanOrEqual(withError.height - baseline.height, twoLines)
        }
    }

    func testScrollLiveStatusKeepsFrameCountThroughFinishing() {
        let model = LongCaptureModel()
        model.onSwitchMode = { _ in }
        model.start()
        let scrolling = String(localized: "Scrolling")
        XCTAssertEqual(model.liveStatus, CaptureStageLiveStatus(text: scrolling))
        model.updatePreview(image: nil, height: 420, frameCount: 3)
        XCTAssertEqual(model.liveStatus, CaptureStageLiveStatus(text: "\(scrolling) · 3"))
        model.cancel()
        XCTAssertFalse(model.showsLeadingModeSlot)
        XCTAssertNil(model.liveStatus)
        model.cancel()
        model.finish()
        XCTAssertTrue(model.showsLeadingModeSlot)
        XCTAssertFalse(model.canSwitchMode)
        XCTAssertEqual(model.liveStatus, CaptureStageLiveStatus(text: "\(scrolling) · 3"))
        model.close()
        XCTAssertFalse(model.showsLeadingModeSlot)
        XCTAssertNil(model.liveStatus)
    }

    func testSubtitleLiveStatusTracksStripsAndAutomaticPause() async throws {
        let controller = try await liveWindow()
        let model = LongCaptureModel(subtitles: controller)
        defer { model.close() }
        model.onSwitchMode = { _ in }
        model.start()
        let title = String(localized: "Subtitles")
        XCTAssertEqual(model.liveStatus, CaptureStageLiveStatus(text: "\(title) · 0"))
        try await controller.session.append()
        let active = CaptureStageLiveStatus(text: "\(title) · 1")
        XCTAssertEqual(model.liveStatus, active)
        model.setMode(.automatic)
        XCTAssertEqual(model.liveStatus, active)
        model.captureSubtitle()
        XCTAssertEqual(model.liveStatus, CaptureStageLiveStatus(text: String(localized: "Paused"), isPaused: true))
        model.setMode(.manual)
        XCTAssertEqual(model.liveStatus, active)
        model.adjustBand()
        XCTAssertFalse(model.showsLeadingModeSlot)
        XCTAssertNil(model.liveStatus)
    }

    func testOnlyTheReturnPressConsumedByTheOverlayIsSwallowed() async throws {
        for code: UInt16 in [36, 76] {
            for useTap in [false, true] {
                let overlay = LongCaptureOverlay()
                defer { overlay.close() }
                func consumes(_ event: NSEvent) throws -> Bool {
                    if useTap {
                        let cgEvent = try XCTUnwrap(event.cgEvent)
                        return overlay.handleKeyTapEvent(cgEvent.type, event: cgEvent)
                    }
                    return overlay.handleLocalKeyEvent(event) == nil
                }
                XCTAssertFalse(try consumes(key(code, flags: [.option, .shift])))
                XCTAssertEqual(overlay.model.phase, .ready)
                XCTAssertTrue(try consumes(key(code)))
                try await waitUntil { overlay.model.phase == .capturing }
                XCTAssertTrue(try consumes(key(code, repeat: true)))
                XCTAssertTrue(try consumes(key(code, down: false)))
                XCTAssertFalse(try consumes(key(code)))
                XCTAssertFalse(try consumes(key(code, repeat: true)))
                XCTAssertFalse(try consumes(key(code, down: false)))
            }
        }
    }

    func testReturnAfterApplyAndKeepEditingRecoversEvenIfReleaseWasMissed() async throws {
        let window = try await liveWindow()
        let overlay = LongCaptureOverlay(subtitles: window)
        defer { overlay.close() }
        overlay.model.start()
        try await window.session.append()
        overlay.model.adjustBand()
        for code: UInt16 in [36, 76] {
            XCTAssertNil(try overlay.handleLocalKeyEvent(key(code)))
            try await waitUntil { overlay.model.phase == .capturing }
            XCTAssertNil(try overlay.handleLocalKeyEvent(key(code, repeat: true)))
            XCTAssertNotNil(try overlay.handleLocalKeyEvent(key(code)))
            XCTAssertNotNil(try overlay.handleLocalKeyEvent(key(code, repeat: true)))
            overlay.model.cancel()
            XCTAssertEqual(overlay.model.phase, .confirmingDiscard)
        }
        XCTAssertEqual(window.session.stack.strips.count, 1)
    }

    func testRetakingFirstFrameLeavesReturnToThePlayerAndKeepsEscape() async throws {
        let window = try await liveWindow()
        let overlay = LongCaptureOverlay(subtitles: window)
        defer { overlay.close() }
        overlay.model.retakeFirstFrame()
        XCTAssertEqual(window.activity, .reading)
        XCTAssertTrue(overlay.handlesKey(53))
        for code: UInt16 in [36, 76] {
            XCTAssertNotNil(try overlay.handleLocalKeyEvent(key(code)))
        }
        await window.operation?.value
        XCTAssertEqual(overlay.model.phase, .ready)
        XCTAssertTrue(overlay.handlesKey(36))
        XCTAssertTrue(overlay.handlesKey(76))
    }

    func testShowingTwiceKeepsOneKeyboardHandlerAndClosingRetiresIt() throws {
        let screen = try XCTUnwrap(NSScreen.main)
        let overlay = LongCaptureOverlay()
        defer { overlay.close() }
        var attempts = 0
        var port: CFMachPort?
        let enable = overlay.enableKeyTap
        overlay.enableKeyTap = { tap in
            attempts += 1
            port = tap
            return enable(tap)
        }
        overlay.show(selectionRect: rect, screen: screen)
        let originalFrame = try XCTUnwrap(overlay.borderFrameForTesting)
        overlay.show(selectionRect: rect.offsetBy(dx: 20, dy: 20), screen: screen)
        XCTAssertEqual(overlay.borderFrameForTesting, originalFrame)
        XCTAssertEqual(attempts, 1)
        if let port {
            let event = try XCTUnwrap(CGEvent(source: nil))
            for reason in [CGEventType.tapDisabledByTimeout, .tapDisabledByUserInput] {
                CGEvent.tapEnable(tap: port, enable: false)
                XCTAssertFalse(CGEvent.tapIsEnabled(tap: port))
                XCTAssertFalse(overlay.handleKeyTapEvent(reason, event: event))
                XCTAssertTrue(CGEvent.tapIsEnabled(tap: port))
            }
        } else {
            XCTAssertNotNil(overlay.globalEscapeMonitorForTesting)
        }
        overlay.close()
        if let port { XCTAssertFalse(CFMachPortIsValid(port)) }
        XCTAssertNil(overlay.globalEscapeMonitorForTesting)
        overlay.show(selectionRect: rect, screen: screen)
        XCTAssertNil(overlay.borderFrameForTesting)
    }

    func testDisabledKeyboardTapRetriesAndRemovesTheFallbackOnRecovery() throws {
        let overlay = LongCaptureOverlay()
        defer { overlay.close() }
        let event = try XCTUnwrap(CGEvent(source: nil))
        var attempts = 0
        overlay.enableKeyTap = { _ in
            attempts += 1
            return attempts.isMultiple(of: 2)
        }
        for reason in [CGEventType.tapDisabledByTimeout, .tapDisabledByUserInput] {
            XCTAssertFalse(overlay.handleKeyTapEvent(reason, event: event))
            XCTAssertNotNil(overlay.globalEscapeMonitorForTesting)
            XCTAssertFalse(overlay.handleKeyTapEvent(reason, event: event))
            XCTAssertNil(overlay.globalEscapeMonitorForTesting)
        }
        XCTAssertEqual(attempts, 4)
    }

    func testDisabledTapWithoutAWorkingPortFallsBackToOneGlobalEscape() async throws {
        for reason in [CGEventType.tapDisabledByTimeout, .tapDisabledByUserInput] {
            let overlay = LongCaptureOverlay()
            defer { overlay.close() }
            var cancellations = 0
            overlay.model.onCancel = { cancellations += 1 }
            overlay.model.start()
            let event = try XCTUnwrap(CGEvent(source: nil))
            XCTAssertFalse(overlay.handleKeyTapEvent(reason, event: event))
            let monitor = try XCTUnwrap(overlay.globalEscapeMonitorForTesting)
            XCTAssertFalse(overlay.handleKeyTapEvent(reason, event: event))
            XCTAssertTrue(overlay.globalEscapeMonitorForTesting === monitor)
            overlay.handleGlobalKeyEvent(try key(53, flags: .command))
            overlay.handleGlobalKeyEvent(try key(53, repeat: true))
            overlay.handleGlobalKeyEvent(try key(53))
            try await waitUntil { cancellations > 0 }
            XCTAssertEqual(cancellations, 1)
            overlay.close()
            XCTAssertNil(overlay.globalEscapeMonitorForTesting)
            XCTAssertFalse(overlay.handleKeyTapEvent(reason, event: event))
            XCTAssertNil(overlay.globalEscapeMonitorForTesting)
        }
    }

    func testScreenSelectionOpensNonactivatingOverlayAndFinishesWithFrozenFrame() async throws {
        let screen = try XCTUnwrap(NSScreen.main)
        let coordinator = try coordinator()
        let screenImage = frame(width: Int(screen.frame.width), height: Int(screen.frame.height))
        let toolbar = try XCTUnwrap(coordinator.showAllInOneToolbarForTesting(
            selectionRect: rect, screen: screen, frozenImage: screenImage
        ))
        defer { coordinator.dismissAllInOneForTesting() }
        toolbar.startLongCapture(.subtitles)
        try await waitUntil { coordinator.longCaptureOverlay != nil }
        let overlay = try XCTUnwrap(coordinator.longCaptureOverlay)
        defer { overlay.close() }
        let window = try XCTUnwrap(coordinator.subtitleController)
        XCTAssertNil(coordinator.subtitleWindow, "Live screen subtitles use pure SubtitleCaptureController without headless window")
        XCTAssertTrue(overlay.model.subtitles === window)
        XCTAssertTrue(coordinator.isCaptureSelectionActive)
        XCTAssertTrue(overlay.bandIsInteractive)
        XCTAssertFalse(overlay.model.canUseAppendShortcut)
        XCTAssertTrue(window.session.stack.strips.isEmpty)
        XCTAssertEqual(window.session.stack.firstFrame.width, Int(rect.width))
        XCTAssertEqual(window.session.stack.firstFrame.height, Int(rect.height))
        XCTAssertFalse(NSApp.windows.contains { $0.isVisible && $0.contentView is NSHostingView<SubtitleCaptureView> })
        coordinator.captureScrolling()
        coordinator.captureSubtitles()
        XCTAssertTrue(coordinator.longCaptureOverlay === overlay)

        overlay.pressKey(36)
        XCTAssertFalse(overlay.bandIsInteractive)
        XCTAssertTrue(overlay.model.canUseAppendShortcut)
        XCTAssertFalse(overlay.handlesKey(36))
        overlay.model.finish()
        await window.operation?.value
        XCTAssertNil(coordinator.subtitleController)
        XCTAssertNil(coordinator.subtitleWindow)
        XCTAssertNil(coordinator.longCaptureOverlay)
        XCTAssertFalse(coordinator.isCaptureSelectionActive)
        XCTAssertEqual(overlay.model.phase, .closed)
        XCTAssertFalse(overlay.model.canUseAppendShortcut)
        XCTAssertEqual(coordinator.lastCaptureMetadata?.mode, .subtitles)
        XCTAssertEqual(coordinator.lastCaptureMetadata?.captureRect, CGRect(
            x: rect.minX, y: screen.frame.height - rect.maxY, width: rect.width, height: rect.height
        ))
    }

    func testLiveAdjustmentCancelRestoresBandAndDiscardRequiresConfirmation() async throws {
        let window = try await liveWindow()
        let overlay = LongCaptureOverlay(subtitles: window)
        let model = overlay.model
        var closed = 0
        window.onClose = { closed += 1 }
        defer { overlay.close() }
        overlay.show(selectionRect: rect, screen: try XCTUnwrap(NSScreen.main))
        let original = window.session.band
        let edited = original.dragged(from: 90, to: 60, previewHeight: 100)
        XCTAssertNotEqual(original, edited)
        model.start()
        window.capture()
        await window.operation?.value
        XCTAssertEqual(window.session.stack.strips.count, 1)
        model.adjustBand()
        XCTAssertTrue(overlay.bandIsInteractive)
        XCTAssertFalse(model.canUseAppendShortcut)
        window.session.band = edited
        overlay.pressKey(53)
        XCTAssertEqual(window.session.band, original)
        XCTAssertFalse(overlay.bandIsInteractive)
        model.adjustBand()
        window.session.band = edited
        overlay.pressKey(76)
        XCTAssertEqual(window.session.band, edited)
        XCTAssertTrue(model.canUseAppendShortcut)
        model.cancel()
        XCTAssertEqual(model.phase, .confirmingDiscard)
        XCTAssertFalse(model.canUseAppendShortcut)
        XCTAssertEqual(closed, 0)
        overlay.pressKey(53)
        XCTAssertTrue(model.canUseAppendShortcut)
        XCTAssertEqual(window.session.stack.strips.count, 1)
        model.cancel()
        model.discard()
        XCTAssertEqual(closed, 1)
    }

    func testAutomaticCaptureFinishesWithoutAnExtraPauseAndPreservesEdits() async throws {
        let window = try await liveWindow()
        let model = LongCaptureModel(subtitles: window)
        try await window.session.append()
        var output: CGImage?
        window.onOutput = { image, _ in output = image }
        model.setMode(.automatic)
        model.start()
        XCTAssertEqual(window.activity, .scanning)
        XCTAssertFalse(model.canUseAppendShortcut)
        model.setMode(.manual)
        XCTAssertEqual(window.activity, .idle)
        XCTAssertTrue(model.canUseAppendShortcut)
        model.setMode(.automatic)
        XCTAssertEqual(window.activity, .scanning)
        model.finish()
        await window.operation?.value
        XCTAssertEqual(output?.height, 288)
    }

    func testAppendShortcutBelongsOnlyToTheActiveManualSession() async throws {
        let window = try await liveWindow()
        let screen = try XCTUnwrap(NSScreen.main)
        let terminated = Mutex(0)
        var sources: [AsyncStream<KeyboardShortcuts.EventType>.Continuation] = []
        var overlay: LongCaptureOverlay? = LongCaptureOverlay(subtitles: window) {
            let (events, source) = AsyncStream<KeyboardShortcuts.EventType>.makeStream()
            source.onTermination = { _ in terminated.withLock { $0 += 1 } }
            sources.append(source)
            return events
        }
        overlay?.show(selectionRect: rect, screen: screen)
        XCTAssertTrue(sources.isEmpty)
        overlay?.model.start()
        let first = try XCTUnwrap(sources.first)
        let firstTask = try XCTUnwrap(overlay?.appendShortcutTask)
        first.yield(.keyDown)
        first.yield(.keyUp)
        try await waitUntil { window.session.stack.strips.count == 1 && window.activity == .idle }

        // Queue a press, then replace its subscription before the main actor can process it.
        first.yield(.keyDown)
        overlay?.model.adjustBand()
        overlay?.model.applyBand()
        guard firstTask.isCancelled else {
            first.finish()
            return XCTFail("The previous shortcut subscription is still active")
        }
        // Stream termination can be synchronous while the previously yielded press is still queued.
        await firstTask.value
        XCTAssertEqual(terminated.withLock { $0 }, 1)
        XCTAssertEqual(sources.count, 2)
        XCTAssertEqual(window.session.stack.strips.count, 1)
        XCTAssertEqual(window.activity, .idle)
        first.yield(.keyDown)
        sources.last?.yield(.keyDown)
        try await waitUntil { window.session.stack.strips.count == 2 && window.activity == .idle }
        overlay = nil
        try await waitUntil { terminated.withLock { $0 } == 2 }
    }

    func testCancellingAnAppendIgnoresTheFrameThatArrivesAfterDismissal() async throws {
        var pending: CheckedContinuation<CGImage, Never>?
        let source = SubtitleSource(duration: nil, frameInterval: 0) { _ in
            await withCheckedContinuation { pending = $0 }
        }
        let session = try await SubtitleSession(source: source, firstFrame: frame())
        let window = SubtitleCaptureController(session: session)
        let model = LongCaptureModel(subtitles: window)
        window.onClose = { model.close() }
        model.start()
        window.capture()
        let operation = try XCTUnwrap(window.operation)
        try await waitUntil { pending != nil }
        model.cancel()
        XCTAssertEqual(model.phase, .closed)
        pending?.resume(returning: frame(shade: 0.8))
        await operation.value
        XCTAssertTrue(session.stack.strips.isEmpty)
        XCTAssertNil(window.message)
    }

    func testFailedOutputKeepsStripsAndSavePanelReleasesTheScreenUntilDismissed() async throws {
        let window = try await liveWindow()
        let overlay = LongCaptureOverlay(subtitles: window)
        defer { overlay.close() }
        let model = overlay.model
        overlay.show(selectionRect: rect, screen: try XCTUnwrap(NSScreen.main))
        window.onClose = { [weak overlay] in overlay?.close() }
        window.onOutput = { _, _ in throw CocoaError(.fileWriteUnknown) }
        model.start()
        window.capture()
        await window.operation?.value
        model.copy()
        await window.operation?.value
        XCTAssertNotNil(window.message)
        XCTAssertEqual(model.phase, .capturing)
        XCTAssertTrue(model.canUseAppendShortcut)
        XCTAssertEqual(window.session.stack.strips.count, 1)

        let file = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).png")
        defer { try? FileManager.default.removeItem(at: file) }
        var target: URL?
        window.savePanelPresentation = SavePanelPresentation(schedule: { $0() }, chooseURL: { _ in
            XCTAssertNil(overlay.previewFrameForTesting)
            XCTAssertFalse(overlay.handlesKey(53))
            XCTAssertFalse(model.canUseAppendShortcut)
            return target
        })
        model.savePNG()
        XCTAssertTrue(model.canUseAppendShortcut)
        XCTAssertNotNil(overlay.previewFrameForTesting)
        XCTAssertTrue(overlay.handlesKey(53))
        target = file
        window.onOutput = { _, output in
            guard case .png(let url) = output else { return XCTFail("Expected PNG output") }
            XCTAssertEqual(url, file)
        }
        model.savePNG()
        await window.operation?.value
        XCTAssertEqual(model.phase, .closed)
        let saved = try XCTUnwrap(CGImageSourceCreateWithURL(file as CFURL, nil))
        XCTAssertEqual(CGImageSourceCreateImageAtIndex(saved, 0, nil)?.height, 288)
    }

    func testFullScreenPreviewCanBeOpenedAndHiddenWithoutCoveringControls() async throws {
        let screen = try XCTUnwrap(NSScreen.main)
        let subtitles = try await liveWindow()
        for overlay in [LongCaptureOverlay(), LongCaptureOverlay(subtitles: subtitles)] {
            defer { overlay.close() }
            overlay.model.onSwitchMode = { _ in }
            overlay.show(selectionRect: CGRect(origin: .zero, size: screen.frame.size), screen: screen)
            XCTAssertNil(overlay.previewFrameForTesting)
            overlay.model.togglePreview()
            let preview = try XCTUnwrap(overlay.previewFrameForTesting)
            let controls = try XCTUnwrap(overlay.controlsFrameForTesting)
            let margin = ScrollCaptureOverlayPlacement.unifiedDockMargin
            XCTAssertEqual(controls.minX, screen.visibleFrame.minX + margin)
            XCTAssertTrue(screen.visibleFrame.contains(preview))
            XCTAssertFalse(preview.intersects(controls))
            if overlay.model.subtitles != nil {
                XCTAssertEqual(controls.maxY, screen.visibleFrame.maxY - margin)
                let levels = try XCTUnwrap(overlay.panelLevelsForTesting)
                XCTAssertGreaterThan(levels.controls, levels.band)
                XCTAssertGreaterThan(levels.preview, levels.band)
            } else {
                XCTAssertEqual(controls.minY, screen.visibleFrame.minY + margin)
            }
            overlay.model.togglePreview()
            XCTAssertNil(overlay.previewFrameForTesting)
        }
    }

    private func openScroll(on coordinator: CaptureCoordinator) throws -> LongCaptureOverlay {
        let toolbar = try XCTUnwrap(coordinator.showAllInOneToolbarForTesting(
            selectionRect: rect, screen: try XCTUnwrap(NSScreen.main), frozenImage: nil
        ))
        toolbar.startLongCapture(.scrolling)
        return try XCTUnwrap(coordinator.longCaptureOverlay)
    }

    func testToolbarScrollKeepsAnAutomatedReplaySeparateAndOpensTheEditor() async throws {
        let coordinator = try coordinator(openEditorAfterCapture: true)
        defer {
            coordinator.longCaptureOverlay?.model.cancel()
            coordinator.annotationWindow?.close()
            coordinator.dismissAllInOneForTesting()
        }
        let image = frame()
        coordinator.makeScrollCaptureController = { config in
            ScrollCaptureController(config: config, frameProvider: { image })
        }

        // A replay has started but its pixels have not arrived when the toolbar opens.
        coordinator.markNextCaptureAsAutomated()
        let scroll = try openScroll(on: coordinator)
        let replay = coordinator.takeCaptureMetadataSnapshot()
        let deadline = try XCTUnwrap(replay.automatedCaptureDeadline)
        XCTAssertGreaterThan(deadline, Date())
        XCTAssertNil(coordinator.takeCaptureMetadataSnapshot().automatedCaptureDeadline)

        scroll.model.start()
        try await waitUntil { scroll.model.frameCount == 1 }
        scroll.model.finish()
        try await waitUntil { coordinator.annotationWindow?.isVisible == true }
        XCTAssertEqual(coordinator.lastCaptureMetadata?.mode, .scrolling)
    }

    func testCancelledScrollCannotDeliverAnImageOrCloseItsReplacement() async throws {
        let coordinator = try coordinator()
        let image = frame()
        weak var worker: ScrollCaptureController?
        coordinator.makeScrollCaptureController = { config in
            let controller = ScrollCaptureController(config: config, frameProvider: { image })
            worker = controller
            return controller
        }
        defer {
            coordinator.longCaptureOverlay?.model.cancel()
            coordinator.dismissAllInOneForTesting()
        }
        let first = try openScroll(on: coordinator)
        first.pressKey(36)
        try await waitUntil { first.model.frameCount == 1 }
        // With frameCount > 0, pressing Esc prompts discard confirmation instead of losing frames silently.
        first.pressKey(53)
        XCTAssertEqual(first.model.phase, .confirmingDiscard)
        XCTAssertTrue(coordinator.longCaptureOverlay === first)
        first.model.discard()
        XCTAssertNil(coordinator.longCaptureOverlay)
        let replacement = try openScroll(on: coordinator)
        try await waitUntil { worker == nil }
        XCTAssertNil(coordinator.lastCaptureMetadata)
        XCTAssertTrue(coordinator.longCaptureOverlay === replacement)
        XCTAssertEqual(replacement.model.phase, .ready)
        XCTAssertFalse(first.handlesKey(53))

        replacement.model.start()
        try await waitUntil { replacement.model.frameCount == 1 }
        replacement.model.finish()
        try await waitUntil { coordinator.longCaptureOverlay == nil }
        XCTAssertEqual(coordinator.lastCaptureMetadata?.mode, .scrolling)
        XCTAssertEqual(coordinator.lastCaptureMetadata?.pixelSize.height, CGFloat(image.height))
        XCTAssertFalse(coordinator.isCaptureSelectionActive)
    }

    func testQueuedScrollCallbacksCannotUpdateOrFinishANewerCapture() async throws {
        let coordinator = try coordinator()
        let callbacks = Mutex<[@MainActor @Sendable () -> Void]>([])
        coordinator.scheduleScrollUpdate = { callback in callbacks.withLock { $0.append(callback) } }
        let image = frame()
        coordinator.makeScrollCaptureController = { config in
            let singleFrame = ScrollCaptureConfig(
                captureRect: config.captureRect, displayID: config.displayID, maxHeight: image.height
            )
            return ScrollCaptureController(config: singleFrame) { image }
        }
        defer {
            coordinator.longCaptureOverlay?.model.cancel()
            coordinator.dismissAllInOneForTesting()
        }
        let first = try openScroll(on: coordinator)
        first.model.start()
        // The worker has already delivered progress and completion. Only the main actor is behind.
        try await waitUntil { callbacks.withLock { $0.count == 2 } }
        let queued = callbacks.withLock { pending in
            defer { pending.removeAll() }
            return pending
        }
        first.model.cancel()
        let replacement = try openScroll(on: coordinator)
        replacement.model.start()
        for callback in queued { callback() }
        XCTAssertTrue(coordinator.longCaptureOverlay === replacement)
        XCTAssertEqual(replacement.model.phase, .capturing)
        XCTAssertNil(replacement.model.previewImage)
        XCTAssertNil(coordinator.lastCaptureMetadata)

        try await waitUntil { callbacks.withLock { $0.count == 2 } }
        for callback in callbacks.withLock({ $0 }) { callback() }
        XCTAssertEqual(coordinator.lastCaptureMetadata?.mode, .scrolling)
        XCTAssertNil(coordinator.longCaptureOverlay)
    }

    func testMissingFirstScrollFrameEndsTheCaptureWithoutAnImage() async throws {
        let coordinator = try coordinator()
        coordinator.makeScrollCaptureController = { ScrollCaptureController(config: $0) { nil } }
        defer { coordinator.dismissAllInOneForTesting() }
        let overlay = try openScroll(on: coordinator)
        overlay.model.start()
        try await waitUntil { coordinator.longCaptureOverlay == nil }
        XCTAssertEqual(overlay.model.phase, .closed)
        XCTAssertNil(coordinator.lastCaptureMetadata)
        XCTAssertFalse(coordinator.isCaptureSelectionActive)
    }

    func testScrollingDiscardGuardProtectsCapturedFramesAndSupportsKeepEditing() async throws {
        let coordinator = try coordinator()
        let image = frame()
        coordinator.makeScrollCaptureController = { config in
            ScrollCaptureController(config: config, frameProvider: { image })
        }
        defer {
            coordinator.longCaptureOverlay?.close()
            coordinator.dismissAllInOneForTesting()
        }

        let scroll = try openScroll(on: coordinator)
        scroll.model.start()
        try await waitUntil { scroll.model.frameCount == 1 }

        // First cancel shows inline discard confirmation instead of discarding immediately.
        scroll.model.cancel()
        XCTAssertEqual(scroll.model.phase, .confirmingDiscard)
        XCTAssertTrue(coordinator.longCaptureOverlay === scroll)

        // Pressing cancel again (Keep Editing) resumes capturing without losing frames.
        scroll.model.cancel()
        XCTAssertEqual(scroll.model.phase, .capturing)
        XCTAssertEqual(scroll.model.frameCount, 1)

        // Explicit discard ends the capture.
        scroll.model.cancel()
        scroll.model.discard()
        XCTAssertNil(coordinator.longCaptureOverlay)
    }

    func testScrollingSupportsDirectCopyActionAndModeSwitching() async throws {
        let coordinator = try coordinator()
        let image = frame()
        coordinator.makeScrollCaptureController = { config in
            ScrollCaptureController(config: config, frameProvider: { image })
        }
        defer {
            coordinator.longCaptureOverlay?.close()
            coordinator.dismissAllInOneForTesting()
        }

        let scroll = try openScroll(on: coordinator)
        XCTAssertEqual(scroll.model.captureMode, .scroll)
        XCTAssertTrue(scroll.model.canSwitchMode)
        XCTAssertFalse(scroll.model.canExport)

        scroll.model.start()
        try await waitUntil { scroll.model.frameCount == 1 }
        XCTAssertTrue(scroll.model.canExport)

        scroll.model.copy()
        try await waitUntil { coordinator.longCaptureOverlay == nil }
        XCTAssertEqual(coordinator.lastCaptureMetadata?.mode, .scrolling)
    }

    func testSubtitleMoreMenuHidesDuplicateExportActionsWhenPreviewIsVisible() async throws {
        let model = LongCaptureModel(subtitles: try await liveWindow())
        defer { model.close() }

        XCTAssertTrue(model.previewVisible)
        XCTAssertFalse(LongCaptureControls.showsSubtitleMoreExportActions(previewVisible: model.previewVisible))
        let visibleHost = NSHostingView(rootView: LongCaptureControls(model: model, availableWidth: 840, onSizeChange: { _ in }))
        XCTAssertGreaterThan(visibleHost.fittingSize.width, 0)

        model.togglePreview()
        XCTAssertFalse(model.previewVisible)
        XCTAssertTrue(LongCaptureControls.showsSubtitleMoreExportActions(previewVisible: model.previewVisible))
        let hiddenHost = NSHostingView(rootView: LongCaptureControls(model: model, availableWidth: 840, onSizeChange: { _ in }))
        XCTAssertGreaterThan(hiddenHost.fittingSize.width, 0)
    }

    func testLongCaptureModelRoutesBusySpinnerToExecutingActionAndClearsOnClose() {
        let idleModel = LongCaptureModel()
        defer { idleModel.close() }
        idleModel.perform(.copy)
        XCTAssertNil(idleModel.activeAction)
        XCTAssertFalse(idleModel.isExecuting(.copy))

        let copyModel = LongCaptureModel()
        defer { copyModel.close() }
        copyModel.start()
        copyModel.updatePreview(image: frame(), height: 240, frameCount: 1)
        copyModel.perform(.copy)
        XCTAssertEqual(copyModel.phase, .finishing)
        XCTAssertEqual(copyModel.activeAction, .copy)
        XCTAssertTrue(copyModel.isExecuting(.copy))
        XCTAssertFalse(copyModel.isExecuting(.savePNG))
        XCTAssertFalse(copyModel.isExecuting(.done))
        copyModel.close()
        XCTAssertNil(copyModel.activeAction)
        XCTAssertFalse(copyModel.isExecuting(.copy))

        let saveModel = LongCaptureModel()
        defer { saveModel.close() }
        saveModel.start()
        saveModel.updatePreview(image: frame(), height: 240, frameCount: 1)
        saveModel.perform(.savePNG)
        XCTAssertEqual(saveModel.phase, .finishing)
        XCTAssertEqual(saveModel.activeAction, .savePNG)
        XCTAssertFalse(saveModel.isExecuting(.copy))
        XCTAssertTrue(saveModel.isExecuting(.savePNG))
        XCTAssertFalse(saveModel.isExecuting(.done))

        let doneModel = LongCaptureModel()
        defer { doneModel.close() }
        doneModel.start()
        doneModel.updatePreview(image: frame(), height: 240, frameCount: 1)
        doneModel.perform(.done)
        XCTAssertEqual(doneModel.phase, .finishing)
        XCTAssertEqual(doneModel.activeAction, .done)
        XCTAssertFalse(doneModel.isExecuting(.copy))
        XCTAssertFalse(doneModel.isExecuting(.savePNG))
        XCTAssertTrue(doneModel.isExecuting(.done))
    }

    func testScrollingSavePNGRetainsCaptureInQuickAccessWhenCancelledOrWriteFails() async throws {
        // 1. Cancelled save panel retains the completed scrolling screenshot in Quick Access.
        let cancelCoordinator = try coordinator()
        defer {
            cancelCoordinator.longCaptureOverlay?.close()
            cancelCoordinator.closeAllQuickAccess()
        }
        let sample = frame()
        cancelCoordinator.makeScrollCaptureController = { config in
            ScrollCaptureController(config: config, frameProvider: { sample })
        }
        cancelCoordinator.previewSavePresentation = SavePanelPresentation(schedule: { $0() }, chooseURL: { _ in nil })

        let cancelScroll = try openScroll(on: cancelCoordinator)
        cancelScroll.model.start()
        try await waitUntil { cancelScroll.model.frameCount == 1 }
        cancelScroll.model.savePNG()

        try await waitUntil {
            cancelCoordinator.longCaptureOverlay == nil
                && cancelCoordinator.previewStack.panels.contains(where: { $0 is QuickAccessWindow })
        }
        let retainedOnCancel = try XCTUnwrap(
            cancelCoordinator.previewStack.panels.compactMap { $0 as? QuickAccessWindow }.first
        )
        XCTAssertNil(retainedOnCancel.delivery.failure)

        // 2. Write failure retains the completed scrolling screenshot in Quick Access with retryable error state.
        let failCoordinator = try coordinator()
        defer {
            failCoordinator.longCaptureOverlay?.close()
            failCoordinator.closeAllQuickAccess()
        }
        failCoordinator.makeScrollCaptureController = { config in
            ScrollCaptureController(config: config, frameProvider: { sample })
        }
        let unwritableDestination = FileManager.default.temporaryDirectory
            .appendingPathComponent("capso-nonexistent-\(UUID().uuidString)")
            .appendingPathComponent("nested")
            .appendingPathComponent("scroll.png")
        var choseDestination = false
        failCoordinator.previewSavePresentation = SavePanelPresentation(
            schedule: { $0() },
            chooseURL: { _ in
                choseDestination = true
                return unwritableDestination
            }
        )

        let failScroll = try openScroll(on: failCoordinator)
        failScroll.model.start()
        try await waitUntil { failScroll.model.frameCount == 1 }
        failScroll.model.savePNG()

        // AppKit can block the main actor while creating the panel. The async write starts afterwards.
        try await waitUntil { choseDestination }
        try await waitUntil {
            failCoordinator.longCaptureOverlay == nil
                && failCoordinator.previewStack.panels.contains(where: { $0 is QuickAccessWindow })
        }
        let retainedOnFail = try XCTUnwrap(
            failCoordinator.previewStack.panels.compactMap { $0 as? QuickAccessWindow }.first
        )
        XCTAssertEqual(retainedOnFail.delivery.failure?.destination, unwritableDestination)
    }
}
