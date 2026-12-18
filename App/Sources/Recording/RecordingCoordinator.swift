// App/Sources/Recording/RecordingCoordinator.swift
import AppKit
// AVFoundation's `AVAssetTrack` and related types aren't annotated as
// `Sendable` in the SDK yet. Without @preconcurrency, Swift 6 strict-
// concurrency builds (Xcode 17 CI) fail compiling `openEditor(…)` where
// `asset.loadTracks(withMediaType:)` returns `[AVAssetTrack]` across an
// async boundary. Local Debug builds may succeed due to DerivedData
// caching old artefacts; CI's clean build is authoritative.
@preconcurrency import AVFoundation
import Observation
import RecordingKit
import CameraKit
import CaptureKit
import SharedKit
import ExportKit
import EffectsKit
import EditorKit
import ShareKit

enum KeyPressOverlayPermissionDecision: Equatable {
    case showOverlay
    case continueWithoutOverlay
    case cancelRecording

    static func forAlertResponse(_ response: NSApplication.ModalResponse) -> Self {
        response == .alertFirstButtonReturn ? .cancelRecording : .continueWithoutOverlay
    }
}

/// Coordinates selection, recording and the session's preview, save or editor action.
@MainActor
@Observable
final class RecordingCoordinator {
    private let settings: AppSettings
    let recorder = ScreenRecorder()
    let cameraManager = CameraManager()
    var shareCoordinator: ShareCoordinator?
    var desktopIconsCover: DesktopIconsCover?

    private var overlayWindows: [CaptureOverlayWindow] = []
    private var selectionModeWindow: RecordingSelectionModeWindow?
    private var windowSelectionTask: Task<Void, Never>?
    private var toolbarWindow: RecordingToolbarWindow?
    private var selectionBorderWindow: SelectionBorderWindow?
    private var controlsWindow: RecordingControlsWindow?
    private var audioWarningPanel: RecordingWarningPanel?
    private var borderWindow: RecordingBorderWindow?
    private struct EditorSession {
        let window: RecordingEditorWindow
        let coordinator: EditorCoordinator
    }

    private struct PreviewSession {
        let window: RecordingPreviewWindow
        let sourceURL: URL
    }

    private var cameraPiPWindow: CameraPiPWindow?
    private var previewSessions: [PreviewSession] = []
    var recordingPreviewWindow: RecordingPreviewWindow? { previewSessions.last?.window }
    var openPreviewCountForTesting: Int { previewSessions.count }
    private var editorSessions: [EditorSession] = []
    var editorWindow: RecordingEditorWindow? { editorSessions.last?.window }
    var editorCoordinator: EditorCoordinator? { editorSessions.last?.coordinator }
    var openEditorCountForTesting: Int { editorSessions.count }
    private var clickMonitor: ClickMonitor?
    private var cursorTelemetry: CursorTelemetry?
    private var clickHighlightWindow: ClickHighlightWindow?
    private var keyPressMonitor: KeyPressMonitor?
    private var keyPressOverlayWindow: KeyPressOverlayWindow?
    private var countdownWindow: CountdownWindow?
    @ObservationIgnored nonisolated(unsafe) private var escGlobalMonitor: Any?
    @ObservationIgnored nonisolated(unsafe) private var escLocalMonitor: Any?
    @ObservationIgnored nonisolated(unsafe) private var escEventTap: CFMachPort?
    @ObservationIgnored nonisolated(unsafe) private var escEventTapRunLoopSource: CFRunLoopSource?
    private var automaticUploadSourceTasks: [URL: Task<URL?, Never>] = [:]
    private struct AutomaticClipboardCopyResult {
        let copied: Bool
        let fileURL: URL?
    }

    private var automaticClipboardCopyTasks: [URL: Task<AutomaticClipboardCopyResult, Never>] = [:]
    private var automaticClipboardCopyState: [URL: RecordingClipboardState] = [:]

    // Selection state
    private var selectedRect: CGRect = .zero
    private var selectedScreen: NSScreen?
    private var selectedDisplayID: CGDirectDisplayID = CGMainDisplayID()
    private var selectedTarget: RecordingTarget?
    private var activeSelectionMode: RecordingSelectionMode?

    // Current recording inputs (used by restart)
    private var currentRequest: RecordingRequest?
    private(set) var isStartingRecording = false
    private var recordingStartupTask: Task<Void, Never>?
    @ObservationIgnored
    var startRecorderForTesting: (@MainActor (RecordingConfig, [CGWindowID]) async throws -> Void)?
    var recordingStartupTaskForTesting: Task<Void, Never>? { recordingStartupTask }

    init(settings: AppSettings) {
        self.settings = settings
        cameraManager.refreshDevices()
        recorder.onStreamInterrupted = { [weak self] error in
            self?.handleRecordingInterrupted(error: error)
        }
        recorder.onDiskSpaceLow = { [weak self] in
            self?.handleDiskSpaceLow()
        }
        recorder.onAudioIssue = { [weak self] issue in
            self?.showAudioWarning(for: issue)
        }
    }

    deinit {
        if let m = escGlobalMonitor { NSEvent.removeMonitor(m) }
        if let m = escLocalMonitor { NSEvent.removeMonitor(m) }
        if let source = escEventTapRunLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
        }
        if let tap = escEventTap {
            CGEvent.tapEnable(tap: tap, enable: false)
        }
    }

    // MARK: - Public API

    var canStartRecordingFlow: Bool {
        recorder.state == .idle
            && !isStartingRecording
            && countdownWindow == nil
            && toolbarWindow == nil
            && overlayWindows.isEmpty
    }

    func startRecordingFlow() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
            guard let self, canStartRecordingFlow else { return }
            if self.showRememberedRecordingArea() {
                return
            }
            self.showAreaSelectionOverlay()
        }
    }

    /// Start a full-screen recording flow for the display under the pointer.
    /// The recording toolbar still appears before capture begins so the user
    /// can confirm camera, microphone, system audio, format, and countdown.
    func startFullScreenRecordingFlow() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
            guard let self, canStartRecordingFlow else { return }
            selectFullScreenForRecording()
        }
    }

    func startRecordingFlow(withSelectedArea rect: CGRect, screen: NSScreen) {
        guard canStartRecordingFlow else { return }
        handleAreaSelected(rect: rect, screen: screen)
    }

    // MARK: - Step 1: Area Selection

    private func showAreaSelectionOverlay() {
        windowSelectionTask?.cancel()
        presentSelectionOverlay(mode: .area, selectedMode: .area) { [weak self] in
            self?.requestWindowSelectionOverlay()
        }
    }

    private func requestWindowSelectionOverlay() {
        windowSelectionTask?.cancel()
        let fallbackMode = Self.windowEnumerationFallbackMode(activeMode: activeSelectionMode)
        windowSelectionTask = Task { [weak self] in
            guard let self else { return }
            let overlayIDs = Set(overlayWindows.map { CGWindowID($0.windowNumber) })
            do {
                let windows = try await ContentEnumerator.windows()
                    .filter { !overlayIDs.contains($0.id) }
                guard !Task.isCancelled else { return }
                guard !windows.isEmpty else {
                    fallBackFromWindowSelection(to: fallbackMode)
                    return
                }
                showWindowSelectionOverlay(windows: windows)
            } catch {
                guard !Task.isCancelled else { return }
                fallBackFromWindowSelection(to: fallbackMode)
                print("Window enumeration failed: \(error)")
            }
        }
    }

    private func fallBackFromWindowSelection(to mode: RecordingSelectionMode) {
        if activeSelectionMode == nil {
            showAreaSelectionOverlay()
        } else {
            selectionModeWindow?.setSelectedMode(mode)
            CaptureOverlayWindow.focusOverlayUnderPointer(overlayWindows)
        }
    }

    private func showWindowSelectionOverlay(windows: [WindowInfo]) {
        presentSelectionOverlay(mode: .windowSelection(windows), selectedMode: .window) { [weak self] in
            self?.showAreaSelectionOverlay()
        }
    }

    private func presentSelectionOverlay(
        mode: CaptureOverlayMode,
        selectedMode: RecordingSelectionMode,
        onSpaceToggle: @escaping () -> Void
    ) {
        dismissOverlay()
        activeSelectionMode = selectedMode

        for screen in NSScreen.screens {
            let overlay = CaptureOverlayWindow(
                screen: screen,
                settings: settings,
                handlesGlobalKeyEvents: overlayWindows.isEmpty,
                presetsDisabled: true,
                allowsMultiWindowSelection: false,
                smartSelection: selectedMode == .area ? .recording : nil
            )
            overlay.onAreaSelected = { [weak self] rect, screen in
                self?.dismissOverlay()
                self?.handleAreaSelected(rect: rect, screen: screen)
            }
            overlay.onWindowSelected = { [weak self] window in
                self?.dismissOverlay()
                self?.handleWindowSelected(window)
            }
            overlay.onCancelled = { [weak self] in
                self?.dismissOverlay()
                self?.selectedTarget = nil
            }
            overlay.onSpaceToggle = onSpaceToggle
            overlay.onShortcutAction = { [weak self] action in
                self?.handleRecordingModeRequest(RecordingSelectionMode(action: action))
            }
            overlay.activate(mode: mode, makeKey: false)
            overlayWindows.append(overlay)
        }

        CaptureOverlayWindow.focusOverlayUnderPointer(overlayWindows)
        showSelectionModeWindow(selectedMode: selectedMode)
        if selectedMode == .area {
            CaptureOverlayWindow.attachWindowSnapCandidates(
                to: overlayWindows, excluding: [selectionModeWindow].compactMap { $0 }
            )
        }
    }

    private func showRememberedRecordingArea() -> Bool {
        guard settings.rememberLastRecordingArea else { return false }
        return selectLastRecordingArea()
    }

    @discardableResult
    private func selectLastRecordingArea() -> Bool {
        guard let selection = settings.lastRecordingArea else { return false }

        guard case let .area(x, y, width, height, screenID) = selection,
              width > 5,
              height > 5,
              let screen = NSScreen.screens.first(where: { $0.displayID == screenID }) else {
            return false
        }

        let screenBounds = CGRect(origin: .zero, size: screen.frame.size)
        let rect = CaptureSelectionGeometry.move(
            CGRect(x: x, y: y, width: width, height: height),
            by: .zero,
            in: screenBounds
        )
        dismissOverlay()
        dismissToolbarUI()
        handleAreaSelected(rect: rect, screen: screen)
        return true
    }

    private var canUseLastRecordingArea: Bool {
        guard let selection = settings.lastRecordingArea,
              case let .area(_, _, width, height, screenID) = selection else {
            return false
        }
        return width > 5
            && height > 5
            && NSScreen.screens.contains(where: { $0.displayID == screenID })
    }

    private func handleRecordingModeRequest(_ mode: RecordingSelectionMode) {
        switch mode {
        case .area:
            showAreaSelectionOverlay()
        case .window:
            requestWindowSelectionOverlay()
        case .fullScreen:
            selectFullScreenForRecording()
        case .lastArea:
            if !selectLastRecordingArea() {
                NSSound.beep()
            }
        }
    }

    private func selectFullScreenForRecording() {
        guard let screen = CaptureOverlayWindow.screenUnderPointer else {
            return
        }

        dismissOverlay()
        dismissToolbarUI()
        handleAreaSelected(
            rect: CGRect(origin: .zero, size: screen.frame.size),
            screen: screen,
            storesAsLastArea: false
        )
    }

    private func showSelectionModeWindow(selectedMode: RecordingSelectionMode) {
        guard let screen = CaptureOverlayWindow.screenUnderPointer else {
            return
        }

        let window = RecordingSelectionModeWindow(
            screen: screen,
            selectedMode: selectedMode,
            canUseLastArea: canUseLastRecordingArea,
            onSelect: { [weak self] mode in
                self?.handleRecordingModeRequest(mode)
            },
            onCancel: { [weak self] in
                self?.dismissOverlay()
                self?.selectedTarget = nil
            },
            onHover: { [weak self] isOver in
                self?.overlayWindows.forEach { $0.setPointerOverPanel(isOver) }
            }
        )
        window.show()
        selectionModeWindow = window
    }

    static func windowEnumerationFallbackMode(
        activeMode: RecordingSelectionMode?
    ) -> RecordingSelectionMode {
        activeMode ?? .area
    }

    private func handleAreaSelected(
        rect: CGRect,
        screen: NSScreen,
        storesAsLastArea: Bool = true
    ) {
        selectedScreen = screen
        selectedDisplayID = screen.displayID
        if storesAsLastArea {
            settings.lastRecordingArea = .area(rect: rect, screenID: screen.displayID)
        }

        // `rect` comes from the overlay view in view-local coordinates:
        // (0,0) at the screen's bottom-left, width/height = screen dimensions.
        // Convert to the display-local top-down coord system that every
        // downstream consumer expects (ScreenCaptureKit, CountdownWindow,
        // showRecordingControls, showBorder — all of them do `+ origin` to
        // turn this back into global AppKit coords).
        //
        // Previously this code subtracted `screenFrame.origin.x` from a
        // view-local X, which mixed coordinate systems and happened to work
        // only for the primary screen (whose origin is (0,0)). On a
        // secondary display, the resulting rect ended up on the primary
        // screen after downstream conversion, so the recording border and
        // controls toolbar both landed on the wrong display.
        let screenFrame = screen.frame
        let flippedY = screenFrame.height - rect.maxY
        selectedRect = CGRect(
            x: rect.origin.x,
            y: flippedY,
            width: rect.width,
            height: rect.height
        )
        selectedTarget = .displayArea(displayID: screen.displayID, rect: selectedRect)

        // Show the recording toolbar below the selected area
        showToolbar(selectionViewRect: rect, screen: screen)
    }

    private func handleWindowSelected(_ window: WindowInfo) {
        guard let screen = screenWithLargestIntersection(forGlobalTopLeftRect: window.frame) else { return }
        // Place the controls on the visible portion. ScreenCaptureKit records the entire window.
        let visible = CaptureDisplayGeometry.displayLocalRect(
            fromGlobalTopLeftRect: window.frame, displayBounds: CGDisplayBounds(screen.displayID)
        )
        guard !visible.isNull, !visible.isEmpty else { return }
        selectedScreen = screen
        selectedDisplayID = screen.displayID
        selectedRect = visible
        selectedTarget = .window(windowID: window.id)
        var viewRect = visible
        viewRect.origin.y = screen.frame.height - visible.maxY
        showToolbar(selectionViewRect: viewRect, screen: screen, windowSize: window.frame.size)
    }

    private func screenWithLargestIntersection(forGlobalTopLeftRect rect: CGRect) -> NSScreen? {
        let screensByVisibleArea = NSScreen.screens.compactMap { screen -> (screen: NSScreen, area: CGFloat)? in
            let intersection = rect.intersection(CGDisplayBounds(screen.displayID))
            guard !intersection.isNull, !intersection.isEmpty else { return nil }
            return (screen, intersection.width * intersection.height)
        }
        return screensByVisibleArea.max { $0.area < $1.area }?.screen
    }

    // MARK: - Step 2: Recording Toolbar

    private func showToolbar(selectionViewRect: CGRect, screen: NSScreen, windowSize: CGSize? = nil) {
        // `selectionViewRect` is view-local (0-based, bottom-left origin on
        // the given screen). Both `SelectionBorderWindow` and
        // `RecordingToolbarWindow` position themselves in GLOBAL AppKit
        // screen coordinates, so convert before handing off. Without this,
        // everything lines up by accident only on the primary display.
        let globalSelectionRect = CGRect(
            x: selectionViewRect.origin.x + screen.frame.origin.x,
            y: selectionViewRect.origin.y + screen.frame.origin.y,
            width: selectionViewRect.width,
            height: selectionViewRect.height
        )

        // Show selection border with corner handles (persists while toolbar is visible)
        selectionBorderWindow = SelectionBorderWindow(selectionRect: globalSelectionRect, screen: screen)
        selectionBorderWindow?.show()

        toolbarWindow = RecordingToolbarWindow(
            selectionRect: globalSelectionRect,
            windowSize: windowSize,
            screen: screen,
            settings: settings,
            onRecord: { [weak self] request in
                guard let self else { return }
                let willShowCountdown = self.settings.showCountdown && self.selectedScreen != nil
                self.dismissToolbarUI(keepCamera: request.cameraEnabled, removeEscapeMonitors: !willShowCountdown)
                if let cameraDeviceID = request.cameraDeviceID {
                    self.cameraManager.selectedDeviceID = cameraDeviceID
                }
                self.startRecording(request)
            },
            onCameraToggled: { [weak self] enabled, deviceID in
                guard let self else { return false }
                if enabled {
                    if let deviceID {
                        self.cameraManager.selectedDeviceID = deviceID
                    }
                    self.cameraManager.stop()
                    do {
                        try await self.cameraManager.requestAccessAndStart()
                        self.showCameraPiP()
                        return true
                    } catch {
                        self.cameraPiPWindow?.close()
                        self.cameraPiPWindow = nil
                        self.cameraManager.stop()
                        if error is CameraError {
                            self.showCameraPermissionDeniedAlert()
                        }
                        return false
                    }
                } else {
                    self.cameraPiPWindow?.close()
                    self.cameraPiPWindow = nil
                    self.cameraManager.stop()
                    return true
                }
            },
            onChangeArea: { [weak self] in
                guard let self else { return }
                self.dismissToolbarUI()
                self.showAreaSelectionOverlay()
            },
            onCancel: { [weak self] in
                self?.cancelPendingRecordingFlow()
            },
            onCameraSettingsChanged: { [weak self] in
                self?.cameraPiPWindow?.applySettings()
            }
        )
        toolbarWindow?.show()

        installEscapeMonitors()
    }

    private func installEscapeMonitors() {
        removeEscapeMonitors()

        escGlobalMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] event in
            if event.keyCode == 53 { // ESC
                Task { @MainActor in
                    self?.cancelPendingRecordingFlow()
                }
            }
        }
        escLocalMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            if event.keyCode == 53 {
                Task { @MainActor in
                    self?.cancelPendingRecordingFlow()
                }
                return nil
            }
            return event
        }

        installEscapeEventTap()
    }

    private func removeEscapeMonitors() {
        if let m = escGlobalMonitor { NSEvent.removeMonitor(m); escGlobalMonitor = nil }
        if let m = escLocalMonitor { NSEvent.removeMonitor(m); escLocalMonitor = nil }
        if let source = escEventTapRunLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
            escEventTapRunLoopSource = nil
        }
        if let tap = escEventTap {
            CGEvent.tapEnable(tap: tap, enable: false)
            escEventTap = nil
        }
    }

    private func installEscapeEventTap() {
        // Keep ESC working even if focus moves away from the setup toolbar.
        let eventMask = CGEventMask(1 << CGEventType.keyDown.rawValue)
        let refcon = Unmanaged.passUnretained(self).toOpaque()

        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: eventMask,
            callback: { _, type, event, refcon in
                guard type == .keyDown,
                      event.getIntegerValueField(.keyboardEventKeycode) == 53,
                      let refcon else {
                    return Unmanaged.passUnretained(event)
                }

                let coordinator = Unmanaged<RecordingCoordinator>.fromOpaque(refcon).takeUnretainedValue()
                Task { @MainActor in
                    coordinator.cancelPendingRecordingFlow()
                }
                return nil
            },
            userInfo: refcon
        ) else {
            return
        }

        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        escEventTap = tap
        escEventTapRunLoopSource = source
    }

    private func cancelPendingRecordingFlow() {
        if cameraPiPWindow?.presentationModeActive == true {
            cameraPiPWindow?.exitPresentationMode()
            return
        }

        guard recorder.state == .idle else { return }

        recordingStartupTask?.cancel()
        countdownWindow?.cancel()
        countdownWindow = nil
        desktopIconsCover?.setHiddenForRecording(false)
        dismissToolbarUI()
        selectedTarget = nil
    }

    private func dismissToolbarUI(keepCamera: Bool = false, removeEscapeMonitors shouldRemoveEscapeMonitors: Bool = true) {
        toolbarWindow?.close()
        toolbarWindow = nil
        selectionBorderWindow?.close()
        selectionBorderWindow = nil
        if !keepCamera {
            cameraPiPWindow?.close()
            cameraPiPWindow = nil
            cameraManager.stop()
        }
        if shouldRemoveEscapeMonitors {
            removeEscapeMonitors()
        }
    }

    // MARK: - Step 3: Start Recording

    private func startRecording(
        _ request: RecordingRequest,
        restoredCameraPiPState: CameraPiPRestorationState? = nil
    ) {
        guard !isStartingRecording, countdownWindow == nil, recorder.state == .idle else { return }

        // Keep the recording flow guarded across synchronous preflight alerts
        // (the setup toolbar has already been dismissed before entering here).
        isStartingRecording = true
        var handedOffToStartupTask = false
        defer {
            if !handedOffToStartupTask {
                isStartingRecording = false
            }
        }

        // Resolve Input Monitoring before creating any recording UI. Opening
        // System Settings cancels this attempt, as the alert instructs the user
        // to grant access and start recording again.
        guard confirmStartDespiteLowDiskSpace() else {
            dismissToolbarUI()
            selectedTarget = nil
            return
        }

        let keyPressOverlayDecision = prepareKeyPressOverlayPermission()
        guard keyPressOverlayDecision != .cancelRecording else {
            dismissToolbarUI()
            selectedTarget = nil
            return
        }
        let keyPressOverlayReady = keyPressOverlayDecision == .showOverlay

        currentRequest = request
        let cameraEnabled = request.cameraEnabled
        // The editor reconstructs the cursor from telemetry instead of baking it in.
        var config = RecordingConfig(
            target: selectedTarget ?? .displayArea(displayID: selectedDisplayID, rect: selectedRect),
            profile: request.profile,
            captureSystemAudio: request.systemAudioEnabled,
            captureMicrophone: request.micEnabled,
            showCursor: request.completion != .edit && settings.showCursor
        )
        if config.captureMicrophone {
            config.microphoneDeviceID = request.microphoneDeviceID
                .flatMap { AVCaptureDevice(uniqueID: $0)?.uniqueID }
        }

        // Start camera if not already running from toolbar preview.
        // Permission was already requested in onCameraToggled, so this
        // uses the sync `start()` — at this point we know it's granted.
        if cameraEnabled && cameraPiPWindow == nil {
            try? cameraManager.start()
            showCameraPiP(restorationState: restoredCameraPiPState)
        }

        if settings.hideDesktopIconsWhileRecording {
            desktopIconsCover?.setHiddenForRecording(true)
        }

        if settings.showCountdown, let screen = selectedScreen {
            let cd = CountdownWindow(selectionRect: selectedRect, screen: screen)
            countdownWindow = cd
            cd.runCountdown { [weak self] in
                guard let self else { return }
                self.countdownWindow = nil
                self.removeEscapeMonitors()
                self.beginRecordingStartup(
                    config: config,
                    cameraEnabled: cameraEnabled,
                    keyPressOverlayReady: keyPressOverlayReady
                )
            }
        } else {
            handedOffToStartupTask = beginRecordingStartup(
                config: config,
                cameraEnabled: cameraEnabled,
                keyPressOverlayReady: keyPressOverlayReady
            )
        }
    }

    @discardableResult
    private func beginRecordingStartup(
        config: RecordingConfig,
        cameraEnabled: Bool,
        keyPressOverlayReady: Bool
    ) -> Bool {
        guard recordingStartupTask == nil, recorder.state == .idle else { return false }

        // Mark startup pending synchronously before any await so repeated
        // shortcuts cannot open a second setup flow while awaiting wallpaper
        // capture or stream setup.
        isStartingRecording = true
        recordingStartupTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                self.isStartingRecording = false
                self.recordingStartupTask = nil
            }
            do {
                if self.settings.hideDesktopIconsWhileRecording {
                    await self.desktopIconsCover?.setHiddenForRecordingAndWait(true)
                }
                try Task.checkCancellation()
                guard self.recorder.state == .idle else { return }
                // Show the red border before starting the stream so its
                // window ID can be passed to SCContentFilter — otherwise
                // it gets composited into the first captured frames.
                self.showBorder()
                self.borderWindow?.displayIfNeeded()
                let excludeIDs: [CGWindowID]
                if let n = self.borderWindow?.windowNumber, n > 0 {
                    excludeIDs = [CGWindowID(n)]
                } else {
                    excludeIDs = []
                }
                if let startRecorderForTesting = self.startRecorderForTesting {
                    try await startRecorderForTesting(config, excludeIDs)
                } else {
                    try await self.recorder.startRecording(config: config, excludeWindowIDs: excludeIDs)
                }
                self.startClickHighlight()
                if keyPressOverlayReady {
                    self.startKeyPressOverlay()
                }
                self.startCursorTelemetry()
                self.showRecordingControls()
            } catch {
                if !(error is CancellationError) {
                    print("Recording failed to start: \(error)")
                }
                if self.recorder.state == .idle {
                    self.desktopIconsCover?.setHiddenForRecording(false)
                    self.borderWindow?.hide()
                    self.borderWindow = nil
                    if cameraEnabled {
                        self.cameraPiPWindow?.close()
                        self.cameraPiPWindow = nil
                        self.cameraManager.stop()
                    }
                }
            }
        }
        return true
    }

    func startRecordingForTesting(_ request: RecordingRequest) {
        dismissToolbarUI(keepCamera: request.cameraEnabled)
        startRecording(request)
    }

    func cancelPendingRecordingFlowForTesting() {
        cancelPendingRecordingFlow()
    }

    func hideRecordingUIForTesting() {
        hideRecordingUI()
    }

    // MARK: - Step 4: During Recording

    /// `afterStop` runs only once the recording was stopped and saved.
    func stopRecording(afterStop: (@MainActor () -> Void)? = nil) {
        if isStartingRecording, recorder.state == .idle {
            cancelPendingRecordingFlow()
            return
        }
        let completion = currentRequest?.completion ?? settings.recordingCompletion
        Task {
            do {
                let result = try await recorder.stopRecording()
                let cursorTelemetryURL = completion == .edit ? stopCursorTelemetry() : nil
                hideRecordingUI()
                let saved = await finishRecording(result, cursorTelemetryURL: cursorTelemetryURL, completion: completion)
                if completion == .save {
                    if let saved {
                        CaptureCoordinator.postNotification(title: String(localized: "Recording saved"), body: saved.path)
                    } else {
                        showRecordingSaveFailureAlert(format: result.format)
                    }
                }
                afterStop?()
            } catch {
                print("Failed to stop/save recording: \(error)")
                hideRecordingUI()
            }
        }
    }

    /// Only direct save produces a final file here. A failed export keeps the source available for retry.
    func finishRecording(
        _ result: RecordingResult, cursorTelemetryURL: URL?, completion: RecordingCompletion
    ) async -> URL? {
        let url = result.fileURL
        let format = result.format
        startAutomaticClipboardCopyIfNeeded(url: url, format: format)
        startAutomaticUploadIfNeeded(url: url, format: format)
        switch completion {
        case .edit:
            openEditor(
                tempURL: url, cursorTelemetryURL: cursorTelemetryURL, showsCursor: settings.showCursor,
                recordingAreaSize: result.size, outputFormat: EditorOutputFormat(recordingFormat: format)
            )
            return nil
        case .save:
            if let saved = await exportRecording(url, format: format) { return saved }
        case .preview:
            break
        }
        let thumbnail = await VideoThumbnail.extractThumbnail(from: url)
        let image = thumbnail.map { NSImage(cgImage: $0, size: NSSize(width: $0.width, height: $0.height)) }
        showRecordingPreview(
            thumbnail: image, duration: VideoThumbnail.formattedDuration(result.duration),
            fileSize: VideoThumbnail.formattedFileSize(VideoThumbnail.fileSize(at: url)),
            tempURL: url, format: format
        )
        return nil
    }

    private func handleRecordingInterrupted(error: Error) {
        NSLog("[Capso] Recording stream stopped unexpectedly: %@", String(describing: error))
        stopRecording()
    }

    private func showAudioWarning(for issue: AudioIssue) {
        guard let screen = selectedScreen, let anchor = controlsWindow?.frame else { return }
        let message: String
        var actions: [RecordingWarningPanel.Action] = [
            .init(title: String(localized: "Stop Recording"), isProminent: true) { [weak self] in
                self?.dismissAudioWarning()
                self?.stopRecording()
            },
            .init(title: String(localized: "Ignore"), isProminent: false) { [weak self] in
                self?.dismissAudioWarning()
            },
        ]
        switch issue {
        case .microphoneSilent:
            guard settings.warnAboutMutedMicrophone else { return }
            message = String(localized: "Your microphone might be muted. No sound has been picked up since the recording started.")
            actions.insert(.init(title: String(localized: "Don't Warn Again"), isProminent: false) { [weak self] in
                self?.settings.warnAboutMutedMicrophone = false
                self?.dismissAudioWarning()
            }, at: 1)
        case .microphoneStopped:
            message = String(localized: "The microphone stopped sending audio. It may have been disconnected.")
        case .systemAudioStopped:
            message = String(localized: "System audio stopped being captured. The rest of the recording may have no sound.")
        }

        dismissAudioWarning()
        audioWarningPanel = RecordingWarningPanel(message: message, actions: actions, above: anchor, screen: screen)
        audioWarningPanel?.show()
    }

    private func dismissAudioWarning() {
        audioWarningPanel?.close()
        audioWarningPanel = nil
    }

    private func handleDiskSpaceLow() {
        stopRecording(afterStop: { [weak self] in self?.showDiskSpaceLowAlert() })
    }

    private func showDiskSpaceLowAlert() {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = String(localized: "Recording stopped because your disk is almost full")
        alert.informativeText = String(localized: "The recording was stopped and saved to prevent data loss. Free up disk space before recording again.")
        alert.addButton(withTitle: String(localized: "OK"))
        alert.runModal()
    }

    private func confirmStartDespiteLowDiskSpace() -> Bool {
        guard settings.warnAboutLowDiskSpace,
              let available = DiskSpace.availableBytes(at: ScreenRecorder.recordingDirectory),
              available < DiskSpace.recommendedToStartRecording else { return true }

        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = String(localized: "Your disk is almost full")
        let free = ByteCountFormatter.string(fromByteCount: available, countStyle: .file)
        alert.informativeText = String(localized: "Only \(free) is free. The recording will be stopped automatically if space runs out.")
        alert.addButton(withTitle: String(localized: "Record Anyway"))
        alert.addButton(withTitle: String(localized: "Cancel"))
        alert.showsSuppressionButton = true
        alert.suppressionButton?.title = String(localized: "Don't warn me again")
        let response = alert.runModal()
        if alert.suppressionButton?.state == .on {
            settings.warnAboutLowDiskSpace = false
        }
        return response == .alertFirstButtonReturn
    }

    private func restartRecording() {
        guard let request = currentRequest else { return }
        let restoredCameraPiPState = request.cameraEnabled ? cameraPiPWindow?.restartRestorationState : nil

        Task {
            do {
                let result = try await recorder.stopRecording()
                // Discard temp file — restart should not show preview.
                try? FileManager.default.removeItem(at: result.fileURL)
                hideRecordingUI()

                startRecording(request, restoredCameraPiPState: restoredCameraPiPState)
            } catch {
                print("Failed to restart recording: \(error)")
                hideRecordingUI()
            }
        }
    }

    private func confirmDeleteRecording() {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = String(localized: "Delete this recording?")
        alert.informativeText = String(localized: "The current recording will be permanently discarded.")
        alert.addButton(withTitle: String(localized: "Delete"))
        alert.addButton(withTitle: String(localized: "Cancel"))

        let response = alert.runModal()
        guard response == .alertFirstButtonReturn else { return }

        Task {
            do {
                let result = try await recorder.stopRecording()
                try? FileManager.default.removeItem(at: result.fileURL)
                hideRecordingUI()
            } catch {
                print("Failed to delete recording: \(error)")
                hideRecordingUI()
            }
        }
    }

    private func exportRecording(
        _ tempURL: URL,
        format: RecordingKit.RecordingFormat,
        destinationOverride: URL? = nil,
        deleteSourceOnSuccess: Bool = true,
        progress: (@Sendable (Double) -> Void)? = nil
    ) async -> URL? {
        let exportFormat: ExportFormat = format == .gif ? .gif : .mp4
        let fileFormat: FileFormat = format == .gif ? .gif : .mp4
        let destURL = destinationOverride ?? FileNaming.generateFileURL(
            in: settings.exportLocation, type: .recording, format: fileFormat
        )
        let exportDir = destURL.deletingLastPathComponent()
        // Both encoders may replace their destination. Publish only a completed file.
        let stagingURL = exportDir.appendingPathComponent(".capso-\(UUID().uuidString)")
            .appendingPathExtension(destURL.pathExtension)
        defer { try? FileManager.default.removeItem(at: stagingURL) }
        let options = ExportOptions(
            format: exportFormat,
            // ScreenRecorder has already encoded the session's selected dimensions and frame rate.
            quality: .maximum,
            destination: stagingURL
        )

        do {
            try FileManager.default.createDirectory(at: exportDir, withIntermediateDirectories: true)
            if deleteSourceOnSuccess,
               let copyTask = automaticClipboardCopyTasks[tempURL] {
                _ = await copyTask.value
            }
            let exported = try await VideoExporter.export(source: tempURL, options: options, progress: progress)
            var result = destURL
            var suffix = 2
            while true {
                do {
                    try FileManager.default.moveItem(at: exported, to: result)
                    break
                } catch CocoaError.fileWriteFileExists {
                    let name = destURL.deletingPathExtension().lastPathComponent
                    result = exportDir.appendingPathComponent("\(name) \(suffix)")
                        .appendingPathExtension(destURL.pathExtension)
                    suffix += 1
                }
            }
            if deleteSourceOnSuccess {
                await waitForBackgroundSourceCopiesThenDeleteSource(tempURL)
            }
            return result
        } catch {
            // Use NSLog so the error is visible in Console.app — `print` only
            // surfaces under Xcode-attached debugging.
            NSLog("[Capso] Recording export FAILED (format=%@, dest=%@): %@",
                  String(describing: format), destURL.path,
                  String(describing: error))
            return nil
        }
    }

    func recoverInterruptedRecording() {
        guard let url = InterruptedRecording.take() else { return }
        Task {
            let duration = (try? await AVURLAsset(url: url).load(.duration).seconds) ?? 0
            guard duration > 0 else {
                try? FileManager.default.removeItem(at: url)
                return
            }
            guard let savedURL = await exportRecording(url, format: .video) else { return }
            CaptureCoordinator.postNotification(
                title: String(localized: "Recording recovered"),
                body: String(localized: "Capso quit unexpectedly during a recording. What was captured has been saved to \(savedURL.deletingLastPathComponent().path).")
            )
        }
    }

    private func showRecordingSaveFailureAlert(format: RecordingKit.RecordingFormat) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = String(localized: "Couldn't save recording")
        let kind = format == .gif ? String(localized: "GIF") : String(localized: "video")
        alert.informativeText = String(localized: "Saving the \(kind) to \(settings.exportLocation.path) failed. The recording is still available in the preview — close this dialog and try Save again, or use Copy.")
        alert.addButton(withTitle: String(localized: "OK"))
        alert.runModal()
    }

    private func showRecordingCopyFailureAlert(
        format: RecordingKit.RecordingFormat,
        previewAvailable: Bool
    ) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = String(localized: "Couldn't copy recording")
        let kind = format == .gif ? String(localized: "GIF") : String(localized: "video")
        if previewAvailable {
            alert.informativeText = String(localized: "Copying the \(kind) to the clipboard failed. The recording is still available in the preview — close this dialog and try Copy again, or use Save.")
        } else {
            alert.informativeText = String(localized: "Copying the \(kind) to the clipboard failed. Try saving or exporting it again.")
        }
        alert.addButton(withTitle: String(localized: "OK"))
        alert.runModal()
    }

    func openEditor(
        tempURL: URL,
        cursorTelemetryURL: URL?,
        showsCursor: Bool,
        recordingAreaSize: CGSize,
        outputFormat: EditorOutputFormat
    ) {
        Task {
            let asset = AVURLAsset(url: tempURL)
            let duration = (try? await asset.load(.duration).seconds) ?? 0
            let tracks = try? await asset.loadTracks(withMediaType: .video)
            let naturalSize = (try? await tracks?.first?.load(.naturalSize)) ?? .zero

            let project = RecordingProject(
                sourceVideoURL: tempURL,
                cursorTelemetryURL: cursorTelemetryURL,
                showsCursor: showsCursor,
                videoDuration: duration,
                videoSize: naturalSize,
                recordingAreaSize: recordingAreaSize == .zero ? naturalSize : recordingAreaSize
            )

            let coordinator = EditorCoordinator(project: project, outputFormat: outputFormat)
            let window = RecordingEditorWindow(coordinator: coordinator)
            let sessionID = ObjectIdentifier(window)
            var didCleanUp = false
            coordinator.onClose = { [weak self, weak window] in
                guard !didCleanUp else { return }
                didCleanUp = true
                if let self {
                    self.editorSessions.removeAll { ObjectIdentifier($0.window) == sessionID }
                    Task { [weak self] in
                        await self?.waitForBackgroundSourceCopiesThenDeleteSource(tempURL)
                    }
                } else {
                    try? FileManager.default.removeItem(at: tempURL)
                }
                if let cursorTelemetryURL {
                    try? FileManager.default.removeItem(at: cursorTelemetryURL)
                }
                if let window, window.isVisible {
                    window.close()
                }
            }
            self.editorSessions.append(EditorSession(window: window, coordinator: coordinator))
            window.showCentered()
        }
    }

    private func showRecordingPreview(thumbnail: NSImage?, duration: String, fileSize: String,
                                      tempURL: URL, format: RecordingKit.RecordingFormat) {
        let stackIndex = previewSessions.count
        let stackCount = stackIndex + 1

        let state = RecordingPreviewState()
        // Never auto-dismiss an unsaved recording preview: without History,
        // dismissing deletes the only local copy of the recording.
        let window = RecordingPreviewWindow(
            thumbnail: thumbnail, duration: duration, fileSize: fileSize,
            state: state, settings: settings,
            allowsAutoDismiss: false,
            stackIndex: stackIndex,
            stackCount: stackCount
        )

        window.onCopy = { [weak self, weak window] in
            // Ignore Copy if a save is already running — same reason we
            // disable the buttons in the view (avoid double-write races).
            guard !state.isSaving else { return }
            guard let self else { return }
            state.isSaving = true
            state.saveProgress = 0
            state.progressLabel = String(localized: "Copying…")
            window?.cancelAutoDismissForSave()

            Task { @MainActor in
                let copied = await self.copyRecordingToClipboard(
                    tempURL,
                    format: format
                ) { progress in
                    Task { @MainActor in state.saveProgress = progress }
                }

                if copied {
                    if let window {
                        self.removeRecordingPreview(window)
                        window.close()
                    }
                } else {
                    state.isSaving = false
                    state.saveProgress = 0
                    state.progressLabel = String(localized: "Saving…")
                    let previewStillVisible = window != nil && self.previewSessions.contains { $0.window === window }
                    if !previewStillVisible {
                        await self.waitForBackgroundSourceCopiesThenDeleteSource(tempURL)
                    }
                    self.showRecordingCopyFailureAlert(format: format, previewAvailable: previewStillVisible)
                }
            }
        }

        window.onSave = { [weak self, weak window] in
            guard let self else { return }
            // Ignore further clicks while a save is in flight — without
            // this guard, repeated clicks during a slow GIF export would
            // queue up multiple identical saves and write duplicate files.
            guard !state.isSaving else { return }
            state.isSaving = true
            state.saveProgress = 0
            state.progressLabel = String(localized: "Saving…")
            window?.cancelAutoDismissForSave()

            Task { @MainActor in
                let result = await self.exportRecording(tempURL, format: format) { progress in
                    // VideoExporter calls this from background contexts;
                    // hop to MainActor to mutate Observable state safely.
                    Task { @MainActor in
                        state.saveProgress = progress
                    }
                }

                if result != nil {
                    if let window {
                        self.removeRecordingPreview(window)
                        window.close()
                    }
                } else {
                    // Reset state so the buttons return and the user can
                    // retry without restarting the recording.
                    state.isSaving = false
                    state.saveProgress = 0
                    let previewStillVisible = window != nil && self.previewSessions.contains { $0.window === window }
                    if previewStillVisible {
                        self.showRecordingSaveFailureAlert(format: format)
                    } else {
                        await self.waitForBackgroundSourceCopiesThenDeleteSource(tempURL)
                    }
                }
            }
        }

        var didClose = false
        window.onClose = { [weak self, weak window] in
            // Closing mid-export would orphan the temp file with no UI to
            // recover from. Block until the save finishes.
            guard !didClose, !state.isSaving else { return }
            didClose = true
            if let window {
                self?.removeRecordingPreview(window)
                window.close()
            }
            Task { [weak self] in
                await self?.waitForBackgroundSourceCopiesThenDeleteSource(tempURL)
            }
        }

        for (index, session) in previewSessions.enumerated() {
            session.window.updateStackPosition(index: index, count: stackCount, animated: true)
        }
        previewSessions.append(PreviewSession(window: window, sourceURL: tempURL))
        window.show()
    }

    private func removeRecordingPreview(_ window: RecordingPreviewWindow) {
        let beforeCount = previewSessions.count
        previewSessions.removeAll { $0.window === window }
        guard previewSessions.count != beforeCount else { return }
        let count = previewSessions.count
        for (index, session) in previewSessions.enumerated() {
            session.window.updateStackPosition(index: index, count: count, animated: true)
        }
    }

    private func startAutomaticClipboardCopyIfNeeded(
        url: URL,
        format: RecordingKit.RecordingFormat
    ) {
        guard settings.recordingAutoCopy else { return }

        let copyTask = Task(priority: .utility) { [weak self] in
            guard let self else { return AutomaticClipboardCopyResult(copied: false, fileURL: nil) }
            let copied = await copyRecordingToClipboard(
                url,
                format: format,
                deleteSourceOnSuccess: false
            )
            return AutomaticClipboardCopyResult(copied: copied, fileURL: automaticClipboardCopyState[url]?.copiedFileURL)
        }
        automaticClipboardCopyTasks[url] = copyTask

        Task { [weak self] in
            let result = await copyTask.value
            guard let self else { return }
            if !result.copied {
                showRecordingCopyFailureAlert(
                    format: format,
                    previewAvailable: self.previewSessions.contains { $0.sourceURL == url }
                )
            }
        }
    }

    private func exportRecordingToClipboard(
        _ tempURL: URL,
        format: RecordingKit.RecordingFormat,
        deleteSourceOnSuccess: Bool = true,
        progress: (@Sendable (Double) -> Void)? = nil
    ) async -> URL? {
        let fileFormat: FileFormat = format == .gif ? .gif : .mp4
        let clipboardDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("capso-clipboard-exports", isDirectory: true)
        let destinationURL = clipboardDir
            .appendingPathComponent("capso_clipboard_\(UUID().uuidString).\(FileNaming.fileExtension(for: fileFormat))")

        return await exportRecording(
            tempURL,
            format: format,
            destinationOverride: destinationURL,
            deleteSourceOnSuccess: deleteSourceOnSuccess,
            progress: progress
        )
    }

    private func copyRecordingToClipboard(
        _ tempURL: URL,
        format: RecordingKit.RecordingFormat,
        deleteSourceOnSuccess: Bool = true,
        progress: (@Sendable (Double) -> Void)? = nil
    ) async -> Bool {
        if deleteSourceOnSuccess {
            if let copyTask = automaticClipboardCopyTasks[tempURL] {
                let result = await copyTask.value
                if result.copied, let copiedFileURL = result.fileURL {
                    automaticClipboardCopyState[tempURL] = RecordingClipboardState(copiedFileURL: copiedFileURL)
                    let restored = RecordingClipboard.copy(
                        fileURL: copiedFileURL,
                        cleaningDirectory: copiedFileURL.deletingLastPathComponent()
                    )
                    if restored {
                        await waitForBackgroundSourceCopiesThenDeleteSource(tempURL)
                        return true
                    }
                }
            } else if let copiedFileURL = automaticClipboardCopyState[tempURL]?.copiedFileURL {
                let restored = RecordingClipboard.copy(
                    fileURL: copiedFileURL,
                    cleaningDirectory: copiedFileURL.deletingLastPathComponent()
                )
                if restored {
                    await waitForBackgroundSourceCopiesThenDeleteSource(tempURL)
                    return true
                }
            }
        }

        guard let clipboardURL = await exportRecordingToClipboard(
            tempURL,
            format: format,
            deleteSourceOnSuccess: deleteSourceOnSuccess,
            progress: progress
        ) else {
            return false
        }

        let copied = RecordingClipboard.copy(
            fileURL: clipboardURL,
            cleaningDirectory: clipboardURL.deletingLastPathComponent()
        )
        if copied {
            automaticClipboardCopyState[tempURL] = RecordingClipboardState(copiedFileURL: clipboardURL)
        }
        return copied
    }

    private func waitForBackgroundSourceCopiesThenDeleteSource(_ tempURL: URL) async {
        if let sourceTask = automaticUploadSourceTasks[tempURL] {
            _ = await sourceTask.value
        }
        if let copyTask = automaticClipboardCopyTasks[tempURL] {
            _ = await copyTask.value
        }
        try? FileManager.default.removeItem(at: tempURL)
        // Evict clipboard copy tracking once no upload task still depends on it.
        if automaticUploadSourceTasks[tempURL] == nil {
            automaticClipboardCopyTasks[tempURL] = nil
            automaticClipboardCopyState[tempURL] = nil
        }
    }

    func setAutomaticClipboardCopyTaskForTesting(
        _ task: Task<Bool, Never>,
        for url: URL
    ) {
        automaticClipboardCopyTasks[url] = Task {
            let copied = await task.value
            return AutomaticClipboardCopyResult(copied: copied, fileURL: nil)
        }
    }

    // MARK: - UI Helpers

    private func dismissOverlay() {
        windowSelectionTask?.cancel()
        windowSelectionTask = nil
        for window in overlayWindows {
            window.deactivate()
        }
        overlayWindows.removeAll()
        selectionModeWindow?.close()
        selectionModeWindow = nil
        activeSelectionMode = nil
    }

    private func startClickHighlight() {
        guard settings.highlightClicks else { return }

        let window = ClickHighlightWindow(displayID: selectedDisplayID)
        window.showWindow()
        clickHighlightWindow = window

        let monitor = ClickMonitor()
        monitor.onClick = { [weak self] point in
            Task { @MainActor in
                self?.clickHighlightWindow?.showClick(at: point)
            }
        }
        monitor.start()
        clickMonitor = monitor
    }

    private func stopClickHighlight() {
        clickMonitor?.stop()
        clickMonitor = nil
        clickHighlightWindow?.hideWindow()
        clickHighlightWindow?.close()
        clickHighlightWindow = nil
    }

    /// Ensures Input Monitoring is available when the key HUD is enabled.
    /// Must run **before** capture starts so permission UI is not recorded.
    /// Returns whether this attempt should show the overlay, continue without
    /// it, or stop so the user can grant access and start recording again.
    private func prepareKeyPressOverlayPermission() -> KeyPressOverlayPermissionDecision {
        guard settings.showKeyPressesWhileRecording else { return .continueWithoutOverlay }

        // Window-target capture only includes the selected app window, so Capso's HUD
        // cannot appear in the file. Skip until we support compositing (if ever).
        if case .window = selectedTarget {
            return .continueWithoutOverlay
        }

        let permissions = PermissionManager()
        if permissions.requestInputMonitoringPermission() {
            return .showOverlay
        }

        return showInputMonitoringNeededAlert(permissions: permissions)
    }

    private func startKeyPressOverlay() {
        guard settings.showKeyPressesWhileRecording else { return }
        if case .window = selectedTarget { return }
        guard let recordingFrame = appKitRecordingFrame() else { return }

        // Permission was preflighted before capture; never create the HUD without access.
        let permissions = PermissionManager()
        permissions.checkInputMonitoringPermission()
        guard permissions.inputMonitoringGranted else { return }

        stopKeyPressOverlay()

        let window = KeyPressOverlayWindow(settings: settings, recordingFrame: recordingFrame)
        window.show()
        keyPressOverlayWindow = window

        let monitor = KeyPressMonitor()
        // Prefer detailed callback so command-ish keys (⌘/⌃) start a new bezel line (KeyCastr).
        monitor.onKeyDisplayDetailed = { [weak self] label, isCommand in
            Task { @MainActor in
                self?.keyPressOverlayWindow?.appendChip(label, isCommand: isCommand)
            }
        }
        monitor.start()
        keyPressMonitor = monitor
    }

    /// Recording selection as an AppKit global frame (bottom-left origin).
    /// Shared by controls, border, PiP, and the key-press HUD.
    private func appKitRecordingFrame() -> CGRect? {
        guard let screen = selectedScreen else { return nil }
        let screenFrame = screen.frame
        let viewY = screenFrame.height - selectedRect.origin.y - selectedRect.height
        return CGRect(
            x: selectedRect.origin.x + screenFrame.origin.x,
            y: viewY + screenFrame.origin.y,
            width: selectedRect.width,
            height: selectedRect.height
        )
    }

    private func stopKeyPressOverlay() {
        keyPressMonitor?.stop()
        keyPressMonitor = nil
        keyPressOverlayWindow?.hideAndClose()
        keyPressOverlayWindow = nil
    }

    private func showInputMonitoringNeededAlert(
        permissions: PermissionManager
    ) -> KeyPressOverlayPermissionDecision {
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = String(localized: "Input Monitoring Needed")
        alert.informativeText = String(localized: "To show key presses while recording, enable Capso in System Settings > Privacy & Security > Input Monitoring, then start recording again.")
        alert.addButton(withTitle: String(localized: "Open Input Monitoring Settings"))
        alert.addButton(withTitle: String(localized: "Continue Without Overlay"))
        alert.window.level = .screenSaver + 2
        let response = alert.runModal()
        let decision = KeyPressOverlayPermissionDecision.forAlertResponse(response)
        if decision == .cancelRecording {
            permissions.openInputMonitoringSettings()
        }
        return decision
    }

    private func startCursorTelemetry() {
        // CursorTelemetry normalizes CGEvent positions, which are in global
        // TOP-LEFT origin. `selectedRect` is in display-local top-left origin
        // (see handleAreaSelected), so the correct global-top-left origin of
        // the recording rect is `CGDisplayBounds(displayID).origin + selectedRect.origin`.
        //
        // Do NOT use NSScreen.frame here — that is in AppKit BOTTOM-LEFT origin
        // and would require flipping CGEvent positions to match, which is what
        // downstream code does NOT do. Using the bottom-left rect against a
        // top-left event position produces an overlay cursor drawn at the
        // wrong on-screen location.
        let displayBounds = CGDisplayBounds(selectedDisplayID)
        let globalRect = CGRect(
            x: displayBounds.origin.x + selectedRect.origin.x,
            y: displayBounds.origin.y + selectedRect.origin.y,
            width: selectedRect.width,
            height: selectedRect.height
        )
        let telemetry = CursorTelemetry(recordingRect: globalRect)
        telemetry.start()
        cursorTelemetry = telemetry
    }

    private func stopCursorTelemetry() -> URL? {
        guard let telemetry = cursorTelemetry else { return nil }
        telemetry.stop()
        cursorTelemetry = nil

        let recordingsDir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Capso/Recordings", isDirectory: true)
        try? FileManager.default.createDirectory(at: recordingsDir, withIntermediateDirectories: true)

        let telemetryURL = recordingsDir.appendingPathComponent("\(UUID().uuidString).cursor.json")
        do {
            try telemetry.save(to: telemetryURL)
            return telemetryURL
        } catch {
            return nil
        }
    }

    private func showRecordingControls() {
        guard let screen = selectedScreen,
              let recordingFrame = appKitRecordingFrame() else { return }

        controlsWindow = RecordingControlsWindow(
            recordingFrame: recordingFrame,
            screen: screen,
            recorder: recorder,
            onStop: { [weak self] in self?.stopRecording() },
            onRestart: { [weak self] in self?.restartRecording() },
            onDelete: { [weak self] in self?.confirmDeleteRecording() }
        )
        controlsWindow?.show()
    }

    private func showBorder() {
        guard let screen = selectedScreen,
              let recordingFrame = appKitRecordingFrame() else { return }
        // Expand the border frame outward by the border width (3pt) so the
        // border is drawn entirely OUTSIDE the capture area. This prevents
        // ScreenCaptureKit from capturing the red border in the recording.
        let borderInset: CGFloat = 3
        let borderFrame = recordingFrame.insetBy(dx: -borderInset, dy: -borderInset)
        borderWindow = RecordingBorderWindow(frame: borderFrame, screen: screen)
        borderWindow?.show()
    }

    private func showCameraPiP(restorationState: CameraPiPRestorationState? = nil) {
        // Close existing PiP first to prevent duplicates
        cameraPiPWindow?.orderOut(nil)
        cameraPiPWindow?.close()
        cameraPiPWindow = nil

        cameraPiPWindow = CameraPiPWindow(
            cameraManager: cameraManager,
            settings: settings,
            recordingFrame: appKitRecordingFrame(),
            restorationState: restorationState
        )
        cameraPiPWindow?.show()
    }

    private func showCameraPermissionDeniedAlert() {
        let shouldRestoreToolbar = toolbarWindow?.isVisible == true
        toolbarWindow?.orderOut(nil)

        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = String(localized: "Camera Access Needed")
        alert.informativeText = String(localized: "Camera access is turned off. Enable Capso in System Settings > Privacy & Security > Camera, then try again.")
        alert.addButton(withTitle: String(localized: "Open Camera Settings"))
        alert.addButton(withTitle: String(localized: "Cancel"))
        alert.window.level = .screenSaver + 2

        let response = alert.runModal()
        if shouldRestoreToolbar {
            toolbarWindow?.show()
        }
        guard response == .alertFirstButtonReturn,
              let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Camera") else {
            return
        }
        NSWorkspace.shared.open(url)
    }

    private func hideRecordingUI() {
        stopClickHighlight()
        stopKeyPressOverlay()
        cursorTelemetry?.stop()
        cursorTelemetry = nil
        controlsWindow?.close()
        controlsWindow = nil
        desktopIconsCover?.setHiddenForRecording(false)
        dismissAudioWarning()
        borderWindow?.hide()
        borderWindow = nil
        // Force PiP window off screen before closing
        cameraPiPWindow?.orderOut(nil)
        cameraPiPWindow?.close()
        cameraPiPWindow = nil
        cameraManager.stop()
    }

    private func startAutomaticUploadIfNeeded(
        url: URL,
        format: RecordingKit.RecordingFormat
    ) {
        guard settings.cloudShareAutoUploadEnabled,
              let shareCoordinator else {
            return
        }

        let sourceTask = Task.detached(priority: .utility) { () -> URL? in
            let stagedURL = FileManager.default.temporaryDirectory
                .appendingPathComponent(UUID().uuidString)
                .appendingPathExtension(url.pathExtension)
            do {
                try FileManager.default.linkItem(at: url, to: stagedURL)
                return stagedURL
            } catch {
                do {
                    try FileManager.default.copyItem(at: url, to: stagedURL)
                    return stagedURL
                } catch {
                    return nil
                }
            }
        }
        automaticUploadSourceTasks[url] = sourceTask

        Task { [weak self] in
            defer {
                self?.automaticUploadSourceTasks[url] = nil
                if !FileManager.default.fileExists(atPath: url.path) {
                    self?.automaticClipboardCopyTasks[url] = nil
                    self?.automaticClipboardCopyState[url] = nil
                }
            }
            guard let self else { return }
            guard let stagedURL = await sourceTask.value else {
                CaptureCoordinator.postNotification(
                    title: String(localized: "Cloud share failed"),
                    body: String(localized: "Couldn't prepare recording for upload.")
                )
                return
            }
            defer { try? FileManager.default.removeItem(at: stagedURL) }

            do {
                let cloudURL = try await Self.uploadRecording(
                    url: stagedURL,
                    format: format,
                    using: shareCoordinator
                )
                if let copyTask = automaticClipboardCopyTasks[url] {
                    _ = await copyTask.value
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(cloudURL.absoluteString, forType: .string)
                }
                CaptureCoordinator.postNotification(
                    title: String(localized: "Cloud share ready"),
                    body: String(localized: "Link copied to clipboard.")
                )
            } catch let error as ShareError {
                CaptureCoordinator.postNotification(
                    title: String(localized: "Cloud share failed"),
                    body: error.localizedSummary
                )
            } catch {
                CaptureCoordinator.postNotification(
                    title: String(localized: "Cloud share failed"),
                    body: error.localizedDescription
                )
            }
        }
    }

    static func uploadRecording(
        url: URL,
        format: RecordingKit.RecordingFormat,
        using shareCoordinator: ShareCoordinator
    ) async throws -> URL {
        let exportFormat: ExportFormat = format == .gif ? .gif : .mp4
        let fileExtension = format == .gif ? "gif" : "mp4"
        let contentType = format == .gif ? "image/gif" : "video/mp4"

        let temporaryURL = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
            .appendingPathExtension(fileExtension)
        defer { try? FileManager.default.removeItem(at: temporaryURL) }

        _ = try await VideoExporter.export(
            source: url,
            options: ExportOptions(
                format: exportFormat,
                quality: .maximum,
                destination: temporaryURL
            )
        )

        return try await shareCoordinator.upload(file: temporaryURL, contentType: contentType)
    }
}
