// App/Sources/Preferences/Tabs/ShortcutSettingsView.swift
import SwiftUI
import AppKit
import KeyboardShortcuts
import SharedKit

extension KeyboardShortcuts.Name {
    static let captureAllInOne = Self("captureAllInOne")
    static let captureArea = Self("captureArea")
    static let captureFullscreen = Self("captureFullscreen")
    static let captureWindow = Self("captureWindow")
    static let captureText = Self("captureText")
    /// Keep the existing storage key so current users retain their recording shortcut.
    static let recordScreen = Self("recordScreen")
    /// Opt-in to avoid adding another default global shortcut.
    static let recordFullscreen = Self("recordFullscreen")
    static let captureScrolling = Self("captureScrolling")
    static let captureSubtitles = Self("captureSubtitles")
    static let appendSubtitle = Self("appendSubtitle", initial: .init(.return, modifiers: [.option, .shift]))
    static let captureAreaToClipboard = Self("captureAreaToClipboard")
    static let captureAreaAndShare = Self("captureAreaAndShare")
    static let captureAreaAndAnnotate = Self("captureAreaAndAnnotate")
    static let captureAreaAndPin = Self("captureAreaAndPin")
    static let pinFromClipboard = Self("pinFromClipboard")
    static let editClipboardImage = Self("editClipboardImage")
    static let captureAndTranslate = Self("captureAndTranslate")
    static let translateSelectedText = Self("translateSelectedText")
    static let translateTypedText = Self("translateTypedText")
    /// No default binding — opt-in. Self-Timer is discoverable from the
    /// menu bar; shipping a default risks colliding with whatever the user
    /// has already bound in macOS or third-party apps.
    static let selfTimerCapture = Self("selfTimerCapture")
    /// Replays the last capture (area / window / fullscreen) without showing
    /// the selection overlay. Unbound by default — user must assign a key.
    static let captureLastArea = Self("captureLastArea")
    /// Unbound by default.
    static let togglePins = Self("togglePins")

    static let allCapso: [Self] = [
        .captureAllInOne, .captureArea, .captureFullscreen, .captureWindow, .captureText, .recordScreen,
        .recordFullscreen, .captureScrolling, .captureSubtitles, .appendSubtitle, .captureAreaToClipboard, .captureAreaAndShare,
        .captureAreaAndAnnotate, .captureAreaAndPin, .pinFromClipboard, .editClipboardImage,
        .captureAndTranslate, .translateSelectedText, .translateTypedText, .selfTimerCapture, .captureLastArea, .togglePins,
    ]
}

@MainActor
enum CaptureShortcuts {
    static let primary: [KeyboardShortcuts.Name: KeyboardShortcuts.Shortcut] = [
        .captureAllInOne: .init(.one, modifiers: [.option, .shift]),
        .recordScreen: .init(.two, modifiers: [.option, .shift]),
    ]

    static func installIfNeeded(
        defaults: UserDefaults,
        storedNames: Set<KeyboardShortcuts.Name>,
        assign: (KeyboardShortcuts.Name, KeyboardShortcuts.Shortcut) -> Void
    ) {
        let key = "didConfigureSmartCaptureShortcuts"
        guard !defaults.bool(forKey: key) else { return }
        defaults.set(true, forKey: key)
        // Previous versions wrote a marker even if all shortcuts were cleared.
        // Ignore `.appendSubtitle` because its `initial:` value persists on static access.
        guard storedNames.subtracting([.appendSubtitle]).isEmpty,
              !defaults.bool(forKey: "shortcutsMigratedToOptionShift") else { return }
        for (name, shortcut) in primary {
            assign(name, shortcut)
        }
    }

    static func applyTwoShortcuts(
        set: (KeyboardShortcuts.Name, KeyboardShortcuts.Shortcut?) -> Void = { KeyboardShortcuts.setShortcut($1, for: $0) }
    ) {
        for name in KeyboardShortcuts.Name.allCapso where name != .appendSubtitle {
            set(name, nil)
        }
        for (name, shortcut) in primary {
            set(name, shortcut)
        }
    }
}

struct ShortcutSettingsView: View {
    @Bindable var viewModel: PreferencesViewModel
    @State private var confirmReset = false
    @State private var showAdvanced = false
    @State private var canSwapSmartScreenshotWithCaptureArea = Self.canSwapSmartScreenshotWithCaptureArea()

    static func canSwapSmartScreenshotWithCaptureArea(
        get: (KeyboardShortcuts.Name) -> KeyboardShortcuts.Shortcut? = { KeyboardShortcuts.getShortcut(for: $0) }
    ) -> Bool {
        get(.captureArea) != nil
    }

    static func swapShortcuts(_ first: KeyboardShortcuts.Name, _ second: KeyboardShortcuts.Name) {
        let firstShortcut = KeyboardShortcuts.getShortcut(for: first)
        let secondShortcut = KeyboardShortcuts.getShortcut(for: second)
        KeyboardShortcuts.setShortcut(nil, for: first)
        KeyboardShortcuts.setShortcut(firstShortcut, for: second)
        KeyboardShortcuts.setShortcut(secondShortcut, for: first)
    }
    private struct ContextualShortcut: Identifiable {
        let id: String
        let scope: LocalizedStringKey
        let action: LocalizedStringKey
        /// One or more keycaps to render for this action. `.copy` in
        /// All-in-One lists all three bindings (⌘C, Return, ⌘⇧C) so users
        /// discover Return and ⌘⇧C alongside ⌘C — see issue #237.
        let shortcuts: [String]
    }

    private let contextualShortcuts: [ContextualShortcut] = [
        ContextualShortcut(id: "select-full-screen", scope: "Selection", action: "Select Full Screen", shortcuts: ["F"]),
        ContextualShortcut(id: "all-in-one-copy", scope: "Smart Screenshot", action: "Copy selected area", shortcuts: ["⌘C", "⏎", "⌘⇧C"]),
        ContextualShortcut(id: "all-in-one-save", scope: "Smart Screenshot", action: "Save selected area", shortcuts: ["⌘S"]),
        ContextualShortcut(id: "all-in-one-pin", scope: "Smart Screenshot", action: "Pin selected area", shortcuts: ["⌘P"]),
        ContextualShortcut(id: "all-in-one-cancel", scope: "Smart Screenshot", action: "Cancel", shortcuts: ["Esc"]),
        ContextualShortcut(id: "window-multi-select", scope: "Window Capture", action: "Select multiple windows", shortcuts: ["⇧ + click"]),
        ContextualShortcut(id: "window-multi-confirm", scope: "Window Capture", action: "Capture selected windows", shortcuts: ["Release ⇧"]),
        ContextualShortcut(id: "quick-access-copy", scope: "Quick Access", action: "Copy", shortcuts: ["⌘C"]),
        ContextualShortcut(id: "quick-access-save", scope: "Quick Access", action: "Save", shortcuts: ["⌘S"]),
        ContextualShortcut(id: "quick-access-annotate", scope: "Quick Access", action: "Annotate", shortcuts: ["⌘E"]),
        ContextualShortcut(id: "quick-access-pin", scope: "Quick Access", action: "Pin", shortcuts: ["⌘P"])
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            Text("Shortcuts")
                .font(.system(size: 20, weight: .bold))

            // Info banner
            HStack(spacing: 8) {
                Image(systemName: "info.circle")
                    .foregroundStyle(.blue)
                Text("Click a customizable shortcut to record a new combination. Press Esc to cancel or Delete to remove. Contextual shortcuts are fixed and work only while that panel is active.")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.blue.opacity(0.08))
            .clipShape(RoundedRectangle(cornerRadius: 8))
            .overlay(
                RoundedRectangle(cornerRadius: 8)
                    .stroke(Color.blue.opacity(0.2), lineWidth: 0.5)
            )

            SettingGroup(title: "Capture Shortcuts") {
                SettingCard {
                    shortcutRow("Smart Screenshot", name: .captureAllInOne)
                    shortcutRow("Smart Recording", name: .recordScreen, showDivider: true)
                }
                Button("Use Two Shortcuts…") { confirmReset = true }
                    .controlSize(.small)
                    .alert("Use Two Shortcuts?", isPresented: $confirmReset) {
                        Button("Replace Shortcuts", role: .destructive) {
                            CaptureShortcuts.applyTwoShortcuts()
                        }
                        Button("Cancel", role: .cancel) {}
                    } message: {
                        Text("Replace global shortcuts with ⌥⇧1 for screenshots and ⌥⇧2 for recording. This clears other custom global shortcuts. The manual subtitle shortcut is kept.")
                    }
            }

            DisclosureGroup("Advanced Shortcuts", isExpanded: $showAdvanced) {
                SettingCard {
                    shortcutRow("Capture Area", name: .captureArea)
                    shortcutRow("Capture Fullscreen", name: .captureFullscreen, showDivider: true)
                    shortcutRow("Capture Window", name: .captureWindow, showDivider: true)
                    shortcutRow("Capture Text (OCR)", name: .captureText, showDivider: true)
                    shortcutRow("Scrolling Capture", name: .captureScrolling, showDivider: true)
                    shortcutRow("Subtitle Capture", name: .captureSubtitles, showDivider: true)
                    shortcutRow(
                        "Append Subtitle", name: .appendSubtitle, showDivider: true,
                        help: "Available during manual subtitle capture from the screen."
                    )
                    shortcutRow("Self-Timer", name: .selfTimerCapture, showDivider: true)
                    shortcutRow("Capture Area to Clipboard", name: .captureAreaToClipboard, showDivider: true)
                    shortcutRow("Capture and Share to Cloud", name: .captureAreaAndShare, showDivider: true)
                    shortcutRow("Capture Area & Annotate", name: .captureAreaAndAnnotate, showDivider: true)
                    shortcutRow("Capture Area & Pin", name: .captureAreaAndPin, showDivider: true)
                    shortcutRow(
                        "Pin from Clipboard",
                        name: .pinFromClipboard,
                        showDivider: true,
                        help: "Float copied images, text, colors, or files above other windows"
                    )
                    shortcutRow(
                        "Edit Clipboard Image",
                        name: .editClipboardImage,
                        showDivider: true,
                        help: "Open the image currently copied to the clipboard in Annotate"
                    )
                    shortcutRow("Hide / Show All Pins", name: .togglePins, showDivider: true)
                    shortcutRow("Capture & Translate", name: .captureAndTranslate, showDivider: true)
                    shortcutRow("Translate Selected Text", name: .translateSelectedText, showDivider: true)
                    shortcutRow("Translate Typed Text", name: .translateTypedText, showDivider: true)
                    shortcutRow("Capture Previous Area", name: .captureLastArea, showDivider: true)
                    shortcutRow("Record Full Screen", name: .recordFullscreen, showDivider: true)
                }
                .padding(.top, 8)
                SystemScreenshotShortcutsCard()
            }

            SettingGroup(title: "Contextual Shortcuts") {
                SettingCard {
                    centerLockRow
                    ForEach(Array(contextualShortcuts.enumerated()), id: \.element.id) { _, item in
                        contextualShortcutRow(item, showDivider: true)
                    }
                }
            }
        }
        .onAppear {
            canSwapSmartScreenshotWithCaptureArea = Self.canSwapSmartScreenshotWithCaptureArea()
        }
        .onReceive(NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification)) { _ in
            canSwapSmartScreenshotWithCaptureArea = Self.canSwapSmartScreenshotWithCaptureArea()
        }
    }

    private var centerLockRow: some View {
        SettingRow(
            label: "Center 1:1 from click",
            sublabel: "Selection",
            showDivider: false
        ) {
            HStack(spacing: 6) {
                ShortcutKeycap(text: "⇧")
                Text("+")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.tertiary)
                SquareCenterLockKeyRecorder(shortcut: $viewModel.squareCenterLockShortcut)
            }
        }
        .help("Hold Shift for 1:1, then this extra key to grow from the click as the center. Shift cannot be changed.")
    }

    @ViewBuilder
    private func shortcutRow(
        _ label: LocalizedStringKey,
        name: KeyboardShortcuts.Name,
        showDivider: Bool = false,
        help: LocalizedStringKey? = nil
    ) -> some View {
        let row = SettingRow(label: label, showDivider: showDivider) {
            if name == .captureAllInOne {
                Button {
                    guard Self.canSwapSmartScreenshotWithCaptureArea() else {
                        canSwapSmartScreenshotWithCaptureArea = false
                        return
                    }
                    Self.swapShortcuts(.captureAllInOne, .captureArea)
                    canSwapSmartScreenshotWithCaptureArea = Self.canSwapSmartScreenshotWithCaptureArea()
                } label: {
                    Label("Swap Smart Screenshot and Capture Area shortcuts", systemImage: "arrow.up.arrow.down")
                        .labelStyle(.iconOnly)
                }
                .buttonStyle(.borderless)
                .disabled(!canSwapSmartScreenshotWithCaptureArea)
                .help(
                    canSwapSmartScreenshotWithCaptureArea
                        ? LocalizedStringKey("Swap Smart Screenshot with Capture Area (under Advanced Shortcuts)")
                        : LocalizedStringKey("Assign a Capture Area shortcut under Advanced Shortcuts before swapping")
                )
            }
            KeyboardShortcuts.Recorder(for: name)
                .controlSize(.small)
        }

        if let help {
            row.help(help)
        } else {
            row
        }
    }

    private func contextualShortcutRow(_ item: ContextualShortcut, showDivider: Bool = false) -> some View {
        SettingRow(label: item.action, sublabel: item.scope, showDivider: showDivider) {
            HStack(spacing: 6) {
                ForEach(Array(item.shortcuts.enumerated()), id: \.offset) { _, shortcut in
                    ShortcutKeycap(text: shortcut)
                }
            }
        }
    }
}

enum CenterLockKeyRecorderPolicy {
    enum KeyAction: Equatable {
        case record(SquareCenterLockShortcut)
        case cancelAndConsume
        case cancelAndPassThrough
        case ignoreAndConsume
    }

    static func action(for event: NSEvent) -> KeyAction {
        let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if modifiers.contains(.command) {
            return .cancelAndPassThrough
        }
        if event.keyCode == 53 {
            return .cancelAndConsume
        }
        if let recorded = SquareCenterLockShortcut(event: event) {
            return .record(recorded)
        }
        return .ignoreAndConsume
    }
}

private struct SquareCenterLockKeyRecorder: View {
    @Binding var shortcut: SquareCenterLockShortcut
    @State private var isRecording = false

    var body: some View {
        Button {
            isRecording.toggle()
        } label: {
            Text(isRecording ? "…" : shortcut.displayCharacter)
                .font(.system(size: 11, weight: .semibold, design: .monospaced))
                .foregroundStyle(isRecording ? Color.accentColor : Color.secondary)
                .padding(.horizontal, 8)
                .frame(height: 24)
                .background(
                    Color.primary.opacity(isRecording ? 0.12 : 0.08),
                    in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .stroke(
                            isRecording ? Color.accentColor : Color.primary.opacity(0.10),
                            lineWidth: isRecording ? 1.5 : 0.5
                        )
                )
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Extra key for centered 1:1")
        .accessibilityValue(shortcut.displayCharacter)
        .help("Click to record a different extra key")
        .background {
            if isRecording {
                CenterLockKeyCapture(
                    onKeyDown: { event in
                        switch CenterLockKeyRecorderPolicy.action(for: event) {
                        case .record(let recorded):
                            shortcut = recorded
                            isRecording = false
                            return nil
                        case .cancelAndConsume:
                            isRecording = false
                            return nil
                        case .cancelAndPassThrough:
                            isRecording = false
                            return event
                        case .ignoreAndConsume:
                            return nil
                        }
                    },
                    onCancel: {
                        isRecording = false
                    }
                )
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in
            isRecording = false
        }
    }
}

/// Local key-down and outside-click monitor used only while the extra-key recorder is listening.
private struct CenterLockKeyCapture: NSViewRepresentable {
    var onKeyDown: (NSEvent) -> NSEvent?
    var onCancel: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onKeyDown: onKeyDown, onCancel: onCancel)
    }

    func makeNSView(context: Context) -> NSView {
        let view = NSView(frame: .zero)
        context.coordinator.hostView = view
        context.coordinator.install()
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        context.coordinator.hostView = nsView
        context.coordinator.onKeyDown = onKeyDown
        context.coordinator.onCancel = onCancel
    }

    static func dismantleNSView(_ nsView: NSView, coordinator: Coordinator) {
        coordinator.uninstall()
    }

    @MainActor
    final class Coordinator {
        var onKeyDown: (NSEvent) -> NSEvent?
        var onCancel: () -> Void
        weak var hostView: NSView?
        private nonisolated(unsafe) var keyMonitor: Any?
        private nonisolated(unsafe) var mouseMonitor: Any?
        private nonisolated(unsafe) var windowResignObserver: Any?

        init(onKeyDown: @escaping (NSEvent) -> NSEvent?, onCancel: @escaping () -> Void) {
            self.onKeyDown = onKeyDown
            self.onCancel = onCancel
        }

        deinit {
            nonisolated(unsafe) let keyMonitor = self.keyMonitor
            nonisolated(unsafe) let mouseMonitor = self.mouseMonitor
            nonisolated(unsafe) let windowResignObserver = self.windowResignObserver
            guard keyMonitor != nil || mouseMonitor != nil || windowResignObserver != nil else { return }
            if Thread.isMainThread {
                if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
                if let mouseMonitor { NSEvent.removeMonitor(mouseMonitor) }
                if let windowResignObserver { NotificationCenter.default.removeObserver(windowResignObserver) }
            } else {
                DispatchQueue.main.async {
                    if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
                    if let mouseMonitor { NSEvent.removeMonitor(mouseMonitor) }
                    if let windowResignObserver { NotificationCenter.default.removeObserver(windowResignObserver) }
                }
            }
        }

        func install() {
            if keyMonitor == nil {
                keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                    guard let self else { return event }
                    return self.onKeyDown(event)
                }
            }
            if mouseMonitor == nil {
                mouseMonitor = NSEvent.addLocalMonitorForEvents(
                    matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]
                ) { [weak self] event in
                    guard let self else { return event }
                    let isInsideRecorder: Bool = {
                        guard let view = self.hostView,
                              let window = view.window,
                              event.window === window else {
                            return false
                        }
                        let localPoint = view.convert(event.locationInWindow, from: nil)
                        return view.bounds.contains(localPoint)
                    }()
                    if !isInsideRecorder {
                        self.onCancel()
                    }
                    return event
                }
            }
            if windowResignObserver == nil {
                windowResignObserver = NotificationCenter.default.addObserver(
                    forName: NSWindow.didResignKeyNotification,
                    object: nil,
                    queue: .main
                ) { [weak self] notification in
                    let resignedObjectID = (notification.object as AnyObject?).map(ObjectIdentifier.init)
                    MainActor.assumeIsolated {
                        guard let self, let window = self.hostView?.window else { return }
                        if resignedObjectID == ObjectIdentifier(window) {
                            self.onCancel()
                        }
                    }
                }
            }
        }

        func uninstall() {
            if let keyMonitor {
                NSEvent.removeMonitor(keyMonitor)
                self.keyMonitor = nil
            }
            if let mouseMonitor {
                NSEvent.removeMonitor(mouseMonitor)
                self.mouseMonitor = nil
            }
            if let windowResignObserver {
                NotificationCenter.default.removeObserver(windowResignObserver)
                self.windowResignObserver = nil
            }
        }
    }
}

private struct ShortcutKeycap: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.system(size: 11, weight: .semibold, design: .monospaced))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 8)
            .frame(height: 24)
            .background(Color.primary.opacity(0.08), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .stroke(Color.primary.opacity(0.10), lineWidth: 0.5)
            )
    }
}

/// Helps hand ⇧⌘3 / ⇧⌘4 / ⇧⌘5 over from the macOS screenshot tool to Capso.
private struct SystemScreenshotShortcutsCard: View {
    @State private var systemShortcutsOn = SystemScreenshotShortcuts.areEnabled
    @State private var capsoUsesAny = Self.capsoUsesAnySystemKey

    private static let assignments: [(KeyboardShortcuts.Name, KeyboardShortcuts.Key)] = [
        (.captureFullscreen, .three), (.captureArea, .four), (.captureAllInOne, .five),
    ]

    /// Once any Capso action uses one of these keys, the user has set them up themselves.
    private static var capsoUsesAnySystemKey: Bool {
        let systemKeys = assignments.map { KeyboardShortcuts.Shortcut($0.1, modifiers: [.command, .shift]) }
        return KeyboardShortcuts.Name.allCapso.contains { name in
            KeyboardShortcuts.getShortcut(for: name).map(systemKeys.contains) ?? false
        }
    }

    var body: some View {
        Group {
            if systemShortcutsOn {
                banner(
                    icon: "exclamationmark.triangle",
                    tint: Color(nsColor: .recoveryWarning),
                    text: "macOS still uses ⇧⌘3, ⇧⌘4 and ⇧⌘5 for its own screenshots. To use them for Capso, turn off the shortcuts under Keyboard Shortcuts → Screenshots."
                ) {
                    Button("Open Keyboard Settings") { NSWorkspace.shared.open(SystemScreenshotShortcuts.settingsURL) }
                }
            } else if !capsoUsesAny {
                banner(
                    icon: "keyboard",
                    tint: .blue,
                    text: "The macOS screenshot shortcuts are off. Capso can take them over: ⇧⌘3 Capture Fullscreen, ⇧⌘4 Capture Area, ⇧⌘5 All-in-One."
                ) {
                    Button("Use ⇧⌘3 / ⇧⌘4 / ⇧⌘5") {
                        for (name, key) in Self.assignments {
                            KeyboardShortcuts.setShortcut(.init(key, modifiers: [.command, .shift]), for: name)
                        }
                        capsoUsesAny = true
                    }
                }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            systemShortcutsOn = SystemScreenshotShortcuts.areEnabled
            capsoUsesAny = Self.capsoUsesAnySystemKey
        }
    }

    private func banner(icon: String, tint: Color, text: LocalizedStringKey, @ViewBuilder action: () -> some View) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: icon).foregroundStyle(tint)
            VStack(alignment: .leading, spacing: 8) {
                Text(text)
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                action()
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(tint.opacity(0.08))
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(tint.opacity(0.2), lineWidth: 0.5))
    }
}
