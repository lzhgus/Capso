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
                .buttonStyle(RecordingToolbarButtonStyle(cornerRadius: 8, hoverOpacity: 0.12))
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

    // MARK: - Camera Menu (unified via CameraMenuBuilder)

    private var cameraMenuButton: some View {
        let input = RecordingInputControl(device: .camera, available: !availableCameras.isEmpty, enabled: state.cameraEnabled)
        return CameraMenuToolbarButton(
            input: input,
            settings: settings,
            isCameraOnly: state.isCameraOnly,
            availableCameras: availableCameras,
            selectedCameraID: state.cameraEnabled ? state.selectedCameraID : nil,
            onCameraSelected: { deviceID in
                if let deviceID {
                    state.cameraEnabled = true
                    state.selectedCameraID = deviceID
                } else {
                    state.cameraEnabled = false
                    state.selectedCameraID = nil
                }
            },
            onCameraSettingsChanged: onCameraSettingsChanged
        )
        .frame(width: 36, height: 32)
        .background(input.isOn ? .white.opacity(0.15) : .clear)
        .clipShape(RoundedRectangle(cornerRadius: 6))
        .help(input.help)
        .accessibilityLabel(Text(input.help))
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
        .buttonStyle(RecordingToolbarButtonStyle(cornerRadius: 6, hoverOpacity: 0.10))
        .help("Teleprompter")
        .accessibilityLabel("Teleprompter")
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
        .buttonStyle(RecordingToolbarButtonStyle(cornerRadius: 6, hoverOpacity: 0.10))
        .help(tooltip)
        .accessibilityLabel(tooltip)
        .accessibilityAddTraits(isOn.wrappedValue ? .isSelected : [])
    }
}

private struct RecordingToolbarButtonStyle: ButtonStyle {
    var cornerRadius: CGFloat = 6
    var hoverOpacity: Double = 0.10

    func makeBody(configuration: Configuration) -> some View {
        StyledBody(configuration: configuration, cornerRadius: cornerRadius, hoverOpacity: hoverOpacity)
    }

    private struct StyledBody: View {
        let configuration: Configuration
        let cornerRadius: CGFloat
        let hoverOpacity: Double
        @Environment(\.isEnabled) private var isEnabled
        @State private var isHovered = false

        var body: some View {
            configuration.label
                .overlay(
                    RoundedRectangle(cornerRadius: cornerRadius)
                        .fill(Color.white.opacity(isEnabled && isHovered ? hoverOpacity : 0))
                        .allowsHitTesting(false)
                )
                .opacity(isEnabled ? (configuration.isPressed ? 0.85 : 1.0) : 0.42)
                .onHover { isHovered = isEnabled && $0 }
                .onChange(of: isEnabled) { _, enabled in
                    if !enabled { isHovered = false }
                }
        }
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
        .buttonStyle(RecordingToolbarButtonStyle(cornerRadius: 6, hoverOpacity: 0.10))
        .font(.system(size: 13, weight: .semibold))
        .lineLimit(1)
        .minimumScaleFactor(0.85)
        .help(state.isCameraOnly
              ? String(localized: "Switch Recording Mode")
              : String(localized: "Change Area") + " · " + CaptureDimensions.selection(state.sourceSize))
    }
}

/// Pops up the recording toolbar's camera `NSMenu` directly below the toolbar camera button.
private struct CameraMenuToolbarButton: NSViewRepresentable {
    let input: RecordingInputControl
    let settings: AppSettings
    let isCameraOnly: Bool
    let availableCameras: [CaptureDeviceDescriptor]
    let selectedCameraID: String?
    let onCameraSelected: (String?) -> Void
    let onCameraSettingsChanged: () -> Void

    func makeNSView(context: Context) -> CameraMenuButtonNSView {
        let view = CameraMenuButtonNSView()
        updateNSView(view, context: context)
        return view
    }

    func updateNSView(_ nsView: CameraMenuButtonNSView, context: Context) {
        nsView.configure(
            symbol: input.symbol,
            enabled: input.available,
            settings: settings,
            isCameraOnly: isCameraOnly,
            availableCameras: availableCameras,
            selectedCameraID: selectedCameraID,
            onCameraSelected: onCameraSelected,
            onCameraSettingsChanged: onCameraSettingsChanged
        )
    }
}

@MainActor
private final class CameraMenuButtonNSView: NSButton {
    private var settings: AppSettings?
    private var isCameraOnly = false
    private var availableCameras: [CaptureDeviceDescriptor] = []
    private var selectedCameraID: String?
    private var onCameraSelected: ((String?) -> Void)?
    private var onCameraSettingsChanged: (() -> Void)?
    private var activeMenuBuilder: CameraMenuBuilder?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        isBordered = false
        bezelStyle = .regularSquare
        imagePosition = .imageOnly
        contentTintColor = .white
        target = self
        action = #selector(openMenu)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func configure(
        symbol: String,
        enabled: Bool,
        settings: AppSettings,
        isCameraOnly: Bool,
        availableCameras: [CaptureDeviceDescriptor],
        selectedCameraID: String?,
        onCameraSelected: @escaping (String?) -> Void,
        onCameraSettingsChanged: @escaping () -> Void
    ) {
        let config = NSImage.SymbolConfiguration(pointSize: 14, weight: .regular)
        image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
            .withSymbolConfiguration(config)
        isEnabled = enabled
        contentTintColor = enabled ? .white : NSColor.white.withAlphaComponent(0.35)
        self.settings = settings
        self.isCameraOnly = isCameraOnly
        self.availableCameras = availableCameras
        self.selectedCameraID = selectedCameraID
        self.onCameraSelected = onCameraSelected
        self.onCameraSettingsChanged = onCameraSettingsChanged
    }

    @objc private func openMenu() {
        guard let settings else { return }
        let builder = CameraMenuBuilder(settings: settings)
        builder.includesPiPOptions = !isCameraOnly
        builder.allowsNone = !isCameraOnly
        builder.camerasOverride = availableCameras
        builder.selectedCameraID = selectedCameraID
        builder.onCameraSelected = { [weak self] id in
            self?.onCameraSelected?(id)
        }
        builder.onShapeSelected = { [weak self] _ in
            self?.onCameraSettingsChanged?()
        }
        builder.onSizeSelected = { [weak self] _ in
            self?.onCameraSettingsChanged?()
        }
        builder.onMirrorToggled = { [weak self] _ in
            self?.onCameraSettingsChanged?()
        }
        builder.onHoverOptionsChanged = { [weak self] in
            self?.onCameraSettingsChanged?()
        }
        builder.onMenuClosed = { [weak self] in
            self?.activeMenuBuilder = nil
        }
        activeMenuBuilder = builder
        let menu = builder.buildMenu()
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: bounds.height + 4), in: self)
    }
}
