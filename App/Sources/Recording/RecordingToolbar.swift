// App/Sources/Recording/RecordingToolbar.swift
import SwiftUI
import AVFoundation
import CameraKit
import SharedKit

import enum RecordingKit.RecordingVideoGeometry

/// Microphone choice shown in the recording toolbar, restored from settings.
struct RecordingMicSelection: Equatable {
    var enabled: Bool
    var deviceID: String?

    /// Restores the last microphone choice against the devices available now.
    /// - A remembered device that is still connected stays selected.
    /// - If it's gone, the mic stays on and the system default is marked.
    /// - With no microphones at all, the mic is turned off.
    static func restored(
        enabled: Bool,
        storedDeviceID: String?,
        availableDeviceIDs: [String],
        defaultDeviceID: String?
    ) -> RecordingMicSelection {
        guard enabled, !availableDeviceIDs.isEmpty else {
            return RecordingMicSelection(enabled: false, deviceID: nil)
        }
        if let storedDeviceID, availableDeviceIDs.contains(storedDeviceID) {
            return RecordingMicSelection(enabled: true, deviceID: storedDeviceID)
        }
        if let defaultDeviceID, availableDeviceIDs.contains(defaultDeviceID) {
            return RecordingMicSelection(enabled: true, deviceID: defaultDeviceID)
        }
        return RecordingMicSelection(enabled: true, deviceID: nil)
    }
}

extension RecordingCompletion {
    var title: LocalizedStringKey {
        switch self {
        case .preview: "Show Preview"
        case .save: "Save Directly"
        case .edit: "Open Editor"
        }
    }
}

extension RecordingResolution {
    var title: LocalizedStringKey {
        switch self {
        case .original: "Original Size"
        case .uhd4K: "4K"
        case .hd1080: "1080p"
        case .hd720: "720p"
        case .gif1920: "1920 px"
        case .gif1080: "1080 px"
        case .gif720: "720 px"
        }
    }
}

struct RecordingInputControl {
    enum Device { case microphone, camera }

    let device: Device
    let available: Bool
    let enabled: Bool
    var isOn: Bool { available && enabled }

    var symbol: String {
        let icon = device == .microphone ? "mic" : "video"
        guard available else { return icon }
        return isOn ? "\(icon).fill" : "\(icon).slash.fill"
    }

    var help: String {
        guard available else {
            return device == .microphone ? String(localized: "No Microphone Found") : String(localized: "No Camera Found")
        }
        let name = device == .microphone ? String(localized: "Microphone") : String(localized: "Camera")
        return name + " · " + (isOn ? String(localized: "On") : String(localized: "Off"))
    }
}

private extension View {
    func recordingInputMenu(_ input: RecordingInputControl) -> some View {
        menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .frame(width: 36, height: 32)
            .background(input.isOn ? .white.opacity(0.15) : .clear)
            .clipShape(RoundedRectangle(cornerRadius: 6))
            .disabled(!input.available)
            .help(input.help)
            .accessibilityLabel(Text(input.help))
    }
}

struct RecordingToolbarView: View {
    let displayScale: CGFloat
    let settings: AppSettings
    @Bindable var state: RecordingToolbarState
    let onRecord: (RecordingRequest) -> Void
    let onCameraToggled: (Bool, String?) async -> Bool
    let onChangeArea: () -> Void
    let onCancel: () -> Void
    let onCameraSettingsChanged: () -> Void
    let onToggleTeleprompter: () -> Void

    @State private var cameraMenuRevision = 0
    @State private var cameraToggleTask: Task<Void, Never>?
    @State private var deviceRefreshTask: Task<Void, Never>?
    @State private var pendingRemoveDisconnected = false
    @State private var availableMics: [CaptureDeviceDescriptor] = CaptureDeviceCatalog.shared.cachedSnapshot()?.microphones ?? []
    @State private var availableCameras: [CaptureDeviceDescriptor] = CaptureDeviceCatalog.shared.cachedSnapshot()?.cameras ?? []

    var body: some View {
        VStack(spacing: 11) {
            HStack(spacing: 8) {
                RecordingSourceDimensionsButton(
                    displayScale: displayScale,
                    state: state,
                    onChangeArea: onChangeArea
                )
                Spacer()
                if state.format == .mp4 {
                    micMenuButton
                    if !state.isCameraOnly {
                        toolbarToggle(
                            icon: state.systemAudioEnabled ? "speaker.wave.2.fill" : "speaker.slash.fill",
                            isOn: $state.systemAudioEnabled, tooltip: "System Audio"
                        )
                    }
                } else {
                    Label("No audio", systemImage: "speaker.slash")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                cameraMenuButton
                teleprompterButton
                Divider().frame(height: 16)
                CaptureIconButton(symbol: "xmark", title: String(localized: "Cancel"), shortcut: "Esc", action: onCancel)
            }
            HStack(spacing: 8) {
                if !state.isCameraOnly {
                    Picker("Format", selection: $state.format) {
                        Text("MP4").tag(RecordingFormat.mp4)
                        Text("GIF").tag(RecordingFormat.gif)
                    }
                    .pickerStyle(.segmented)
                    .frame(width: 112)
                }
                Picker("Resolution", selection: $state.profile.resolution) {
                    ForEach(state.format.resolutions, id: \.self) { resolution in
                        Text(resolution.title).tag(resolution)
                    }
                }
                .help(state.format == .gif
                      ? "Maximum length of the longer edge. Smaller selections stay at their original size."
                      : "Fits the selection without stretching or enlarging it.")
                Picker("Frame Rate", selection: $state.profile.fps) {
                    ForEach(state.format.frameRates, id: \.self) { rate in
                        Text(verbatim: "\(rate) fps").tag(rate)
                    }
                }
                .frame(width: 88)
                .help(state.format == .gif
                      ? "Long GIFs may use fewer frames to stay within the 600-frame limit."
                      : "Maximum frames per second. Static content may use fewer frames.")
                if state.format == .mp4 {
                    Picker("Video Codec", selection: $state.codec) {
                        Text("H.264").tag(VideoCodec.h264)
                        if state.isHEVCSupported {
                            Text("HEVC").tag(VideoCodec.hevc)
                        }
                    }
                    .frame(width: 82)
                    .help("Video codec: H.264 for maximum compatibility, HEVC (H.265) for smaller files.")
                }
            }
            .labelsHidden()
            .controlSize(.regular)
            Divider()
            HStack(spacing: 8) {
                ViewThatFits(in: .horizontal) {
                    Text("After Recording")
                    Image(systemName: "arrow.right.circle")
                }
                .font(.system(size: 12))
                .accessibilityHidden(true)
                Picker("After Recording", selection: $state.completion) {
                    ForEach(RecordingCompletion.allCases, id: \.self) { value in
                        Text(value.title).tag(value)
                    }
                }
                .labelsHidden()
                .fixedSize()
                .help(state.completion == .save ? settings.exportLocation.path : String(localized: "After Recording"))
                Spacer(minLength: 4)
                Button {
                    onRecord(state.request())
                } label: {
                    HStack(spacing: 7) {
                        Circle().fill(.white).frame(width: 9, height: 9)
                        Text("Start Recording").font(.system(size: 13, weight: .semibold))
                        Image(systemName: "return").font(.caption).opacity(0.8)
                    }
                    .lineLimit(1)
                    .padding(.horizontal, 14)
                    .frame(height: 32)
                    .background(Color(red: 0.79, green: 0.15, blue: 0.2), in: RoundedRectangle(cornerRadius: 8))
                }
                .buttonStyle(.plain)
                .fixedSize()
                .disabled(!state.canRecord)
                .help(state.recordingShortcutHelp(cameraAvailable: !availableCameras.isEmpty))
            }
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 15)
        .padding(.vertical, 12)
        .frame(width: 506)
        .captureSurface()
        .padding(12)
        .onChange(of: state.cameraEnabled) { _, enabled in
            guard !state.isCameraOnly else { return }
            updateCamera(enabled: enabled, deviceID: state.selectedCameraID)
        }
        .onChange(of: state.selectedCameraID) { _, deviceID in
            if state.cameraEnabled {
                updateCamera(enabled: true, deviceID: deviceID)
            }
        }
        .onAppear { refreshAvailableDevices(forceRefresh: false, removeDisconnected: false) }
        .onReceive(NotificationCenter.default.publisher(for: AVCaptureDevice.wasConnectedNotification)) { _ in
            refreshAvailableDevices(forceRefresh: true, removeDisconnected: false)
        }
        .onReceive(NotificationCenter.default.publisher(for: AVCaptureDevice.wasDisconnectedNotification)) { _ in
            refreshAvailableDevices(forceRefresh: true, removeDisconnected: true)
        }
        .onDisappear {
            cameraToggleTask?.cancel()
            deviceRefreshTask?.cancel()
        }
    }

    private func refreshAvailableDevices(forceRefresh: Bool, removeDisconnected: Bool) {
        if removeDisconnected {
            pendingRemoveDisconnected = true
        }
        if !forceRefresh, let cached = CaptureDeviceCatalog.shared.cachedSnapshot() {
            availableMics = cached.microphones
            availableCameras = cached.cameras
            state.applyInitialDeviceSnapshotIfNeeded(cached)
        }
        deviceRefreshTask?.cancel()
        deviceRefreshTask = Task { @MainActor in
            let snapshot = await CaptureDeviceCatalog.shared.snapshotAsync(forceRefresh: forceRefresh)
            guard !Task.isCancelled else { return }
            availableMics = snapshot.microphones
            availableCameras = snapshot.cameras
            state.applyInitialDeviceSnapshotIfNeeded(snapshot)
            if pendingRemoveDisconnected {
                pendingRemoveDisconnected = false
                state.removeDisconnectedInputs(
                    microphoneIDs: snapshot.microphones.map(\.id),
                    cameraIDs: snapshot.cameras.map(\.id)
                )
            }
        }
    }

    private func updateCamera(enabled: Bool, deviceID: String?) {
        cameraToggleTask?.cancel()
        cameraToggleTask = Task { @MainActor in
            let didApply = await onCameraToggled(enabled, deviceID)
            guard !Task.isCancelled else { return }
            if enabled && !didApply {
                state.cameraEnabled = false
                state.selectedCameraID = nil
            }
        }
    }
    // MARK: - Mic Menu

    private var micMenuButton: some View {
        let input = RecordingInputControl(device: .microphone, available: !availableMics.isEmpty, enabled: state.micEnabled)
        return Menu {
            Button {
                state.markUserModifiedMicSelection()
                state.micEnabled = false
                state.selectedMicID = nil
                persistMicSelection()
            } label: {
                if !state.micEnabled {
                    Label("Do Not Record Microphone", systemImage: "checkmark")
                } else {
                    Text("Do Not Record Microphone")
                }
            }

            Divider()

            ForEach(availableMics) { device in
                Button {
                    state.markUserModifiedMicSelection()
                    state.micEnabled = true
                    state.selectedMicID = device.id
                    persistMicSelection()
                } label: {
                    if state.micEnabled && state.selectedMicID == device.id {
                        Label(device.name, systemImage: "checkmark")
                    } else {
                        Text(device.name)
                    }
                }
            }
        } label: {
            Image(systemName: input.symbol).font(.system(size: 14))
        }
        .recordingInputMenu(input)
    }

    private func persistMicSelection() {
        settings.recordingMicEnabled = state.micEnabled
        settings.recordingMicDeviceID = state.micEnabled ? state.selectedMicID : nil
    }

    // MARK: - Camera Menu

    private var cameraMenuButton: some View {
        let input = RecordingInputControl(device: .camera, available: !availableCameras.isEmpty, enabled: state.cameraEnabled)
        return Menu {
            cameraDeviceMenuItems

            Divider()

            cameraShapeMenuItems

            Divider()

            cameraSizeMenuItems

            Divider()

            Button {
                settings.cameraMirror.toggle()
                cameraMenuRevision += 1
                onCameraSettingsChanged()
            } label: {
                if settings.cameraMirror {
                    Label("Mirror", systemImage: "checkmark")
                } else {
                    Text("Mirror")
                }
            }

            Divider()

            Button {
                settings.cameraPiPFadeOnHover.toggle()
                cameraMenuRevision += 1
                onCameraSettingsChanged()
            } label: {
                if settings.cameraPiPFadeOnHover {
                    Label("Fade on Hover", systemImage: "checkmark")
                } else {
                    Text("Fade on Hover")
                }
            }

            Button {
                settings.cameraPiPClickThrough.toggle()
                cameraMenuRevision += 1
                onCameraSettingsChanged()
            } label: {
                if settings.cameraPiPClickThrough {
                    Label("Click Through PiP", systemImage: "checkmark")
                } else {
                    Text("Click Through PiP")
                }
            }
        } label: {
            Image(systemName: input.symbol).font(.system(size: 14))
        }
        .id(cameraMenuRevision)
        .recordingInputMenu(input)
    }

    @ViewBuilder
    private var cameraDeviceMenuItems: some View {
        if !state.isCameraOnly {
            Button {
                state.cameraEnabled = false
                state.selectedCameraID = nil
            } label: {
                if !state.cameraEnabled || state.selectedCameraID == nil {
                    Label("None", systemImage: "checkmark")
                } else {
                    Text("None")
                }
            }
        }

        ForEach(availableCameras) { device in
            Button {
                state.cameraEnabled = true
                state.selectedCameraID = device.id
            } label: {
                if state.cameraEnabled && state.selectedCameraID == device.id {
                    Label(device.name, systemImage: "checkmark")
                } else {
                    Text(device.name)
                }
            }
        }
    }

    private var teleprompterButton: some View {
        Button(action: onToggleTeleprompter) {
            Image(systemName: "text.justify.left")
                .font(.system(size: 14))
                .foregroundStyle(state.teleprompterEnabled ? .white : .white.opacity(0.4))
                .frame(width: 36, height: 32)
                .background(state.teleprompterEnabled ? .white.opacity(0.15) : .clear)
                .clipShape(RoundedRectangle(cornerRadius: 6))
        }
        .buttonStyle(.plain)
        .help("Teleprompter")
        .accessibilityLabel("Teleprompter")
    }

    @ViewBuilder
    private var cameraShapeMenuItems: some View {
        Text("SHAPE")

        ForEach(CameraShape.allCases, id: \.rawValue) { shape in
            Button {
                settings.cameraShape = shape
                cameraMenuRevision += 1
                onCameraSettingsChanged()
            } label: {
                if settings.cameraShape == shape {
                    Label(shape.displayName, systemImage: "checkmark")
                } else {
                    Label(shape.displayName, systemImage: shape.iconName)
                }
            }
        }
    }

    @ViewBuilder
    private var cameraSizeMenuItems: some View {
        Text("SIZE")

        ForEach(SharedKit.CameraSize.allCases, id: \.rawValue) { size in
            Button {
                settings.cameraSize = size
                settings.cameraCustomSizePt = 0
                cameraMenuRevision += 1
                onCameraSettingsChanged()
            } label: {
                if settings.cameraCustomSizePt <= 0 && settings.cameraSize == size {
                    Label(size.displayName, systemImage: "checkmark")
                } else {
                    Text(size.displayName)
                }
            }
        }
    }

    // MARK: - Helpers

    private func toolbarToggle(icon: String, isOn: Binding<Bool>, tooltip: LocalizedStringKey) -> some View {
        Button(action: { isOn.wrappedValue.toggle() }) {
            Image(systemName: icon)
                .font(.system(size: 14))
                .foregroundStyle(isOn.wrappedValue ? .white : .white.opacity(0.8))
                .frame(width: 36, height: 32)
                .background(isOn.wrappedValue ? .white.opacity(0.15) : .clear)
                .clipShape(RoundedRectangle(cornerRadius: 6))
        }
        .buttonStyle(.plain)
        .help(tooltip)
        .accessibilityLabel(tooltip)
        .accessibilityAddTraits(isOn.wrappedValue ? .isSelected : [])
    }
}

private struct RecordingSourceDimensionsButton: View {
    let displayScale: CGFloat
    let state: RecordingToolbarState
    let onChangeArea: () -> Void

    var body: some View {
        Button(action: onChangeArea) {
            if state.isCameraOnly {
                Label("Camera Only", systemImage: "video.fill")
            } else {
                let size = RecordingVideoGeometry.dimensions(
                    for: CGRect(origin: .zero, size: state.sourceSize),
                    pointPixelScale: displayScale, resolution: state.profile.resolution
                )
                Label {
                    Text(CaptureDimensions.output(width: size.w, height: size.h))
                        .monospacedDigit()
                } icon: {
                    Image(systemName: "viewfinder")
                }
            }
        }
        .buttonStyle(.plain)
        .font(.system(size: 13, weight: .semibold))
        .lineLimit(1)
        .minimumScaleFactor(0.85)
        .help(state.isCameraOnly
              ? String(localized: "Switch Recording Mode")
              : String(localized: "Change Area") + " · " + CaptureDimensions.selection(state.sourceSize))
    }
}

private extension CameraShape {
    var displayName: LocalizedStringKey {
        switch self {
        case .circle: "Circle"
        case .square: "Square"
        case .landscape: "Landscape (16:9)"
        case .portrait: "Portrait (9:16)"
        }
    }

    var iconName: String {
        switch self {
        case .circle: "circle"
        case .square: "square"
        case .landscape: "rectangle"
        case .portrait: "rectangle.portrait"
        }
    }
}

private extension SharedKit.CameraSize {
    var displayName: LocalizedStringKey {
        switch self {
        case .small: "Small"
        case .medium: "Medium"
        case .large: "Large"
        }
    }
}
