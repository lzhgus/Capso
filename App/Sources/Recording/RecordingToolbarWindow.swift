import AppKit
import AVFoundation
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
}

@Observable
@MainActor
final class RecordingToolbarState {
    private let settings: AppSettings
    private var video: RecordingProfile
    private var gif: RecordingProfile
    var format: RecordingFormat
    var completion: RecordingCompletion
    var cameraEnabled = false
    var selectedCameraID: String?
    var micEnabled: Bool
    var selectedMicID: String?
    var systemAudioEnabled: Bool

    init(
        settings: AppSettings,
        availableMicDeviceIDs: [String]? = nil,
        defaultMicDeviceID: String? = nil
    ) {
        self.settings = settings
        video = settings.recordingProfile(for: .mp4)
        gif = settings.recordingProfile(for: .gif)
        format = settings.recordingFormat
        completion = settings.recordingCompletion
        systemAudioEnabled = settings.recordingSystemAudioEnabled
        let availableMics: [String]
        let defaultMic: String?
        if let availableMicDeviceIDs {
            availableMics = availableMicDeviceIDs
            defaultMic = defaultMicDeviceID
        } else {
            availableMics = AVCaptureDevice.DiscoverySession(
                deviceTypes: [.microphone, .external],
                mediaType: .audio,
                position: .unspecified
            ).devices.map(\.uniqueID)
            defaultMic = defaultMicDeviceID ?? AVCaptureDevice.default(for: .audio)?.uniqueID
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

    var profile: RecordingProfile {
        get { format == .mp4 ? video : gif }
        set {
            if newValue.format == .mp4 { video = newValue } else { gif = newValue }
        }
    }

    func request(forceGIF: Bool = false) -> RecordingRequest {
        let chosen = forceGIF ? gif : profile
        let withAudio = chosen.format == .mp4
        settings.saveRecordingProfile(chosen)
        settings.recordingCompletion = completion
        if withAudio {
            settings.recordingSystemAudioEnabled = systemAudioEnabled
        }
        return RecordingRequest(
            profile: chosen, completion: completion,
            cameraEnabled: cameraEnabled, cameraDeviceID: selectedCameraID,
            micEnabled: withAudio && micEnabled,
            microphoneDeviceID: withAudio && micEnabled ? selectedMicID : nil,
            systemAudioEnabled: withAudio && systemAudioEnabled
        )
    }
}

/// Floating toolbar shown after area selection, before recording starts.
@MainActor
final class RecordingToolbarWindow: NSPanel {
    private let onCancelAction: () -> Void
    private let onRecordAction: (RecordingRequest) -> Void
    private let toolbarState: RecordingToolbarState

    init(
        selectionRect: CGRect,
        windowSize: CGSize? = nil,
        screen: NSScreen,
        settings: AppSettings,
        onRecord: @escaping (RecordingRequest) -> Void,
        onCameraToggled: @escaping (Bool, String?) async -> Bool,
        onChangeArea: @escaping () -> Void,
        onCancel: @escaping () -> Void,
        onCameraSettingsChanged: @escaping () -> Void
    ) {
        let state = RecordingToolbarState(settings: settings)
        self.toolbarState = state
        self.onCancelAction = onCancel
        self.onRecordAction = onRecord
        let view = RecordingToolbarView(
            sourceSize: windowSize ?? selectionRect.size, displayScale: screen.backingScaleFactor,
            settings: settings, state: state, onRecord: onRecord, onCameraToggled: onCameraToggled,
            onChangeArea: onChangeArea, onCancel: onCancel, onCameraSettingsChanged: onCameraSettingsChanged
        )
        let hosting = NSHostingView(rootView: view)
        let size = hosting.fittingSize
        let visible = screen.visibleFrame.insetBy(dx: 8, dy: 8)
        let below = selectionRect.minY - size.height - 6
        let above = selectionRect.maxY + 6
        let y = below >= visible.minY ? below
            : (above + size.height <= visible.maxY ? above : selectionRect.midY - size.height / 2)
        let origin = NSPoint(
            x: max(visible.minX, min(selectionRect.midX - size.width / 2, visible.maxX - size.width)),
            y: max(visible.minY, min(y, visible.maxY - size.height))
        )
        super.init(
            contentRect: NSRect(origin: origin, size: size),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered, defer: false
        )
        level = .screenSaver + 1
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        isMovableByWindowBackground = true
        hidesOnDeactivate = false
        contentView = hosting
    }

    func show() {
        orderFrontRegardless()
        makeKey()
        makeFirstResponder(contentView)
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 {
            onCancelAction()
            return
        }
        let modifiers = event.modifierFlags.intersection([.command, .control, .shift, .option])
        if (event.keyCode == 36 || event.keyCode == 76), modifiers.isEmpty || modifiers == .option {
            if !event.isARepeat { onRecordAction(toolbarState.request(forceGIF: modifiers == .option)) }
            return
        }
        super.keyDown(with: event)
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}
