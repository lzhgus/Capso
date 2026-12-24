// App/Sources/MenuBar/MenuBarController.swift
import AppKit
import SharedKit
import KeyboardShortcuts

extension Notification.Name {
    /// Posted when `AppSettings.showMenuBarIcon` changes so the menu bar can show/hide live.
    static let menuBarVisibilityChanged = Notification.Name("menuBarVisibilityChanged")
    /// Posted when the menu bar icon click actions change, so the status item
    /// can switch between the attached menu and the custom click handler.
    static let menuBarClickActionsChanged = Notification.Name("menuBarClickActionsChanged")
}

@MainActor
final class MenuBarController: NSObject {
    private static let statusBarIcon: NSImage? = {
        guard let image = NSImage(named: "MenuBarIcon")?.copy() as? NSImage else {
            return nil
        }
        image.size = NSSize(width: 18, height: 18)
        image.isTemplate = true
        return image
    }()

    private var statusItem: NSStatusItem?
    /// The status item's menu. While both clicks show the menu it stays
    /// attached to the status item, exactly as before click actions existed.
    /// Otherwise it is attached only while it is being shown, so clicks can
    /// run the action chosen in Settings > General instead.
    private var menu: NSMenu?
    private let settings: AppSettings
    private let captureCoordinator: CaptureCoordinator
    private let recordingCoordinator: RecordingCoordinator
    private let ocrCoordinator: OCRCoordinator
    private let translationCoordinator: TranslationCoordinator
    private let desktopIconsCover: DesktopIconsCover
    private let onShowPreferences: () -> Void

    init(settings: AppSettings, captureCoordinator: CaptureCoordinator, recordingCoordinator: RecordingCoordinator, ocrCoordinator: OCRCoordinator, translationCoordinator: TranslationCoordinator, desktopIconsCover: DesktopIconsCover, onShowPreferences: @escaping () -> Void) {
        self.settings = settings
        self.captureCoordinator = captureCoordinator
        self.recordingCoordinator = recordingCoordinator
        self.ocrCoordinator = ocrCoordinator
        self.translationCoordinator = translationCoordinator
        self.desktopIconsCover = desktopIconsCover
        self.onShowPreferences = onShowPreferences
        super.init()
        applyVisibility()
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleVisibilityChange),
            name: .menuBarVisibilityChanged,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(applyClickHandling),
            name: .menuBarClickActionsChanged,
            object: nil
        )
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    @objc private func handleVisibilityChange() {
        applyVisibility()
    }

    /// Installs or removes the status item based on `settings.showMenuBarIcon`.
    private func applyVisibility() {
        if settings.showMenuBarIcon {
            guard statusItem == nil else { return }
            setupStatusItem()
        } else {
            guard let item = statusItem else { return }
            NSStatusBar.system.removeStatusItem(item)
            statusItem = nil
            menu = nil
        }
    }

    private func setupStatusItem() {
        PerformanceSignpost.withInterval(.coldStart, name: "MenuBar.SetupStatusItem") {
            statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
            if let button = statusItem?.button {
                button.image = Self.statusBarIcon
            }
            // Populated lazily in `menuNeedsUpdate(_:)` on first open so cold
            // launch avoids eager UserDefaults + Carbon shortcut lookups.
            let menu = NSMenu()
            menu.delegate = self
            self.menu = menu
            applyClickHandling()
        }
    }

    /// Legacy `.screenshotHistory` is retired; coerce stored values to `.showMenu`
    /// while keeping decoding compatibility in `AppSettings`.
    static func normalizedClickAction(_ action: MenuBarClickAction) -> MenuBarClickAction {
        action == .screenshotHistory ? .showMenu : action
    }

    /// Keeps the menu attached to the status item while both clicks show it,
    /// so VoiceOver and Control-F8 keyboard navigation work as usual. Only
    /// when a click runs another action does the button handle clicks itself.
    @objc private func applyClickHandling() {
        guard let statusItem, let button = statusItem.button else { return }
        let left = Self.normalizedClickAction(settings.menuBarLeftClickAction)
        let right = Self.normalizedClickAction(settings.menuBarRightClickAction)
        let usesCustomClicks = MenuBarClickAction.needsCustomClickHandling(
            left: left,
            right: right
        )
        if usesCustomClicks {
            statusItem.menu = nil
            button.target = self
            button.action = #selector(statusItemClicked)
            button.sendAction(on: [.leftMouseDown, .rightMouseDown])
        } else {
            button.target = nil
            button.action = nil
            button.sendAction(on: [.leftMouseDown])
            statusItem.menu = menu
        }
    }

    /// Runs the action chosen for this click in Settings > General.
    @objc private func statusItemClicked() {
        let action = MenuBarClickAction.resolve(
            click: currentClick(),
            left: Self.normalizedClickAction(settings.menuBarLeftClickAction),
            right: Self.normalizedClickAction(settings.menuBarRightClickAction)
        )
        guard let action else { return }
        if action == .showMenu {
            showMenu()
        } else {
            // Wait for the click to finish: the button tracks the mouse in the
            // event-tracking run loop mode until mouse-up, so this runs once
            // the button is released rather than while it is still held.
            RunLoop.main.perform(inModes: [.default]) { [weak self] in
                MainActor.assumeIsolated {
                    self?.perform(action)
                }
            }
        }
    }

    /// Classifies the event that triggered the button. Only a left or right
    /// mouse-down in the status button's own window counts as a click; any
    /// other activation, such as VoiceOver pressing the button, is `.other`,
    /// so a stale event can never pick the wrong action.
    private func currentClick() -> MenuBarClick {
        guard let event = NSApp.currentEvent,
              event.type == .leftMouseDown || event.type == .rightMouseDown,
              event.window != nil,
              event.window === statusItem?.button?.window else {
            return .other
        }
        let modifiers = event.modifierFlags.union(NSEvent.modifierFlags)
        if modifiers.contains(.command) { return .commandClick }
        if modifiers.contains(.option) { return .optionClick }
        if event.type == .rightMouseDown || modifiers.contains(.control) { return .right }
        return .left
    }

    private func showMenu() {
        guard let statusItem, let menu else { return }
        // Attach the menu just for this click: performClick then shows it
        // below the icon with the usual highlight, like a regular status menu.
        statusItem.menu = menu
        statusItem.button?.performClick(nil)
        statusItem.menu = nil
    }

    private func perform(_ action: MenuBarClickAction) {
        switch Self.normalizedClickAction(action) {
        case .showMenu, .screenshotHistory: showMenu()
        case .allInOne: captureAllInOne()
        case .captureArea: captureCoordinator.captureArea()
        case .captureFullscreen: captureCoordinator.captureFullscreen()
        case .captureWindow: captureCoordinator.captureWindow()
        case .scrollingCapture: captureScrolling()
        case .selfTimer: captureSelfTimer()
        case .preferences: openPreferences()
        }
    }

    func buildMenu(defaults: UserDefaults = .standard) -> NSMenu {
        let menu = NSMenu()
        menu.delegate = self
        makeMenuContent().update(menu, defaults: defaults)
        return menu
    }

    private func makeMenuContent() -> MenuContent {
        MenuContent(
            target: self,
            settings: settings,
            hasPins: captureCoordinator.hasPins,
            pinsHidden: captureCoordinator.arePinsHidden,
            hasQuickAccess: captureCoordinator.hasQuickAccess,
            canReopen: captureCoordinator.canReopenQuickAccess,
            desktopIconsHidden: desktopIconsCover.isHiddenManually,
            cameraOverlayVisible: recordingCoordinator.isStandaloneCameraOverlayVisible
        )
    }

    @objc private func toggleCameraOverlay() {
        recordingCoordinator.toggleStandaloneCameraOverlay()
    }

    @objc private func captureAllInOne() {
        captureCoordinator.captureAllInOne()
    }

    @objc private func editClipboardImage() {
        captureCoordinator.editClipboardImage()
    }

    @objc private func openImageFile() {
        captureCoordinator.openImageFilesWithPanel()
    }

    @objc private func openVideoOrProject() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = RecordingCoordinator.supportedLocalVideoContentTypes + [.capsoProject]
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.treatsFilePackagesAsDirectories = false
        panel.allowsMultipleSelection = false
        SavePanelPresentation.presentOpenPanel(panel) { [weak self] urls in
            guard let self, let url = urls.first else { return }
            let (projects, videos) = ImageFileOpenRequest.partitionProjects(urls: [url])
            if let projectURL = projects.first {
                self.recordingCoordinator.openProjectBundle(at: projectURL)
            } else if !videos.isEmpty {
                self.recordingCoordinator.openVideoFiles(videos)
            }
        }
    }

    @objc private func translateText() {
        translationCoordinator.translateTypedText()
    }

    @objc private func captureScrolling() {
        captureCoordinator.captureScrolling()
    }

    @objc private func openSubtitleVideo() {
        captureCoordinator.openSubtitleVideo()
    }

    @objc private func captureSelfTimer() {
        captureCoordinator.captureAreaWithSelfTimer()
    }

    @objc private func recordArea() {
        recordingCoordinator.startRecordingFlow()
    }

    @objc private func openPreferences() {
        onShowPreferences()
    }

    @objc private func quitApp() {
        NSApp.terminate(nil)
    }

    @objc private func togglePins() {
        captureCoordinator.togglePinsVisibility()
    }

    @objc private func saveAllQuickAccess() {
        captureCoordinator.saveAllQuickAccess()
    }

    @objc private func closeAllQuickAccess() {
        captureCoordinator.closeAllQuickAccess()
    }

    @objc private func reopenQuickAccess() {
        captureCoordinator.reopenQuickAccess()
    }

    @objc private func toggleDesktopIcons() {
        desktopIconsCover.setHiddenManually(!desktopIconsCover.isHiddenManually)
    }
}

// MARK: - Rebuild flat 1-level menu from saved layout when it opens

extension MenuBarController: NSMenuDelegate {
    func menuNeedsUpdate(_ menu: NSMenu) {
        guard self.menu == nil || menu === self.menu else { return }
        makeMenuContent().update(menu)
    }

    @MainActor
    struct MenuContent {
        weak var target: AnyObject?
        let settings: AppSettings
        var hasPins = false
        var pinsHidden = false
        var hasQuickAccess = false
        var canReopen = false
        var desktopIconsHidden = false
        var cameraOverlayVisible = false

        func update(_ menu: NSMenu, defaults: UserDefaults = .standard) {
            menu.removeAllItems()

            for group in MenuBarGroup.allCases {
                let order = group.order(from: defaults.string(forKey: group.orderKey) ?? "")
                let hidden = group.layout.hidden(from: defaults.string(forKey: group.hiddenKey) ?? "")
                let items = order.filter { !hidden.contains($0) }.compactMap { makeItem($0) }
                guard !items.isEmpty else { continue }
                for item in items {
                    menu.addItem(item)
                }
                // Keep `.other` (Hide Desktop Icons) in the same Workspace section as Settings & Quit.
                if group != .other {
                    menu.addItem(.separator())
                }
            }

            menu.addItem(menuItem(String(localized: "Settings…"), action: #selector(MenuBarController.openPreferences), key: ","))
            menu.addItem(menuItem(String(localized: "Quit Capso"), action: #selector(MenuBarController.quitApp), key: "q"))
        }

        private func menuItem(_ title: String, action: Selector, key: String = "") -> NSMenuItem {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
            item.keyEquivalentModifierMask = key.isEmpty ? [] : [.command]
            item.target = target
            return item
        }

        private func makeItem(_ command: MenuBarItem) -> NSMenuItem? {
            func item(_ action: Selector, shortcut: KeyboardShortcuts.Name? = nil) -> NSMenuItem {
                let item = menuItem(command.localizedTitle, action: action)
                // Rebuilt on every open, so avoid registering a change observer per item.
                if let shortcut { item.setShortcut(KeyboardShortcuts.Shortcut(name: shortcut)) }
                return item
            }

            switch command {
            case .allInOne:
                return item(#selector(MenuBarController.captureAllInOne), shortcut: .captureAllInOne)
            case .translateText:
                return item(#selector(MenuBarController.translateText), shortcut: .translateTypedText)
            case .recordArea:
                return item(#selector(MenuBarController.recordArea), shortcut: .recordScreen)
            case .cameraPiP:
                let toggle = item(#selector(MenuBarController.toggleCameraOverlay))
                toggle.state = cameraOverlayVisible ? .on : .off
                toggle.toolTip = String(localized: "Show or hide the floating camera overlay")
                return toggle
            case .togglePins:
                guard hasPins else { return nil }
                let toggle = item(#selector(MenuBarController.togglePins), shortcut: .togglePins)
                if pinsHidden { toggle.title = String(localized: "Show All Pins") }
                return toggle
            case .saveAllQuickAccess:
                return hasQuickAccess ? item(#selector(MenuBarController.saveAllQuickAccess)) : nil
            case .closeAllQuickAccess:
                return hasQuickAccess ? item(#selector(MenuBarController.closeAllQuickAccess)) : nil
            case .reopenQuickAccess:
                return canReopen ? item(#selector(MenuBarController.reopenQuickAccess)) : nil
            case .editClipboardImage:
                let edit = item(#selector(MenuBarController.editClipboardImage), shortcut: .editClipboardImage)
                edit.toolTip = String(localized: "Open the image currently copied to the clipboard in Annotate")
                return edit
            case .openImageFile:
                let open = menuItem(command.localizedTitle, action: #selector(MenuBarController.openImageFile), key: "o")
                open.toolTip = String(localized: "Open an image file in Annotate")
                return open
            case .openVideoFile:
                let open = item(#selector(MenuBarController.openVideoOrProject))
                open.toolTip = String(localized: "Open a local video file in the video editor")
                return open
            case .stitchVideoSubtitles:
                return item(#selector(MenuBarController.openSubtitleVideo))
            case .hideDesktopIcons:
                let icons = item(#selector(MenuBarController.toggleDesktopIcons))
                icons.state = desktopIconsHidden ? .on : .off
                return icons
            }
        }
    }
}

// MARK: - Click action titles

extension MenuBarClickAction {
    /// Title shown in the Settings pickers; matches the menu item where there is one.
    var localizedTitle: String {
        switch self {
        case .showMenu, .screenshotHistory: return String(localized: "Show Menu")
        case .allInOne: return String(localized: "All-in-One")
        case .captureArea: return String(localized: "Capture Area")
        case .captureFullscreen: return String(localized: "Capture Fullscreen")
        case .captureWindow: return String(localized: "Capture Window")
        case .scrollingCapture: return String(localized: "Scrolling Capture")
        case .selfTimer: return String(localized: "Self-Timer")
        case .preferences: return String(localized: "Preferences")
        }
    }
}
