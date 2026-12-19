import AppKit
import EditorKit
import SwiftUI
import UniformTypeIdentifiers

final class RecordingEditorWindow: NSPanel {

    private let coordinator: EditorCoordinator

    init(coordinator: EditorCoordinator) {
        self.coordinator = coordinator

        let contentRect = NSRect(x: 0, y: 0, width: 960, height: 640)
        super.init(
            contentRect: contentRect,
            styleMask: [.titled, .closable, .resizable, .miniaturizable],
            backing: .buffered,
            defer: false
        )

        identifier = DockPresenceController.windowIdentifier
        minSize = NSSize(width: 930, height: 540)
        isReleasedWhenClosed = false
        hidesOnDeactivate = false
        titlebarAppearsTransparent = false

        let visualEffect = NSVisualEffectView()
        visualEffect.blendingMode = .behindWindow
        visualEffect.material = .sidebar
        visualEffect.state = .active
        contentView = visualEffect

        let editorView = RecordingEditorView(coordinator: coordinator)
        let hostingView = NSHostingView(rootView: editorView)
        hostingView.translatesAutoresizingMaskIntoConstraints = false
        visualEffect.addSubview(hostingView)
        NSLayoutConstraint.activate([
            hostingView.topAnchor.constraint(equalTo: visualEffect.topAnchor),
            hostingView.bottomAnchor.constraint(equalTo: visualEffect.bottomAnchor),
            hostingView.leadingAnchor.constraint(equalTo: visualEffect.leadingAnchor),
            hostingView.trailingAnchor.constraint(equalTo: visualEffect.trailingAnchor),
        ])

        updateTitle()
        coordinator.onProjectBundleChange = { [weak self] in self?.updateTitle() }
        coordinator.onRestoreFocus = { [weak self] in
            NSApp.activate(ignoringOtherApps: true)
            self?.makeKeyAndOrderFront(nil)
        }
        // Quitting doesn't close windows first.
        NotificationCenter.default.addObserver(
            self, selector: #selector(applicationWillTerminate),
            name: NSApplication.willTerminateNotification, object: nil
        )
    }

    private func updateTitle() {
        title = coordinator.projectBundleURL?.lastPathComponent ?? String(localized: "Recording Editor")
    }

    override func close() {
        coordinator.flushPendingProjectSave()
        super.close()
    }

    @objc private func applicationWillTerminate() {
        coordinator.flushPendingProjectSave()
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if !coordinator.isExporting, event.charactersIgnoringModifiers?.lowercased() == "s" {
            switch event.modifierFlags.intersection([.command, .shift, .option, .control]) {
            case .command:
                if !coordinator.saveCurrentProjectInPlace() { coordinator.presentSaveProjectPanel() }
                return true
            case [.command, .shift]:
                coordinator.presentSaveProjectPanel()
                return true
            default:
                break
            }
        }

        let isEditingText = (firstResponder as? NSTextView)?.isEditable == true
        if !coordinator.isExporting, !isEditingText,
           event.charactersIgnoringModifiers?.lowercased() == "z" {
            switch event.modifierFlags.intersection([.command, .shift, .option, .control]) {
            case .command:
                coordinator.undo()
                return true
            case [.command, .shift]:
                coordinator.redo()
                return true
            default:
                break
            }
        }
        let deleteKeys: Set<String> = ["\u{7F}", "\u{F728}"]
        if !coordinator.isExporting, !isEditingText,
           event.modifierFlags.intersection([.command, .shift, .option, .control]).isEmpty,
           let key = event.charactersIgnoringModifiers, deleteKeys.contains(key),
           coordinator.removeSelectedSegment() {
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    /// - Parameter preferredScreen: The screen to open on; `nil` means the one with keyboard focus.
    func showCentered(on preferredScreen: NSScreen? = nil) {
        guard let screen = preferredScreen ?? NSScreen.main else { return }
        setFrameOrigin(Self.centeredOrigin(for: frame.size, in: screen.visibleFrame))
        NSApp.activate(ignoringOtherApps: true)
        makeKeyAndOrderFront(nil)
    }
}

extension RecordingEditorWindow {
    nonisolated static func centeredOrigin(for size: NSSize, in visibleFrame: NSRect) -> NSPoint {
        NSPoint(x: visibleFrame.midX - size.width / 2, y: visibleFrame.midY - size.height / 2)
    }
}

extension UTType {
    static let capsoProject = UTType(exportedAs: CapsoProjectBundle.utiIdentifier)
}

extension EditorCoordinator {
    func presentSaveProjectPanel(using presentation: SavePanelPresentation = .live) {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.capsoProject]
        panel.nameFieldStringValue = projectBundleURL?.lastPathComponent
            ?? "Recording.\(CapsoProjectBundle.fileExtension)"
        panel.canCreateDirectories = true

        presentation.present(panel) { [weak self] url in
            guard let self else { return }
            // Last, so it also covers the failure alert.
            defer { onRestoreFocus?() }
            guard let url else { return }
            do {
                try saveProjectBundle(to: url)
            } catch {
                Self.showProjectAlert(String(localized: "Failed to Save Project"), error: error)
            }
        }
    }

    static func showProjectAlert(_ title: String, error: Error) {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = title
        alert.informativeText = switch error as? CapsoProjectError {
        case .unsupportedSchemaVersion:
            String(localized: "This project was made with a newer version of Capso. Update Capso to open it.")
        case .missingMedia:
            String(localized: "The project's video file is missing.")
        case .missingManifest, .invalidBundle:
            String(localized: "The file is damaged or isn't a Capso project.")
        case nil:
            error.localizedDescription
        }
        alert.addButton(withTitle: String(localized: "OK"))
        alert.runModal()
    }
}
