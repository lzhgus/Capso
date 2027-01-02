// App/Sources/Recording/RecordingCoordinator.swift
import AppKit
import AgentKit
// AVFoundation's `AVAssetTrack` and related types aren't annotated as
// `Sendable` in the SDK yet. Without @preconcurrency, Swift 6 strict-
// concurrency builds (Xcode 17 CI) fail compiling `loadEditor(…)` where
// `asset.loadTracks(withMediaType:)` returns `[AVAssetTrack]` across an
// async boundary. Local Debug builds may succeed due to DerivedData
// caching old artefacts; CI's clean build is authoritative.
@preconcurrency import AVFoundation
import Observation
import HistoryKit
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

/// Orchestrates recording flow:
/// 1. Show overlay for area selection (drag, or Space to switch to window selection)
/// 2. Show recording toolbar (format, camera, mic, audio)
/// 3. User clicks Record → start recording with selected area
/// 4. Show controls (pause/stop/timer) + red border
/// 5. Stop → finalize MP4
@MainActor
@Observable
final class RecordingCoordinator {
    private let settings: AppSettings
    let recorder = ScreenRecorder()
    let cameraManager = CameraManager()
    var historyCoordinator: HistoryCoordinator?
    var desktopIconsCover: DesktopIconsCover?

    private var agentRecording: AgentWindowRecording?
    @ObservationIgnored private var stopTask: Task<Void, Never>?
    @ObservationIgnored private var historyWrites: [UUID: Task<UUID?, Never>] = [:]
    private(set) var quitting = false

    var stoppingRecording: Bool { stopTask != nil }
    var finishingRecording: Bool { stoppingRecording || !historyWrites.isEmpty }

    @ObservationIgnored private(set) var quitAlert: NSAlert?
    @ObservationIgnored private var preparedQuitAlert: NSAlert?
    @ObservationIgnored private(set) var systemQuitRequested = false
    @ObservationIgnored private var confirmingQuit = false
    @ObservationIgnored private weak var confirmingEditor: RecordingEditorWindow?
    @ObservationIgnored private var stopRequestedDuringAlert = false
    @ObservationIgnored private var interruptionDuringAlert: RecordingInterruption?

    private enum RecordingInterruption { case diskSpace, stream }

    /// Both prompts run nested event loops. Do not tear anything down until both agree.
    func confirmQuitIfNeeded(system: Bool, askEditors: () -> Bool = { true }) -> Bool {
        guard !confirmingQuit else {
            if system { takeOverQuitPrompt() }
            return false
        }
        systemQuitRequested = false
        confirmingQuit = true
        defer { confirmingQuit = false }
        let initial: RecordingState = recorder.resumePending ? .recording : recorder.state
        let decision = RecordingQuit.decide(
            state: initial, stopping: stoppingRecording, system: system,
            pause: {
                quitAlert = preparedQuitAlert ?? makeQuitAlert()
                recorder.pause()
            },
            askRecording: { askToSaveRecording(wasRecording: initial == .recording) },
            askEditors: askEditors,
            resume: {
                if !stoppingRecording { recorder.resume(afterHiding: preparedQuitAlert?.window.windowNumber) }
            }
        )
        if let interruption = interruptionDuringAlert {
            interruptionDuringAlert = nil
            stopForInterruption(interruption)
        }
        return decision == .quit
    }

    func confirmEditorQuit(_ editor: RecordingEditorWindow) -> Bool {
        // Once the system takes over a prompt, do not open another one.
        if systemQuitRequested { return true }
        confirmingEditor = editor
        defer { confirmingEditor = nil }
        return RecordingQuit.withSystemQuitHandler({ [weak self] in self?.takeOverQuitPrompt() }) {
            editor.canCloseEditor()
        }
    }

    private func takeOverQuitPrompt() {
        if quitAlert != nil {
            systemQuitRequested = true
            stopRecording()
        } else if let confirmingEditor {
            systemQuitRequested = true
            confirmingEditor.dismissFollowConfirmation()
        }
    }

    /// Keep the same window for the life of the filter, including repeated quits.
    func prepareQuitAlert(for config: inout RecordingConfig) {
        guard case .displayArea = config.target else { return }
        let alert = makeQuitAlert()
        preparedQuitAlert = alert
        // NSAlert defers creating its WindowServer window until first ordered.
        // Order behind everything, outside the desktop, and remove in the same
        // turn. Leave the alert's hit testing and opacity untouched.
        let window = alert.window
        let origin = window.frame.origin
        let desktop = NSScreen.screens.reduce(CGRect.null) { $0.union($1.frame) }
        guard !desktop.isNull else { return }
        window.setFrameOrigin(NSPoint(x: desktop.minX - window.frame.width - 100, y: desktop.minY))
        window.orderBack(nil)
        let number = window.windowNumber
        window.orderOut(nil)
        window.setFrameOrigin(origin)
        if number > 0 { config.hiddenWindowID = CGWindowID(number) }
    }

    private func makeQuitAlert() -> NSAlert {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = String(localized: "Stop recording and quit Capso?")
        alert.addButton(withTitle: String(localized: "Stop and Save"))
        alert.addButton(withTitle: String(localized: "Continue Recording")).keyEquivalent = "\u{1b}"
        alert.window.sharingType = .none
        alert.window.animationBehavior = .none
        alert.layout()
        return alert
    }

    private func askToSaveRecording(wasRecording: Bool) -> RecordingQuit.Answer {
        let alert = quitAlert ?? preparedQuitAlert ?? makeQuitAlert()
        quitAlert = alert
        defer {
            quitAlert = nil
            stopRequestedDuringAlert = false
        }

        if settings.historyEnabled {
            alert.informativeText = String(localized: "The recording is paused. It will be saved to History.")
        } else {
            let folder = settings.exportLocation.lastPathComponent
            alert.informativeText = String(localized: "The recording is paused. It will be saved to “\(folder)” the next time you open Capso.")
        }
        alert.buttons[1].title = wasRecording ? String(localized: "Continue Recording") : String(localized: "Keep Paused")
        alert.layout()
        let response = RecordingQuit.withSystemQuitHandler({ [weak self] in self?.takeOverQuitPrompt() }) {
            NSApp.activate(ignoringOtherApps: true)
            return stopRequestedDuringAlert ? .alertFirstButtonReturn : alert.runModal()
        }
        alert.window.orderOut(nil)
        if interruptionDuringAlert != nil { return .interrupted }
        return response == .alertFirstButtonReturn || stopRequestedDuringAlert ? .save : .cancel
    }

    func prepareForQuit() {
        quitting = true
        countdownWindow?.cancel()
        countdownWindow = nil
        if recorder.state.isActive { stopRecording() }
    }

    func cancelQuit() { quitting = false }

    func finishForQuit() async {
        await stopTask?.value
        for write in Array(historyWrites.values) { _ = await write.value }
    }

    weak var agentTools: RecordingTools?

    private var waitingForAgent = false
    private var interruptedAgentStop = false
    private(set) var recordingBusyToast: ToastWindow?

    func yieldToUser(timeout: Duration = ScreenRecorder.agentHandoffLimit,
                     _ resume: @escaping @MainActor () -> Void) -> Bool {
        if waitingForAgent { return true }
        if agentTools?.isBusy == true { agentTools?.interrupt(.user) }
        // Once the recorder is free, history insertion need not delay the user's shortcut.
        guard let session = agentRecording else { return false }
        waitingForAgent = true
        let deadline = ContinuousClock.now.advanced(by: timeout)
        Task {
            while agentRecording === session && ContinuousClock.now < deadline {
                let wake = min(deadline, ContinuousClock.now.advanced(by: .milliseconds(25)))
                try? await Task.sleep(until: wake, clock: .continuous)
            }
            waitingForAgent = false
            guard !isRecording else { return showRecordingBusyToast() }
            resume()
        }
        return true
    }

    private func showRecordingBusyToast() {
        recordingBusyToast?.close()
        let message = String(localized: "Capso couldn’t start recording. Wait a moment and try again.")
        recordingBusyToast = ToastWindow(message: message, icon: "exclamationmark.triangle.fill", iconColor: .systemOrange)
        recordingBusyToast?.show(autoDismissAfter: 4, withoutActivation: true)
    }

    var isRecording: Bool {
        agentRecording != nil || recorder.state != .idle
    }

    var blocksAgentCapture: Bool {
        quitting || stopTask != nil || isRecording || waitingForAgent || activeSelectionMode != nil || windowSelectionTask != nil || !overlayWindows.isEmpty
            || toolbarWindow != nil || countdownWindow != nil || borderWindow != nil
    }

    private var overlayWindows: [CaptureOverlayWindow] = []
    private var selectionModeWindow: RecordingSelectionModeWindow?
    private var windowSelectionTask: Task<Void, Never>?
    private var toolbarWindow: RecordingToolbarWindow?
    private var selectionBorderWindow: SelectionBorderWindow?
    private var controlsWindow: RecordingControlsWindow?
    private var audioWarningPanel: RecordingWarningPanel?
    private var borderWindow: RecordingBorderWindow?
    private var cameraPiPWindow: CameraPiPWindow?
    private var recordingPreviewWindow: RecordingPreviewWindow?
    private var editorWindows: [RecordingEditorWindow] = []
    private var clickMonitor: ClickMonitor?
    private var cursorTelemetry: CursorTelemetry?
    /// Copy of the cursor data kept up to date during a recording, for recovery after a crash.
    private var inProgressTelemetryURL: URL?
    private var clickHighlightWindow: ClickHighlightWindow?
    private var keyPressMonitor: KeyPressMonitor?
    private var keyPressOverlayWindow: KeyPressOverlayWindow?
    var countdownWindow: CountdownWindow?
    private var escGlobalMonitor: Any?
    private var escLocalMonitor: Any?
    private var escEventTap: CFMachPort?
    private var escEventTapRunLoopSource: CFRunLoopSource?
    private var automaticUploadSourceTasks: [URL: Task<(UploadStaging, URL)?, Never>] = [:]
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
    private var currentRecordingFormat: RecordingFormatChoice?
    private var currentCameraEnabled = false
    private var currentMicEnabled = false
    private var currentSystemAudioEnabled = false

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
        recorder.onPauseChanged = { [weak self] isPaused, hostTime in
            if isPaused {
                self?.cursorTelemetry?.pause(at: hostTime)
                self?.cameraManager.pauseRecording(at: hostTime)
            } else {
                self?.cursorTelemetry?.resume(at: hostTime)
                self?.cameraManager.resumeRecording(at: hostTime)
            }
        }
    }

    // MARK: - Public API

    /// Reserve the recording slot across startup and finalization. The caller receives
    /// both explicit stops and interruptions through the same completion.
    func startAgentRecording(
        windowID: CGWindowID, size: CGSize, source: AgentRecordingSource,
        driver: any WindowRecordingDriver = ScreenRecorder(),
        onFinish: @escaping (AgentWindowRecording.Outcome) -> Void
    ) async throws -> AgentWindowRecording {
        guard !blocksAgentCapture else { throw RecordingError.alreadyRecording }
        let session = AgentWindowRecording(size: size, driver: driver)
        agentRecording = session
        do {
            try await session.start(windowID: windowID, source: source) { [weak self, weak session] outcome in
                guard let self, self.agentRecording === session else { return }
                self.agentRecording = nil
                if case .interrupted = outcome.reason { self.interruptedAgentStop = true }
                onFinish(outcome)
            }
            return session
        } catch {
            if agentRecording === session { agentRecording = nil }
            throw error
        }
    }

    /// Opening the setup UI would take the camera and selection away from a recording in progress.
    private var canStartNewRecording: Bool {
        guard !quitting, stopTask == nil, !isRecording, countdownWindow == nil else {
            NSSound.beep()
            return false
        }
        return true
    }

    /// Start the recording flow: show overlay for area selection.
    func startRecordingFlow() {
        guard quitAlert == nil else { return }
        if yieldToUser({ [weak self] in self?.startRecordingFlow() }) { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
            guard let self, self.canStartNewRecording else { return }
            if self.showRememberedRecordingArea() {
                return
            }
            if self.settings.recordingSelectsWindow {
                self.requestWindowSelectionOverlay()
            } else {
                self.showAreaSelectionOverlay()
            }
        }
    }

    /// Start a full-screen recording flow for the display under the pointer.
    /// The recording toolbar still appears before capture begins so the user
    /// can confirm camera, microphone, system audio, format, and countdown.
    func startFullScreenRecordingFlow() {
        guard quitAlert == nil else { return }
        if yieldToUser({ [weak self] in self?.startFullScreenRecordingFlow() }) { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
            guard let self, self.canStartNewRecording else { return }
            self.selectFullScreenForRecording()
        }
    }

    func startRecordingFlow(withSelectedArea rect: CGRect, screen: NSScreen) {
        if yieldToUser({ [weak self] in self?.startRecordingFlow(withSelectedArea: rect, screen: screen) }) { return }
        guard canStartNewRecording else { return }
        dismissOverlay()
        dismissToolbarUI()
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
        settings.recordingSelectsWindow = selectedMode == .window

        for screen in NSScreen.screens {
            let overlay = CaptureOverlayWindow(
                screen: screen,
                settings: settings,
                handlesGlobalKeyEvents: overlayWindows.isEmpty,
                presetsDisabled: true,
                allowsMultiWindowSelection: false
            )
            overlay.onAreaSelected = { [weak self] rect, screen in
                self?.dismissOverlay()
                self?.handleAreaSelected(rect: rect, screen: screen)
            }
            overlay.onWindowSelected = { [weak self] windowID in
                self?.dismissOverlay()
                self?.handleWindowSelected(windowID: windowID)
            }
            overlay.onCancelled = { [weak self] in
                self?.dismissOverlay()
                self?.selectedTarget = nil
            }
            overlay.onSpaceToggle = onSpaceToggle
            overlay.onShortcutAction = { [weak self] action in
                self?.handleRecordingModeRequest(RecordingSelectionMode(action: action))
            }
            overlay.activate(mode: mode)
            overlayWindows.append(overlay)
        }

        showSelectionModeWindow(selectedMode: selectedMode)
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
        guard let screen = screenUnderPointer else {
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
        guard let screen = screenUnderPointer else {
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

    private var screenUnderPointer: NSScreen? {
        let location = NSEvent.mouseLocation
        return NSScreen.screens.first(where: { $0.frame.contains(location) })
            ?? NSScreen.main
            ?? NSScreen.screens.first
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

    private func handleWindowSelected(windowID: CGWindowID) {
        Task {
            let windows = try? await ContentEnumerator.windows()
            guard let window = windows?.first(where: { $0.id == windowID }) else { return }
            guard canStartNewRecording else { return }

            guard let screen = screenWithLargestIntersection(forGlobalTopLeftRect: window.frame)
                    ?? NSScreen.main ?? NSScreen.screens.first else {
                return
            }
            let pickedDisplayID = screen.displayID
            selectedScreen = screen
            selectedDisplayID = pickedDisplayID

            let displayBounds = CGDisplayBounds(pickedDisplayID)
            let displayLocalRect = CaptureDisplayGeometry.displayLocalRect(
                fromGlobalTopLeftRect: window.frame,
                displayBounds: displayBounds
            )
            guard !displayLocalRect.isNull, !displayLocalRect.isEmpty else { return }
            selectedRect = displayLocalRect
            selectedTarget = .window(windowID: windowID)

            let screenFrame = screen.frame
            let viewY = screenFrame.height - selectedRect.origin.y - selectedRect.height
            let viewRect = CGRect(
                x: selectedRect.origin.x,
                y: viewY,
                width: selectedRect.width,
                height: selectedRect.height
            )
            showToolbar(selectionViewRect: viewRect, screen: screen)
        }
    }

    func screenWithLargestIntersection(forGlobalTopLeftRect rect: CGRect) -> NSScreen? {
        let screensByVisibleArea = NSScreen.screens.compactMap { screen -> (screen: NSScreen, area: CGFloat)? in
            let intersection = rect.intersection(CGDisplayBounds(screen.displayID))
            guard !intersection.isNull, !intersection.isEmpty else { return nil }
            return (screen, intersection.width * intersection.height)
        }
        return screensByVisibleArea.max { $0.area < $1.area }?.screen
    }

    // MARK: - Step 2: Recording Toolbar

    private func showToolbar(selectionViewRect: CGRect, screen: NSScreen) {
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
            screen: screen,
            settings: settings,
            onRecord: { [weak self] format, cameraEnabled, cameraDeviceID, micEnabled, systemAudioEnabled in
                guard let self, self.canStartNewRecording else { return }
                let willShowCountdown = self.settings.showCountdown && self.selectedScreen != nil
                self.dismissToolbarUI(keepCamera: cameraEnabled, removeEscapeMonitors: !willShowCountdown)
                if let cameraDeviceID {
                    self.cameraManager.selectedDeviceID = cameraDeviceID
                }
                self.startRecording(
                    format: format,
                    cameraEnabled: cameraEnabled,
                    micEnabled: micEnabled,
                    systemAudioEnabled: systemAudioEnabled
                )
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

    private func makeRecordingConfig(
        format: RecordingKit.RecordingFormat,
        fps: Int,
        captureSystemAudio: Bool,
        captureMicrophone: Bool
    ) -> RecordingConfig {
        switch selectedTarget ?? .displayArea(displayID: selectedDisplayID, rect: selectedRect) {
        case .displayArea(let displayID, let rect):
            return RecordingConfig(
                captureRect: rect,
                displayID: displayID,
                format: format,
                fps: fps,
                captureSystemAudio: captureSystemAudio,
                captureMicrophone: captureMicrophone
            )
        case .window(let windowID):
            return RecordingConfig(
                windowID: windowID,
                format: format,
                fps: fps,
                captureSystemAudio: captureSystemAudio,
                captureMicrophone: captureMicrophone
            )
        }
    }

    private func startRecording(
        format: RecordingFormatChoice,
        cameraEnabled: Bool,
        micEnabled: Bool,
        systemAudioEnabled: Bool,
        restoredCameraPiPState: CameraPiPRestorationState? = nil
    ) {
        guard canStartNewRecording else { return }
        // A selection left open from a second start would replace the area being recorded.
        dismissOverlay()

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

        currentRecordingFormat = format
        currentCameraEnabled = cameraEnabled
        currentMicEnabled = micEnabled
        currentSystemAudioEnabled = systemAudioEnabled

        // Editor flow renders cursor, camera, and keystrokes non-destructively from sidecar data,
        // so keep them out of the raw capture. Quick-preview records them directly into the video.
        let rendersOverlaysInEditor = settings.openEditorAfterRecording
        var config = makeRecordingConfig(
            format: format == .gif ? .gif : .video,
            fps: format == .gif ? 30 : settings.recordingFPS,
            captureSystemAudio: systemAudioEnabled,
            captureMicrophone: micEnabled
        )
        config.exportDirectoryURL = settings.exportLocation
        config.configureCursor(visible: settings.showCursor, openEditorAfterRecording: rendersOverlaysInEditor)
        config.cursorTelemetryURL = ScreenRecorder.recordingDirectory
            .appendingPathComponent("capso_recording_\(UUID().uuidString).cursor.json")
        if cameraEnabled, rendersOverlaysInEditor {
            config.cameraVideoURL = ScreenRecorder.recordingDirectory
                .appendingPathComponent("capso_recording_\(UUID().uuidString).camera.mov")
        }
        if micEnabled {
            // An unplugged device falls back to the system default, matching the toolbar.
            config.microphoneDeviceID = settings.recordingMicDeviceID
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

        let actuallyStart: @MainActor () -> Void = { [weak self] in
            guard let self else { return }
            Task { @MainActor in
                // Another recording may have started during the countdown; its UI and cursor data must survive.
                guard !self.quitting, self.stopTask == nil, !self.isRecording else { return }
                do {
                    // Show the red border before starting the stream so its
                    // window ID can be passed to SCContentFilter — otherwise
                    // it gets composited into the first captured frames.
                    self.showBorder()
                    self.borderWindow?.displayIfNeeded()
                    // Started first so that they are listening when the first frame sets their zero point.
                    self.startCursorTelemetry(savingTo: config.cursorTelemetryURL)
                    let keystrokePolicy = Self.keystrokeCapturePolicy(
                        openEditorAfterRecording: rendersOverlaysInEditor
                    )
                    if keyPressOverlayReady {
                        self.startKeyPressOverlay(recordTelemetry: keystrokePolicy.recordTelemetry)
                    }
                    // When opening the editor, keystrokes are rendered non-destructively from telemetry,
                    // so keep the live HUD out of the raw capture. Quick-preview records it directly.
                    var excludedWindows: [NSWindow?] = [self.borderWindow]
                    if keystrokePolicy.excludeHUDFromCapture {
                        excludedWindows.append(self.keyPressOverlayWindow)
                    }
                    if config.cameraVideoURL != nil {
                        excludedWindows.append(self.cameraPiPWindow)
                    }
                    let excludeIDs = excludedWindows
                        .compactMap { $0?.windowNumber }
                        .filter { $0 > 0 }
                        .map { CGWindowID($0) }
                    if let cameraVideoURL = config.cameraVideoURL {
                        self.cameraManager.startRecording(to: cameraVideoURL)
                    }
                    self.prepareQuitAlert(for: &config)
                    try await self.recorder.startRecording(config: config, excludeWindowIDs: excludeIDs)
                    if self.quitting {
                        self.stopRecording()
                        return
                    }
                    self.interruptedAgentStop = false
                    self.startClickHighlight()
                    self.showRecordingControls()
                } catch {
                    self.preparedQuitAlert = nil
                    print("Recording failed to start: \(error)")
                    if self.interruptedAgentStop {
                        self.showRecordingBusyToast()
                        self.interruptedAgentStop = false
                    }
                    self.stopKeyPressOverlay()
                    self.discardCursorTelemetry()
                    self.cameraManager.discardRecording()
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

        if settings.showCountdown, let screen = selectedScreen {
            let cd = CountdownWindow(selectionRect: selectedRect, screen: screen)
            countdownWindow = cd
            cd.runCountdown {
                self.countdownWindow = nil
                self.removeEscapeMonitors()
                actuallyStart()
            }
        } else {
            actuallyStart()
        }
    }

    // MARK: - Step 4: During Recording

    /// `afterStop` runs only once the recording was stopped and saved.
    func stopRecording(afterStop: (@MainActor () -> Void)? = nil) {
        if let quitAlert {
            // Let the outer quit request start the single stop task with previews disabled.
            guard !stopRequestedDuringAlert else { return }
            stopRequestedDuringAlert = true
            if NSApp.modalWindow === quitAlert.window { NSApp.stopModal(withCode: .alertFirstButtonReturn) }
            return
        }
        guard stopTask == nil, recorder.state.isActive else { return }
        stopTask = Task {
            defer { stopTask = nil }
            do {
                let result = try await recorder.stopRecording()
                let cursorTelemetryURL = stopCursorTelemetry()
                let cameraVideoURL = await cameraManager.stopRecording()
                let save = RecordingSave(video: result.fileURL, cursor: cursorTelemetryURL, camera: cameraVideoURL)
                InterruptedRecording.updateFiles(save)
                hideRecordingUI()

                await deliverRecording(result, save: save)
                if !quitting { afterStop?() }
            } catch {
                // The movie may still contain playable fragments. Keep both sidecars for recovery.
                _ = stopCursorTelemetry()
                _ = await cameraManager.stopRecording()
                hideRecordingUI()
                if !quitting {
                    let message: String
                    if case RecordingError.noFramesCaptured = error {
                        message = String(localized: "No video frames were recorded.")
                    } else {
                        message = String(localized: "The recording couldn’t be saved to History. The file is still here. Reopen Capso to recover it.")
                    }
                    CaptureCoordinator.postNotification(title: String(localized: "Couldn't save recording"), body: message)
                }
            }
        }
    }

    func deliverRecording(_ result: RecordingResult, save: RecordingSave, defaults: UserDefaults = .standard) async {
        let tempURL = save.video
        let cameraVideoURL = save.camera
        let format = result.format
        let usesHistory = settings.historyEnabled
        var savedID: UUID?
        if usesHistory {
            savedID = await saveRecordingToHistory(save, format: format, info: HistoryRecordingInfo(
                showsCursor: result.showsCursorInEditor,
                recordingAreaWidth: result.size.width,
                recordingAreaHeight: result.size.height
            ), defaults: defaults)
        }
        guard !quitting else { return }
        startAutomaticClipboardCopyIfNeeded(url: tempURL, format: format)
        startAutomaticUploadIfNeeded(url: tempURL, format: format, entryID: savedID ?? UUID())

        // Only the editor can show a separately recorded camera, so it opens even if
        // the setting was switched off during the recording.
        if settings.openEditorAfterRecording || cameraVideoURL != nil {
            // Open the full recording editor (trim, zoom, export)
            await loadEditor(
                tempURL: tempURL,
                cursorTelemetryURL: save.cursor,
                cameraVideoURL: cameraVideoURL,
                showsCursor: result.showsCursorInEditor,
                recordingAreaSize: result.size,
                outputFormat: EditorOutputFormat(recordingFormat: format),
                persistenceTarget: savedID.flatMap { historyCoordinator?.projectManifestURL(for: $0) }
                    .map { .historyManifest($0) },
                on: selectedScreen
            )
            if !quitting && !usesHistory,
               editorWindows.contains(where: { $0.isVisible && $0.coordinator.project.sourceVideoURL == tempURL }) {
                save.finish(.editor, defaults: defaults)
            }
        } else {
            // Quick-preview flow: show thumbnail preview with Save/Copy/Discard
            let thumbnail = await VideoThumbnail.extractThumbnail(from: tempURL)
            guard !quitting, !NSScreen.screens.isEmpty else { return }
            let nsThumb = thumbnail.map { NSImage(cgImage: $0, size: NSSize(width: $0.width, height: $0.height)) }
            let size = VideoThumbnail.formattedFileSize(VideoThumbnail.fileSize(at: tempURL))
            let duration = VideoThumbnail.formattedDuration(result.duration)
            showRecordingPreview(thumbnail: nsThumb, duration: duration, fileSize: size,
                                tempURL: tempURL, format: format, usesHistory: usesHistory, defaults: defaults)
            if !usesHistory, recordingPreviewWindow?.isVisible == true {
                save.finish(.preview, defaults: defaults)
            }
        }
    }

    private func handleRecordingInterrupted(error: Error) {
        NSLog("[Capso] Recording stream stopped unexpectedly: %@", String(describing: error))
        stopForInterruption(.stream)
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
        stopForInterruption(.diskSpace)
    }

    private func stopForInterruption(_ reason: RecordingInterruption) {
        if quitAlert != nil { interruptionDuringAlert = reason }
        stopRecording { [weak self] in
            if reason == .diskSpace { self?.showDiskSpaceLowAlert() }
        }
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
              let available = DiskSpace.availableBytesForRecording(exportingTo: settings.exportLocation),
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
        guard let format = currentRecordingFormat else { return }
        let restoredCameraPiPState = currentCameraEnabled ? cameraPiPWindow?.restartRestorationState : nil

        guard !quitting, stopTask == nil, recorder.state.isActive else { return }
        stopTask = Task {
            do {
                let result = try await recorder.stopRecording(discarding: .restart)
                try? FileManager.default.removeItem(at: result.fileURL)
                hideRecordingUI()
                stopTask = nil
                guard !quitting else { return }
                startRecording(
                    format: format,
                    cameraEnabled: currentCameraEnabled,
                    micEnabled: currentMicEnabled,
                    systemAudioEnabled: currentSystemAudioEnabled,
                    restoredCameraPiPState: restoredCameraPiPState
                )
            } catch {
                stopTask = nil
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

        guard !quitting, stopTask == nil, recorder.state.isActive else { return }
        stopTask = Task {
            defer { stopTask = nil }
            do {
                let result = try await recorder.stopRecording(discarding: .delete)
                try? FileManager.default.removeItem(at: result.fileURL)
                hideRecordingUI()
            } catch {
                print("Failed to delete recording: \(error)")
                hideRecordingUI()
            }
        }
    }

    func exportRecording(
        _ tempURL: URL,
        format: RecordingKit.RecordingFormat,
        destinationOverride: URL? = nil,
        deleteSourceOnSuccess: Bool = true,
        forRecovery: Bool = false,
        progress: (@Sendable (Double) -> Void)? = nil
    ) async -> URL? {
        let exportFormat: ExportFormat = format == .gif ? .gif : .mp4
        let fileFormat: FileFormat = format == .gif ? .gif : .mp4
        let destURL: URL
        if let destinationOverride {
            destURL = destinationOverride
        } else {
            let exportDir = settings.exportLocation
            let fileName = FileNaming.generateFileName(for: .recording, format: fileFormat)
            destURL = exportDir.appendingPathComponent(fileName)
        }
        let exportDir = destURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: exportDir, withIntermediateDirectories: true)

        let options = ExportOptions(
            format: exportFormat,
            quality: settings.exportQuality,
            codec: settings.videoExportCodec,
            destination: destURL
        )

        do {
            if deleteSourceOnSuccess,
               let copyTask = automaticClipboardCopyTasks[tempURL] {
                _ = await copyTask.value
            }
            let result = try await VideoExporter.export(
                source: tempURL, options: options, forRecovery: forRecovery, progress: progress
            )
            if deleteSourceOnSuccess {
                if let sourceTask = automaticUploadSourceTasks[tempURL] {
                    _ = await sourceTask.value
                }
                try? FileManager.default.removeItem(at: tempURL)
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
        let pending = InterruptedRecording.prepareRecovery()
        Task {
            for url in await ScreenRecorder.removeStaleRecordings(exportDirectory: settings.exportLocation) {
                notifyOriginalMoved(url, notify: CaptureCoordinator.postNotification)
            }
        }
        Task {
            for item in pending where item.agentSource == nil {
                await recoverUserRecording(item)
            }
            let agents = pending.filter { $0.agentSource != nil }
            if !agents.isEmpty {
                let destination = FileNaming.generateFileURL(in: settings.exportLocation, type: .recording, format: .mp4)
                await recoverAgentRecordings(agents, destination: destination)
            }
        }
    }

    func recoverAgentRecordings(_ pending: [InterruptedRecording], destination: URL,
                                 defaults: UserDefaults = .standard,
                                 notify: @MainActor (String, String) -> Void = CaptureCoordinator.postNotification) async {
        let base = destination.deletingPathExtension()
        let fm = FileManager.default
        var output = destination
        var suffix = 2
        for recording in pending {
            let url = recording.videoURL
            func finishRecovery() {
                InterruptedRecording.forget(url, defaults: defaults)
                try? Self.discardRecording(video: url, cursor: recording.cursorTelemetryURL)
            }
            var recoveryHistory = historyCoordinator
            if let id = recording.entryID, let historyCoordinator {
                do {
                    if try historyCoordinator.containsRecording(id) { finishRecovery(); continue }
                } catch {
                    // The previous insert may have succeeded. Prefer a visible copy to losing it.
                    recoveryHistory = nil
                }
            }
            guard let duration = try? await AVURLAsset(url: url).load(.duration).seconds,
                  duration.isFinite, duration > 0 else {
                finishRecovery()
                continue
            }
            if let historyCoordinator = recoveryHistory, historyCoordinator.settings.historyEnabled,
               let source = recording.agentSource {
                let id = UUID()
                InterruptedRecording.associate(url, with: id, defaults: defaults)
                let size = recording.recordingAreaSize ?? .zero
                let info = HistoryRecordingInfo(showsCursor: true, recordingAreaWidth: size.width,
                                                recordingAreaHeight: size.height)
                if await historyCoordinator.saveAgentRecording(id: id, url: url, cursor: recording.cursorTelemetryURL,
                                                               info: info, source: source) != nil {
                    finishRecovery()
                    notify(String(localized: "Recording recovered"), String(localized: "The recording was recovered in History."))
                    continue
                }
            }
            while fm.fileExists(atPath: output.path) {
                output = base.deletingLastPathComponent()
                    .appendingPathComponent("\(base.lastPathComponent) \(suffix).\(destination.pathExtension)")
                suffix += 1
            }
            guard let saved = await exportRecording(url, format: .video, destinationOverride: output,
                                                     deleteSourceOnSuccess: false, forRecovery: true) else { continue }
            finishRecovery()
            notify(String(localized: "Recording recovered"), String(localized: "The recording was recovered and saved to \(saved.path)."))
        }
    }

    private func notifyOriginalMoved(_ url: URL, notify: @MainActor (String, String) -> Void) {
        notify(String(localized: "Couldn't recover a recording"),
               String(localized: "The original file was moved to “\(url.path)”."))
    }

    func recoverUserRecording(
        _ item: InterruptedRecording, defaults: UserDefaults = .standard,
        notify: @MainActor (String, String) -> Void = CaptureCoordinator.postNotification
    ) async {
        // An earlier insert may have committed before the app could forget its marker.
        if item.entryID != nil {
            guard let historyCoordinator, (try? historyCoordinator.needsRecordingInsert(item, defaults: defaults)) == true else { return }
        }
        let url = item.videoURL
        let duration = try? await AVURLAsset(url: url).load(.duration).seconds
        guard let duration, duration.isFinite, duration > 0 else {
            do {
                let moved = try item.handOffOriginal(to: settings.exportLocation, defaults: defaults)
                if let moved { notifyOriginalMoved(moved, notify: notify) }
            } catch {
                // Keep the original and retry on the next launch.
            }
            return
        }

        var camera = item.cameraVideoURL
        if let file = camera, (try? await AVURLAsset(url: file).load(.isPlayable)) != true {
            camera = nil
        }
        let save = RecordingSave(video: url, cursor: item.cursorTelemetryURL, camera: camera)
        InterruptedRecording.updateFiles(save, defaults: defaults)
        let message: String
        if settings.historyEnabled {
            let info = item.recordingAreaSize.map {
                HistoryRecordingInfo(showsCursor: item.showsCursor ?? true,
                                     recordingAreaWidth: $0.width, recordingAreaHeight: $0.height)
            }
            guard await saveRecordingToHistory(save, format: item.format ?? .video, info: info,
                                               defaults: defaults, notify: notify) != nil else { return }
            message = String(localized: "The recording was recovered in History.")
        } else {
            let destination = FileNaming.generateFileURL(in: settings.exportLocation, type: .recording, format: .mp4)
            let result = await item.recoverToFolder(destination, includeCamera: camera != nil, defaults: defaults) { output in
                await self.exportRecording(url, format: .video, destinationOverride: output,
                                           deleteSourceOnSuccess: false, forRecovery: true) != nil
            }
            switch result {
            case .exported(let saved):
                message = String(localized: "The recording was recovered and saved to \(saved.path).")
            case .original(let moved):
                notifyOriginalMoved(moved, notify: notify)
                return
            case nil:
                return
            }
        }
        notify(String(localized: "Recording recovered"), message)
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
            alert.informativeText = String(localized: "Copying the \(kind) to the clipboard failed. Try Copy from History, or export it again from the editor.")
        }
        alert.addButton(withTitle: String(localized: "OK"))
        alert.runModal()
    }

    private func loadEditor(
        tempURL: URL,
        cursorTelemetryURL: URL?,
        cameraVideoURL: URL? = nil,
        showsCursor: Bool,
        recordingAreaSize: CGSize,
        outputFormat: EditorOutputFormat,
        persistenceTarget: EditorCoordinator.ProjectPersistenceTarget? = nil,
        on screen: NSScreen? = nil
    ) async {
        let asset = AVURLAsset(url: tempURL)
        let duration = (try? await asset.load(.duration).seconds) ?? 0
        let tracks = try? await asset.loadTracks(withMediaType: .video)
        let naturalSize = (try? await tracks?.first?.load(.naturalSize)) ?? .zero

        guard !quitting else { return }
        // A second open can finish loading the same recording while we await its tracks.
        if let persistenceTarget, focusEditor(savingTo: persistenceTarget.url) { return }

        let project = RecordingProject(
            sourceVideoURL: tempURL,
            cursorTelemetryURL: cursorTelemetryURL,
            cameraVideoURL: cameraVideoURL,
            showsCursor: showsCursor,
            videoDuration: duration,
            videoSize: naturalSize,
            recordingAreaSize: recordingAreaSize == .zero ? naturalSize : recordingAreaSize,
            cameraOverlay: CameraOverlayStyle(
                cameraShape: settings.cameraShape,
                mirrored: settings.cameraMirror,
                enabled: cameraVideoURL != nil
            )
        )

        presentEditor(
            project: project,
            outputFormat: outputFormat,
            quality: settings.exportQuality,
            codec: settings.videoExportCodec,
            persistenceTarget: persistenceTarget,
            on: screen
        )
    }

    private func presentEditor(
        project: RecordingProject,
        outputFormat: EditorOutputFormat,
        quality: ExportQuality,
        codec: VideoCodec,
        persistenceTarget: EditorCoordinator.ProjectPersistenceTarget?,
        on screen: NSScreen? = nil
    ) {
        let coordinator = EditorCoordinator(
            project: project,
            outputFormat: outputFormat,
            initialQuality: quality,
            initialCodec: codec,
            persistenceTarget: persistenceTarget
        )
        let window = RecordingEditorWindow(coordinator: coordinator)
        coordinator.onClose = { [weak window] in window?.close() }
        window.onClosed = { [weak self] closed in
            self?.editorWindows.removeAll { $0 === closed }
        }
        editorWindows.append(window)
        window.showCentered(on: screen)
    }

    private func presentEditor(
        restoring manifest: CapsoProjectManifest,
        persistenceTarget: EditorCoordinator.ProjectPersistenceTarget
    ) {
        presentEditor(
            project: manifest.project,
            outputFormat: manifest.outputFormat == EditorOutputFormat.gif.fileExtension ? .gif : .mp4,
            quality: manifest.exportQualityRawValue.flatMap(ExportQuality.init) ?? settings.exportQuality,
            codec: manifest.videoCodecRawValue.flatMap(VideoCodec.init) ?? settings.videoExportCodec,
            persistenceTarget: persistenceTarget
        )
    }

    // History points at project.json, Finder at its enclosing package. Resolve
    // the parent separately because the first autosave may not have happened yet.
    private static func manifestPath(for url: URL) -> String {
        let name = CapsoProjectBundle.manifestFileName
        let directory = url.lastPathComponent == name ? url.deletingLastPathComponent() : url
        return directory.resolvingSymlinksInPath().appendingPathComponent(name).resolvingSymlinksInPath().path
    }

    private func editors(savingTo url: URL) -> [RecordingEditorWindow] {
        let path = Self.manifestPath(for: url)
        return editorWindows.filter { window in
            // Save As can change this while the window is open.
            guard let target = window.coordinator.persistenceTarget else { return false }
            return Self.manifestPath(for: target.url) == path
        }
    }

    /// Two editors saving to the same place would overwrite each other's edits.
    private func focusEditor(savingTo url: URL) -> Bool {
        guard let window = editors(savingTo: url).first else { return false }
        NSApp.activate(ignoringOtherApps: true)
        if window.isMiniaturized { window.deminiaturize(nil) }
        window.makeKeyAndOrderFront(nil)
        return true
    }

    private func showRecordingPreview(thumbnail: NSImage?, duration: String, fileSize: String,
                                      tempURL: URL, format: RecordingKit.RecordingFormat, usesHistory: Bool,
                                      defaults: UserDefaults) {
        recordingPreviewWindow?.close()
        recordingPreviewWindow = nil

        let state = RecordingPreviewState()
        let window = RecordingPreviewWindow(
            thumbnail: thumbnail, duration: duration, fileSize: fileSize,
            state: state, settings: settings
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
                    self.recordingPreviewWindow?.close()
                    self.recordingPreviewWindow = nil
                } else {
                    state.isSaving = false
                    state.saveProgress = 0
                    state.progressLabel = String(localized: "Saving…")
                    self.showRecordingCopyFailureAlert(format: format, previewAvailable: true)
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
                let result = await self.exportRecording(
                    tempURL, format: format, deleteSourceOnSuccess: !InterruptedRecording.isPending(tempURL)
                ) { progress in
                    // VideoExporter calls this from background contexts;
                    // hop to MainActor to mutate Observable state safely.
                    Task { @MainActor in
                        state.saveProgress = progress
                    }
                }

                if result != nil {
                    self.recordingPreviewWindow?.close()
                    self.recordingPreviewWindow = nil
                } else {
                    // Reset state so the buttons return and the user can
                    // retry without restarting the recording.
                    state.isSaving = false
                    state.saveProgress = 0
                    self.showRecordingSaveFailureAlert(format: format)
                }
            }
        }

        window.onClose = { [weak self] in
            // Closing mid-export would orphan the temp file with no UI to
            // recover from. Block until the save finishes.
            guard !state.isSaving else { return }
            if !usesHistory { RecordingSave(video: tempURL).finish(.discardPreview, defaults: defaults) }
            self?.recordingPreviewWindow?.close()
            self?.recordingPreviewWindow = nil
        }

        window.show()
        recordingPreviewWindow = window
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
                    previewAvailable: self.recordingPreviewWindow != nil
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

        let exportedURL = await exportRecording(
            tempURL,
            format: format,
            destinationOverride: destinationURL,
            deleteSourceOnSuccess: deleteSourceOnSuccess && !InterruptedRecording.isPending(tempURL),
            progress: progress
        )
        if exportedURL == nil {
            try? FileManager.default.removeItem(at: destinationURL)
        }
        return exportedURL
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
                        await waitForUploadStagingThenDeleteSource(tempURL)
                        return true
                    }
                }
            } else if let copiedFileURL = automaticClipboardCopyState[tempURL]?.copiedFileURL {
                let restored = RecordingClipboard.copy(
                    fileURL: copiedFileURL,
                    cleaningDirectory: copiedFileURL.deletingLastPathComponent()
                )
                if restored {
                    await waitForUploadStagingThenDeleteSource(tempURL)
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

    private func waitForUploadStagingThenDeleteSource(_ tempURL: URL) async {
        if let sourceTask = automaticUploadSourceTasks[tempURL] {
            _ = await sourceTask.value
        }
        if !InterruptedRecording.isPending(tempURL) {
            try? FileManager.default.removeItem(at: tempURL)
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

        // Window-target recordings don't show or record keystrokes yet.
        if case .window = selectedTarget {
            return .continueWithoutOverlay
        }

        let permissions = PermissionManager()
        if permissions.requestInputMonitoringPermission() {
            return .showOverlay
        }

        return showInputMonitoringNeededAlert(permissions: permissions)
    }

    /// Keeps HUD exclusion and telemetry capture in lockstep so keystrokes are never both
    /// burned into the raw video and recorded for editor re-rendering.
    nonisolated static func keystrokeCapturePolicy(
        openEditorAfterRecording: Bool
    ) -> (excludeHUDFromCapture: Bool, recordTelemetry: Bool) {
        (excludeHUDFromCapture: openEditorAfterRecording, recordTelemetry: openEditorAfterRecording)
    }

    private func startKeyPressOverlay(recordTelemetry: Bool) {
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
        // Only record keystrokes to telemetry when the HUD is excluded from raw capture.
        let telemetryToRecord = recordTelemetry ? cursorTelemetry : nil
        // Prefer detailed callback so command-ish keys (⌘/⌃) start a new bezel line (KeyCastr).
        monitor.onKeyDisplayDetailed = { [weak self, weak telemetry = telemetryToRecord] label, isCommand in
            telemetry?.recordKeystroke(label: label, isCommand: isCommand)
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

    private func startCursorTelemetry(savingTo inProgressURL: URL?) {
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
        recorder.onFirstVideoFrame = { [weak telemetry, cameraManager] hostTime in
            telemetry?.alignOrigin(toHostTime: hostTime)
            cameraManager.setRecordingOrigin(hostTime: hostTime)
        }
        telemetry.start(incrementalSaveURL: inProgressURL)
        cursorTelemetry = telemetry
        inProgressTelemetryURL = inProgressURL
    }

    private func discardCursorTelemetry() {
        cursorTelemetry?.stop()
        cursorTelemetry = nil
        if let inProgressTelemetryURL {
            try? FileManager.default.removeItem(at: inProgressTelemetryURL)
        }
        inProgressTelemetryURL = nil
    }

    private func stopCursorTelemetry() -> URL? {
        guard let telemetry = cursorTelemetry, let url = inProgressTelemetryURL else { return nil }
        telemetry.stop()
        cursorTelemetry = nil
        inProgressTelemetryURL = nil
        // Overwrite atomically after draining incremental saves. A failed write leaves the last snapshot.
        try? telemetry.save(to: url)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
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
        preparedQuitAlert = nil
        stopClickHighlight()
        stopKeyPressOverlay()
        discardCursorTelemetry()
        // Does nothing once the camera video was finished.
        cameraManager.discardRecording()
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

    private func saveRecordingToHistory(
        _ save: RecordingSave, format: RecordingKit.RecordingFormat, info: HistoryRecordingInfo?,
        defaults: UserDefaults = .standard,
        notify: @MainActor (String, String) -> Void = CaptureCoordinator.postNotification
    ) async -> UUID? {
        let entryID = UUID()
        let write = Task { [historyCoordinator] in
            await save.insertWithRetry(entryID: entryID, defaults: defaults, prepareRetry: { item in
                guard let historyCoordinator else { return true }
                return try historyCoordinator.needsRecordingInsert(item, defaults: defaults)
            }, insert: { id in
                await historyCoordinator?.enqueueRecording(
                    url: save.video, mode: format == .gif ? .gif : .recording, entryID: id,
                    cursorTelemetryURL: save.cursor, cameraVideoURL: save.camera, info: info, agentSource: nil,
                    pendingSave: save
                )?.value
            })
        }
        historyWrites[entryID] = write
        let saved = await write.value
        historyWrites[entryID] = nil
        if saved == nil {
            notify(String(localized: "Couldn't save recording"),
                   String(localized: "The recording is still here. Capso will try to save it to History again the next time you open the app."))
        }
        return saved
    }

    func isAnalyzingBlur(at url: URL) -> Bool {
        editors(savingTo: url).contains { $0.coordinator.blurFollow.progress != nil }
    }

    @discardableResult
    func flushHistoryEdits(at url: URL) -> Bool {
        var saved = true
        for window in editors(savingTo: url) {
            window.coordinator.endEditTransaction()
            if !window.coordinator.flushPendingProjectSave() { saved = false }
        }
        return saved
    }

    func reviewBlur(in source: HistoryRecordingSource, warning: BlurExportWarning) {
        openEditor(for: source)
        editors(savingTo: source.projectManifestURL).first?.coordinator.reviewBlur(
            id: warning.segmentID, time: warning.time
        )
    }

    /// Reopens a recording saved in history in the editor, with its earlier edits.
    func openEditor(for source: HistoryRecordingSource) {
        let manifestURL = source.projectManifestURL
        guard !focusEditor(savingTo: manifestURL) else { return }

        // A package reached through history must keep its media file names on save.
        let directory = source.entryDirectory.resolvingSymlinksInPath()
        if directory.pathExtension.lowercased() == CapsoProjectBundle.fileExtension {
            openProjectBundle(at: directory)
            return
        }

        var persistenceTarget: EditorCoordinator.ProjectPersistenceTarget? = .historyManifest(manifestURL)
        if source.hasSavedProject {
            do {
                let manifest = try CapsoProjectBundle.loadManifest(
                    from: manifestURL,
                    rebindingVideoURL: source.videoURL,
                    cursorTelemetryURL: source.cursorTelemetryURL,
                    cameraVideoURL: source.cameraVideoURL
                )
                presentEditor(restoring: manifest, persistenceTarget: .historyManifest(manifestURL))
                return
            } catch {
                NSLog("[Capso] Couldn't restore saved project: %@", String(describing: error))
                if !source.setAsideSavedProject() { persistenceTarget = nil }
            }
        }

        let target = persistenceTarget
        Task {
            await loadEditor(
                tempURL: source.videoURL,
                cursorTelemetryURL: source.cursorTelemetryURL,
                cameraVideoURL: source.cameraVideoURL,
                showsCursor: source.info?.showsCursor ?? true,
                recordingAreaSize: source.info.map { CGSize(width: $0.recordingAreaWidth, height: $0.recordingAreaHeight) } ?? .zero,
                outputFormat: source.mode == .gif ? .gif : .mp4,
                persistenceTarget: target
            )
        }
    }

    func openProjectBundle(at url: URL) {
        guard !focusEditor(savingTo: url) else { return }
        do {
            let manifest = try CapsoProjectBundle.loadBundle(at: url)
            presentEditor(restoring: manifest, persistenceTarget: .projectBundle(url))
        } catch {
            NSLog("[Capso] Couldn't open project: %@", String(describing: error))
            EditorCoordinator.showProjectAlert(String(localized: "Failed to Open Project"), error: error)
        }
    }

    func openProjectBundleWithPanel() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.capsoProject]
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.treatsFilePackagesAsDirectories = false
        panel.allowsMultipleSelection = false
        SavePanelPresentation.presentOpenPanel(panel) { [weak self] urls in
            guard let url = urls.first else { return }
            self?.openProjectBundle(at: url)
        }
    }

    func startAutomaticUploadIfNeeded(
        url: URL,
        format: RecordingKit.RecordingFormat,
        entryID: UUID
    ) {
        guard let historyCoordinator, let coordinator = historyCoordinator.shareCoordinator,
              coordinator.automaticallyUploads(settings) else {
            return
        }

        let mode: HistoryCaptureMode = format == .gif ? .gif : .recording
        let handle = historyCoordinator.recordingUploadHandle(for: entryID, version: "raw")
        guard handle.activity == nil else { return }
        let sourceTask = Task.detached(priority: .utility) { () -> (UploadStaging, URL)? in
            guard let staging = try? UploadStaging() else { return nil }
            let stagedURL = staging.directory.appending(path: "source").appendingPathExtension(url.pathExtension)
            do {
                try FileManager.default.linkItem(at: url, to: stagedURL)
            } catch {
                do { try FileManager.default.copyItem(at: url, to: stagedURL) }
                catch { return nil }
            }
            return (staging, stagedURL)
        }
        automaticUploadSourceTasks[url] = sourceTask
        handle.start(automatic: true) { [weak self] activity in
            activity.backgroundNotices = (coordinator.destination as? CloudDestination)?.access.notices
            defer { self?.automaticUploadSourceTasks[url] = nil }
            do {
                guard let (staging, stagedURL) = await sourceTask.value else {
                    throw ShareError.unknown(String(localized: "Couldn't prepare recording for upload."))
                }
                defer { withExtendedLifetime(staging) {} }
                try Task.checkCancellation()
                let copyTask = self?.automaticClipboardCopyTasks[url]
                let link = try await historyCoordinator.uploadRecording(
                    url: stagedURL, mode: mode, entryID: entryID, using: coordinator, progress: activity.report,
                    waitForCopy: { _ = await copyTask?.value }
                )
                guard !activity.publishedAfterCancel else { return link }
                CaptureCoordinator.postNotification(
                    title: String(localized: "Cloud share ready"),
                    body: String(localized: "Link copied to clipboard.")
                )
                return link
            } catch {
                if let message = CaptureCoordinator.uploadFailureMessage(error) {
                    CaptureCoordinator.postNotification(title: String(localized: "Cloud share failed"), body: message)
                }
                throw error
            }
        }
    }
}

extension CameraOverlayStyle {
    /// Starts out looking like the floating camera window.
    init(cameraShape: CameraShape, mirrored: Bool, enabled: Bool) {
        let shape: CameraOverlayShape = switch cameraShape {
        case .circle: .circle
        case .square: .square
        case .landscape, .portrait: .roundedRect
        }
        self.init(enabled: enabled, shape: shape, mirrored: mirrored)
    }
}
