// App/Sources/AppDelegate.swift
import AppKit
import SharedKit
import ShareKit
import class RecordingKit.RecordingQuit
import KeyboardShortcuts
import Sparkle

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    /// Static reference to the live AppDelegate. Use this instead of
    /// `NSApp.delegate as? AppDelegate`, which fails under SwiftUI's
    /// `@NSApplicationDelegateAdaptor` proxy wrapping.
    static private(set) var shared: AppDelegate?

    private var menuBarController: MenuBarController?
    let settings = AppSettings()
    let permissionManager = PermissionManager()
    private(set) var captureCoordinator: CaptureCoordinator?
    private(set) var recordingCoordinator: RecordingCoordinator?
    let desktopIconsCover = DesktopIconsCover()
    private(set) var ocrCoordinator: OCRCoordinator?
    private(set) var translationCoordinator: TranslationCoordinator?
    private(set) var historyCoordinator: HistoryCoordinator?
    private(set) var shareCoordinator: ShareCoordinator?
    private(set) var agentService: AgentService?
    private var preferencesWindow: PreferencesWindow?
    private var dockPresenceController: DockPresenceController?
    private var automationURLRequestBuffer = AutomationURLRequestBuffer()
    private var imageFileOpenBuffer = ImageFileOpenBuffer()
    private var pdfFileOpenBuffer = ImageFileOpenBuffer()
    private var projectFileOpenBuffer = ImageFileOpenBuffer()
    let networkPolicy: NetworkPolicy = .process
    /// Sparkle update coordinator used by preferences and manual update checks.
    let updateManager = UpdateManager(isOffline: NetworkPolicy.process.isOffline)

    private let recordingQuit = RecordingQuit()

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if recordingQuit.waiting { return .terminateLater }
        let requestedBySystem = RecordingQuit.isSystemQuit(NSAppleEventManager.shared().currentAppleEvent)
        let user = recordingCoordinator
        guard Self.confirmTermination(recording: user, system: requestedBySystem, windows: sender.windows) else {
            return .terminateCancel
        }
        let system = requestedBySystem || user?.systemQuitRequested == true
        let active = user?.recorder.state.isActive == true
        let agents = agentService?.recordings
        let history = historyCoordinator
        let stopping = active || user?.finishingRecording == true
        guard stopping || agents?.isBusy == true || history?.savingHistoryEdits == true else { return .terminateNow }

        let edits = history?.finishHistoryEdits()
        user?.prepareForQuit()
        let limit: Duration = system ? .seconds(5) : .seconds(10)
        let end = ContinuousClock.now.advanced(by: limit)
        recordingQuit.wait(limit: system || stopping ? limit : nil, save: {
            guard await edits?.value ?? true else { return false }
            if let agents, agents.isBusy {
                let remaining = system ? max(.zero, ContinuousClock.now.duration(to: end)) : limit
                await agents.stopAndWait(.quit, timeout: remaining)
            }
            await user?.finishForQuit()
            return true
        }, reply: { saved in
            if !saved { user?.cancelQuit() }
            sender.reply(toApplicationShouldTerminate: saved)
        })
        return .terminateLater
    }

    static func confirmTermination(recording: RecordingCoordinator?, system: Bool, windows: [NSWindow]) -> Bool {
        func askEditors() -> Bool {
            let editors = windows.compactMap { $0 as? RecordingEditorWindow }
                .filter { $0.coordinator.blurFollow.progress != nil }
            // canCloseEditor temporarily disarms queued exports during its nested modal loop.
            let pending = editors.map { window in
                let session = window.coordinator.blurFollow
                return (session, session.request, session.exportPrompt)
            }
            guard editors.allSatisfy({ recording?.confirmEditorQuit($0) ?? $0.canCloseEditor() }) else {
                if !system && recording?.systemQuitRequested != true {
                    for (session, request, prompt) in pending
                        where session.request == request && session.progress != nil && session.exportPrompt == nil {
                        session.exportPrompt = prompt
                    }
                }
                return false
            }
            for editor in editors { editor.coordinator.blurFollow.reset() }
            return true
        }
        return recording?.confirmQuitIfNeeded(system: system, askEditors: askEditors) ?? askEditors()
    }

    func applicationWillTerminate(_ notification: Notification) {
        agentService?.stop()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // A hosted unit-test bundle only needs the AppKit run loop. Avoid
        // registering global shortcuts, touching real settings, or starting
        // coordinators in the separate test-host process.
        if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil {
            return
        }

        Task.detached(priority: .utility) {
            UploadStaging.removeAbandoned()
            CloudAccess.cleanLocalFiles()
        }
        Self.shared = self
        NSAppleEventManager.shared().setEventHandler(
            self, andSelector: #selector(handleReopen(_:withReplyEvent:)),
            forEventClass: AEEventClass(kCoreEventClass), andEventID: AEEventID(kAEReopenApplication)
        )
        DiagnosticLogger.installUncaughtExceptionHandler()

        // Show tooltips faster (default is ~2s, reduce to 0.3s)
        UserDefaults.standard.set(300, forKey: "NSInitialToolTipDelay")

        migrateShortcutsIfNeeded()
        settings.startTrial()
        captureCoordinator = CaptureCoordinator(settings: settings, networkPolicy: networkPolicy)
        recordingCoordinator = RecordingCoordinator(settings: settings)
        let ocrPrewarmer = OCRPrewarmer.shared
        ocrCoordinator = OCRCoordinator(settings: settings, ocrPrewarmer: ocrPrewarmer)
        translationCoordinator = TranslationCoordinator(
            settings: settings, ocrPrewarmer: ocrPrewarmer, networkPolicy: networkPolicy
        )
        ocrCoordinator?.onTranslateText = { [weak self] text, screen in
            self?.translationCoordinator?.translate(text: text, anchorScreen: screen)
        }
        historyCoordinator = HistoryCoordinator(settings: settings)
        shareCoordinator = makeShareCoordinator(settings: settings)
        captureCoordinator!.ocrCoordinator = ocrCoordinator
        captureCoordinator!.translationCoordinator = translationCoordinator
        captureCoordinator!.recordingCoordinator = recordingCoordinator
        captureCoordinator!.historyCoordinator = historyCoordinator
        captureCoordinator!.shareCoordinator = shareCoordinator
        historyCoordinator!.shareCoordinator = shareCoordinator
        recordingCoordinator!.historyCoordinator = historyCoordinator
        historyCoordinator!.recordingExports.isAnalyzingBlur = { [weak recordingCoordinator] url in
            recordingCoordinator?.isAnalyzingBlur(at: url) == true
        }
        historyCoordinator!.recordingExports.flushEdits = { [weak recordingCoordinator] url in
            recordingCoordinator?.flushHistoryEdits(at: url) ?? true
        }
        historyCoordinator!.onEditRecording = { [weak recordingCoordinator] source in
            recordingCoordinator?.openEditor(for: source)
        }
        historyCoordinator!.onReviewBlur = { [weak recordingCoordinator] source, warning in
            recordingCoordinator?.reviewBlur(in: source, warning: warning)
        }
        recordingCoordinator!.desktopIconsCover = desktopIconsCover
        recordingCoordinator!.recoverInterruptedRecording()
        preferencesWindow = PreferencesWindow(
            settings: settings,
            permissionManager: permissionManager,
            updateManager: updateManager,
            networkPolicy: networkPolicy
        )
        dockPresenceController = DockPresenceController()
        if settings.diagnosticLoggingEnabled {
            DiagnosticLogger.append(
                "App launched version=\(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "unknown") build=\(Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "unknown")",
                category: "App"
            )
        }
        menuBarController = MenuBarController(
            settings: settings,
            captureCoordinator: captureCoordinator!,
            recordingCoordinator: recordingCoordinator!,
            ocrCoordinator: ocrCoordinator!,
            translationCoordinator: translationCoordinator!,
            historyCoordinator: historyCoordinator!,
            desktopIconsCover: desktopIconsCover,
            onShowPreferences: { [weak self] in self?.showPreferences() }
        )
        registerGlobalShortcuts()
        performPendingAutomationURLAction()
        performPendingImageFileOpen()
        performPendingPDFFileOpen()
        performPendingProjectFileOpen()
        if let historyCoordinator, let id = Bundle.main.bundleIdentifier {
            agentService = AgentService(history: historyCoordinator, bundleID: id, coordinator: recordingCoordinator, onEnable: {
                ocrPrewarmer.prewarmForInteraction(forAgents: true)
            }) { [weak self] in
                guard let self, let captureCoordinator, let recordingCoordinator else { return true }
                return captureCoordinator.blocksAgentCapture || recordingCoordinator.blocksAgentCapture
            }
        }

        historyCoordinator?.runCleanup()

        NotificationCenter.default.addObserver(
            forName: .openScreenshotSettings,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            let tabRaw = (notification.object as? PreferencesTab)?.rawValue
            MainActor.assumeIsolated {
                let tab = tabRaw.flatMap(PreferencesTab.init(rawValue:)) ?? .screenshots
                self?.preferencesWindow?.show(tab: tab)
            }
        }
        NotificationCenter.default.addObserver(
            forName: .openPreferencesTab,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            let tabRaw = (notification.object as? PreferencesTab)?.rawValue
            MainActor.assumeIsolated {
                let tab = tabRaw.flatMap(PreferencesTab.init(rawValue:)) ?? .general
                self?.preferencesWindow?.show(tab: tab)
            }
        }
        // A bridge launch must not trigger a screen recording authorization prompt.
        if !CommandLine.arguments.contains("--agent-launch") {
            Task { await permissionManager.checkScreenRecordingPermission() }
        }
        ocrPrewarmer.prewarmAtLaunch()
    }

    /// One-time migration: clear stale KeyboardShortcuts UserDefaults so new defaults apply.
    private func migrateShortcutsIfNeeded() {
        let migrationKey = "shortcutsMigratedToOptionShift"
        if !UserDefaults.standard.bool(forKey: migrationKey) {
            KeyboardShortcuts.reset(.captureArea, .captureFullscreen, .captureWindow, .captureText, .recordScreen)
            UserDefaults.standard.set(true, forKey: migrationKey)
        }

        let translationMigrationKey = "captureAndTranslateShortcutMigratedToOptionShift"
        guard !UserDefaults.standard.bool(forKey: translationMigrationKey) else { return }
        let oldDefault = KeyboardShortcuts.Shortcut(.t, modifiers: [.command, .shift])
        if KeyboardShortcuts.getShortcut(for: .captureAndTranslate) == oldDefault {
            KeyboardShortcuts.reset(.captureAndTranslate)
        }
        UserDefaults.standard.set(true, forKey: translationMigrationKey)
    }

    private func registerGlobalShortcuts() {
        KeyboardShortcuts.onKeyDown(for: .captureArea) { [weak self] in
            self?.captureCoordinator?.captureArea()
        }
        KeyboardShortcuts.onKeyDown(for: .captureAllInOne) { [weak self] in
            self?.captureCoordinator?.captureAllInOne()
        }
        KeyboardShortcuts.onKeyDown(for: .captureFullscreen) { [weak self] in
            self?.captureCoordinator?.captureFullscreen()
        }
        KeyboardShortcuts.onKeyDown(for: .captureWindow) { [weak self] in
            self?.captureCoordinator?.captureWindow()
        }
        KeyboardShortcuts.onKeyDown(for: .captureText) { [weak self] in
            self?.ocrCoordinator?.startInstantOCR()
        }
        KeyboardShortcuts.onKeyDown(for: .recordScreen) { [weak self] in
            self?.recordingCoordinator?.startRecordingFlow()
        }
        KeyboardShortcuts.onKeyDown(for: .recordFullscreen) { [weak self] in
            self?.recordingCoordinator?.startFullScreenRecordingFlow()
        }
        KeyboardShortcuts.onKeyDown(for: .captureScrolling) { [weak self] in
            self?.captureCoordinator?.captureScrolling()
        }
        KeyboardShortcuts.onKeyDown(for: .selfTimerCapture) { [weak self] in
            self?.captureCoordinator?.captureAreaWithSelfTimer()
        }
        KeyboardShortcuts.onKeyDown(for: .captureAreaToClipboard) { [weak self] in
            self?.captureCoordinator?.captureAreaToClipboard()
        }
        KeyboardShortcuts.onKeyDown(for: .captureAreaAndShare) { [weak self] in
            self?.captureCoordinator?.captureAreaAndShare()
        }
        KeyboardShortcuts.onKeyDown(for: .captureAreaAndAnnotate) { [weak self] in
            self?.captureCoordinator?.captureAreaAndAnnotate()
        }
        KeyboardShortcuts.onKeyDown(for: .captureAreaAndPin) { [weak self] in
            self?.captureCoordinator?.captureAreaAndPin()
        }
        KeyboardShortcuts.onKeyDown(for: .pinFromClipboard) { [weak self] in
            self?.captureCoordinator?.pinFromClipboard()
        }
        KeyboardShortcuts.onKeyDown(for: .togglePins) { [weak self] in
            self?.captureCoordinator?.togglePinsVisibility()
        }
        KeyboardShortcuts.onKeyDown(for: .editClipboardImage) { [weak self] in
            self?.captureCoordinator?.editClipboardImage()
        }
        KeyboardShortcuts.onKeyDown(for: .captureLastArea) { [weak self] in
            self?.captureCoordinator?.replayLastCapture()
        }
        KeyboardShortcuts.onKeyDown(for: .adjustPreviousArea) { [weak self] in
            self?.captureCoordinator?.adjustPreviousArea()
        }
        KeyboardShortcuts.onKeyDown(for: .screenshotHistory) { [weak self] in
            self?.historyCoordinator?.toggleWindow()
        }
        KeyboardShortcuts.onKeyDown(for: .captureAndTranslate) { [weak self] in
            guard let self else { return }
            // If the user pressed the global Translate shortcut while a Quick
            // Access panel has focus
            // (hovered / clicked), translate THAT capture rather than
            // starting a brand-new capture flow. The global hotkey otherwise
            // always wins over the panel's local `.keyboardShortcut`.
            if self.captureCoordinator?.invokeQuickAccessTranslateIfKey() == true {
                return
            }
            self.translationCoordinator?.startCaptureAndTranslate()
        }
        KeyboardShortcuts.onKeyDown(for: .translateSelectedText) { [weak self] in
            self?.translationCoordinator?.translateSelectedText()
        }
        KeyboardShortcuts.onKeyDown(for: .translateTypedText) { [weak self] in
            self?.translationCoordinator?.translateTypedText()
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        CloudAccess.shared.becameActive()
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        let urls = CloudAccess.shared.route(urls) { preferencesWindow?.show(tab: .cloud) }
        let (imageFiles, nonImageURLs) = ImageFileOpenRequest.partition(urls: urls)
        let (pdfFiles, nonPDFURLs) = ImageFileOpenRequest.partitionPDFs(urls: nonImageURLs)
        let (projectFiles, remainder) = ImageFileOpenRequest.partitionProjects(urls: nonPDFURLs)

        // Opening image, PDF and project files is never gated by the Automation URLs toggle —
        // that setting only governs the `capso://` automation scheme.
        if !imageFiles.isEmpty {
            imageFileOpenBuffer.enqueue(imageFiles)
            performPendingImageFileOpen()
        }

        if !pdfFiles.isEmpty {
            pdfFileOpenBuffer.enqueue(pdfFiles)
            performPendingPDFFileOpen()
        }

        if !projectFiles.isEmpty {
            projectFileOpenBuffer.enqueue(projectFiles)
            performPendingProjectFileOpen()
        }

        guard !remainder.isEmpty else { return }

        guard let actionURL = remainder.first(where: { AutomationURLAction(url: $0) != nil }),
              let action = AutomationURLAction(url: actionURL) else {
            logAutomationURL("Ignored unsupported request")
            return
        }
        guard settings.automationURLsEnabled || askToAllowAutomationURLs(for: actionURL) else {
            logAutomationURL("Ignored request because Automation URLs are disabled")
            return
        }

        automationURLRequestBuffer.enqueue(action)
        performPendingAutomationURLAction()
    }

    /// Asks once whether other apps may control Capso. Returns whether to run the command.
    private func askToAllowAutomationURLs(for url: URL) -> Bool {
        guard !settings.automationURLsAsked else { return false }
        settings.automationURLsAsked = true

        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = String(localized: "Another app wants to control Capso")
        alert.informativeText = String(localized: "It sent this command:\n\(url.absoluteString)\n\nAllow other apps to start captures and recordings with Capso? You can change this later in Settings → General.")
        alert.addButton(withTitle: String(localized: "Allow"))
        alert.addButton(withTitle: String(localized: "Don't Allow"))
        let allowed = alert.runModal() == .alertFirstButtonReturn
        settings.automationURLsEnabled = allowed
        return allowed
    }

    private func performPendingImageFileOpen() {
        guard let urls = imageFileOpenBuffer.takeIfReady(coordinatorIsReady: captureCoordinator != nil) else {
            return
        }
        captureCoordinator?.openImageFiles(urls)
    }

    private func performPendingPDFFileOpen() {
        guard let urls = pdfFileOpenBuffer.takeIfReady(coordinatorIsReady: historyCoordinator != nil) else {
            return
        }
        historyCoordinator?.importPDFFiles(urls, openHistoryWindow: true)
    }

    private func performPendingProjectFileOpen() {
        let urls = projectFileOpenBuffer.takeIfReady(coordinatorIsReady: recordingCoordinator != nil)
        guard let url = urls?.first else { return }
        recordingCoordinator?.openProjectBundle(at: url)
    }

    private func performPendingAutomationURLAction() {
        let selectionIsActive = captureCoordinator?.isCaptureSelectionActive ?? false
        guard let action = automationURLRequestBuffer.takeIfReady(
            coordinatorIsReady: captureCoordinator != nil,
            captureSelectionIsActive: selectionIsActive
        ), let captureCoordinator else {
            return
        }

        switch action {
        case .captureArea:
            captureCoordinator.captureArea()
        case .captureFullscreen:
            captureCoordinator.markNextCaptureAsAutomated()
            captureCoordinator.captureFullscreen()
        case .captureWindow:
            captureCoordinator.captureWindow()
        case .captureAllInOne:
            captureCoordinator.captureAllInOne()
        case .captureScrolling:
            captureCoordinator.captureScrolling()
        case .captureSelfTimer:
            captureCoordinator.captureAreaWithSelfTimer()
        case .captureLastArea:
            captureCoordinator.markNextCaptureAsAutomated()
            captureCoordinator.replayLastCapture()
        case .adjustPreviousArea:
            captureCoordinator.adjustPreviousArea()
        case .captureAreaToClipboard:
            captureCoordinator.captureAreaToClipboard()
        case .captureAreaAndShare:
            captureCoordinator.captureAreaAndShare()
        case .captureAreaAndAnnotate:
            captureCoordinator.captureAreaAndAnnotate()
        case .captureAreaAndPin:
            captureCoordinator.captureAreaAndPin()
        case .pinFromClipboard:
            captureCoordinator.pinFromClipboard()
        case .editClipboardImage:
            captureCoordinator.editClipboardImage()
        case .openImageFile:
            captureCoordinator.openImageFilesWithPanel()
        case .captureOCR:
            ocrCoordinator?.startInstantOCR()
        case .captureAndTranslate:
            translationCoordinator?.startCaptureAndTranslate()
        case .translateSelectedText:
            translationCoordinator?.translateSelectedText()
        case .translateTypedText:
            translationCoordinator?.translateTypedText()
        case .recordArea:
            recordingCoordinator?.startRecordingFlow()
        case .recordFullscreen:
            recordingCoordinator?.startFullScreenRecordingFlow()
        case .openHistory:
            historyCoordinator?.showWindow()
        case .openPreferences:
            showPreferences()
        case .hideDesktopIcons:
            desktopIconsCover.setHiddenManually(true)
        case .showDesktopIcons:
            desktopIconsCover.setHiddenManually(false)
        case .toggleDesktopIcons:
            desktopIconsCover.setHiddenManually(!desktopIconsCover.isHiddenManually)
        }
        logAutomationURL("Performed action \(String(describing: action))")
    }

    private func logAutomationURL(_ message: String) {
        guard settings.diagnosticLoggingEnabled else { return }
        DiagnosticLogger.append(message, category: "AutomationURL")
    }

    /// Called when the user reopens the app while it's already running
    /// (Spotlight, Launchpad, Finder). Launch — including Launch at Login —
    /// stays silent. Reopen always shows Preferences, since the menu bar icon
    /// may be hidden by the user or crowded out behind the notch. Handled as a
    /// raw Apple Event because SwiftUI never forwards
    /// `applicationShouldHandleReopen` to the adaptor delegate.
    @objc private func handleReopen(_ event: NSAppleEventDescriptor, withReplyEvent reply: NSAppleEventDescriptor) {
        showPreferences()
    }

    func showPreferences() {
        preferencesWindow?.show()
    }

    func relaunchApplication() {
        if recordingCoordinator?.isRecording == true {
            NSApp.activate(ignoringOtherApps: true)
            let alert = NSAlert()
            alert.alertStyle = .informational
            alert.messageText = String(localized: "Stop recording before restarting")
            alert.informativeText = String(localized: "A screen recording is currently in progress. Stop the recording before restarting Capso.")
            alert.addButton(withTitle: String(localized: "OK"))
            alert.runModal()
            return
        }

        let config = NSWorkspace.OpenConfiguration()
        config.createsNewApplicationInstance = true
        let bundleURL = Bundle.main.bundleURL
        NSWorkspace.shared.openApplication(at: bundleURL, configuration: config) { _, error in
            Task { @MainActor in
                if let error {
                    NSApp.activate(ignoringOtherApps: true)
                    let alert = NSAlert()
                    alert.alertStyle = .warning
                    alert.messageText = String(localized: "Couldn't restart Capso")
                    alert.informativeText = error.localizedDescription
                    alert.addButton(withTitle: String(localized: "OK"))
                    alert.runModal()
                    return
                }
                NSApp.terminate(nil)
            }
        }
    }

    /// Rebuild the live `ShareCoordinator` from current `AppSettings` + Keychain.
    /// Called after the Cloud Share wizard saves new credentials, and after the
    /// user resets the configuration — so the next capture's share button
    /// reflects the current state without requiring a relaunch.
    func refreshShareCoordinator() {
        shareCoordinator = makeShareCoordinator(settings: settings)
        captureCoordinator?.shareCoordinator = shareCoordinator
        historyCoordinator?.shareCoordinator = shareCoordinator
    }

    private func makeShareCoordinator(settings: AppSettings) -> ShareCoordinator? {
        guard !networkPolicy.isOffline else { return nil }
        if UserDefaults.standard.bool(forKey: "UploadToCapsoCloud"), CloudAccess.shared.selected {
            guard let destination = CloudAccess.shared.destination(offline: NetworkPolicy().isOffline, history: historyCoordinator)
            else { return nil }
            CloudAccess.shared.checkPending()
            return ShareCoordinator(destination: destination) { [settings] in
                settings.cloudShareCopyLinkWhenUploadStarts
            }
        }
        guard
            settings.isCloudShareConfigured,
            let providerRaw = settings.cloudShareProvider,
            let provider = ShareProvider(rawValue: providerRaw),
            let urlPrefix = settings.cloudShareURLPrefix,
            let bucket = settings.cloudShareBucket
        else {
            return nil
        }

        let keychain = KeychainHelper(service: "com.awesomemacapps.capso.share.\(provider.rawValue)")
        guard
            let access = AppDelegate.keychainString(keychain, account: "accessKey"),
            let secret = AppDelegate.keychainString(keychain, account: "secretKey")
        else {
            return nil
        }

        var fields: [String: String] = [:]
        if let accountID = settings.cloudShareAccountID {
            fields["accountID"] = accountID
        }
        if let region = settings.cloudShareRegion {
            fields["region"] = region
        }
        if let endpoint = settings.cloudShareEndpoint {
            fields["endpoint"] = endpoint
        }
        if let pathPrefix = settings.cloudSharePathPrefix {
            fields["pathPrefix"] = pathPrefix
        }

        let config = ShareConfig(provider: provider, urlPrefix: urlPrefix, bucket: bucket, fields: fields)
        guard let destination = try? ShareDestinationFactory.make(config: config, accessKey: access, secretKey: secret) else {
            return nil
        }
        return ShareCoordinator(destination: destination) { [settings] in
            settings.cloudShareCopyLinkWhenUploadStarts
        }
    }

    /// Read a string from Keychain. Returns nil on missing entry or known recoverable errors.
    /// Any unexpected error triggers an assertion failure in debug builds.
    private static func keychainString(_ keychain: KeychainHelper, account: String) -> String? {
        do {
            return try keychain.get(account: account)
        } catch KeychainError.interactionNotAllowed {
            // Keychain locked (e.g., app launched at login before user logs in).
            // Returning nil leaves the coordinator nil; the user can re-enter
            // Settings → Cloud Share to trigger refreshShareCoordinator().
            return nil
        } catch {
            assertionFailure("Unexpected Keychain error reading '\(account)': \(error)")
            return nil
        }
    }
}
