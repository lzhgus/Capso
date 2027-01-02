// App/Sources/OCR/OCROverlayWindow.swift
import AppKit
import SwiftUI
import OCRKit

@MainActor
final class OCROverlayWindow: NSPanel {
    var onClose: (() -> Void)?
    var onTranslate: ((String, NSScreen?) -> Void)?
    private let document: OCRDocument
    private var tableTask: Task<Void, Never>?
    private var tableImage: CGImage?

    init(image: CGImage, regions: [TextRegion], anchorScreen: NSScreen? = nil, keepLineBreaks: Bool = false) {
        if #available(macOS 26, *), regions.contains(where: { !$0.isQRCode }) {
            tableImage = image
        }
        document = OCRDocument(regions: regions, keepLineBreaks: keepLineBreaks)
        // Pick the screen the capture came from, not the primary by default.
        // `NSWindow.center()` centers within the window's *current* screen,
        // which for a freshly-constructed window is the primary — so relying
        // on it means secondary-display captures always open on main.
        let screen = anchorScreen ?? NSScreen.main ?? NSScreen.screens.first!
        let size = NSSize(width: 900, height: 550)
        let visible = screen.visibleFrame
        let origin = NSPoint(
            x: visible.midX - size.width / 2,
            y: visible.midY - size.height / 2
        )

        super.init(
            contentRect: NSRect(origin: origin, size: size),
            styleMask: [.titled, .closable, .resizable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        // AppKit creates titled windows on the main screen, whatever the rect says.
        setFrameOrigin(origin)

        self.level = .floating
        self.title = String(localized: "Text Recognition")
        self.isMovableByWindowBackground = false
        self.minSize = NSSize(width: 700, height: 400)

        let view = OCROverlayView(
            image: image,
            regions: regions,
            document: document,
            onTranslate: { [weak self] text in self?.onTranslate?(text, self?.screen) },
            onCopyAll: { [weak self] in self?.copyAll() }
        )

        self.contentView = NSHostingView(rootView: view)
    }

    func show() {
        NSApp.activate(ignoringOtherApps: true)
        makeKeyAndOrderFront(nil)
        if #available(macOS 26, *), let image = tableImage {
            tableImage = nil
            tableTask = Task(priority: .utility) { [weak self] in
                guard let table = try? await OCRTable.recognize(in: image), !Task.isCancelled else { return }
                self?.document.table = table
            }
        }
    }

    private func copyAll() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(document.current.textView.string, forType: .string)
        close()
    }

    // The OCR panel alone leaves the app in accessory mode. Route these
    // commands to the editor even when there is no visible Edit menu.
    static func performEdit(_ key: String?, modifiers: NSEvent.ModifierFlags, in editor: NSTextView) -> Bool {
        guard modifiers == .command, !editor.hasMarkedText() else { return false }
        switch key {
        case "a": editor.selectAll(nil)
        case "x": editor.cut(nil)
        case "v": editor.paste(nil)
        default: return false
        }
        return true
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let draft = document.current
        let editor = draft.textView
        let modifiers = event.modifierFlags.intersection([.command, .control, .option, .shift])
        // Leave the find bar's field editor and marked text to AppKit.
        if let responder = firstResponder as? NSTextView, responder !== editor || responder.hasMarkedText() {
            return super.performKeyEquivalent(with: event)
        }
        let key = event.charactersIgnoringModifiers?.lowercased()
        if Self.performEdit(key, modifiers: modifiers, in: editor) { return true }
        switch (key, modifiers) {
        case ("c", .command):
            if let selected = draft.selectedText {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(selected, forType: .string)
            } else {
                copyAll()
            }
        case ("f", .command):
            let item = NSMenuItem()
            item.tag = NSTextFinder.Action.showFindInterface.rawValue
            editor.performTextFinderAction(item)
        case ("z", .command): editor.undoManager?.undo()
        case ("z", [.command, .shift]): editor.undoManager?.redo()
        default: return super.performKeyEquivalent(with: event)
        }
        return true
    }

    override func close() {
        tableTask?.cancel()
        tableTask = nil
        tableImage = nil
        contentView = nil
        onClose?()
        super.close()
    }
}
