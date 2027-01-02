import AppKit
import EditorKit
import SwiftUI
import UniformTypeIdentifiers

final class RecordingEditorWindow: NSPanel {

    let coordinator: EditorCoordinator
    var onClosed: ((RecordingEditorWindow) -> Void)?

    init(coordinator: EditorCoordinator) {
        self.coordinator = coordinator

        let contentRect = NSRect(x: 0, y: 0, width: 960, height: 676)
        super.init(
            contentRect: contentRect,
            styleMask: [.titled, .closable, .resizable, .miniaturizable],
            backing: .buffered,
            defer: false
        )

        identifier = DockPresenceController.windowIdentifier
        minSize = NSSize(width: 930, height: 576)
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

    private weak var followConfirmation: NSAlert?

    func dismissFollowConfirmation() {
        if let alert = followConfirmation, NSApp.modalWindow === alert.window {
            NSApp.stopModal(withCode: .alertSecondButtonReturn)
        }
    }

    lazy var confirmUnfinishedFollow: @MainActor () -> Bool = { [weak self] in
        let alert = NSAlert()
        self?.followConfirmation = alert
        defer { self?.followConfirmation = nil }
        alert.messageText = String(localized: "Follow Content hasn't finished.")
        alert.informativeText = String(localized: "If you close now, the blur stays fixed where you drew it.")
        alert.addButton(withTitle: String(localized: "Keep Editing"))
        alert.addButton(withTitle: String(localized: "Close Anyway"))
        return alert.runModal() == .alertSecondButtonReturn
    }

    func canCloseEditor() -> Bool {
        guard coordinator.blurFollow.progress != nil else { return true }
        // A modal confirmation runs a nested event loop. Don't let an export
        // start behind it if the decoder finishes while the user decides.
        coordinator.blurFollow.exportPrompt = nil
        makeKeyAndOrderFront(nil)
        return confirmUnfinishedFollow()
    }

    override func close() {
        guard canCloseEditor() else { return }
        finishWordCorrection()
        coordinator.prepareForClose()
        super.close()
        onClosed?(self)
    }

    @objc private func applicationWillTerminate() {
        finishWordCorrection()
        coordinator.flushPendingProjectSave()
    }

    private var correctionReader: TranscriptTextView? {
        let field = (firstResponder as? NSTextView)?.delegate as? NSTextField
        return field?.superview as? TranscriptTextView
    }

    private func finishWordCorrection() {
        if correctionReader != nil { makeFirstResponder(nil) }
    }

    override func sendEvent(_ event: NSEvent) {
        // A click on a SwiftUI timeline segment need not take AppKit focus.
        if event.type == .leftMouseDown,
           let reader = firstResponder as? TranscriptTextView ?? correctionReader {
            let area: NSView = reader.enclosingScrollView ?? reader
            if !area.bounds.contains(area.convert(event.locationInWindow, from: nil)) {
                makeFirstResponder(nil)
            }
        }
        super.sendEvent(event)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.charactersIgnoringModifiers?.lowercased() == "w",
           event.modifierFlags.intersection([.command, .option, .control, .shift]) == .command {
            performClose(nil)
            return true
        }
        if !coordinator.isExporting, event.charactersIgnoringModifiers?.lowercased() == "s" {
            switch event.modifierFlags.intersection([.command, .shift, .option, .control]) {
            case .command:
                finishWordCorrection()
                if !coordinator.saveCurrentProjectInPlace() { coordinator.presentSaveProjectPanel() }
                return true
            case [.command, .shift]:
                finishWordCorrection()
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
        // The playback shortcut would otherwise take the spaces typed in a caption.
        if isEditingText, event.charactersIgnoringModifiers == " ",
           event.modifierFlags.intersection([.command, .option, .control]).isEmpty {
            return false
        }
        if let transcript = firstResponder as? TranscriptTextView, !coordinator.isExporting {
            let modifiers = event.modifierFlags.intersection([.command, .shift, .option, .control])
            switch (event.charactersIgnoringModifiers?.lowercased(), modifiers) {
            case ("\u{7F}", []), ("\u{F728}", []): transcript.toggleCut()
            case ("c", .command): transcript.copy(nil)
            case ("f", .command):
                let item = NSMenuItem()
                item.tag = NSTextFinder.Action.showFindInterface.rawValue
                transcript.performTextFinderAction(item)
            default: return super.performKeyEquivalent(with: event)
            }
            return true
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
        // The first caption's text field gets the focus by default, and with it the playback shortcut.
        makeFirstResponder(nil)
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

    func presentImportSubtitlesPanel() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = ["srt", "vtt"].compactMap { UTType(filenameExtension: $0) }
        panel.allowsMultipleSelection = false

        SavePanelPresentation.presentOpenPanel(panel) { [weak self] urls in
            guard let self else { return }
            defer { onRestoreFocus?() }
            guard let url = urls.first else { return }
            // A failure is shown next to the button.
            _ = try? importSubtitles(from: url)
        }
    }

    func presentExportSubtitlesPanel(using presentation: SavePanelPresentation = .live) {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [UTType(filenameExtension: "srt")].compactMap { $0 }
        let name = projectBundleURL?.deletingPathExtension().lastPathComponent ?? "Recording"
        panel.nameFieldStringValue = "\(name).srt"
        panel.canCreateDirectories = true

        presentation.present(panel) { [weak self] url in
            guard let self else { return }
            defer { onRestoreFocus?() }
            guard let url else { return }
            try? exportSubtitles(to: url, format: .srt)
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
