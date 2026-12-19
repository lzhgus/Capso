import AppKit
import Carbon.HIToolbox
import SwiftUI

final class RecordingEditorWindow: NSPanel, NSWindowDelegate {

    private let coordinator: EditorCoordinator

    init(coordinator: EditorCoordinator) {
        self.coordinator = coordinator

        let contentRect = NSRect(x: 0, y: 0, width: 1080, height: 720)
        super.init(
            contentRect: contentRect,
            styleMask: [.titled, .closable, .resizable, .miniaturizable],
            backing: .buffered,
            defer: false
        )

        identifier = DockPresenceController.windowIdentifier
        title = String(localized: "Recording Editor")
        minSize = NSSize(width: 880, height: 600)
        isReleasedWhenClosed = false
        hidesOnDeactivate = false
        titlebarAppearsTransparent = false
        delegate = self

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
    }

    func showCentered() {
        guard let screen = NSScreen.main else { return }
        let screenFrame = screen.visibleFrame
        let x = screenFrame.midX - frame.width / 2
        let y = screenFrame.midY - frame.height / 2
        setFrameOrigin(NSPoint(x: x, y: y))
        NSApp.activate(ignoringOtherApps: true)
        makeKeyAndOrderFront(nil)
    }

    // MARK: - Keyboard Shortcuts (Frame Step, 1s Jump, Undo/Redo)

    private var isEditingTextInput: Bool {
        firstResponder is NSTextView
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard !isEditingTextInput else {
            return super.performKeyEquivalent(with: event)
        }

        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let chars = event.charactersIgnoringModifiers?.lowercased()

        // ⌘Z -> Undo, ⇧⌘Z -> Redo
        if chars == "z", flags == .command {
            if coordinator.canUndo {
                coordinator.undo()
                return true
            }
        } else if chars == "z", flags == [.command, .shift] {
            if coordinator.canRedo {
                coordinator.redo()
                return true
            }
        }

        return super.performKeyEquivalent(with: event)
    }

    override func keyDown(with event: NSEvent) {
        guard !isEditingTextInput else {
            super.keyDown(with: event)
            return
        }

        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let relevantFlags = flags.subtracting([.numericPad, .function])
        let keyCode = Int(event.keyCode)

        // ← / → frame step, ⇧← / ⇧→ 1s jump
        if keyCode == kVK_LeftArrow {
            if relevantFlags == .shift {
                coordinator.jumpSeconds(-1.0)
            } else if relevantFlags.isEmpty {
                coordinator.stepFrame(forward: false)
            } else {
                super.keyDown(with: event)
            }
            return
        }

        if keyCode == kVK_RightArrow {
            if relevantFlags == .shift {
                coordinator.jumpSeconds(1.0)
            } else if relevantFlags.isEmpty {
                coordinator.stepFrame(forward: true)
            } else {
                super.keyDown(with: event)
            }
            return
        }

        super.keyDown(with: event)
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        !coordinator.isExporting
    }

    func windowWillClose(_ notification: Notification) {
        coordinator.closeEditor()
    }
}
