// App/Sources/Preferences/PreferencesViewModel.swift
import Foundation
import Observation
import SharedKit
import TranslationKit

@MainActor
@Observable
final class PreferencesViewModel {
    private let settings: AppSettings
    private let permissionManager: PermissionManager
    @ObservationIgnored private var defaultsObserver: DefaultsObservationToken?
    @ObservationIgnored private var lastObservedRecordingFormat: RecordingFormat
    @ObservationIgnored private var lastObservedRecordingCompletion: RecordingCompletion
    @ObservationIgnored private var lastObservedRecordingFPS: Int
    let networkPolicy: NetworkPolicy

    private(set) var screenRecordingGranted: Bool = false
    private(set) var accessibilityGranted: Bool = false
    private(set) var inputMonitoringGranted: Bool = false
    private(set) var cameraGranted: Bool = false
    private(set) var microphoneGranted: Bool = false
    private(set) var speechRecognitionGranted: Bool = false
    private(set) var cameraStatus: PermissionAuthorizationStatus = .notDetermined
    private(set) var microphoneStatus: PermissionAuthorizationStatus = .notDetermined
    private(set) var speechRecognitionStatus: PermissionAuthorizationStatus = .notDetermined

    private static let filenamePreviewDate: Date = {
        var components = DateComponents()
        components.calendar = Calendar(identifier: .gregorian)
        components.timeZone = .current
        components.year = 2026
        components.month = 6
        components.day = 7
        components.hour = 16
        components.minute = 11
        components.second = 23
        return components.date ?? Date(timeIntervalSince1970: 0)
    }()

    init(
        settings: AppSettings,
        permissionManager: PermissionManager,
        networkPolicy: NetworkPolicy = .process
    ) {
        self.settings = settings
        self.permissionManager = permissionManager
        self.networkPolicy = networkPolicy
        self.lastObservedRecordingFormat = settings.recordingFormat
        self.lastObservedRecordingCompletion = settings.recordingCompletion
        self.lastObservedRecordingFPS = settings.recordingFPS
        self.defaultsObserver = settings.observeDefaultsChanges { [weak self] in
            self?.syncExternalRecordingSettings()
        }
    }

    private func syncExternalRecordingSettings() {
        let currentFormat = settings.recordingFormat
        if currentFormat != lastObservedRecordingFormat {
            withMutation(keyPath: \.recordingFormat) {
                lastObservedRecordingFormat = currentFormat
            }
        }
        let currentCompletion = settings.recordingCompletion
        if currentCompletion != lastObservedRecordingCompletion {
            withMutation(keyPath: \.recordingCompletion) {
                lastObservedRecordingCompletion = currentCompletion
            }
        }
        let currentFPS = settings.recordingFPS
        if currentFPS != lastObservedRecordingFPS {
            withMutation(keyPath: \.recordingFPS) {
                lastObservedRecordingFPS = currentFPS
            }
        }
    }

    // MARK: - Observable Forwarding Helpers

    private func read<T>(_ keyPath: KeyPath<PreferencesViewModel, T>, from setting: KeyPath<AppSettings, T>) -> T {
        access(keyPath: keyPath)
        return settings[keyPath: setting]
    }

    private func write<T>(
        _ keyPath: KeyPath<PreferencesViewModel, T>,
        to setting: ReferenceWritableKeyPath<AppSettings, T>,
        value: T
    ) {
        withMutation(keyPath: keyPath) {
            settings[keyPath: setting] = value
        }
    }

    private func writeCloudShare<T>(
        _ keyPath: KeyPath<PreferencesViewModel, T>,
        to setting: ReferenceWritableKeyPath<AppSettings, T>,
        value: T
    ) {
        withMutation(keyPath: keyPath) {
            withMutation(keyPath: \.isCloudShareConfigured) {
                settings[keyPath: setting] = value
            }
        }
    }

    // MARK: General

    var playShutterSound: Bool {
        get { read(\.playShutterSound, from: \.playShutterSound) }
        set { write(\.playShutterSound, to: \.playShutterSound, value: newValue) }
    }
    var showMenuBarIcon: Bool {
        get { read(\.showMenuBarIcon, from: \.showMenuBarIcon) }
        set {
            write(\.showMenuBarIcon, to: \.showMenuBarIcon, value: newValue)
            NotificationCenter.default.post(name: .menuBarVisibilityChanged, object: nil)
        }
    }
    var menuBarLeftClickAction: MenuBarClickAction {
        get {
            access(keyPath: \.menuBarLeftClickAction)
            return settings.menuBarLeftClickAction
        }
        set {
            withMutation(keyPath: \.menuBarLeftClickAction) {
                settings.menuBarLeftClickAction = newValue
            }
            NotificationCenter.default.post(name: .menuBarClickActionsChanged, object: nil)
        }
    }
    var menuBarRightClickAction: MenuBarClickAction {
        get {
            access(keyPath: \.menuBarRightClickAction)
            return settings.menuBarRightClickAction
        }
        set {
            withMutation(keyPath: \.menuBarRightClickAction) {
                settings.menuBarRightClickAction = newValue
            }
            NotificationCenter.default.post(name: .menuBarClickActionsChanged, object: nil)
        }
    }
    var diagnosticLoggingEnabled: Bool {
        get { read(\.diagnosticLoggingEnabled, from: \.diagnosticLoggingEnabled) }
        set { write(\.diagnosticLoggingEnabled, to: \.diagnosticLoggingEnabled, value: newValue) }
    }
    var automationURLsEnabled: Bool {
        get { read(\.automationURLsEnabled, from: \.automationURLsEnabled) }
        set { write(\.automationURLsEnabled, to: \.automationURLsEnabled, value: newValue) }
    }
    var offlineMode: Bool {
        get {
            access(keyPath: \.offlineMode)
            return settings.offlineMode
        }
        set {
            guard !isOfflineModeManaged else { return }
            withMutation(keyPath: \.offlineMode) {
                settings.offlineMode = newValue
            }
        }
    }
    var isOfflineModeManaged: Bool {
        networkPolicy.isManaged || settings.isOfflineModeManaged
    }
    var isOfflineModeActive: Bool {
        networkPolicy.isOffline
    }
    var offlineModeRequiresRelaunch: Bool {
        offlineMode != isOfflineModeActive
    }

    // MARK: Screenshots

    var quickScreenshot: Bool {
        get { read(\.quickScreenshot, from: \.quickScreenshot) }
        set { write(\.quickScreenshot, to: \.quickScreenshot, value: newValue) }
    }
    var dimScreenWhileSelecting: Bool {
        get { read(\.dimScreenWhileSelecting, from: \.dimScreenWhileSelecting) }
        set { write(\.dimScreenWhileSelecting, to: \.dimScreenWhileSelecting, value: newValue) }
    }
    var showMagnifier: Bool {
        get { read(\.showMagnifier, from: \.showMagnifier) }
        set { write(\.showMagnifier, to: \.showMagnifier, value: newValue) }
    }
    var screenshotShowPreview: Bool {
        get { read(\.screenshotShowPreview, from: \.screenshotShowPreview) }
        set { write(\.screenshotShowPreview, to: \.screenshotShowPreview, value: newValue) }
    }
    var openEditorAfterCapture: Bool {
        get { read(\.openEditorAfterCapture, from: \.openEditorAfterCapture) }
        set { write(\.openEditorAfterCapture, to: \.openEditorAfterCapture, value: newValue) }
    }
    var screenshotAutoCopy: Bool {
        get { read(\.screenshotAutoCopy, from: \.screenshotAutoCopy) }
        set { write(\.screenshotAutoCopy, to: \.screenshotAutoCopy, value: newValue) }
    }
    var screenshotClipboardFormat: ScreenshotClipboardFormat {
        get { read(\.screenshotClipboardFormat, from: \.screenshotClipboardFormat) }
        set { write(\.screenshotClipboardFormat, to: \.screenshotClipboardFormat, value: newValue) }
    }
    var screenshotClipboardContent: ScreenshotClipboardContent {
        get { read(\.screenshotClipboardContent, from: \.screenshotClipboardContent) }
        set { write(\.screenshotClipboardContent, to: \.screenshotClipboardContent, value: newValue) }
    }
    var screenshotAutoSave: Bool {
        get { read(\.screenshotAutoSave, from: \.screenshotAutoSave) }
        set { write(\.screenshotAutoSave, to: \.screenshotAutoSave, value: newValue) }
    }
    var screenshotOutputFormat: ScreenshotOutputFormat {
        get { read(\.screenshotOutputFormat, from: \.screenshotOutputFormat) }
        set { write(\.screenshotOutputFormat, to: \.screenshotOutputFormat, value: newValue) }
    }
    var screenshotOutputQualityPercent: Int {
        get { read(\.screenshotOutputQualityPercent, from: \.screenshotOutputQualityPercent) }
        set { write(\.screenshotOutputQualityPercent, to: \.screenshotOutputQualityPercent, value: newValue) }
    }
    var screenshotMonthlyFolders: Bool {
        get { read(\.screenshotMonthlyFolders, from: \.screenshotMonthlyFolders) }
        set { write(\.screenshotMonthlyFolders, to: \.screenshotMonthlyFolders, value: newValue) }
    }
    var screenshotShowsCursor: Bool {
        get { read(\.screenshotShowsCursor, from: \.screenshotShowsCursor) }
        set { write(\.screenshotShowsCursor, to: \.screenshotShowsCursor, value: newValue) }
    }
    var openedImageSaveBehavior: OpenedImageSaveBehavior {
        get { read(\.openedImageSaveBehavior, from: \.openedImageSaveBehavior) }
        set { write(\.openedImageSaveBehavior, to: \.openedImageSaveBehavior, value: newValue) }
    }
    var autoBeautifyScreenshots: Bool {
        get { read(\.autoBeautifyScreenshots, from: \.autoBeautifyScreenshots) }
        set { write(\.autoBeautifyScreenshots, to: \.autoBeautifyScreenshots, value: newValue) }
    }
    var screenshotTimestampEnabled: Bool {
        get { read(\.screenshotTimestampEnabled, from: \.screenshotTimestampEnabled) }
        set { write(\.screenshotTimestampEnabled, to: \.screenshotTimestampEnabled, value: newValue) }
    }
    var screenshotTimestampPosition: ScreenshotTimestampPosition {
        get { read(\.screenshotTimestampPosition, from: \.screenshotTimestampPosition) }
        set { write(\.screenshotTimestampPosition, to: \.screenshotTimestampPosition, value: newValue) }
    }
    var screenshotTimestampFormat: ScreenshotTimestampFormat {
        get { read(\.screenshotTimestampFormat, from: \.screenshotTimestampFormat) }
        set { write(\.screenshotTimestampFormat, to: \.screenshotTimestampFormat, value: newValue) }
    }
    var screenshotTimestampColorHex: String {
        get { read(\.screenshotTimestampColorHex, from: \.screenshotTimestampColorHex) }
        set { write(\.screenshotTimestampColorHex, to: \.screenshotTimestampColorHex, value: newValue) }
    }
    var screenshotTimestampFontSize: Int {
        get { read(\.screenshotTimestampFontSize, from: \.screenshotTimestampFontSize) }
        set { write(\.screenshotTimestampFontSize, to: \.screenshotTimestampFontSize, value: newValue) }
    }
    var captureWindowShadow: Bool {
        get { read(\.captureWindowShadow, from: \.captureWindowShadow) }
        set { write(\.captureWindowShadow, to: \.captureWindowShadow, value: newValue) }
    }

    // MARK: Self-Timer

    var selfTimerDurationSeconds: Int {
        get { read(\.selfTimerDurationSeconds, from: \.selfTimerDurationSeconds) }
        set { write(\.selfTimerDurationSeconds, to: \.selfTimerDurationSeconds, value: newValue) }
    }
    var selfTimerPlayTickSound: Bool {
        get { read(\.selfTimerPlayTickSound, from: \.selfTimerPlayTickSound) }
        set { write(\.selfTimerPlayTickSound, to: \.selfTimerPlayTickSound, value: newValue) }
    }

    // MARK: Capture Presets

    var capturePresetsEnabled: Bool {
        get { read(\.capturePresetsEnabled, from: \.capturePresetsEnabled) }
        set { write(\.capturePresetsEnabled, to: \.capturePresetsEnabled, value: newValue) }
    }
    var squareCenterLockShortcut: SquareCenterLockShortcut {
        get { read(\.squareCenterLockShortcut, from: \.squareCenterLockShortcut) }
        set { write(\.squareCenterLockShortcut, to: \.squareCenterLockShortcut, value: newValue) }
    }
    var customCapturePresets: [CapturePreset] {
        get { read(\.customCapturePresets, from: \.customCapturePresets) }
        set { write(\.customCapturePresets, to: \.customCapturePresets, value: newValue) }
    }
    func removeCustomCapturePreset(at index: Int, matching preset: CapturePreset) {
        withMutation(keyPath: \.customCapturePresets) {
            settings.removeCustomCapturePreset(at: index, matching: preset)
        }
    }
    var hiddenBuiltinPresets: Set<CapturePreset> {
        get { read(\.hiddenBuiltinPresets, from: \.hiddenBuiltinPresets) }
        set { write(\.hiddenBuiltinPresets, to: \.hiddenBuiltinPresets, value: newValue) }
    }

    // MARK: Recording

    var recordingFormat: RecordingFormat {
        get { read(\.recordingFormat, from: \.recordingFormat) }
        set {
            withMutation(keyPath: \.recordingFormat) {
                lastObservedRecordingFormat = newValue
                settings.recordingFormat = newValue
            }
        }
    }
    var recordingFPS: Int {
        get {
            access(keyPath: \.recordingFPS)
            return settings.recordingFPS
        }
        set {
            withMutation(keyPath: \.recordingFPS) {
                settings.recordingFPS = newValue
                lastObservedRecordingFPS = settings.recordingFPS
            }
        }
    }
    var showCursor: Bool {
        get { read(\.showCursor, from: \.showCursor) }
        set { write(\.showCursor, to: \.showCursor, value: newValue) }
    }
    var highlightClicks: Bool {
        get { read(\.highlightClicks, from: \.highlightClicks) }
        set { write(\.highlightClicks, to: \.highlightClicks, value: newValue) }
    }
    var showKeyPressesWhileRecording: Bool {
        get { read(\.showKeyPressesWhileRecording, from: \.showKeyPressesWhileRecording) }
        set { write(\.showKeyPressesWhileRecording, to: \.showKeyPressesWhileRecording, value: newValue) }
    }
    var showCountdown: Bool {
        get { read(\.showCountdown, from: \.showCountdown) }
        set { write(\.showCountdown, to: \.showCountdown, value: newValue) }
    }
    var hideDesktopIconsWhileRecording: Bool {
        get { read(\.hideDesktopIconsWhileRecording, from: \.hideDesktopIconsWhileRecording) }
        set { write(\.hideDesktopIconsWhileRecording, to: \.hideDesktopIconsWhileRecording, value: newValue) }
    }
    var recordingCompletion: RecordingCompletion {
        get { read(\.recordingCompletion, from: \.recordingCompletion) }
        set {
            withMutation(keyPath: \.recordingCompletion) {
                lastObservedRecordingCompletion = newValue
                settings.recordingCompletion = newValue
            }
        }
    }
    var recordingAutoCopy: Bool {
        get { read(\.recordingAutoCopy, from: \.recordingAutoCopy) }
        set { write(\.recordingAutoCopy, to: \.recordingAutoCopy, value: newValue) }
    }
    var rememberLastRecordingArea: Bool {
        get { read(\.rememberLastRecordingArea, from: \.rememberLastRecordingArea) }
        set { write(\.rememberLastRecordingArea, to: \.rememberLastRecordingArea, value: newValue) }
    }

    // MARK: Camera

    var cameraPiPFadeOnHover: Bool {
        get { read(\.cameraPiPFadeOnHover, from: \.cameraPiPFadeOnHover) }
        set { write(\.cameraPiPFadeOnHover, to: \.cameraPiPFadeOnHover, value: newValue) }
    }
    var cameraPiPClickThrough: Bool {
        get { read(\.cameraPiPClickThrough, from: \.cameraPiPClickThrough) }
        set { write(\.cameraPiPClickThrough, to: \.cameraPiPClickThrough, value: newValue) }
    }

    // MARK: Quick Access

    var quickAccessCardSize: QuickAccessCardSize {
        get { read(\.quickAccessCardSize, from: \.quickAccessCardSize) }
        set { write(\.quickAccessCardSize, to: \.quickAccessCardSize, value: newValue) }
    }
    var quickAccessPosition: QuickAccessPosition {
        get { read(\.quickAccessPosition, from: \.quickAccessPosition) }
        set { write(\.quickAccessPosition, to: \.quickAccessPosition, value: newValue) }
    }
    var quickAccessFollowsPointer: Bool {
        get { read(\.quickAccessFollowsPointer, from: \.quickAccessFollowsPointer) }
        set { write(\.quickAccessFollowsPointer, to: \.quickAccessFollowsPointer, value: newValue) }
    }
    var quickAccessSwipeGestures: Bool {
        get {
            access(keyPath: \.quickAccessSwipeGestures)
            return settings.quickAccessSwipeGestures
        }
        set {
            withMutation(keyPath: \.quickAccessSwipeGestures) {
                settings.quickAccessSwipeGestures = newValue
            }
        }
    }
    var quickAccessCloseAfterDrag: Bool {
        get { read(\.quickAccessCloseAfterDrag, from: \.quickAccessCloseAfterDrag) }
        set { write(\.quickAccessCloseAfterDrag, to: \.quickAccessCloseAfterDrag, value: newValue) }
    }
    var quickAccessAutoClose: Bool {
        get { read(\.quickAccessAutoClose, from: \.quickAccessAutoClose) }
        set { write(\.quickAccessAutoClose, to: \.quickAccessAutoClose, value: newValue) }
    }
    var quickAccessAutoCloseInterval: Int {
        get { read(\.quickAccessAutoCloseInterval, from: \.quickAccessAutoCloseInterval) }
        set { write(\.quickAccessAutoCloseInterval, to: \.quickAccessAutoCloseInterval, value: newValue) }
    }

    // MARK: Export

    var exportQuality: ExportQuality {
        get { read(\.exportQuality, from: \.exportQuality) }
        set { write(\.exportQuality, to: \.exportQuality, value: newValue) }
    }
    var videoExportCodec: VideoCodec {
        get {
            access(keyPath: \.videoExportCodec)
            return settings.videoExportCodec
        }
        set {
            withMutation(keyPath: \.videoExportCodec) {
                settings.videoExportCodec = newValue
            }
        }
    }
    var exportLocation: URL {
        read(\.exportLocation, from: \.exportLocation)
    }
    func setExportLocation(_ url: URL) {
        withMutation(keyPath: \.exportLocation) {
            settings.setExportLocation(url)
        }
    }
    var screenshotFilenameTemplate: String {
        get { read(\.screenshotFilenameTemplate, from: \.screenshotFilenameTemplate) }
        set { write(\.screenshotFilenameTemplate, to: \.screenshotFilenameTemplate, value: newValue) }
    }
    func resetScreenshotFilenameTemplate() {
        screenshotFilenameTemplate = FileNaming.defaultScreenshotTemplate
    }
    var screenshotFilenamePreview: String {
        FileNaming.generateFileName(
            for: .screenshot,
            format: screenshotOutputFormat.fileFormat,
            date: Self.filenamePreviewDate,
            sourceAppName: "Safari",
            sourceWindowTitle: "Example Window",
            template: screenshotFilenameTemplate
        )
    }

    // MARK: OCR

    var ocrKeepLineBreaks: Bool {
        get { read(\.ocrKeepLineBreaks, from: \.ocrKeepLineBreaks) }
        set { write(\.ocrKeepLineBreaks, to: \.ocrKeepLineBreaks, value: newValue) }
    }
    var ocrDetectLinks: Bool {
        get { read(\.ocrDetectLinks, from: \.ocrDetectLinks) }
        set { write(\.ocrDetectLinks, to: \.ocrDetectLinks, value: newValue) }
    }

    // MARK: Translation

    var translationTargetLanguage: String {
        get { read(\.translationTargetLanguage, from: \.translationTargetLanguage) }
        set { write(\.translationTargetLanguage, to: \.translationTargetLanguage, value: newValue) }
    }
    var translationProvider: TranslationProviderKind {
        get { read(\.translationProvider, from: \.translationProvider) }
        set { write(\.translationProvider, to: \.translationProvider, value: newValue) }
    }
    var translationProviderModel: String {
        get { read(\.translationProviderModel, from: \.translationProviderModel) }
        set { write(\.translationProviderModel, to: \.translationProviderModel, value: newValue) }
    }
    var translationProviderEndpoint: String {
        get { read(\.translationProviderEndpoint, from: \.translationProviderEndpoint) }
        set { write(\.translationProviderEndpoint, to: \.translationProviderEndpoint, value: newValue) }
    }
    func translationAPIKey() -> String {
        settings.translationAPIKey() ?? ""
    }
    func setTranslationAPIKey(_ value: String) throws {
        try settings.setTranslationAPIKey(value)
    }
    func testTranslationProviderConnection() async throws {
        let provider = settings.translationProvider
        let config = TranslationProviderConfiguration(
            apiKey: settings.translationAPIKey() ?? "",
            endpoint: settings.translationProviderEndpoint,
            model: settings.translationProviderModel
        )
        let target = settings.translationTargetLanguage
        try await testTranslationProviderConnection(
            provider: provider,
            config: config,
            targetLanguage: target
        )
    }

    typealias ProviderTranslator = @Sendable (
        String,
        String,
        TranslationProviderKind,
        TranslationProviderConfiguration,
        NetworkPolicy
    ) async throws -> ProviderTranslationResult

    func testTranslationProviderConnection(
        provider: TranslationProviderKind,
        config: TranslationProviderConfiguration,
        targetLanguage: String,
        translator: ProviderTranslator = { text, target, provider, config, policy in
            try await ProviderTranslationService.translate(
                text: text,
                target: target,
                provider: provider,
                config: config,
                networkPolicy: policy
            )
        }
    ) async throws {
        guard !networkPolicy.isOffline else {
            throw ProviderTranslationError.offline
        }
        guard provider != .apple else { return }
        let result = try await translator(
            "hello",
            targetLanguage,
            provider,
            config,
            networkPolicy
        )
        if result.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            throw ProviderTranslationError.badResponse
        }
    }
    var translationAutoCopy: Bool {
        get { read(\.translationAutoCopy, from: \.translationAutoCopy) }
        set { write(\.translationAutoCopy, to: \.translationAutoCopy, value: newValue) }
    }
    var translationShowOriginal: Bool {
        get { read(\.translationShowOriginal, from: \.translationShowOriginal) }
        set { write(\.translationShowOriginal, to: \.translationShowOriginal, value: newValue) }
    }
    var translationAutoDismiss: TranslationAutoDismiss {
        get { read(\.translationAutoDismiss, from: \.translationAutoDismiss) }
        set { write(\.translationAutoDismiss, to: \.translationAutoDismiss, value: newValue) }
    }

    // MARK: Permissions

    func permissionStatus(for kind: PermissionKind) -> PermissionAuthorizationStatus {
        switch kind {
        case .screenRecording:
            screenRecordingGranted ? .authorized : .denied
        case .accessibility:
            accessibilityGranted ? .authorized : .denied
        case .inputMonitoring:
            inputMonitoringGranted ? .authorized : .denied
        case .camera:
            cameraStatus
        case .microphone:
            microphoneStatus
        case .speechRecognition:
            speechRecognitionStatus
        }
    }

    func refreshPermissions() async {
        await permissionManager.refreshAll()
        updatePermissionSnapshot()
    }

    func requestPermission(_ kind: PermissionKind) async {
        await permissionManager.requestOrOpenSettings(for: kind)
        updatePermissionSnapshot()
    }

    func openPermissionSettings(_ kind: PermissionKind) {
        permissionManager.openSettings(for: kind)
    }

    private func updatePermissionSnapshot() {
        screenRecordingGranted = permissionManager.screenRecordingGranted
        accessibilityGranted = permissionManager.accessibilityGranted
        inputMonitoringGranted = permissionManager.inputMonitoringGranted
        cameraGranted = permissionManager.cameraGranted
        microphoneGranted = permissionManager.microphoneGranted
        speechRecognitionGranted = permissionManager.speechRecognitionGranted
        cameraStatus = permissionManager.cameraStatus
        microphoneStatus = permissionManager.microphoneStatus
        speechRecognitionStatus = permissionManager.speechRecognitionStatus
    }

    // MARK: Cloud Share

    var isCloudShareConfigured: Bool {
        read(\.isCloudShareConfigured, from: \.isCloudShareConfigured)
    }
    var cloudShareProvider: String? {
        get { read(\.cloudShareProvider, from: \.cloudShareProvider) }
        set { writeCloudShare(\.cloudShareProvider, to: \.cloudShareProvider, value: newValue) }
    }
    var cloudShareURLPrefix: String? {
        get { read(\.cloudShareURLPrefix, from: \.cloudShareURLPrefix) }
        set { writeCloudShare(\.cloudShareURLPrefix, to: \.cloudShareURLPrefix, value: newValue) }
    }
    var cloudShareAccountID: String? {
        get { read(\.cloudShareAccountID, from: \.cloudShareAccountID) }
        set { writeCloudShare(\.cloudShareAccountID, to: \.cloudShareAccountID, value: newValue) }
    }
    var cloudShareBucket: String? {
        get { read(\.cloudShareBucket, from: \.cloudShareBucket) }
        set { writeCloudShare(\.cloudShareBucket, to: \.cloudShareBucket, value: newValue) }
    }
    var cloudShareRegion: String? {
        get { read(\.cloudShareRegion, from: \.cloudShareRegion) }
        set { writeCloudShare(\.cloudShareRegion, to: \.cloudShareRegion, value: newValue) }
    }
    var cloudShareEndpoint: String? {
        get { read(\.cloudShareEndpoint, from: \.cloudShareEndpoint) }
        set { write(\.cloudShareEndpoint, to: \.cloudShareEndpoint, value: newValue) }
    }
    var cloudSharePathPrefix: String? {
        get { read(\.cloudSharePathPrefix, from: \.cloudSharePathPrefix) }
        set { write(\.cloudSharePathPrefix, to: \.cloudSharePathPrefix, value: newValue) }
    }
    var cloudShareCopyLinkWhenUploadStarts: Bool {
        get { read(\.cloudShareCopyLinkWhenUploadStarts, from: \.cloudShareCopyLinkWhenUploadStarts) }
        set { write(\.cloudShareCopyLinkWhenUploadStarts, to: \.cloudShareCopyLinkWhenUploadStarts, value: newValue) }
    }
    var cloudShareAutoUploadEnabled: Bool {
        get { read(\.cloudShareAutoUploadEnabled, from: \.cloudShareAutoUploadEnabled) }
        set { write(\.cloudShareAutoUploadEnabled, to: \.cloudShareAutoUploadEnabled, value: newValue) }
    }

    // MARK: Version

    var appVersion: String {
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0.0"
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "1"
        return "\(version) (\(build))"
    }
}
