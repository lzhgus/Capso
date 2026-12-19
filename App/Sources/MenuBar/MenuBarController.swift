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
    private let historyCoordinator: HistoryCoordinator
    private let desktopIconsCover: DesktopIconsCover
    private let onShowPreferences: () -> Void

    init(settings: AppSettings, captureCoordinator: CaptureCoordinator, recordingCoordinator: RecordingCoordinator, ocrCoordinator: OCRCoordinator, translationCoordinator: TranslationCoordinator, historyCoordinator: HistoryCoordinator, desktopIconsCover: DesktopIconsCover, onShowPreferences: @escaping () -> Void) {
        self.settings = settings
        self.captureCoordinator = captureCoordinator
        self.recordingCoordinator = recordingCoordinator
        self.ocrCoordinator = ocrCoordinator
        self.translationCoordinator = translationCoordinator
        self.historyCoordinator = historyCoordinator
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
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if let button = statusItem?.button {
            button.image = NSImage(named: "MenuBarIcon")
            button.image?.size = NSSize(width: 18, height: 18)
            button.image?.isTemplate = true
        }
        menu = buildMenu()
        applyClickHandling()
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
        case .captureArea: captureArea()
        case .captureFullscreen: captureFullscreen()
        case .captureWindow: captureWindow()
        case .scrollingCapture: captureScrolling()
        case .selfTimer: captureSelfTimer()
        case .screenshotHistory: openHistory()
        case .preferences: openPreferences()
        }
    }

    private func buildMenu() -> NSMenu {
        let menu = NSMenu()
        menu.delegate = self

        let captureAllInOne = menuItem(String(localized: "All-in-One"), action: #selector(captureAllInOne))
        captureAllInOne.setShortcut(for: .captureAllInOne)
        menu.addItem(captureAllInOne)

        menu.addItem(.separator())

        let captureArea = menuItem(String(localized: "Capture Area"), action: #selector(captureArea))
        captureArea.setShortcut(for: .captureArea)
        menu.addItem(captureArea)

        let captureFullscreen = menuItem(String(localized: "Capture Fullscreen"), action: #selector(captureFullscreen))
        captureFullscreen.setShortcut(for: .captureFullscreen)
        menu.addItem(captureFullscreen)

        let captureWindow = menuItem(String(localized: "Capture Window"), action: #selector(captureWindow))
        captureWindow.setShortcut(for: .captureWindow)
        menu.addItem(captureWindow)

        let pinFromClipboard = menuItem(String(localized: "Pin from Clipboard"), action: #selector(pinFromClipboard))
        pinFromClipboard.setShortcut(for: .pinFromClipboard)
        pinFromClipboard.toolTip = String(localized: "Float copied images, text, colors, or files above other windows")
        menu.addItem(pinFromClipboard)
        let togglePins = menuItem(String(localized: "Hide All Pins"), action: #selector(togglePins))
        togglePins.setShortcut(for: .togglePins)
        menu.addItem(togglePins)
        menu.addItem(menuItem(String(localized: "Save All in Quick Access"), action: #selector(saveAllQuickAccess)))
        menu.addItem(menuItem(String(localized: "Close Quick Access"), action: #selector(closeAllQuickAccess)))
        menu.addItem(menuItem(String(localized: "Reopen Last Closed Screenshot"), action: #selector(reopenQuickAccess)))

        let editClipboardImage = menuItem(String(localized: "Edit Clipboard Image"), action: #selector(editClipboardImage))
        editClipboardImage.setShortcut(for: .editClipboardImage)
        editClipboardImage.toolTip = String(localized: "Open the image currently copied to the clipboard in Annotate")
        menu.addItem(editClipboardImage)

        let openImageFile = menuItem(String(localized: "Open Image..."), action: #selector(openImageFile), key: "o", modifiers: [.command])
        openImageFile.toolTip = String(localized: "Open an image file in Annotate")
        menu.addItem(openImageFile)
        menu.addItem(menuItem(String(localized: "Open Project..."), action: #selector(openProject)))

        menu.addItem(.separator())

        let captureText = menuItem(String(localized: "Capture Text (OCR)"), action: #selector(captureText))
        captureText.setShortcut(for: .captureText)
        menu.addItem(captureText)

        let captureAndTranslate = menuItem(String(localized: "Capture & Translate"), action: #selector(self.captureAndTranslate))
        captureAndTranslate.setShortcut(for: .captureAndTranslate)
        menu.addItem(captureAndTranslate)

        let translateSelectedText = menuItem(String(localized: "Translate Selected Text"), action: #selector(self.translateSelectedText))
        translateSelectedText.setShortcut(for: .translateSelectedText)
        menu.addItem(translateSelectedText)

        let translateTypedText = menuItem(String(localized: "Translate Typed Text"), action: #selector(self.translateTypedText))
        translateTypedText.setShortcut(for: .translateTypedText)
        menu.addItem(translateTypedText)

        let captureScrolling = menuItem(String(localized: "Scrolling Capture"), action: #selector(captureScrolling))
        captureScrolling.setShortcut(for: .captureScrolling)
        menu.addItem(captureScrolling)

        let selfTimer = selfTimerMenuItem()
        menu.addItem(selfTimer)

        menu.addItem(.separator())

        let recordArea = menuItem(String(localized: "Record Area"), action: #selector(recordArea))
        recordArea.setShortcut(for: .recordScreen)
        menu.addItem(recordArea)

        let recordFullscreen = menuItem(String(localized: "Record Full Screen"), action: #selector(recordFullscreen))
        recordFullscreen.setShortcut(for: .recordFullscreen)
        menu.addItem(recordFullscreen)

        menu.addItem(cameraPiPMenuItem())

        menu.addItem(.separator())

        let screenshotHistory = menuItem(String(localized: "Screenshot History..."), action: #selector(openHistory))
        screenshotHistory.setShortcut(for: .screenshotHistory)
        menu.addItem(screenshotHistory)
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
        submenu.addItem(fadeItem)

        let clickThroughItem = NSMenuItem(
            title: String(localized: "Click Through PiP"),
            action: #selector(toggleCameraPiPClickThrough),
            keyEquivalent: ""
        )
        clickThroughItem.target = self
        clickThroughItem.state = settings.cameraPiPClickThrough ? .on : .off
        submenu.addItem(clickThroughItem)

        item.submenu = submenu
        return item
    }

    private func refreshCameraPiPMenuItems(in menu: NSMenu) {
        for item in menu.items {
            if let submenu = item.submenu {
                refreshCameraPiPMenuItems(in: submenu)
            }
            switch item.action {
            case #selector(toggleCameraPiPFadeOnHover):
                item.state = settings.cameraPiPFadeOnHover ? .on : .off
            case #selector(toggleCameraPiPClickThrough):
                item.state = settings.cameraPiPClickThrough ? .on : .off
            default:
                break
            }
        }
    }

    @objc private func toggleCameraPiPFadeOnHover() {
        settings.cameraPiPFadeOnHover.toggle()
    }

    @objc private func toggleCameraPiPClickThrough() {
        settings.cameraPiPClickThrough.toggle()
    }

    /// Self-Timer menu row. Title is "Self-Timer" with the saved duration
    /// rendered in tertiary color as a trailing tag (e.g. "Self-Timer  5s").
    /// Refreshed in `menuWillOpen` so the tag stays in sync with Preferences.
    private func selfTimerMenuItem() -> NSMenuItem {
        let item = NSMenuItem(title: "", action: #selector(captureSelfTimer), keyEquivalent: "")
        item.target = self
        refreshSelfTimerTitle(item)
        item.setShortcut(for: .selfTimerCapture)
        return item
    }

    private func refreshSelfTimerTitle(_ item: NSMenuItem) {
        let label = String(localized: "Self-Timer")
        let duration = "\(settings.selfTimerDurationSeconds)s"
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

    @objc private func captureArea() {
        captureCoordinator.captureArea()
    }

    @objc private func captureAllInOne() {
        captureCoordinator.captureAllInOne()
    }

    @objc private func captureFullscreen() {
        captureCoordinator.captureFullscreen()
    }

    @objc private func captureWindow() {
        captureCoordinator.captureWindow()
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

    @objc private func captureSelfTimer() {
        captureCoordinator.captureAreaWithSelfTimer()
    }

    @objc private func recordArea() {
        recordingCoordinator.startRecordingFlow()
    }

    @objc private func recordFullscreen() {
        recordingCoordinator.startFullScreenRecordingFlow()
    }

    @objc private func openHistory() {
        historyCoordinator.showWindow()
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
        // Refresh shortcut display from KeyboardShortcuts in case user changed them
        for item in menu.items {
            switch item.action {
            case #selector(toggleDesktopIcons): item.state = desktopIconsCover.isHiddenManually ? .on : .off
            case #selector(togglePins):
                item.title = captureCoordinator.arePinsHidden
                    ? String(localized: "Show All Pins")
                    : String(localized: "Hide All Pins")
                item.isHidden = !captureCoordinator.hasPins
                item.setShortcut(for: .togglePins)
            case #selector(saveAllQuickAccess), #selector(closeAllQuickAccess):
                item.isHidden = !captureCoordinator.hasQuickAccess
            case #selector(reopenQuickAccess): item.isHidden = !captureCoordinator.canReopenQuickAccess
            case #selector(captureAllInOne): item.setShortcut(for: .captureAllInOne)
            case #selector(captureArea): item.setShortcut(for: .captureArea)
            case #selector(captureFullscreen): item.setShortcut(for: .captureFullscreen)
            case #selector(captureWindow): item.setShortcut(for: .captureWindow)
            case #selector(pinFromClipboard): item.setShortcut(for: .pinFromClipboard)
            case #selector(editClipboardImage): item.setShortcut(for: .editClipboardImage)
            case #selector(captureText): item.setShortcut(for: .captureText)
            case #selector(captureAndTranslate): item.setShortcut(for: .captureAndTranslate)
            case #selector(translateSelectedText): item.setShortcut(for: .translateSelectedText)
            case #selector(translateTypedText): item.setShortcut(for: .translateTypedText)
            case #selector(recordArea): item.setShortcut(for: .recordScreen)
            case #selector(recordFullscreen): item.setShortcut(for: .recordFullscreen)
            case #selector(captureScrolling): item.setShortcut(for: .captureScrolling)
            case #selector(captureSelfTimer):
                item.setShortcut(for: .selfTimerCapture)
                refreshSelfTimerTitle(item)
            case #selector(openHistory): item.setShortcut(for: .screenshotHistory)
            default: break
            }
        }
        refreshCameraPiPMenuItems(in: menu)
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
