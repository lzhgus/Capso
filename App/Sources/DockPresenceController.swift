import AppKit

/// Shows Capso in the Dock and the Cmd+Tab switcher while an editor-style
/// window (Annotate, Settings, the recording editor) is
/// open, and returns to a menu-bar-only app once the last one closes.
///
/// Windows opt in by setting `identifier` to `windowIdentifier`, so auxiliary
/// panels such as the color picker, OCR overlay, or Quick Access never count.
@MainActor
final class DockPresenceController {
    static let windowIdentifier = NSUserInterfaceItemIdentifier("com.capso.dockPresence")

    nonisolated(unsafe) private var defaultObservers: [NSObjectProtocol] = []
    nonisolated(unsafe) private var workspaceObservers: [NSObjectProtocol] = []
    private var updateScheduled = false
    private let isAppActive: @MainActor () -> Bool
    private let setActivationPolicy: @MainActor (NSApplication.ActivationPolicy) -> Void
    private let activateApp: @MainActor () -> Void
    private let isOtherAppFullScreenProvider: @MainActor (NSScreen) -> Bool

    init(
        isAppActive: @escaping @MainActor () -> Bool = { NSApp.isActive },
        setActivationPolicy: @escaping @MainActor (NSApplication.ActivationPolicy) -> Void = { _ = NSApp.setActivationPolicy($0) },
        activateApp: @escaping @MainActor () -> Void = { NSApp.activate(ignoringOtherApps: true) },
        isOtherAppFullScreen: @escaping @MainActor (NSScreen) -> Bool = { DockPresenceController.isOtherAppFullScreen(on: $0) }
    ) {
        self.isAppActive = isAppActive
        self.setActivationPolicy = setActivationPolicy
        self.activateApp = activateApp
        self.isOtherAppFullScreenProvider = isOtherAppFullScreen
        let windowNotifications: [Notification.Name] = [
            NSWindow.didBecomeKeyNotification,
            NSWindow.willCloseNotification,
            NSWindow.didChangeOcclusionStateNotification,
            NSWindow.didMiniaturizeNotification,
            NSWindow.didDeminiaturizeNotification,
        ]
        for name in windowNotifications {
            defaultObservers.append(NotificationCenter.default.addObserver(
                forName: name,
                object: nil,
                queue: .main
            ) { [weak self] notification in
                let window = notification.object as? NSWindow
                MainActor.assumeIsolated {
                    guard Self.shouldScheduleUpdate(for: window) else { return }
                    self?.scheduleUpdate()
                }
            })
        }
        defaultObservers.append(NotificationCenter.default.addObserver(
            forName: NSApplication.didUnhideNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.scheduleUpdate()
            }
        })
        workspaceObservers.append(NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.activeSpaceDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                Self.invalidateFullScreenCache()
                self?.scheduleUpdate()
            }
        })
    }

    deinit {
        for observer in defaultObservers {
            NotificationCenter.default.removeObserver(observer)
        }
        for observer in workspaceObservers {
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
        }
    }

    /// Ignore window-scoped notifications emitted by untagged auxiliary panels
    /// (Quick Access, toast, overlays, color picker) since they cannot affect
    /// Dock presence or active-Space policy.
    static func shouldScheduleUpdate(for window: NSWindow?) -> Bool {
        guard let window else { return true }
        return window.identifier == windowIdentifier
    }

    /// Where the tagged windows sit relative to the Space the user is on.
    enum ActiveSpace {
        case normal
        /// Another app's full-screen Space. Menus of a `.regular` app open
        /// off screen there, so pop-up buttons look dead.
        case otherAppFullScreen
        /// No tagged window is on the active Space.
        case elsewhere
    }

    /// Miniaturized windows still count: their Dock tile is the only way back.
    static func shouldShowInDock(windows: [NSWindow]) -> Bool {
        windows.contains { window in
            window.identifier == windowIdentifier
                && (window.isVisible || window.isMiniaturized)
        }
    }

    /// Coalesce to the next run-loop turn: `willCloseNotification` fires
    /// while the window still reports `isVisible == true`.
    private func scheduleUpdate() {
        guard !updateScheduled else { return }
        updateScheduled = true
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                self.updateScheduled = false
                self.applyPolicy()
            }
        }
    }

    /// Evaluates Dock policy lazily so `resolveActiveSpace` (and its
    /// `CGWindowListCopyWindowInfo` query) is skipped whenever the app is
    /// hidden or has no tagged Dock-eligible window.
    static func policy(
        windows: [NSWindow],
        appIsHidden: Bool,
        current: NSApplication.ActivationPolicy,
        resolveActiveSpace: () -> ActiveSpace
    ) -> NSApplication.ActivationPolicy {
        // Hiding the app orders every window out; keep the Dock tile so the
        // user can bring the hidden editor back.
        if appIsHidden { return current }
        guard shouldShowInDock(windows: windows) else { return .accessory }
        switch resolveActiveSpace() {
        case .normal: return .regular
        case .otherAppFullScreen: return .accessory
        // Activating as `.regular` from another Space would pull the user
        // back to the editor's Space.
        case .elsewhere: return current
        }
    }

    static func activeSpace(
        of windows: [NSWindow],
        isOtherAppFullScreen: (NSScreen) -> Bool = { DockPresenceController.isOtherAppFullScreen(on: $0) }
    ) -> ActiveSpace {
        var activeVisibleScreen: NSScreen?
        for window in windows where window.identifier == windowIdentifier {
            if window.isMiniaturized { return .normal }
            if activeVisibleScreen == nil, window.isVisible, window.isOnActiveSpace {
                activeVisibleScreen = window.screen
            }
        }
        guard let screen = activeVisibleScreen else {
            return .elsewhere
        }
        return isOtherAppFullScreen(screen) ? .otherAppFullScreen : .normal
    }

    private struct FullScreenCacheEntry {
        let isFullScreen: Bool
        let expiresAt: TimeInterval
    }
    private static var fullScreenCache: [CGDirectDisplayID: FullScreenCacheEntry] = [:]
    private static let fullScreenCacheTTL: TimeInterval = 0.12

    private static func invalidateFullScreenCache() {
        fullScreenCache.removeAll(keepingCapacity: true)
    }

    /// ponytail: a full-screen Space shows exactly one window covering the
    /// whole display, menu bar strip included; a desktop window rarely does.
    /// A false positive only hides the Dock tile. Swap in a Space-type API if
    /// AppKit ever ships one.
    private static func isOtherAppFullScreen(on screen: NSScreen) -> Bool {
        let displayID = screen.displayID
        let now = ProcessInfo.processInfo.systemUptime
        if let cached = fullScreenCache[displayID], now < cached.expiresAt {
            return cached.isFullScreen
        }
        let display = CGDisplayBounds(displayID)
        let pid = ProcessInfo.processInfo.processIdentifier
        let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
            as? [[String: Any]] ?? []
        let result = windows.contains { info in
            guard (info[kCGWindowLayer as String] as? Int) == 0,
                  (info[kCGWindowOwnerPID as String] as? pid_t) != pid,
                  let boundsInfo = info[kCGWindowBounds as String],
                  let bounds = CGRect(dictionaryRepresentation: boundsInfo as! CFDictionary) else { return false }
            return bounds.contains(display)
        }
        fullScreenCache[displayID] = FullScreenCacheEntry(
            isFullScreen: result,
            expiresAt: now + fullScreenCacheTTL
        )
        return result
    }

    /// Only re-activate on an `.accessory` -> `.regular` switch if Capso is
    /// already actively presenting or focusing a tagged window. Background
    /// transitions (such as leaving another app's full-screen Space or
    /// occlusion changes) must restore the Dock tile without stealing focus
    /// from the user's active app.
    static func shouldActivateOnPolicyTransition(
        from current: NSApplication.ActivationPolicy,
        to policy: NSApplication.ActivationPolicy,
        windows: [NSWindow],
        appIsActive: Bool
    ) -> Bool {
        guard current != policy, policy == .regular else { return false }
        if appIsActive { return true }
        return windows.contains { $0.identifier == windowIdentifier && $0.isKeyWindow }
    }

    private func applyPolicy() {
        let current = NSApp.activationPolicy()
        let windows = NSApp.windows
        let fullScreenCheck = isOtherAppFullScreenProvider
        let policy = Self.policy(
            windows: windows,
            appIsHidden: NSApp.isHidden,
            current: current,
            resolveActiveSpace: {
                Self.activeSpace(of: windows, isOtherAppFullScreen: fullScreenCheck)
            }
        )
        guard current != policy else { return }
        // Sample pre-transition state before switching policies: macOS
        // `.accessory -> .regular` transitions can transiently drop
        // `NSApp.isActive` / `isKeyWindow`.
        let shouldActivate = Self.shouldActivateOnPolicyTransition(
            from: current,
            to: policy,
            windows: windows,
            appIsActive: isAppActive()
        )
        setActivationPolicy(policy)
        // Switching to `.regular` does not always keep the app forward when
        // Capso is already actively presenting a window.
        if shouldActivate {
            activateApp()
        }
    }
}
