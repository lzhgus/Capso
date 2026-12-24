// App/Sources/Preferences/PreferencesWindow.swift
import AppKit
import SwiftUI
import SharedKit

@MainActor
final class PreferencesWindow {
    private var window: NSWindow?
    private let interfaceLanguage = InterfaceLanguage()
    private let settings: AppSettings
    private let permissionManager: PermissionManager
    private let updateManager: UpdateManager?
    private let networkPolicy: NetworkPolicy

    init(
        settings: AppSettings,
        permissionManager: PermissionManager,
        updateManager: UpdateManager? = nil,
        networkPolicy: NetworkPolicy = .process
    ) {
        self.settings = settings
        self.permissionManager = permissionManager
        self.updateManager = updateManager
        self.networkPolicy = networkPolicy
    }

    func show(tab: PreferencesTab? = nil) {
        interfaceLanguage.refresh()
        if let window {
            window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            // Navigate to requested tab if window already exists.
            // Use a dedicated notification name (NOT .openScreenshotSettings)
            // to avoid recursing back through AppDelegate's observer.
            if let tab {
                NotificationCenter.default.post(name: .preferencesSwitchTab, object: tab)
            }
            return
        }

        let width: CGFloat
        if #available(macOS 26.0, *) {
            width = 724
        } else {
            width = 680
        }
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: width, height: 480),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.identifier = DockPresenceController.windowIdentifier
        window.title = String(localized: "Capso Settings")
        window.minSize = NSSize(width: width, height: 480)
        window.maxSize = NSSize(width: width, height: 480)
        window.isReleasedWhenClosed = false
        if #available(macOS 26.0, *) {
            // Lets the sidebar run the full height of the window, behind the traffic lights.
            window.styleMask.insert(.fullSizeContentView)
        }
        window.center()

        // Liquid Glass-inspired background
        let visualEffect = NSVisualEffectView()
        visualEffect.blendingMode = .behindWindow
        visualEffect.material = .sidebar
        visualEffect.state = .active
        window.contentView = visualEffect

        let viewModel = PreferencesViewModel(
            settings: settings,
            permissionManager: permissionManager,
            networkPolicy: networkPolicy
        )
        let hostingView = NSHostingView(rootView: PreferencesView(viewModel: viewModel, updateManager: updateManager, initialTab: tab)
            .environment(interfaceLanguage))
        if #available(macOS 26.0, *) {
            // Nested hosting views do not bridge toolbars by default. Bridging
            // lets the split-view toolbar reach the window, which is what makes
            // the glass sidebar wrap the traffic lights on macOS 26.
            hostingView.sceneBridgingOptions = [.toolbars, .title]
        }
        hostingView.translatesAutoresizingMaskIntoConstraints = false
        visualEffect.addSubview(hostingView)
        NSLayoutConstraint.activate([
            hostingView.topAnchor.constraint(equalTo: visualEffect.topAnchor),
            hostingView.bottomAnchor.constraint(equalTo: visualEffect.bottomAnchor),
            hostingView.leadingAnchor.constraint(equalTo: visualEffect.leadingAnchor),
            hostingView.trailingAnchor.constraint(equalTo: visualEffect.trailingAnchor),
        ])

        self.window = window
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }
}
