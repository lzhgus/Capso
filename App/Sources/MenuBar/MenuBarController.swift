// App/Sources/MenuBar/MenuBarController.swift
import AppKit
import Carbon.HIToolbox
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
    private weak var cameraPiPFadeItem: NSMenuItem?
    private weak var cameraPiPClickThroughItem: NSMenuItem?
    private weak var selfTimerItem: NSMenuItem?
    private var lastSelfTimerDuration: Int?
    private var cachedShortcutRawValues: [String: String?] = [:]
    private var shortcutDefaultsGeneration: UInt64 = 1
    private var syncedMenuShortcutGenerations: [ObjectIdentifier: UInt64] = [:]
    private nonisolated(unsafe) var shortcutDefaultsObserver: NSObjectProtocol?
    private nonisolated(unsafe) var inputSourceObserver: NSObjectProtocol?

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
        shortcutDefaultsObserver = NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            if Thread.isMainThread {
                MainActor.assumeIsolated {
                    self?.shortcutDefaultsGeneration &+= 1
                }
            } else {
                Task { @MainActor [weak self] in
                    self?.shortcutDefaultsGeneration &+= 1
                }
            }
        }
        inputSourceObserver = DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name(kTISNotifySelectedKeyboardInputSourceChanged as String),
            object: nil,
            queue: nil
        ) { [weak self] _ in
            if Thread.isMainThread {
                MainActor.assumeIsolated {
                    self?.invalidateShortcutGlyphCache()
                }
            } else {
                Task { @MainActor [weak self] in
                    self?.invalidateShortcutGlyphCache()
                }
            }
        }
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
        if let shortcutDefaultsObserver {
            NotificationCenter.default.removeObserver(shortcutDefaultsObserver)
        }
        if let inputSourceObserver {
            DistributedNotificationCenter.default().removeObserver(inputSourceObserver)
        }
    }

    private func invalidateShortcutGlyphCache() {
        cachedShortcutRawValues.removeAll(keepingCapacity: true)
        shortcutDefaultsGeneration &+= 1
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
            syncedMenuShortcutGenerations.removeAll(keepingCapacity: true)
            cachedShortcutRawValues.removeAll(keepingCapacity: true)
        }
    }

    private func setupStatusItem() {
        PerformanceSignpost.withInterval(.coldStart, name: "MenuBar.SetupStatusItem") {
            statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
            if let button = statusItem?.button {
                button.image = Self.statusBarIcon
            }
            menu = buildMenu()
            applyClickHandling()
        }
    }

    /// Keeps the menu attached to the status item while both clicks show it,
    /// so VoiceOver and Control-F8 keyboard navigation work as usual. Only
    /// when a click runs another action does the button handle clicks itself.
    @objc private func applyClickHandling() {
        guard let statusItem, let button = statusItem.button else { return }
        let usesCustomClicks = MenuBarClickAction.needsCustomClickHandling(
            left: settings.menuBarLeftClickAction,
            right: settings.menuBarRightClickAction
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
            left: settings.menuBarLeftClickAction,
            right: settings.menuBarRightClickAction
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
        switch action {
        case .showMenu: showMenu()
        case .allInOne: captureAllInOne()
        case .captureArea: captureCoordinator.captureArea()
        case .captureFullscreen: captureCoordinator.captureFullscreen()
        case .captureWindow: captureCoordinator.captureWindow()
        case .scrollingCapture: captureScrolling()
        case .selfTimer: captureSelfTimer()
        case .screenshotHistory: showMenu()
        case .preferences: openPreferences()
        }
    }

    func buildMenu() -> NSMenu {
        // Shortcut key equivalents and dynamic Self-Timer attributed titles are
        // populated lazily in `menuWillOpen(_:)` (wired on the root menu and each
        // submenu), avoiding 12 eager UserDefaults + JSON + Carbon keyboard-layout
        // lookups during cold launch.
        cachedShortcutRawValues.removeAll(keepingCapacity: true)
        let menu = NSMenu()
        menu.delegate = self
        syncedMenuShortcutGenerations.removeValue(forKey: ObjectIdentifier(menu))

        let captureAllInOne = menuItem(String(localized: "Smart Screenshot"), action: #selector(captureAllInOne))
        menu.addItem(captureAllInOne)

        let recordArea = menuItem(String(localized: "Smart Recording"), action: #selector(recordArea))
        menu.addItem(recordArea)

        let moreItem = NSMenuItem(title: String(localized: "More Capture Tools"), action: nil, keyEquivalent: "")
        let more = NSMenu()
        more.delegate = self
        syncedMenuShortcutGenerations.removeValue(forKey: ObjectIdentifier(more))
        moreItem.submenu = more
        menu.addItem(moreItem)

        let captureText = menuItem(String(localized: "Capture Text (OCR)"), action: #selector(captureText))
        more.addItem(captureText)

        let captureAndTranslate = menuItem(String(localized: "Capture & Translate"), action: #selector(self.captureAndTranslate))
        more.addItem(captureAndTranslate)

        let translateSelectedText = menuItem(String(localized: "Translate Selected Text"), action: #selector(self.translateSelectedText))
        more.addItem(translateSelectedText)

        let translateTypedText = menuItem(String(localized: "Translate Typed Text"), action: #selector(self.translateTypedText))
        more.addItem(translateTypedText)

        more.addItem(.separator())

        let captureScrolling = menuItem(String(localized: "Scrolling Capture"), action: #selector(captureScrolling))
        more.addItem(captureScrolling)

        let subtitles = NSMenuItem(title: String(localized: "Subtitle Capture"), action: nil, keyEquivalent: "")
        let sources = NSMenu()
        sources.delegate = self
        syncedMenuShortcutGenerations.removeValue(forKey: ObjectIdentifier(sources))
        let area = menuItem(String(localized: "Select Video Area…"), action: #selector(captureSubtitles))
        sources.addItem(area)
        sources.addItem(menuItem(String(localized: "Open Video…"), action: #selector(openSubtitleVideo)))
        subtitles.submenu = sources
        more.addItem(subtitles)

        let selfTimer = selfTimerMenuItem()
        more.addItem(selfTimer)

        menu.addItem(.separator())

        let pinFromClipboard = menuItem(String(localized: "Pin from Clipboard"), action: #selector(pinFromClipboard))
        pinFromClipboard.toolTip = String(localized: "Float copied images, text, colors, or files above other windows")
        menu.addItem(pinFromClipboard)
        let togglePins = menuItem(String(localized: "Hide All Pins"), action: #selector(togglePins))
        menu.addItem(togglePins)
        menu.addItem(menuItem(String(localized: "Save All Screenshots in Quick Access"), action: #selector(saveAllQuickAccess)))
        menu.addItem(menuItem(String(localized: "Close All Screenshot Previews"), action: #selector(closeAllQuickAccess)))
        menu.addItem(menuItem(String(localized: "Reopen Last Closed Screenshot"), action: #selector(reopenQuickAccess)))

        let editClipboardImage = menuItem(String(localized: "Edit Clipboard Image"), action: #selector(editClipboardImage))
        editClipboardImage.toolTip = String(localized: "Open the image currently copied to the clipboard in Annotate")
        menu.addItem(editClipboardImage)

        let openImageFile = menuItem(String(localized: "Open Image..."), action: #selector(openImageFile), key: "o", modifiers: [.command])
        openImageFile.toolTip = String(localized: "Open an image file in Annotate")
        menu.addItem(openImageFile)
        menu.addItem(menuItem(String(localized: "Open Project..."), action: #selector(openProject)))

        let openVideoFile = menuItem(String(localized: "Open Video..."), action: #selector(openVideoFile))
        openVideoFile.toolTip = String(localized: "Open a local video file in the video editor")
        menu.addItem(openVideoFile)

        menu.addItem(.separator())

        menu.addItem(cameraPiPMenuItem())

        menu.addItem(.separator())

        menu.addItem(menuItem(String(localized: "Hide Desktop Icons"), action: #selector(toggleDesktopIcons)))
        menu.addItem(.separator())

        menu.addItem(menuItem(String(localized: "Preferences..."), action: #selector(openPreferences), key: ",", modifiers: [.command]))
        menu.addItem(menuItem(String(localized: "About Capso"), action: #selector(openAbout)))
        menu.addItem(.separator())
        menu.addItem(menuItem(String(localized: "Quit Capso"), action: #selector(quitApp), key: "q", modifiers: [.command]))

        return menu
    }

    private func menuItem(_ title: String, action: Selector?, key: String = "", modifiers: NSEvent.ModifierFlags = []) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
        item.keyEquivalentModifierMask = modifiers
        item.target = self
        return item
    }

    /// Submenu for camera PiP interaction options (fade / click-through).
    /// Kept in the status-item menu so users can disable click-through without opening Preferences
    /// (click-through blocks dragging the PiP while active).
    private func cameraPiPMenuItem() -> NSMenuItem {
        let item = NSMenuItem(title: String(localized: "Camera PiP"), action: nil, keyEquivalent: "")
        let submenu = NSMenu()

        let fadeItem = NSMenuItem(
            title: String(localized: "Fade on Hover"),
            action: #selector(toggleCameraPiPFadeOnHover),
            keyEquivalent: ""
        )
        fadeItem.target = self
        fadeItem.state = settings.cameraPiPFadeOnHover ? .on : .off
        cameraPiPFadeItem = fadeItem
        submenu.addItem(fadeItem)

        let clickThroughItem = NSMenuItem(
            title: String(localized: "Click Through PiP"),
            action: #selector(toggleCameraPiPClickThrough),
            keyEquivalent: ""
        )
        clickThroughItem.target = self
        clickThroughItem.state = settings.cameraPiPClickThrough ? .on : .off
        cameraPiPClickThroughItem = clickThroughItem
        submenu.addItem(clickThroughItem)

        item.submenu = submenu
        return item
    }

    private func refreshCameraPiPMenuItems() {
        cameraPiPFadeItem?.state = settings.cameraPiPFadeOnHover ? .on : .off
        cameraPiPClickThroughItem?.state = settings.cameraPiPClickThrough ? .on : .off
    }

    @objc private func toggleCameraPiPFadeOnHover() {
        settings.cameraPiPFadeOnHover.toggle()
    }

    @objc private func toggleCameraPiPClickThrough() {
        settings.cameraPiPClickThrough.toggle()
    }

    /// Self-Timer menu row. Title is "Self-Timer" with the saved duration
    /// rendered in tertiary color as a trailing tag (e.g. "Self-Timer  5s").
    /// Styled lazily in `menuWillOpen` so cold launch avoids font/attributed-string work.
    private func selfTimerMenuItem() -> NSMenuItem {
        let item = NSMenuItem(title: String(localized: "Self-Timer"), action: #selector(captureSelfTimer), keyEquivalent: "")
        item.target = self
        selfTimerItem = item
        lastSelfTimerDuration = nil
        return item
    }

    private func refreshSelfTimerTitle(_ item: NSMenuItem) {
        let seconds = settings.selfTimerDurationSeconds
        if item === selfTimerItem, lastSelfTimerDuration == seconds, item.attributedTitle != nil {
            return
        }
        if item === selfTimerItem {
            lastSelfTimerDuration = seconds
        }
        let label = String(localized: "Self-Timer")
        let duration = "\(seconds)s"
        let attributed = NSMutableAttributedString(
            string: label,
            attributes: [.font: NSFont.safeMenuFont(ofSize: 0)]
        )
        attributed.append(NSAttributedString(
            string: "   \(duration)",
            attributes: [
                .font: NSFont.safeMenuFont(ofSize: 0),
                .foregroundColor: NSColor.tertiaryLabelColor,
            ]
        ))
        item.attributedTitle = attributed
    }

    /// Refreshes a menu item's keyEquivalent only when its underlying
    /// `KeyboardShortcuts` UserDefaults entry actually changed (avoids repeated
    /// JSON decodes on every menu open).
    private func syncShortcutIfChanged(for name: KeyboardShortcuts.Name, on item: NSMenuItem) {
        let key = "KeyboardShortcuts_\(name.rawValue)"
        let raw = UserDefaults.standard.string(forKey: key)
        if let cached = cachedShortcutRawValues[key], cached == raw, item.menu === menu || !item.keyEquivalent.isEmpty || raw == nil {
            return
        }
        cachedShortcutRawValues[key] = raw
        item.setShortcut(for: name)
    }

    @objc private func captureAllInOne() {
        captureCoordinator.captureAllInOne()
    }

    @objc private func pinFromClipboard() {
        captureCoordinator.pinFromClipboard()
    }

    @objc private func editClipboardImage() {
        captureCoordinator.editClipboardImage()
    }

    @objc private func openImageFile() {
        captureCoordinator.openImageFilesWithPanel()
    }

    @objc private func openVideoFile() {
        recordingCoordinator.openVideoFileWithPanel()
    }

    @objc private func openProject() {
        recordingCoordinator.openProjectBundleWithPanel()
    }
    @objc private func captureText() {
        ocrCoordinator.startInstantOCR()
    }

    @objc private func captureAndTranslate() {
        translationCoordinator.startCaptureAndTranslate()
    }

    @objc private func translateSelectedText() {
        translationCoordinator.translateSelectedText()
    }

    @objc private func translateTypedText() {
        translationCoordinator.translateTypedText()
    }

    @objc private func captureScrolling() {
        captureCoordinator.captureScrolling()
    }

    @objc private func captureSubtitles() {
        captureCoordinator.captureSubtitles()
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

    @objc private func openAbout() {
        NSApp.activate()
        NSApp.orderFrontStandardAboutPanel(nil)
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

// MARK: - Update shortcut display when menu opens

extension MenuBarController: NSMenuDelegate {
    func menuWillOpen(_ menu: NSMenu) {
        let menuID = ObjectIdentifier(menu)
        let shouldSyncShortcuts = syncedMenuShortcutGenerations[menuID] != shortcutDefaultsGeneration

        // Refresh shortcut display only when stored shortcuts changed, and update
        // dynamic state in O(items in this menu) without recursive submenu traversal.
        for item in menu.items {
            switch item.action {
            case #selector(toggleDesktopIcons): item.state = desktopIconsCover.isHiddenManually ? .on : .off
            case #selector(togglePins):
                item.title = captureCoordinator.arePinsHidden
                    ? String(localized: "Show All Pins")
                    : String(localized: "Hide All Pins")
                item.isHidden = !captureCoordinator.hasPins
                if shouldSyncShortcuts { syncShortcutIfChanged(for: .togglePins, on: item) }
            case #selector(saveAllQuickAccess), #selector(closeAllQuickAccess):
                item.isHidden = !captureCoordinator.hasQuickAccess
            case #selector(reopenQuickAccess): item.isHidden = !captureCoordinator.canReopenQuickAccess
            case #selector(captureAllInOne): if shouldSyncShortcuts { syncShortcutIfChanged(for: .captureAllInOne, on: item) }
            case #selector(pinFromClipboard): if shouldSyncShortcuts { syncShortcutIfChanged(for: .pinFromClipboard, on: item) }
            case #selector(editClipboardImage): if shouldSyncShortcuts { syncShortcutIfChanged(for: .editClipboardImage, on: item) }
            case #selector(captureText): if shouldSyncShortcuts { syncShortcutIfChanged(for: .captureText, on: item) }
            case #selector(captureAndTranslate): if shouldSyncShortcuts { syncShortcutIfChanged(for: .captureAndTranslate, on: item) }
            case #selector(translateSelectedText): if shouldSyncShortcuts { syncShortcutIfChanged(for: .translateSelectedText, on: item) }
            case #selector(translateTypedText): if shouldSyncShortcuts { syncShortcutIfChanged(for: .translateTypedText, on: item) }
            case #selector(recordArea): if shouldSyncShortcuts { syncShortcutIfChanged(for: .recordScreen, on: item) }
            case #selector(captureSubtitles): if shouldSyncShortcuts { syncShortcutIfChanged(for: .captureSubtitles, on: item) }
            case #selector(captureScrolling): if shouldSyncShortcuts { syncShortcutIfChanged(for: .captureScrolling, on: item) }
            case #selector(captureSelfTimer):
                if shouldSyncShortcuts { syncShortcutIfChanged(for: .selfTimerCapture, on: item) }
                refreshSelfTimerTitle(item)
            default: break
            }
        }
        if shouldSyncShortcuts {
            syncedMenuShortcutGenerations[menuID] = shortcutDefaultsGeneration
        }
        if menu === self.menu {
            refreshCameraPiPMenuItems()
        }
    }
}

// MARK: - Click action titles

extension MenuBarClickAction {
    /// Title shown in the Settings pickers; matches the menu item where there is one.
    var localizedTitle: String {
        switch self {
        case .showMenu: return String(localized: "Show Menu")
        case .allInOne: return String(localized: "All-in-One")
        case .captureArea: return String(localized: "Capture Area")
        case .captureFullscreen: return String(localized: "Capture Fullscreen")
        case .captureWindow: return String(localized: "Capture Window")
        case .scrollingCapture: return String(localized: "Scrolling Capture")
        case .selfTimer: return String(localized: "Self-Timer")
        case .screenshotHistory: return String(localized: "Screenshot History")
        case .preferences: return String(localized: "Preferences")
        }
    }
}
