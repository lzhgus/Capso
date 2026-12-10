// App/Sources/History/HistoryWindow.swift
import AppKit
import Quartz
import SwiftUI

@MainActor
final class HistoryWindow {
    private var window: NSWindow?
    private let coordinator: HistoryCoordinator
    private let toolbarController: HistoryToolbarController
    private var observers: [NSObjectProtocol] = []

    /// The grid drops its selection when clicked outside a card or when the window leaves the front.
    static let clearSelectionRequested = Notification.Name("CapsoHistoryClearSelectionRequested")

    init(coordinator: HistoryCoordinator) {
        self.coordinator = coordinator
        let model = HistoryToolbarModel()
        model.tab = switch coordinator.currentFilter {
        case .screenshots: .screenshots
        case .recordings: .recordings
        case .all, .collections: .all
        }
        model.onTabChange = { [weak coordinator] tab in
            switch tab {
            case .all: coordinator?.setFilter(.all)
            case .screenshots: coordinator?.setFilter(.screenshots)
            case .recordings: coordinator?.setFilter(.recordings)
            }
        }
        toolbarController = HistoryToolbarController(model: model)
    }

    func show() {
        if let window {
            if window.isMiniaturized {
                window.deminiaturize(nil)
            }
            window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }

        let window = HistoryNSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 820, height: 580),
            styleMask: [.titled, .closable, .resizable, .miniaturizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.identifier = DockPresenceController.windowIdentifier
        window.title = String(localized: "History")
        window.titlebarAppearsTransparent = true
        window.toolbar = toolbarController.toolbar
        window.toolbarStyle = .unified
        window.onFind = { [weak toolbarController] in toolbarController?.focusSearch() }
        window.minSize = NSSize(width: 560, height: 400)
        window.isReleasedWhenClosed = false
        window.center()

        let hostingView = NSHostingView(rootView: HistoryView(
            coordinator: coordinator,
            toolbar: toolbarController.model
        ) { [weak window] urls in
            window?.toggleQuickLook(for: urls)
        })
        window.contentView = Self.makeBackground(content: hostingView)
        window.isOverCard = { [weak hostingView, weak model = toolbarController.model] point in
            guard let hostingView, let model else { return false }
            var location = hostingView.convert(point, from: nil)
            if !hostingView.isFlipped { location.y = hostingView.bounds.maxY - location.y }
            return model.cardFrames.contains { $0.contains(location) }
        }
        if #available(macOS 26.0, *) {
            // Let the glass show the desktop through the whole window. Not
            // quite clear: with a fully clear background the window server
            // reports no corner radius, so tools that trace the window's
            // edge (a focus border) draw square-ish corners that miss it.
            window.isOpaque = false
            window.backgroundColor = NSColor(white: 0, alpha: 0.001)
        }

        self.window = window
        watchLeavingFront(window)
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    /// Native Liquid Glass behind the whole window on macOS 26, the
    /// window material before.
    private static func makeBackground(content: NSView) -> NSView {
#if compiler(>=6.2)
        if #available(macOS 26.0, *) {
            let glass = NSGlassEffectView()
            glass.style = .regular
            glass.contentView = content
            return glass
        }
#endif
        let visualEffect = NSVisualEffectView()
        visualEffect.blendingMode = .behindWindow
        visualEffect.material = .sidebar
        visualEffect.state = .active
        content.translatesAutoresizingMaskIntoConstraints = false
        visualEffect.addSubview(content)
        NSLayoutConstraint.activate([
            content.topAnchor.constraint(equalTo: visualEffect.topAnchor),
            content.bottomAnchor.constraint(equalTo: visualEffect.bottomAnchor),
            content.leadingAnchor.constraint(equalTo: visualEffect.leadingAnchor),
            content.trailingAnchor.constraint(equalTo: visualEffect.trailingAnchor),
        ])
        return visualEffect
    }

    private func watchLeavingFront(_ window: NSWindow) {
        let center = NotificationCenter.default
        let post = { center.post(name: Self.clearSelectionRequested, object: nil) }
        observers = [
            center.addObserver(forName: NSWindow.willCloseNotification, object: window, queue: .main) { _ in post() },
            center.addObserver(forName: NSWindow.didMiniaturizeNotification, object: window, queue: .main) { _ in post() },
            // Another app came to the front, or Capso was hidden. Quick
            // Look and the delete confirmation are Capso's own, so they keep
            // the selection.
            center.addObserver(forName: NSApplication.didResignActiveNotification, object: nil, queue: .main) { _ in post() },
        ]
    }

    func toggle() {
        guard let window else {
            show()
            return
        }

        if window.isVisible, !window.isMiniaturized {
            window.orderOut(nil)
            NotificationCenter.default.post(name: Self.clearSelectionRequested, object: nil)
        } else {
            show()
        }
    }

#if DEBUG
    var isVisibleForTesting: Bool {
        window?.isVisible == true && window?.isMiniaturized == false
    }
#endif
}

/// Hosts Quick Look for the history grid: Space previews the selected captures.
private final class HistoryNSWindow: NSWindow, QLPreviewPanelDataSource {
    private var previewURLs: [URL] = []
    private var mouseDownLocation: NSPoint?
    /// ⌘F: jump to the toolbar search, as in Finder.
    var onFind: (() -> Void)?
    var isOverCard: ((NSPoint) -> Bool)?

    override func sendEvent(_ event: NSEvent) {
        let location = event.locationInWindow
        switch event.type {
        case .leftMouseDown:
            mouseDownLocation = location
            if location.y >= contentLayoutRect.maxY {
                NotificationCenter.default.post(name: HistoryWindow.clearSelectionRequested, object: nil)
            }
        case .leftMouseUp:
            if let start = mouseDownLocation, contentLayoutRect.contains(location),
               hypot(location.x - start.x, location.y - start.y) < 4,
               isOverCard?(location) == false {
                NotificationCenter.default.post(name: HistoryWindow.clearSelectionRequested, object: nil)
            }
            mouseDownLocation = nil
        case .leftMouseDragged:
            mouseDownLocation = nil
        default:
            break
        }
        super.sendEvent(event)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command,
           event.charactersIgnoringModifiers?.lowercased() == "f" {
            onFind?()
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    func toggleQuickLook(for urls: [URL]) {
        guard let panel = QLPreviewPanel.shared() else { return }
        if QLPreviewPanel.sharedPreviewPanelExists(), panel.isVisible {
            panel.orderOut(nil)
            return
        }
        guard !urls.isEmpty else { return }
        previewURLs = urls
        panel.makeKeyAndOrderFront(nil)
        panel.reloadData()
    }

    override func acceptsPreviewPanelControl(_ panel: QLPreviewPanel!) -> Bool { true }

    override func beginPreviewPanelControl(_ panel: QLPreviewPanel!) {
        // Older SDKs don't mark these callbacks main-actor, though AppKit calls them there.
        MainActor.assumeIsolated { panel.dataSource = self }
    }

    override func endPreviewPanelControl(_ panel: QLPreviewPanel!) {
        MainActor.assumeIsolated { panel.dataSource = nil }
    }

    nonisolated func numberOfPreviewItems(in panel: QLPreviewPanel!) -> Int {
        MainActor.assumeIsolated { previewURLs.count }
    }

    nonisolated func previewPanel(_ panel: QLPreviewPanel!, previewItemAt index: Int) -> (any QLPreviewItem)! {
        MainActor.assumeIsolated { previewURLs[index] as NSURL }
    }
}
