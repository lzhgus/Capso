// App/Sources/AppDelegate.swift
import AppKit
import SharedKit
import ShareKit
import OCRKit
import KeyboardShortcuts
import Sparkle

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    /// Static reference to the live AppDelegate. Use this instead of
    /// `NSApp.delegate as? AppDelegate`, which fails under SwiftUI's
    /// `@NSApplicationDelegateAdaptor` proxy wrapping.
    static private(set) var shared: AppDelegate?

    private var menuBarController: MenuBarController?
    let settings: AppSettings
    let permissionManager = PermissionManager()
    let overlaySessionArbiter = OverlaySessionArbiter()
    private(set) var captureCoordinator: CaptureCoordinator?
    private(set) var recordingCoordinator: RecordingCoordinator?
    let desktopIconsCover = DesktopIconsCover()
    enum ShareCoordinatorState: Equatable {
        case unconfigured
        case loading
        case ready
    }

    private(set) var ocrCoordinator: OCRCoordinator?
    private(set) var translationCoordinator: TranslationCoordinator?
    private(set) var shareCoordinator: ShareCoordinator?
    private(set) var shareCoordinatorState: ShareCoordinatorState = .unconfigured
    private var shareCoordinatorGeneration: UInt64 = 0
    private var shareCoordinatorLoadTask: Task<Void, Never>?
    private var pendingCaptureAreaAndShareTask: Task<Void, Never>?
    private var pendingCaptureAreaAndShareGeneration: UInt64 = 0
    private var shareCoordinatorLoadWaiters: [(id: UUID, continuation: CheckedContinuation<Void, Never>)] = []
    var shareDestinationLoader: @Sendable (ShareConfigSnapshot) async -> (any ShareDestination)? = { snapshot in
        await Task.detached(priority: .userInitiated) {
            AppDelegate.loadShareDestination(from: snapshot)
        }.value
    }
    var captureAreaAndShareAction: (@MainActor () -> Void)?
    private var preferencesWindow: PreferencesWindow?
    private var dockPresenceController: DockPresenceController?
    private var automationURLRequestBuffer = AutomationURLRequestBuffer()
    private var imageFileOpenBuffer = ImageFileOpenBuffer()
    private var videoFileOpenBuffer = VideoFileOpenBuffer()
    private var projectFileOpenBuffer = ImageFileOpenBuffer()
    let networkPolicy: NetworkPolicy = .process
    /// Sparkle update coordinator used by preferences and manual update checks.
    /// Deferred until after menu bar and global shortcuts are ready.
    let updateManager = UpdateManager(startImmediately: false, isOffline: NetworkPolicy.process.isOffline)

    override init() {
        self.settings = AppSettings()
        super.init()
    }

    init(settings: AppSettings) {
        self.settings = settings
        super.init()
    }

    func setCoordinatorsForTesting(
        capture: CaptureCoordinator?,
        recording: RecordingCoordinator?
    ) {
        captureCoordinator = capture
        recordingCoordinator = recording
        performPendingAutomationURLAction()
        performPendingImageFileOpen()
        performPendingVideoFileOpen()
        performPendingProjectFileOpen()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // A hosted unit-test bundle only needs the AppKit run loop. Avoid
        // registering global shortcuts, touching real settings, or starting
        // coordinators in the separate test-host process.
        if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil {
            return
        }

        let launchInterval = PerformanceSignpost.beginInterval(.coldStart, name: "Launch")
        defer { PerformanceSignpost.endInterval(.coldStart, name: "Launch", launchInterval) }

        Self.shared = self
        NSAppleEventManager.shared().setEventHandler(
            self, andSelector: #selector(handleReopen(_:withReplyEvent:)),
            forEventClass: AEEventClass(kCoreEventClass), andEventID: AEEventID(kAEReopenApplication)
        )
        DiagnosticLogger.installUncaughtExceptionHandler()

        // Show tooltips faster (default is ~2s, reduce to 0.3s) without forcing a
        // redundant CFPreferences write + didChangeNotification broadcast on every launch.
        if UserDefaults.standard.object(forKey: "NSInitialToolTipDelay") as? Int != 300 {
            UserDefaults.standard.set(300, forKey: "NSInitialToolTipDelay")
        }

        // Guard before evaluating `KeyboardShortcuts.storedNames`, which otherwise scans
        // the entire `UserDefaults.standard.dictionaryRepresentation()` on every cold start.
        PerformanceSignpost.withInterval(.coldStart, name: "Launch.ShortcutsSetup") {
            if !UserDefaults.standard.bool(forKey: "didConfigureSmartCaptureShortcuts") {
                CaptureShortcuts.installIfNeeded(defaults: .standard, storedNames: KeyboardShortcuts.storedNames) {
                    KeyboardShortcuts.setShortcut($1, for: $0)
                }
            }
        }

        PerformanceSignpost.withInterval(.coldStart, name: "Launch.Coordinators") {
            captureCoordinator = CaptureCoordinator(settings: settings, networkPolicy: networkPolicy)
            recordingCoordinator = RecordingCoordinator(settings: settings, previewStack: captureCoordinator?.previewStack)
            ocrCoordinator = OCRCoordinator(settings: settings, captureCoordinator: captureCoordinator)
            translationCoordinator = TranslationCoordinator(
                settings: settings,
                networkPolicy: networkPolicy,
                captureCoordinator: captureCoordinator
            )
            captureCoordinator!.overlaySessionArbiter = overlaySessionArbiter
            recordingCoordinator!.overlaySessionArbiter = overlaySessionArbiter
            ocrCoordinator!.overlaySessionArbiter = overlaySessionArbiter
            translationCoordinator!.overlaySessionArbiter = overlaySessionArbiter
            captureCoordinator!.ocrCoordinator = ocrCoordinator
            captureCoordinator!.translationCoordinator = translationCoordinator
            captureCoordinator!.recordingCoordinator = recordingCoordinator
            ocrCoordinator!.translationCoordinator = translationCoordinator
            translationCoordinator!.ocrCoordinator = ocrCoordinator
            recordingCoordinator!.desktopIconsCover = desktopIconsCover
            recordingCoordinator!.recoverInterruptedRecording()
            dockPresenceController = DockPresenceController()
        }

        if settings.diagnosticLoggingEnabled {
            DiagnosticLogger.append(
                "App launched version=\(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "unknown") build=\(Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "unknown")",
                category: "App"
            )
        }

        PerformanceSignpost.withInterval(.coldStart, name: "Launch.MenuBar") {
            menuBarController = MenuBarController(
                settings: settings,
                captureCoordinator: captureCoordinator!,
                recordingCoordinator: recordingCoordinator!,
                ocrCoordinator: ocrCoordinator!,
                translationCoordinator: translationCoordinator!,
                desktopIconsCover: desktopIconsCover,
                onShowPreferences: { [weak self] in self?.showPreferences() }
            )
        }

        PerformanceSignpost.withInterval(.coldStart, name: "Launch.GlobalShortcuts") {
            registerGlobalShortcuts()
        }

        PerformanceSignpost.withInterval(.coldStart, name: "Launch.ShareCoordinator") {
            refreshShareCoordinator()
        }

        PerformanceSignpost.withInterval(.coldStart, name: "Launch.PendingOpens") {
            performPendingAutomationURLAction()
            performPendingImageFileOpen()
            performPendingVideoFileOpen()
            performPendingProjectFileOpen()
        }

        // Start Sparkle after menu bar & shortcuts are live so update subsystem
        // setup stays off the launch critical path while retaining auto-updates.
        DispatchQueue.main.async { [weak self] in
            PerformanceSignpost.withInterval(.coldStart, name: "Launch.DeferredSparkle") {
                self?.updateManager.startUpdaterIfNeeded()
            }
        }

        NotificationCenter.default.addObserver(
            forName: .openScreenshotSettings,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            let tabRaw = (notification.object as? PreferencesTab)?.rawValue
            MainActor.assumeIsolated {
                let tab = tabRaw.flatMap(PreferencesTab.init(rawValue:)) ?? .screenshots
                self?.ensurePreferencesWindow().show(tab: tab)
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
                self?.ensurePreferencesWindow().show(tab: tab)
            }
        }
        // Defer ScreenCaptureKit permission XPC probe off the launch critical path;
        // PermissionSettingsView refreshes live when opened.
        Task(priority: .utility) { [weak self] in
            try? await Task.sleep(for: .milliseconds(500))
            await PerformanceSignpost.withAsyncInterval(.coldStart, name: "Launch.DeferredPermissions") {
                await self?.permissionManager.checkScreenRecordingPermission()
            }
        }
        // Load Vision's OCR models off the critical path so the first
        // "Capture Text" of a session doesn't stall on one-time model setup.
        if !OCRProcessFallback.shouldSkipPrewarm {
            Task.detached(priority: .utility) {
                await PerformanceSignpost.withAsyncInterval(.coldStart, name: "Launch.DeferredOCRPrewarm") {
                    await TextRecognizer.prewarm()
                }
            }
        }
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
            self?.ocrCoordinator?.startAreaOCR()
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
        KeyboardShortcuts.onKeyDown(for: .captureSubtitles) { [weak self] in
            self?.captureCoordinator?.captureSubtitles()
        }
        KeyboardShortcuts.onKeyDown(for: .selfTimerCapture) { [weak self] in
            self?.captureCoordinator?.captureAreaWithSelfTimer()
        }
        KeyboardShortcuts.onKeyDown(for: .captureAreaToClipboard) { [weak self] in
            self?.captureCoordinator?.captureAreaToClipboard()
        }
        KeyboardShortcuts.onKeyDown(for: .captureAreaAndShare) { [weak self] in
            self?.performCaptureAreaAndShare()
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
        KeyboardShortcuts.onKeyDown(for: .captureAndTranslate) { [weak self] in
            guard let self else { return }
            if self.captureCoordinator?.handleQuickAccessTranslation(keyWindow: NSApp.keyWindow) == true {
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

    func application(_ application: NSApplication, open urls: [URL]) {
        let (imageFiles, videoFiles, nonMediaURLs) = ImageFileOpenRequest.partition(urls: urls)
        let (projectFiles, remainder) = ImageFileOpenRequest.partitionProjects(urls: nonMediaURLs)

        // Opening image, video, and project files is never gated by the Automation URLs toggle —
        // that setting only governs the `capso://` automation scheme.
        if !imageFiles.isEmpty {
            imageFileOpenBuffer.enqueue(imageFiles)
            performPendingImageFileOpen()
        }
        if !videoFiles.isEmpty {
            videoFileOpenBuffer.enqueue(videoFiles)
            performPendingVideoFileOpen()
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

    private func performPendingVideoFileOpen() {
        guard let batches = videoFileOpenBuffer.takeBatchesIfReady(
            coordinatorIsReady: recordingCoordinator != nil
        ) else {
            return
        }
        for batch in batches {
            recordingCoordinator?.openVideoFiles(batch)
        }
    }

    private func performPendingProjectFileOpen() {
        guard let urls = projectFileOpenBuffer.takeIfReady(coordinatorIsReady: recordingCoordinator != nil) else {
            return
        }
        for url in urls {
            recordingCoordinator?.openProjectBundle(at: url)
        }
    }

    private func performPendingAutomationURLAction() {
        let selectionIsActive = (captureCoordinator?.isCaptureSelectionActive ?? false)
            || overlaySessionArbiter.hasActiveSession
        guard let action = automationURLRequestBuffer.takeIfReady(
            coordinatorIsReady: captureCoordinator != nil && recordingCoordinator != nil,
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
        case .captureSubtitles:
            captureCoordinator.captureSubtitles()
        case .captureSelfTimer:
            captureCoordinator.captureAreaWithSelfTimer()
        case .captureLastArea:
            captureCoordinator.markNextCaptureAsAutomated()
            captureCoordinator.replayLastCapture()
        case .captureAreaToClipboard:
            captureCoordinator.captureAreaToClipboard()
        case .captureAreaAndShare:
            performCaptureAreaAndShare()
        case .captureAreaAndAnnotate:
            captureCoordinator.captureAreaAndAnnotate()
        case .captureAreaAndPin:
            captureCoordinator.captureAreaAndPin()
        case .pinFromClipboard:
            captureCoordinator.pinFromClipboard()
        case .togglePins:
            captureCoordinator.togglePinsVisibility()
        case .editClipboardImage:
            captureCoordinator.editClipboardImage()
        case .openImageFile:
            captureCoordinator.openImageFilesWithPanel()
        case .openVideoFile:
            recordingCoordinator?.openVideoFileWithPanel()
        case .captureOCR:
            ocrCoordinator?.startAreaOCR()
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

    private func ensurePreferencesWindow() -> PreferencesWindow {
        if let existing = preferencesWindow {
            return existing
        }
        let window = PreferencesWindow(
            settings: settings,
            permissionManager: permissionManager,
            updateManager: updateManager,
            networkPolicy: networkPolicy
        )
        preferencesWindow = window
        return window
    }

    func showPreferences() {
        updateManager.startUpdaterIfNeeded()
        ensurePreferencesWindow().show()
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

    func performCaptureAreaAndShare() {
        pendingCaptureAreaAndShareTask?.cancel()
        pendingCaptureAreaAndShareTask = nil
        pendingCaptureAreaAndShareGeneration &+= 1
        let requestGeneration = pendingCaptureAreaAndShareGeneration

        guard shareCoordinatorState == .loading else {
            invokeCaptureAreaAndShare()
            return
        }

        pendingCaptureAreaAndShareTask = Task { @MainActor [weak self] in
            while let self, !Task.isCancelled, self.shareCoordinatorState == .loading {
                await self.waitForShareCoordinatorLoadCompletion()
            }
            guard let self,
                  !Task.isCancelled,
                  self.pendingCaptureAreaAndShareGeneration == requestGeneration else {
                return
            }
            self.pendingCaptureAreaAndShareTask = nil
            guard self.shareCoordinatorState != .loading else { return }
            self.invokeCaptureAreaAndShare()
        }
    }

    private func invokeCaptureAreaAndShare() {
        if let captureAreaAndShareAction {
            captureAreaAndShareAction()
        } else {
            captureCoordinator?.captureAreaAndShare()
        }
    }

    private func waitForShareCoordinatorLoadCompletion() async {
        guard shareCoordinatorState == .loading, !Task.isCancelled else { return }
        let waiterID = UUID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if Task.isCancelled || self.shareCoordinatorState != .loading {
                    continuation.resume()
                    return
                }
                self.shareCoordinatorLoadWaiters.append((waiterID, continuation))
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.cancelShareCoordinatorLoadWaiter(id: waiterID)
            }
        }
    }

    private func cancelShareCoordinatorLoadWaiter(id: UUID) {
        guard let index = shareCoordinatorLoadWaiters.firstIndex(where: { $0.id == id }) else {
            return
        }
        let waiter = shareCoordinatorLoadWaiters.remove(at: index)
        waiter.continuation.resume()
    }

    private func resumeShareCoordinatorLoadWaiters() {
        guard !shareCoordinatorLoadWaiters.isEmpty else { return }
        let waiters = shareCoordinatorLoadWaiters
        shareCoordinatorLoadWaiters.removeAll()
        for waiter in waiters {
            waiter.continuation.resume()
        }
    }

    struct ShareConfigSnapshot: Sendable {
        let provider: ShareProvider
        let urlPrefix: String
        let bucket: String
        let fields: [String: String]
    }

    /// Rebuild the live `ShareCoordinator` from current `AppSettings` + Keychain
    /// off the main thread so startup and settings changes never stall on Keychain I/O.
    func refreshShareCoordinator() {
        shareCoordinatorLoadTask?.cancel()
        shareCoordinatorLoadTask = nil
        shareCoordinatorGeneration &+= 1
        let generation = shareCoordinatorGeneration

        // Immediately isolate stale share targets when reconfiguring or loading
        // so captures/recordings can never upload to a previous bucket.
        shareCoordinator = nil
        captureCoordinator?.shareCoordinator = nil
        recordingCoordinator?.shareCoordinator = nil

        guard let snapshot = makeShareConfigSnapshot(settings: settings) else {
            shareCoordinatorState = .unconfigured
            resumeShareCoordinatorLoadWaiters()
            return
        }

        shareCoordinatorState = .loading
        let settings = self.settings
        let loader = self.shareDestinationLoader
        shareCoordinatorLoadTask = Task { @MainActor [weak self] in
            let destination: (any ShareDestination)? = await loader(snapshot)

            guard let self, self.shareCoordinatorGeneration == generation, !Task.isCancelled else {
                return
            }
            self.shareCoordinatorLoadTask = nil
            if let destination {
                let coordinator = ShareCoordinator(destination: destination) { [settings] in
                    settings.cloudShareCopyLinkWhenUploadStarts
                }
                self.shareCoordinator = coordinator
                self.shareCoordinatorState = .ready
                self.captureCoordinator?.shareCoordinator = coordinator
                self.recordingCoordinator?.shareCoordinator = coordinator
            } else {
                self.shareCoordinator = nil
                self.shareCoordinatorState = .unconfigured
                self.captureCoordinator?.shareCoordinator = nil
                self.recordingCoordinator?.shareCoordinator = nil
            }
            self.resumeShareCoordinatorLoadWaiters()
        }
    }

    private func makeShareConfigSnapshot(settings: AppSettings) -> ShareConfigSnapshot? {
        guard !networkPolicy.isOffline else { return nil }
        guard
            let providerRaw = settings.cloudShareProvider,
            let provider = ShareProvider(rawValue: providerRaw),
            let urlPrefix = settings.cloudShareURLPrefix,
            let bucket = settings.cloudShareBucket
        else {
            return nil
        }

        var fields: [String: String] = [:]
        switch providerRaw {
        case "r2":
            guard let accountID = settings.cloudShareAccountID else { return nil }
            fields["accountID"] = accountID
            if let region = settings.cloudShareRegion {
                fields["region"] = region
            }
        case "s3", "tencentCOS", "aliyunOSS":
            guard let region = settings.cloudShareRegion else { return nil }
            fields["region"] = region
            if let accountID = settings.cloudShareAccountID {
                fields["accountID"] = accountID
            }
        default:
            return nil
        }
        if let endpoint = settings.cloudShareEndpoint {
            fields["endpoint"] = endpoint
        }
        if let pathPrefix = settings.cloudSharePathPrefix {
            fields["pathPrefix"] = pathPrefix
        }
        return ShareConfigSnapshot(
            provider: provider,
            urlPrefix: urlPrefix,
            bucket: bucket,
            fields: fields
        )
    }

    nonisolated private static func loadShareDestination(from snapshot: ShareConfigSnapshot) -> (any ShareDestination)? {
        let keychain = KeychainHelper(service: "com.awesomemacapps.capso.share.\(snapshot.provider.rawValue)")
        guard
            let access = AppDelegate.keychainString(keychain, account: "accessKey"),
            let secret = AppDelegate.keychainString(keychain, account: "secretKey")
        else {
            return nil
        }

        let config = ShareConfig(
            provider: snapshot.provider,
            urlPrefix: snapshot.urlPrefix,
            bucket: snapshot.bucket,
            fields: snapshot.fields
        )
        return try? ShareDestinationFactory.make(config: config, accessKey: access, secretKey: secret)
    }

    /// Read a string from Keychain. Returns nil on missing entry or known recoverable errors.
    /// Any unexpected error triggers an assertion failure in debug builds.
    nonisolated private static func keychainString(_ keychain: KeychainHelper, account: String) -> String? {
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
