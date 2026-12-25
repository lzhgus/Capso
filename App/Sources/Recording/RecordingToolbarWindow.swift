import AppKit
import AVFoundation
import CameraKit
import Observation
import SharedKit
import SwiftUI

struct RecordingRequest {
    let profile: RecordingProfile
    let completion: RecordingCompletion
    let cameraEnabled: Bool
    let cameraDeviceID: String?
    let micEnabled: Bool
    let microphoneDeviceID: String?
    let systemAudioEnabled: Bool
    let codec: VideoCodec

    init(
        profile: RecordingProfile,
        completion: RecordingCompletion,
        cameraEnabled: Bool,
        cameraDeviceID: String?,
        micEnabled: Bool,
        microphoneDeviceID: String?,
        systemAudioEnabled: Bool,
        codec: VideoCodec = .h264
    ) {
        self.profile = profile
        self.completion = completion
        self.cameraEnabled = cameraEnabled
        self.cameraDeviceID = cameraDeviceID
        self.micEnabled = micEnabled
        self.microphoneDeviceID = microphoneDeviceID
        self.systemAudioEnabled = systemAudioEnabled
        self.codec = codec
    }
}

@Observable
@MainActor
final class RecordingToolbarState {
    private let settings: AppSettings
    private var video: RecordingProfile
    private var gif: RecordingProfile
    var sourceSize: CGSize
    var isCameraOnly: Bool
    let isHEVCSupported: Bool
    var format: RecordingFormat
    var codec: VideoCodec {
        didSet { settings.recordingVideoCodec = codec }
    }
    var completion: RecordingCompletion
    var cameraEnabled = false
    var selectedCameraID: String?
    var micEnabled: Bool
    var selectedMicID: String?
    var systemAudioEnabled: Bool
    var teleprompterEnabled: Bool = false
    @ObservationIgnored private var hasAppliedInitialMicCatalog = false
    @ObservationIgnored private var userModifiedMicSelection = false

    init(
        settings: AppSettings,
        sourceSize: CGSize = .zero,
        isCameraOnly: Bool = false,
        initialCameraEnabled: Bool = false,
        initialCameraDeviceID: String? = nil,
        teleprompterEnabled: Bool = false,
        availableMicDeviceIDs: [String]? = nil,
        defaultMicDeviceID: String? = nil,
        deviceCatalog: CaptureDeviceCatalog = .shared,
        isHEVCSupported: Bool = VideoCodec.hevc.isHardwareSupported
    ) {
        self.settings = settings
        self.sourceSize = sourceSize
        self.isCameraOnly = isCameraOnly
        self.isHEVCSupported = isHEVCSupported
        self.teleprompterEnabled = teleprompterEnabled
        video = settings.recordingProfile(for: .mp4)
        gif = settings.recordingProfile(for: .gif)
        format = isCameraOnly ? .mp4 : settings.recordingFormat
        let storedCodec = settings.recordingVideoCodec
        codec = (storedCodec == .hevc && !isHEVCSupported) ? .h264 : storedCodec
        completion = settings.recordingCompletion
        systemAudioEnabled = isCameraOnly ? false : settings.recordingSystemAudioEnabled
        if initialCameraEnabled || (isCameraOnly && initialCameraDeviceID != nil) {
            cameraEnabled = true
            selectedCameraID = initialCameraDeviceID
        }
        let availableMics: [String]
        let defaultMic: String?
        if let availableMicDeviceIDs {
            availableMics = availableMicDeviceIDs
            defaultMic = defaultMicDeviceID
            hasAppliedInitialMicCatalog = true
        } else if let cached = deviceCatalog.cachedSnapshot() {
            availableMics = cached.microphones.map(\.id)
            defaultMic = defaultMicDeviceID ?? cached.defaultMicrophoneID
            hasAppliedInitialMicCatalog = true
            deviceCatalog.prewarm()
        } else {
            availableMics = []
            defaultMic = defaultMicDeviceID
            hasAppliedInitialMicCatalog = false
            deviceCatalog.prewarm()
        }
        let mic = RecordingMicSelection.restored(
            enabled: settings.recordingMicEnabled,
            storedDeviceID: settings.recordingMicDeviceID,
            availableDeviceIDs: availableMics,
            defaultDeviceID: defaultMic
        )
        micEnabled = mic.enabled
        selectedMicID = mic.deviceID
    }

    func applyInitialDeviceSnapshotIfNeeded(_ snapshot: CaptureDeviceSnapshot) {
        guard !hasAppliedInitialMicCatalog, !userModifiedMicSelection else { return }
        hasAppliedInitialMicCatalog = true
        let mic = RecordingMicSelection.restored(
            enabled: settings.recordingMicEnabled,
            storedDeviceID: settings.recordingMicDeviceID,
            availableDeviceIDs: snapshot.microphones.map(\.id),
            defaultDeviceID: snapshot.defaultMicrophoneID
        )
        micEnabled = mic.enabled
        selectedMicID = mic.deviceID
    }

    func markUserModifiedMicSelection() {
        userModifiedMicSelection = true
    }

    var profile: RecordingProfile {
        get { format == .mp4 ? video : gif }
        set {
            if newValue.format == .mp4 { video = newValue } else { gif = newValue }
        }
    }

    var canRecord: Bool { !isCameraOnly || selectedCameraID != nil }

    /// Unplugging an input disarms this take without changing the saved preference.
    func removeDisconnectedInputs(microphoneIDs: [String], cameraIDs: [String]) {
        if microphoneIDs.isEmpty || selectedMicID.map({ !microphoneIDs.contains($0) }) == true {
            micEnabled = false
            selectedMicID = nil
        }
        if let selectedCameraID, !cameraIDs.contains(selectedCameraID) {
            cameraEnabled = false
            self.selectedCameraID = nil
        }
    }

    func recordingShortcutHelp(cameraAvailable: Bool) -> String {
        if !canRecord {
            return cameraAvailable ? String(localized: "Select a camera to start recording.") : String(localized: "No Camera Found")
        }
        if isCameraOnly { return String(localized: "Press Return to record the camera in MP4.") }
        if format == .gif { return String(localized: "Press Return to record a silent GIF.") }
        return String(localized: "Return to record the selected format · ⌥Return for GIF")
    }

    func request(forceGIF: Bool = false) -> RecordingRequest {
        let chosen = (forceGIF && !isCameraOnly) ? gif : profile
        let withAudio = chosen.format == .mp4
        settings.saveRecordingProfile(chosen)
        settings.recordingVideoCodec = codec
        settings.recordingCompletion = completion
        if withAudio && !isCameraOnly {
            settings.recordingSystemAudioEnabled = systemAudioEnabled
        }
        return RecordingRequest(
            profile: chosen,
            completion: completion,
            cameraEnabled: isCameraOnly ? true : cameraEnabled,
            cameraDeviceID: selectedCameraID,
            micEnabled: withAudio && micEnabled,
            microphoneDeviceID: withAudio && micEnabled ? selectedMicID : nil,
            systemAudioEnabled: withAudio && !isCameraOnly && systemAudioEnabled,
            codec: codec
        )
    }
}

/// Floating toolbar shown after area selection, before recording starts.
@MainActor
final class RecordingToolbarWindow: NSPanel {
    private let onCancelAction: () -> Void
    private let onRecordAction: (RecordingRequest) -> Void
    let toolbarState: RecordingToolbarState

    init(
        selectionRect: CGRect,
        windowSize: CGSize? = nil,
        screen: NSScreen,
        settings: AppSettings,
        isCameraOnly: Bool = false,
        initialCameraEnabled: Bool = false,
        initialCameraDeviceID: String? = nil,
        teleprompterEnabled: Bool = false,
        onRecord: @escaping (RecordingRequest) -> Void,
        onCameraToggled: @escaping (Bool, String?) async -> Bool,
        onChangeArea: @escaping () -> Void,
        onCancel: @escaping () -> Void,
        onCameraSettingsChanged: @escaping () -> Void,
        onToggleTeleprompter: (() -> Void)? = nil
    ) {
        let state = RecordingToolbarState(
            settings: settings,
            sourceSize: windowSize ?? selectionRect.size,
            isCameraOnly: isCameraOnly,
            initialCameraEnabled: initialCameraEnabled,
            initialCameraDeviceID: initialCameraDeviceID,
            teleprompterEnabled: teleprompterEnabled
        )
        self.toolbarState = state
        self.onCancelAction = onCancel
        self.onRecordAction = onRecord
        let view = RecordingToolbarView(
            displayScale: screen.backingScaleFactor,
            settings: settings,
            state: state,
            onRecord: onRecord,
            onCameraToggled: onCameraToggled,
            onChangeArea: onChangeArea,
            onCancel: onCancel,
            onCameraSettingsChanged: onCameraSettingsChanged,
            onToggleTeleprompter: onToggleTeleprompter ?? {}
        )
        let hosting = NSHostingView(rootView: view)
        hosting.sizingOptions = []
        let size = hosting.fittingSize
        let origin = Self.preferredOrigin(
            forSelectionRect: selectionRect,
            toolbarSize: size,
            screen: screen
        )
        super.init(
            contentRect: NSRect(origin: origin, size: size),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered, defer: false
        )
        level = OverlayWindowLevel.stageCanvas
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        sharingType = .none
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        isMovableByWindowBackground = true
        hidesOnDeactivate = false
        contentView = hosting
    }

    static func preferredOrigin(
        forSelectionRect selectionRect: CGRect,
        toolbarSize size: CGSize,
        screen: NSScreen
    ) -> NSPoint {
        let visible = screen.visibleFrame.insetBy(dx: 8, dy: 8)
        let below = selectionRect.minY - size.height - 6
        let above = selectionRect.maxY + 6
        let y = below >= visible.minY ? below
            : (above + size.height <= visible.maxY ? above : selectionRect.midY - size.height / 2)
        return NSPoint(
            x: max(visible.minX, min(selectionRect.midX - size.width / 2, visible.maxX - size.width)),
            y: max(visible.minY, min(y, visible.maxY - size.height))
        )
    }

    func updateSelectionRect(_ selectionRect: CGRect, screen: NSScreen) {
        if toolbarState.sourceSize != selectionRect.size {
            toolbarState.sourceSize = selectionRect.size
        }
        let origin = Self.preferredOrigin(
            forSelectionRect: selectionRect,
            toolbarSize: frame.size,
            screen: screen
        )
        if frame.origin != origin {
            setFrameOrigin(origin)
        }
    }

    func setTeleprompterEnabled(_ enabled: Bool) {
        toolbarState.teleprompterEnabled = enabled
    }

    func setCameraSelection(enabled: Bool, deviceID: String?) {
        toolbarState.cameraEnabled = enabled
        toolbarState.selectedCameraID = deviceID
    }

    func show() {
        orderFrontRegardless()
        makeKey()
        makeFirstResponder(contentView)
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 {
            if !event.isARepeat {
                onCancelAction()
            }
            return
        }
        let modifiers = event.modifierFlags.intersection([.command, .control, .shift, .option])
        if (event.keyCode == 36 || event.keyCode == 76), modifiers.isEmpty || modifiers == .option {
            if toolbarState.canRecord, !event.isARepeat {
                onRecordAction(toolbarState.request(forceGIF: modifiers == .option))
            }
            return
        }
        super.keyDown(with: event)
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}
