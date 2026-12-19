// App/Sources/Capture/CaptureCoordinator.swift
import AppKit
import Combine
import CoreImage
import Observation
import os
import UniformTypeIdentifiers
import UserNotifications
import AnnotationKit
import CaptureKit
import OCRKit
import SharedKit
import ShareKit

@MainActor
@Observable
final class CaptureCoordinator {
    private let settings: AppSettings
    private let pointerLocation: () -> NSPoint
    private let capturePasteboard: NSPasteboard
    private var overlayWindows: [CaptureOverlayWindow] = []
    private var isSelectionFlowStarting = false
    private var pendingSelectionWorkItem: DispatchWorkItem?
    private var pendingSelectionTask: Task<Void, Never>?
    private var windowEnumerationTask: Task<Void, Never>?
    private var selectionGeneration: UInt64 = 0
    private var clipboardWriteGeneration: UInt64 = 0
    /// Stack of active preview windows:
    /// - `[0]` is the OLDEST preview, anchored at the bottom-left primary slot
    /// - `[N]` is the NEWEST preview, sitting at the top of the visual stack
    /// - New captures append to the end, growing the stack upward
    /// - When the stack overflows, `[0]` (the oldest) slides off-screen to
    ///   the left and the rest shift down one slot
    private var quickAccessWindows: [QuickAccessWindow] = []
    @ObservationIgnored private var quickAccessHideDepth = 0
    @ObservationIgnored private var hiddenQuickAccessWindows: [QuickAccessWindow] = []
    @ObservationIgnored private var deferredQuickAccessPresentations: [(window: QuickAccessWindow, sourceFrame: NSRect?)] = []
    @ObservationIgnored private var quickAccessHideCommitTask: Task<Void, Never>?
    @ObservationIgnored private var quickAccessHideCommitGeneration: UInt64 = 0
    @ObservationIgnored private var quickAccessDisplayTimer: Timer?
    @ObservationIgnored private var quickAccessDisplayChanges: AnyCancellable?
    /// Brings back the last Quick Access screenshot that was closed, timed out or pushed out of the stack.
    /// ponytail: only the last one, so at most one extra screenshot is kept in memory.
    private var reopenLastClosedQuickAccess: (() -> Void)?
    /// Maximum previews kept on-screen. Oldest is evicted when exceeded.
    private let maxQuickAccessStackSize = 5
    private var quickAccessPreviewWindow: QuickAccessPreviewWindow?
    private(set) var annotationWindow: AnnotationEditorWindow?
    private var inlineAnnotationWindow: InlineAnnotationEditorWindow?
    private var allInOneToolbarWindow: CaptureAllInOneToolbarWindow?
    private var pinnedControllers: [PinnedScreenshotController] = []
    /// Opaque freeze-screen windows (one per display) that replace the live desktop
    private var freezeWindows: [NSWindow] = []
    /// Passive 0.38-alpha dimming overlays kept on non-active displays while All-in-One is active.
    private var secondaryDimWindows: [NSWindow] = []
    @ObservationIgnored private var needsOverlayDismissCommitWait = false
    private var scrollCaptureController: ScrollCaptureController?
    private(set) var longCaptureOverlay: LongCaptureOverlay?
    @ObservationIgnored var makeScrollCaptureController: (ScrollCaptureConfig) -> ScrollCaptureController = {
        ScrollCaptureController(config: $0)
    }
    @ObservationIgnored var scheduleScrollUpdate: @Sendable (@escaping @MainActor @Sendable () -> Void) -> Void = { update in
        Task { @MainActor in update() }
    }
    private(set) var subtitleWindow: SubtitleCaptureWindow?
    private var isOpeningSubtitles = false
    private var isAllInOneActionInFlight = false
    private var isInAtomicWindowSwap = false
    private var selfTimerHUD: SelfTimerHUD?
    private(set) var toastWindow: ToastWindow?

    var isCaptureSelectionActive: Bool {
        isSelectionFlowStarting
            || !overlayWindows.isEmpty
            || allInOneToolbarWindow != nil
            || selfTimerHUD != nil
            || longCaptureOverlay != nil
            || isOpeningSubtitles
    }

    var lastCaptureResult: CaptureResult?
    var ocrCoordinator: OCRCoordinator?
    var translationCoordinator: TranslationCoordinator?
    var recordingCoordinator: RecordingCoordinator?
    var shareCoordinator: ShareCoordinator?

    /// Post-capture action override. When set, ignores Settings toggles.
    private(set) var pendingAction: PostCaptureAction = .default
    private var pendingSourceApplication: SourceApplication?

    struct SourceApplication: Equatable, Sendable {
        let name: String?
        let bundleIdentifier: String?
    }

    /// User's answer to the "Overwrite Original" / "Save as New Copy" prompt
    /// shown when saving a file opened from disk (see `handleOpenedFileSave`).
    enum OpenedImageSaveChoice {
        case overwrite
        case saveAsCopy
        case cancel
    }

    enum PostCaptureAction {
        case `default`    // Copy to clipboard + optional Show Preview / Auto Save / Cloud Share
        case clipboard    // Copy to clipboard only, no preview
        case annotate     // Open the full annotation editor directly
        case inlineAnnotate // Open the All-in-One inline annotation editor
        case ocr          // Open visual OCR directly
        case translate
        case pin          // Pin selected capture to screen
        case save         // Save to file only, no preview
        case share        // Upload to cloud, skip Quick Access

        var playsShutterSound: Bool {
            switch self {
            case .annotate, .inlineAnnotate:
                false
            case .default, .clipboard, .ocr, .translate, .pin, .save, .share:
                true
            }
        }
    }

    init(
        settings: AppSettings,
        capturePasteboard: NSPasteboard = .general,
        pointerLocation: @escaping () -> NSPoint = { NSEvent.mouseLocation }
    ) {
        self.settings = settings
        self.pointerLocation = pointerLocation
        self.capturePasteboard = capturePasteboard
    }

    private func rememberSourceApplication() {
        pendingSourceApplication = currentSourceApplication()
    }

    private func currentSourceApplication() -> SourceApplication? {
        guard let app = NSWorkspace.shared.frontmostApplication else { return nil }
        if app.bundleIdentifier == Bundle.main.bundleIdentifier {
            return nil
        }

        let name = app.localizedName?.trimmingCharacters(in: .whitespacesAndNewlines)
        let bundleIdentifier = app.bundleIdentifier
        guard !(name?.isEmpty ?? true) || bundleIdentifier != nil else { return nil }
        return SourceApplication(name: name, bundleIdentifier: bundleIdentifier)
    }

    private func captureResult(_ result: CaptureResult, applying source: SourceApplication?) -> CaptureResult {
        guard let source,
              result.appName == nil || result.appBundleIdentifier == nil else {
            return result
        }

        return CaptureResult(
            image: result.image,
            mode: result.mode,
            captureRect: result.captureRect,
            windowName: result.windowName,
            appName: result.appName ?? source.name,
            appBundleIdentifier: result.appBundleIdentifier ?? source.bundleIdentifier,
            timestamp: result.timestamp,
            displayID: result.displayID
        )
    }

    private func captureResultWithPendingSource(_ result: CaptureResult) -> CaptureResult {
        defer { pendingSourceApplication = nil }
        return captureResult(result, applying: pendingSourceApplication)
    }

    struct CaptureMetadataSnapshot: Equatable {
        let action: PostCaptureAction
        let sourceApplication: SourceApplication?
        let automatedCaptureDeadline: Date?
    }

    /// Captures and resets capture-specific pending state synchronously before
    /// an async capture suspends, so a concurrent shortcut cannot have its
    /// `pendingAction` or `pendingSourceApplication` consumed or overwritten.
    func takeCaptureMetadataSnapshot(sourceApplication: SourceApplication? = nil) -> CaptureMetadataSnapshot {
        let snapshot = CaptureMetadataSnapshot(
            action: pendingAction,
            sourceApplication: sourceApplication ?? pendingSourceApplication ?? currentSourceApplication(),
            automatedCaptureDeadline: automatedCaptureDeadline
        )
        pendingAction = .default
        pendingSourceApplication = nil
        automatedCaptureDeadline = nil
        return snapshot
    }

    nonisolated private static func timestampedResultIfNeeded(
        _ result: CaptureResult,
        options: ScreenshotTimestampOptions
    ) -> CaptureResult {
        guard options.isEnabled,
              let image = ScreenshotTimestampRenderer.render(
                image: result.image,
                date: result.timestamp,
                options: options
              ) else {
            return result
        }

        return CaptureResult(
            image: image,
            mode: result.mode,
            captureRect: result.captureRect,
            windowName: result.windowName,
            appName: result.appName,
            appBundleIdentifier: result.appBundleIdentifier,
            timestamp: result.timestamp,
            displayID: result.displayID
        )
    }

    private func timestampedResultIfNeeded(_ result: CaptureResult) -> CaptureResult {
        Self.timestampedResultIfNeeded(result, options: settings.screenshotTimestampOptions)
    }

    nonisolated private static func beautifiedResultIfNeeded(
        _ result: CaptureResult,
        style: BeautifySettings?
    ) -> CaptureResult {
        guard let style,
              let image = BeautifyRenderer.render(image: result.image, settings: style) else {
            return result
        }

        return CaptureResult(
            image: image,
            mode: result.mode,
            captureRect: result.captureRect,
            windowName: result.windowName,
            appName: result.appName,
            appBundleIdentifier: result.appBundleIdentifier,
            timestamp: result.timestamp,
            displayID: result.displayID
        )
    }

    func resolvedBeautifyStyle(for action: PostCaptureAction) -> BeautifySettings? {
        // Editors start from the plain capture so Beautify stays adjustable there.
        guard settings.autoBeautifyScreenshots,
              ![.pin, .ocr, .translate, .annotate, .inlineAnnotate].contains(action) else { return nil }
        var style = BeautifySettings.saved(settings: settings)
        style.isEnabled = true
        return style.resolvedForBackgroundRendering()
    }

    private func beautifiedResultIfNeeded(_ result: CaptureResult, action: PostCaptureAction) -> CaptureResult {
        Self.beautifiedResultIfNeeded(result, style: resolvedBeautifyStyle(for: action))
    }

    func captureArea() {
        startAreaCapture(action: .default)
    }

    func captureAreaToClipboard() {
        startAreaCapture(action: .clipboard)
    }

    func captureAreaAndAnnotate() {
        startAreaCapture(action: .annotate)
    }

    func captureAreaAndPin() {
        startAreaCapture(action: .pin)
    }

    func pinFromClipboard(pasteboard: NSPasteboard = .general) {
        let screen = NSScreen.screens.first {
            NSMouseInRect(NSEvent.mouseLocation, $0.frame, false)
        } ?? NSScreen.main

        switch ClipboardPinContentReader.render(
            from: pasteboard,
            visibleFrame: screen?.visibleFrame
        ) {
        case let .image(image):
            pinRenderedImage(
                image,
                anchor: screen?.frame,
                sourceAppName: String(localized: "Clipboard"),
                activatesApp: false
            )
        case .tooLarge:
            showToast(
                String(localized: "Clipboard content is too large to pin"),
                icon: "exclamationmark.triangle",
                iconColor: .systemYellow
            )
        case .unsupported:
            showToast(
                String(localized: "No supported content found on clipboard"),
                icon: "doc.on.clipboard",
                iconColor: .systemYellow
            )
        }
    }

    func editClipboardImage() {
        guard let image = ClipboardImageReader.image() else {
            showToast(
                String(localized: "No image found on clipboard"),
                icon: "photo.on.rectangle.angled",
                iconColor: .systemYellow
            )
            return
        }

        let screen = NSScreen.screens.first { NSMouseInRect(NSEvent.mouseLocation, $0.frame, false) }
            ?? NSScreen.main
        let result = CaptureResult(
            image: image,
            mode: .area,
            captureRect: CGRect(x: 0, y: 0, width: image.width, height: image.height),
            appName: String(localized: "Clipboard"),
            displayID: screen?.displayID ?? CGMainDisplayID()
        )
        openAnnotationEditor(result, anchorScreen: screen)
    }

    /// Test seam — injected by tests so no real NSOpenPanel appears.
    var openPanelURLsProvider: (() -> [URL])?

    @discardableResult
    func openImageFiles(_ urls: [URL]) -> Bool {
        let candidates = urls.filter(ImageFileReader.isSupported)
        guard let (url, image) = candidates.lazy
            .compactMap({ candidateURL in ImageFileReader.image(at: candidateURL).map { (candidateURL, $0) } })
            .first
        else {
            if !urls.isEmpty {
                showToast(
                    String(localized: "Couldn't open image"),
                    icon: "photo.on.rectangle.angled",
                    iconColor: .systemYellow
                )
            }
            return false
        }

        let screen = NSScreen.screens.first { NSMouseInRect(NSEvent.mouseLocation, $0.frame, false) }
            ?? NSScreen.main
        let result = CaptureResult(
            image: image,
            mode: .area,
            captureRect: CGRect(x: 0, y: 0, width: image.width, height: image.height),
            appName: url.deletingPathExtension().lastPathComponent,
            displayID: screen?.displayID ?? CGMainDisplayID()
        )

        if candidates.count > 1 {
            showToast(
                String(localized: "Opened 1 of \(candidates.count) images"),
                icon: "photo.on.rectangle.angled",
                iconColor: .systemYellow
            )
        }

        openAnnotationEditor(result, anchorScreen: screen, openedFileURL: url)
        return true
    }

    func openImageFilesWithPanel() {
        if let openPanelURLsProvider {
            let urls = openPanelURLsProvider()
            if !urls.isEmpty { openImageFiles(urls) }
            return
        }
        let panel = NSOpenPanel()
        panel.allowedContentTypes = ImageFileReader.supportedContentTypes
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        // Presented on a later turn (it can be invoked from a menu action);
        // prepareForModalSession activates this LSUIElement app first.
        SavePanelPresentation.presentOpenPanel(panel) { [weak self] urls in
            guard let self, !urls.isEmpty else { return }
            self.openImageFiles(urls)
        }
    }

    /// Test seam — injected by tests so no real NSAlert appears.
    var saveChoicePrompt: ((URL) -> OpenedImageSaveChoice)?

    /// Save handler for a file opened from disk (vs. a fresh capture).
    /// Returns `false` when the user cancels (window should stay open).
    @discardableResult
    func handleOpenedFileSave(
        _ rendered: CGImage,
        originalURL: URL,
        sourceAppName: String?,
        sourceWindowTitle: String?,
        date: Date
    ) -> Bool {
        switch settings.openedImageSaveBehavior {
        case .overwrite:
            return overwriteOriginalFile(rendered, at: originalURL)
        case .copy:
            saveRenderedImage(rendered, sourceAppName: sourceAppName, sourceWindowTitle: sourceWindowTitle, date: date)
            return true
        case .ask:
            let choice = saveChoicePrompt?(originalURL) ?? promptSaveChoice(for: originalURL)
            switch choice {
            case .overwrite:
                return overwriteOriginalFile(rendered, at: originalURL)
            case .saveAsCopy:
                saveRenderedImage(rendered, sourceAppName: sourceAppName, sourceWindowTitle: sourceWindowTitle, date: date)
                return true
            case .cancel:
                return false
            }
        }
    }

    private func promptSaveChoice(for url: URL) -> OpenedImageSaveChoice {
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = String(localized: "Save changes to \"\(url.lastPathComponent)\"?")
        alert.informativeText = String(localized: "You can overwrite the original file or save your annotations as a new file.")
        alert.addButton(withTitle: String(localized: "Save as New Copy"))
        alert.addButton(withTitle: String(localized: "Overwrite Original"))
        alert.addButton(withTitle: String(localized: "Cancel"))

        NSApp.activate(ignoringOtherApps: true)
        switch alert.runModal() {
        case .alertFirstButtonReturn:
            return .saveAsCopy
        case .alertSecondButtonReturn:
            return .overwrite
        default:
            return .cancel
        }
    }

    @MainActor
    final class OverwriteOperationState {
        var isOverwriting = false
        weak var editorWindow: AnnotationEditorWindow?
    }

    /// Asynchronous opened-file save used by interactive editor actions so
    /// image encoding and atomic writes never block the main thread.
    ///
    /// Returns `true` only when the editor can close immediately (`.copy` /
    /// `.saveAsCopy`). For `.overwrite`, returns `false` so the editor stays
    /// open while the background write runs, and invokes `onOverwriteCompleted`
    /// on `@MainActor` with `true` only if the overwrite succeeded (leaving the
    /// editor open for Save As on failure).
    @discardableResult
    func handleOpenedFileSaveAsync(
        _ rendered: CGImage,
        originalURL: URL,
        sourceAppName: String?,
        sourceWindowTitle: String?,
        date: Date,
        overwriteState: OverwriteOperationState = OverwriteOperationState(),
        onOverwriteCompleted: (@MainActor (Bool) -> Void)? = nil
    ) -> Bool {
        guard !overwriteState.isOverwriting else { return false }

        let choice: OpenedImageSaveChoice
        switch settings.openedImageSaveBehavior {
        case .overwrite:
            choice = .overwrite
        case .copy:
            choice = .saveAsCopy
        case .ask:
            choice = saveChoicePrompt?(originalURL) ?? promptSaveChoice(for: originalURL)
        }

        switch choice {
        case .overwrite:
            overwriteState.isOverwriting = true
            overwriteState.editorWindow?.beginExternalSave()
            overwriteOriginalFileAsync(rendered, at: originalURL) { didOverwrite in
                overwriteState.isOverwriting = false
                overwriteState.editorWindow?.endExternalSave()
                onOverwriteCompleted?(didOverwrite)
            }
            return false
        case .saveAsCopy:
            saveRenderedImageAsync(
                rendered,
                sourceAppName: sourceAppName,
                sourceWindowTitle: sourceWindowTitle,
                date: date
            )
            return true
        case .cancel:
            return false
        }
    }

    private func overwriteOriginalFileAsync(
        _ rendered: CGImage,
        at url: URL,
        completion: (@MainActor (Bool) -> Void)? = nil
    ) {
        Task { @MainActor [weak self] in
            let didOverwrite = await Task.detached(priority: .userInitiated) {
                Self.encodeAndOverwriteOriginalFile(rendered, at: url)
            }.value
            if !didOverwrite {
                self?.showToast(
                    String(localized: "Couldn't overwrite file"),
                    icon: "exclamationmark.triangle",
                    iconColor: .systemRed
                )
            }
            completion?(didOverwrite)
        }
    }

    nonisolated private static func encodeAndOverwriteOriginalFile(_ rendered: CGImage, at url: URL) -> Bool {
        guard let data = ImageFileWriter.data(from: rendered, matchingFormatOf: url) else {
            return false
        }
        do {
            try data.write(to: url, options: .atomic)
            return true
        } catch {
            return false
        }
    }

    @discardableResult
    private func overwriteOriginalFile(_ rendered: CGImage, at url: URL) -> Bool {
        guard Self.encodeAndOverwriteOriginalFile(rendered, at: url) else {
            showToast(
                String(localized: "Couldn't overwrite file"),
                icon: "exclamationmark.triangle",
                iconColor: .systemRed
            )
            return false
        }
        return true
    }

    func captureAreaAndShare() {
        logDiagnostic("Capture and Share shortcut invoked")
        // Gate: Cloud Share not configured → ask AppDelegate (via notification) to
        // open Preferences → Cloud Share tab. We avoid `NSApp.delegate as? AppDelegate`
        // because the cast fails under SwiftUI's @NSApplicationDelegateAdaptor proxying.
        guard shareCoordinator != nil else {
            logDiagnostic("Cloud Share shortcut blocked: coordinator not configured")
            NotificationCenter.default.post(
                name: .openScreenshotSettings,
                object: PreferencesTab.cloudShare
            )
            return
        }

        // Upload requests are serialized by ShareCoordinator, so a capture made
        // during another upload waits in FIFO order instead of being dropped.
        startAreaCapture(action: .share)
    }

    func captureAllInOne() {
        guard !isCaptureSelectionActive else { return }
        isSelectionFlowStarting = true
        pendingAction = .default
        rememberSourceApplication()
        scheduleSelectionStart { [weak self] in
            self?.showFrozenAllInOneOverlay()
        }
    }

    private func startAreaCapture(action: PostCaptureAction) {
        guard !isCaptureSelectionActive else { return }
        pendingAction = action
        isSelectionFlowStarting = true
        rememberSourceApplication()
        // Always freeze the screen first, then show the selection overlay on top
        // of the frozen backdrop. Freezing captures the current frame (including
        // any open dropdowns/popovers/menus) BEFORE the overlay takes key-window
        // status and dismisses that transient UI. See showFrozenOverlay().
        scheduleSelectionStart { [weak self] in
            self?.showFrozenOverlay()
        }
    }

    private func scheduleSelectionStart(_ action: @escaping () -> Void) {
        pendingSelectionWorkItem?.cancel()
        let workItem = DispatchWorkItem(block: action)
        pendingSelectionWorkItem = workItem
        DispatchQueue.main.async(execute: workItem)
    }

    func captureFullscreen() {
        let metadataSnapshot = takeCaptureMetadataSnapshot(sourceApplication: currentSourceApplication())
        // Capture the display the user is currently looking at (the one
        // containing the mouse cursor), not unconditionally the primary.
        // For keyboard-shortcut invocations this matches where attention is;
        // for menu-bar clicks the mouse is on the screen whose menu bar was
        // clicked. Fall back to `NSScreen.main` then the primary CGDisplay
        // so we never end up with no target at all.
        let mouseLocation = NSEvent.mouseLocation
        let targetScreen = NSScreen.screens.first { $0.frame.contains(mouseLocation) }
            ?? NSScreen.main
        let displayID = targetScreen?.displayID ?? CGMainDisplayID()
        let screenFrameSize = targetScreen?.frame.size ?? .zero
        settings.lastCaptureSelection = .fullscreen(screenID: displayID)

        Task {
            // Freeze the display BEFORE any focus change so open
            // dropdowns/popovers/menus are baked into the capture. CGDisplayCreateImage
            // does not include the cursor, so we draw it back onto the frozen frame
            // when the user has opted into cursor-inclusive screenshots.
            if let image = await self.withQuickAccessHidden({
                await Task.detached(priority: .userInitiated) {
                    Self.syncCaptureDisplay(displayID)
                }.value
            }) {
                let fullScreenRect = CGRect(origin: .zero, size: screenFrameSize)
                let outputImage = targetScreen.flatMap {
                    self.cursorCompositedIfNeeded(on: image, selectionRect: fullScreenRect, screen: $0)
                } ?? image
                let result = CaptureResult(
                    image: outputImage,
                    mode: .fullscreen,
                    captureRect: CGDisplayBounds(displayID),
                    displayID: displayID
                )
                self.handleCaptureResult(result, metadataSnapshot: metadataSnapshot)
                return
            }

            do {
                let result = try await self.withQuickAccessHidden {
                    try await ScreenCaptureManager.captureFullscreen(
                        displayID: displayID,
                        showsCursor: self.settings.screenshotShowsCursor
                    )
                }
                self.handleCaptureResult(result, metadataSnapshot: metadataSnapshot)
            } catch {
                print("Fullscreen capture failed: \(error)")
            }
        }
    }

    func captureScrolling() {
        guard !isCaptureSelectionActive else { return }
        isSelectionFlowStarting = true
        pendingAction = .default
        rememberSourceApplication()
        // Freeze first (preserves open dropdowns), then select area on the
        // frozen backdrop. After selection, dismiss the freeze layer and run
        // the live scrolling capture on the real desktop.
        scheduleSelectionStart { [weak self] in
            self?.showFrozenOverlay { rect, screen, _ in
                self?.startScrollingCapture(rect: rect, screen: screen)
            }
        }
    }

    private func beginSubtitleRequest() -> Bool {
        guard !isCaptureSelectionActive else { return false }
        if let subtitleWindow, let screen = NSScreen.main {
            subtitleWindow.show(on: screen)
            return false
        }
        return true
    }

    func captureSubtitles() {
        guard beginSubtitleRequest() else { return }
        isSelectionFlowStarting = true
        pendingAction = .default
        rememberSourceApplication()
        scheduleSelectionStart { [weak self] in
            self?.showFrozenOverlay { [weak self] rect, screen, frozenImage in
                self?.startSubtitleCapture(rect: rect, screen: screen, frozenImage: frozenImage)
            }
        }
    }

    func openSubtitleVideo() {
        guard beginSubtitleRequest() else { return }
        let open: @MainActor ([URL]) -> Void = { [weak self] urls in
            guard let url = urls.first, let screen = NSScreen.main else { return }
            self?.openSubtitles(.video(url), on: screen)
        }
        if let openPanelURLsProvider {
            open(openPanelURLsProvider())
            return
        }
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.movie]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        SavePanelPresentation.presentOpenPanel(panel, completion: open)
    }

    private enum SubtitleInput {
        case screen(CGRect, CGImage?, SourceApplication?)
        case video(URL)
    }

    private func startSubtitleCapture(rect: CGRect, screen: NSScreen, frozenImage: CGImage?) {
        let app = pendingSourceApplication
        pendingSourceApplication = nil
        openSubtitles(.screen(rect, frozenImage, app), on: screen)
    }

    private func openSubtitles(_ input: SubtitleInput, on screen: NSScreen) {
        guard longCaptureOverlay == nil, !isOpeningSubtitles else { return }
        if let subtitleWindow {
            subtitleWindow.show(on: screen)
            return
        }
        isOpeningSubtitles = true
        Task {
            defer { isOpeningSubtitles = false }
            do {
                let session: SubtitleSession
                let captureRect: CGRect
                let sourceApp: SourceApplication?
                let displayID = screen.displayID
                switch input {
                case .screen(let rect, let frozenImage, let app):
                    let selection = try SubtitleScreenSelection(
                        rect: rect, screenSize: screen.frame.size, frozenImage: frozenImage
                    )
                    captureRect = selection.captureRect
                    session = try await SubtitleSession(
                        source: .screen(displayID: displayID, selection: selection), firstFrame: selection.firstFrame
                    )
                    sourceApp = app
                case .video(let url):
                    session = try await SubtitleSession(source: .video(url: url))
                    captureRect = .zero
                    sourceApp = nil
                }
                let window = SubtitleCaptureWindow(session: session)
                window.onClose = { [weak self, weak window] in
                    guard let self, let window, self.subtitleWindow === window else { return }
                    if self.longCaptureOverlay?.model.subtitles === window {
                        self.closeLongCaptureOverlay()
                    }
                    self.subtitleWindow = nil
                }
                window.onOutput = { [weak self] image, output in
                    guard let self else { return }
                    let id = session.stack.revisionID
                    let result = CaptureResult(
                        image: image, mode: .subtitles, captureRect: captureRect,
                        appName: sourceApp?.name, appBundleIdentifier: sourceApp?.bundleIdentifier,
                        displayID: displayID
                    )
                    switch output {
                    case .done:
                        guard self.deliverCaptureResult(result, action: .default, captureID: id) else {
                            throw CocoaError(.fileWriteUnknown)
                        }
                    case .copy, .png:
                        if case .copy = output, !self.copyScreenshotToClipboard(
                            result, captureID: id, pasteboard: self.capturePasteboard
                        ) {
                            throw CocoaError(.fileWriteUnknown)
                        }
                        self.lastCaptureResult = result
                    }
                }
                subtitleWindow = window
                switch input {
                case .screen:
                    let overlay = LongCaptureOverlay(subtitles: window)
                    longCaptureOverlay = overlay
                    let selection = CaptureDisplayGeometry.screenLocalRect(
                        fromTopLeftCaptureRect: captureRect, screenHeight: screen.frame.height
                    )
                    overlay.show(selectionRect: selection, screen: screen)
                case .video:
                    window.show(on: screen)
                }
            } catch {
                showToast(error.localizedDescription, icon: "exclamationmark.triangle", iconColor: .systemOrange, screen: screen)
            }
        }
    }

    /// Self-timer area capture: pick area, show countdown HUD, then capture.
    /// Uses `settings.selfTimerDurationSeconds` as the delay.
    func captureAreaWithSelfTimer() {
        guard !isCaptureSelectionActive else { return }
        isSelectionFlowStarting = true
        pendingAction = .default
        rememberSourceApplication()
        let seconds = settings.selfTimerDurationSeconds
        // Freeze first (preserves open dropdowns), then select area on the
        // frozen backdrop. After selection, dismiss the freeze layer and run
        // the self-timer countdown + live capture.
        scheduleSelectionStart { [weak self] in
            self?.showFrozenOverlay { rect, screen, _ in
                self?.runSelfTimerThenCapture(rect: rect, screen: screen, seconds: seconds)
            }
        }
    }

    func captureWindow() {
        guard !isCaptureSelectionActive else { return }
        isSelectionFlowStarting = true
        pendingSourceApplication = nil
        scheduleSelectionStart { [weak self] in
            self?.startFrozenWindowSelection()
        }
    }

    enum WindowEnumerationBudgetResult: Sendable {
        case completed([WindowInfo])
        case failed
        case timedOut
    }

    private final class WindowEnumerationBudgetRace: Sendable {
        private struct State: Sendable {
            var continuation: CheckedContinuation<WindowEnumerationBudgetResult, Never>?
            var pendingResult: WindowEnumerationBudgetResult?
            var isFinished = false
            var timeoutTask: Task<Void, Never>?
        }

        private let lock = OSAllocatedUnfairLock(initialState: State())

        func attachContinuation(
            _ continuation: CheckedContinuation<WindowEnumerationBudgetResult, Never>
        ) -> Bool {
            let immediate: WindowEnumerationBudgetResult? = lock.withLock { state in
                if state.isFinished {
                    let result = state.pendingResult ?? .timedOut
                    state.pendingResult = nil
                    return result
                }
                state.continuation = continuation
                return nil
            }
            if let immediate {
                continuation.resume(returning: immediate)
                return false
            }
            return true
        }

        func setTimeoutTask(_ timeoutTask: Task<Void, Never>) {
            let shouldCancel = lock.withLock { state -> Bool in
                if state.isFinished {
                    return true
                }
                state.timeoutTask = timeoutTask
                return false
            }
            if shouldCancel {
                timeoutTask.cancel()
            }
        }

        func finish(with result: WindowEnumerationBudgetResult) {
            let (continuation, timeoutTask): (
                CheckedContinuation<WindowEnumerationBudgetResult, Never>?,
                Task<Void, Never>?
            ) = lock.withLock { state in
                guard !state.isFinished else { return (nil, nil) }
                state.isFinished = true
                let cont = state.continuation
                state.continuation = nil
                if cont == nil {
                    state.pendingResult = result
                }
                let timer = state.timeoutTask
                state.timeoutTask = nil
                return (cont, timer)
            }
            timeoutTask?.cancel()
            continuation?.resume(returning: result)
        }
    }

    nonisolated static func awaitWindowEnumeration(
        _ task: Task<[WindowInfo], Error>,
        budgetMilliseconds: Int = 120
    ) async -> WindowEnumerationBudgetResult {
        if Task.isCancelled {
            return .timedOut
        }
        let race = WindowEnumerationBudgetRace()
        let budget = max(budgetMilliseconds, 0)
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                guard race.attachContinuation(continuation) else { return }

                Task.detached(priority: .userInitiated) {
                    do {
                        let windows = try await task.value
                        race.finish(with: .completed(windows))
                    } catch {
                        race.finish(with: .failed)
                    }
                }

                let timeoutTask = Task.detached(priority: .userInitiated) {
                    do {
                        try await Task.sleep(for: .milliseconds(budget))
                        race.finish(with: .timedOut)
                    } catch {
                        // Timer cancelled after enumeration completed or caller cancelled.
                    }
                }
                race.setTimeoutTask(timeoutTask)
            }
        } onCancel: {
            race.finish(with: .timedOut)
        }
    }

    private var quickAccessExclusionWindows: [NSWindow] {
        quickAccessWindows + quickAccessWindows.compactMap(\.activeTransitionWindow)
    }

    private func startFrozenWindowSelection() {
        let generation = beginSelectionFlow()
        // Start enumerating windows concurrently in the background (no focus
        // change), while immediately freezing the screen and presenting the
        // window-selection overlay. Freezing MUST finish and show before the
        // overlay takes key status so open dropdowns/popovers stay intact in
        // the frozen frame.
        let initialQuickAccessIDs = Set(quickAccessExclusionWindows.map { CGWindowID($0.windowNumber) })
        let enumerationTask = Task.detached(priority: .userInitiated) {
            try await ContentEnumerator.windows()
        }

        pendingSelectionTask = Task { @MainActor [weak self] in
            guard let self else {
                enumerationTask.cancel()
                return
            }
            var delayedWindowEnumeration = false
            await self.captureAndPresentFrozenScreens(generation: generation) { frozenScreens in
                let budgetResult = await Self.awaitWindowEnumeration(enumerationTask)
                guard !Task.isCancelled, self.selectionGeneration == generation else {
                    enumerationTask.cancel()
                    return
                }

                switch budgetResult {
                case .completed(let enumeratedWindows):
                    let preExcluded = initialQuickAccessIDs
                        .union(self.quickAccessExclusionWindows.map { CGWindowID($0.windowNumber) })
                    let filtered = enumeratedWindows.filter { !preExcluded.contains($0.id) }
                    guard !filtered.isEmpty else {
                        self.isSelectionFlowStarting = false
                        print("No windows found to capture")
                        return
                    }
                    NotificationCenter.default.post(name: .capsoCaptureDidFreezeDesktop, object: nil)
                    self.presentFrozenOverlay(
                        frozenScreens: frozenScreens,
                        mode: .windowSelection(filtered),
                        areaSelected: nil
                    )
                    self.isSelectionFlowStarting = false

                case .failed:
                    self.isSelectionFlowStarting = false
                    print("Window enumeration failed")

                case .timedOut:
                    NotificationCenter.default.post(name: .capsoCaptureDidFreezeDesktop, object: nil)
                    self.presentFrozenOverlay(
                        frozenScreens: frozenScreens,
                        mode: .windowSelection([]),
                        areaSelected: nil
                    )
                    self.isSelectionFlowStarting = false
                    delayedWindowEnumeration = true
                }
            }

            guard delayedWindowEnumeration,
                  !Task.isCancelled,
                  self.selectionGeneration == generation else {
                enumerationTask.cancel()
                return
            }

            let excludedIDs = initialQuickAccessIDs
                .union(self.overlayWindows.map { CGWindowID($0.windowNumber) })
                .union(self.freezeWindows.map { CGWindowID($0.windowNumber) })
                .union(self.quickAccessExclusionWindows.map { CGWindowID($0.windowNumber) })
            let targetOverlays = self.overlayWindows

            self.windowEnumerationTask = Task { @MainActor [weak self] in
                defer { enumerationTask.cancel() }
                do {
                    let windows = try await enumerationTask.value
                        .filter { !excludedIDs.contains($0.id) }
                    guard let self,
                          !Task.isCancelled,
                          self.selectionGeneration == generation else { return }
                    guard !windows.isEmpty else {
                        self.dismissOverlay()
                        print("No windows found to capture")
                        return
                    }
                    self.applyWindowSelectionCandidates(windows, to: targetOverlays)
                } catch {
                    guard let self,
                          !Task.isCancelled,
                          self.selectionGeneration == generation else { return }
                    self.dismissOverlay()
                    print("Window enumeration failed: \(error)")
                }
            }
        }
    }

    private func applyWindowSelectionCandidates(
        _ windows: [WindowInfo],
        to overlays: [CaptureOverlayWindow]
    ) {
        let mouseLocation = NSEvent.mouseLocation
        for overlay in overlays where overlay.isVisible {
            guard let overlayView = overlay.contentView as? CaptureOverlayView else { continue }
            overlayView.setMode(.windowSelection(windows))
            if overlay.frame.contains(mouseLocation) {
                let windowPoint = overlay.convertPoint(fromScreen: mouseLocation)
                if let moveEvent = NSEvent.mouseEvent(
                    with: .mouseMoved,
                    location: windowPoint,
                    modifierFlags: NSEvent.modifierFlags,
                    timestamp: ProcessInfo.processInfo.systemUptime,
                    windowNumber: overlay.windowNumber,
                    context: nil,
                    eventNumber: 0,
                    clickCount: 0,
                    pressure: 0
                ) {
                    overlayView.mouseMoved(with: moveEvent)
                }
            }
        }
    }

    private func beginSelectionFlow() -> UInt64 {
        selectionGeneration &+= 1
        pendingSelectionTask?.cancel()
        pendingSelectionTask = nil
        windowEnumerationTask?.cancel()
        windowEnumerationTask = nil
        dismissSelectionOverlays()
        dismissFreezeWindows()
        dismissAllInOneToolbar()
        dismissSecondaryDimWindows()
        isSelectionFlowStarting = true
        return selectionGeneration
    }

    /// Replay the last area or fullscreen capture without showing the
    /// selection overlay. Bound to the user-assignable "Capture Previous
    /// Area" global shortcut. Silent no-op when nothing has been captured
    /// yet, or when the saved display is no longer connected.
    ///
    /// `pendingAction` is reset to `.default` on every branch so a previous
    /// `Capture Area & Annotate` (or any other mode-specific entry point)
    /// that left `pendingAction` non-default can't leak into the replay.
    /// Set by automation commands that capture with no on-screen step. A capture
    /// that completes before it expires posts a notification; a failed or
    /// skipped capture just lets it lapse.
    private var automatedCaptureDeadline: Date?

    func markNextCaptureAsAutomated() {
        automatedCaptureDeadline = Date().addingTimeInterval(10)
    }

    func replayLastCapture() {
        guard let selection = settings.lastCaptureSelection else { return }
        switch selection {
        case let .area(x, y, width, height, screenID):
            guard let screen = NSScreen.screens.first(where: { $0.displayID == screenID }) else {
                return
            }
            let rect = CGRect(x: x, y: y, width: width, height: height)
            pendingAction = .default
            performAreaCapture(rect: rect, screen: screen)
        case let .fullscreen(screenID):
            pendingAction = .default
            Task {
                do {
                    let result = try await self.withQuickAccessHidden {
                        try await ScreenCaptureManager.captureFullscreen(
                            displayID: screenID,
                            showsCursor: self.settings.screenshotShowsCursor
                        )
                    }
                    handleCaptureResult(result)
                } catch {
                    print("Fullscreen replay failed: \(error)")
                }
            }
        }
    }

    private func showOverlay(
        mode: CaptureOverlayMode = .area,
        isScrollingCapture: Bool = false,
        selfTimerSeconds: Int? = nil,
        isAllInOne: Bool = false,
        resettingSelectionFlow: Bool = true,
        areaSelected: ((CGRect, NSScreen, CGImage?) -> Void)? = nil
    ) {
        if resettingSelectionFlow {
            dismissOverlay()
        } else {
            dismissSelectionOverlays()
            dismissFreezeWindows()
        }
        dismissAllInOneToolbar()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for screen in NSScreen.screens {
            let overlay = CaptureOverlayWindow(
                screen: screen,
                settings: settings,
                handlesGlobalKeyEvents: overlayWindows.isEmpty,
                smartSelection: isAllInOne ? .screenshot : nil
            )
            overlay.onAreaSelected = { [weak self] rect, screen in
                guard let self else { return }
                if let areaSelected {
                    self.settings.lastCaptureSelection = .area(rect: rect, screenID: screen.displayID)
                    self.withAtomicWindowSwap {
                        areaSelected(rect, screen, nil)
                        self.dismissOverlay(flush: false)
                    }
                } else if isAllInOne {
                    self.finishSmartSelection(rect: rect, screen: screen, frozenImage: nil, modifiers: NSEvent.modifierFlags)
                } else if isScrollingCapture {
                    self.withAtomicWindowSwap {
                        self.startScrollingCapture(rect: rect, screen: screen)
                        self.dismissOverlay(flush: false)
                    }
                } else if let seconds = selfTimerSeconds {
                    self.withAtomicWindowSwap {
                        self.runSelfTimerThenCapture(rect: rect, screen: screen, seconds: seconds)
                        self.dismissOverlay(flush: false)
                    }
                } else {
                    self.dismissOverlay()
                    self.settings.lastCaptureSelection = .area(rect: rect, screenID: screen.displayID)
                    self.performAreaCapture(rect: rect, screen: screen)
                }
            }
            overlay.onWindowSelected = { [weak self] window in
                self?.dismissOverlay()
                // Window captures are intentionally not persisted for replay;
                // see `StoredCaptureSelection` docs for the rationale.
                self?.performWindowCapture(windowID: window.id)
            }
            overlay.onWindowsSelected = { [weak self] windowIDs in
                self?.dismissOverlay()
                self?.performMultiWindowCapture(windowIDs: windowIDs)
            }
            overlay.onCancelled = { [weak self] in
                self?.pendingSourceApplication = nil
                self?.dismissOverlay()
            }
            overlay.activate(mode: mode, makeKey: false, flush: false)
            overlayWindows.append(overlay)
        }
        CaptureOverlayWindow.focusOverlayUnderPointer(overlayWindows)
        CATransaction.commit()
        CATransaction.flush()

        if isAllInOne {
            CaptureOverlayWindow.attachWindowSnapCandidates(
                to: overlayWindows, excluding: freezeWindows + quickAccessExclusionWindows
            )
        }
    }

    private func showFrozenAllInOneOverlay() {
        let generation = beginSelectionFlow()
        let initialQuickAccessIDs = Set(quickAccessExclusionWindows.map { CGWindowID($0.windowNumber) })
        let enumerationTask = Task.detached(priority: .userInitiated) {
            try await ContentEnumerator.windows()
        }
        pendingSelectionTask = Task { @MainActor [weak self] in
            guard let self else {
                enumerationTask.cancel()
                return
            }
            var attachLateCandidates = false
            await self.captureAndPresentFrozenScreens(generation: generation) { frozenScreens in
                let budgetResult = await Self.awaitWindowEnumeration(enumerationTask)
                guard !Task.isCancelled, self.selectionGeneration == generation else {
                    enumerationTask.cancel()
                    return
                }
                let preloadedCandidates: [WindowInfo]?
                switch budgetResult {
                case .completed(let windows):
                    preloadedCandidates = windows
                case .failed:
                    preloadedCandidates = []
                case .timedOut:
                    preloadedCandidates = nil
                    attachLateCandidates = true
                }
                self.presentFrozenAllInOneOverlay(
                    frozenScreens: frozenScreens,
                    preloadedWindowSnapCandidates: preloadedCandidates,
                    initialExcludedWindowIDs: initialQuickAccessIDs
                )
                self.isSelectionFlowStarting = false
            }

            if attachLateCandidates,
               !Task.isCancelled,
               self.selectionGeneration == generation,
               !self.overlayWindows.isEmpty {
                CaptureOverlayWindow.attachWindowSnapCandidates(
                    to: self.overlayWindows,
                    excluding: self.freezeWindows + self.quickAccessExclusionWindows,
                    excludingWindowIDs: initialQuickAccessIDs,
                    enumerateWindows: { try await enumerationTask.value }
                )
            } else {
                enumerationTask.cancel()
            }
        }
    }

    private func presentFrozenAllInOneOverlay(
        frozenScreens: [(NSScreen, CGImage)],
        preloadedWindowSnapCandidates: [WindowInfo]? = nil,
        initialExcludedWindowIDs: Set<CGWindowID> = []
    ) {
        guard !frozenScreens.isEmpty else {
            showOverlay(mode: .area, isAllInOne: true, resettingSelectionFlow: false)
            return
        }

        CATransaction.begin()
        CATransaction.setDisableActions(true)

        showFreezeWindows(frozenScreens, flush: false)
        let frozenImagesByDisplayID = Dictionary(
            uniqueKeysWithValues: frozenScreens.map { ($0.0.displayID, $0.1) }
        )

        var newOverlays: [CaptureOverlayWindow] = []
        newOverlays.reserveCapacity(frozenScreens.count)
        for (screen, _) in frozenScreens {
            let overlay = CaptureOverlayWindow(
                screen: screen,
                settings: settings,
                handlesGlobalKeyEvents: newOverlays.isEmpty,
                smartSelection: .screenshot
            )
            overlay.onAreaSelected = { [weak self] rect, screen in
                self?.finishSmartSelection(
                    rect: rect, screen: screen,
                    frozenImage: frozenImagesByDisplayID[screen.displayID],
                    modifiers: NSEvent.modifierFlags
                )
            }
            overlay.onWindowSelected = { [weak self] window in
                self?.dismissOverlay()
                self?.performWindowCapture(windowID: window.id)
            }
            overlay.onWindowsSelected = { [weak self] windowIDs in
                self?.dismissOverlay()
                self?.performMultiWindowCapture(windowIDs: windowIDs)
            }
            overlay.onCancelled = { [weak self] in
                self?.pendingSourceApplication = nil
                self?.dismissOverlay()
            }
            newOverlays.append(overlay)
        }

        if let preloadedWindowSnapCandidates {
            let excludedIDs = initialExcludedWindowIDs
                .union(freezeWindows.map { CGWindowID($0.windowNumber) })
                .union(newOverlays.map { CGWindowID($0.windowNumber) })
                .union(quickAccessExclusionWindows.map { CGWindowID($0.windowNumber) })
            let filtered = preloadedWindowSnapCandidates.filter { !excludedIDs.contains($0.id) }
            for overlay in newOverlays {
                overlay.setWindowSnapCandidates(filtered, animated: false)
            }
        }

        for overlay in newOverlays {
            overlay.activate(mode: .area, makeKey: false, flush: false)
            overlayWindows.append(overlay)
        }
        CaptureOverlayWindow.focusOverlayUnderPointer(overlayWindows)

        CATransaction.commit()
        CATransaction.flush()
    }

    func finishSmartSelection(
        rect: CGRect, screen: NSScreen, frozenImage: CGImage?, modifiers: NSEvent.ModifierFlags
    ) {
        settings.lastCaptureSelection = .area(rect: rect, screenID: screen.displayID)
        if settings.quickScreenshot && !modifiers.contains(.command) {
            dismissSelectionOverlays()
            if !handleFrozenAllInOneAction(rect: rect, screen: screen, frozenImage: frozenImage, action: .clipboard) {
                dismissFreezeWindows()
                CATransaction.flush()
                pendingAction = .clipboard
                performAreaCapture(rect: rect, screen: screen)
            }
            return
        }

        // Swap All-in-One windows + secondary display dimmers in and outgoing
        // selection overlays out inside ONE disabled-actions CATransaction
        // before a single flush so neither a bright gap nor a 0.38+0.38
        // double-dimmed dark flash can composite.
        withAtomicWindowSwap {
            showAllInOneToolbar(selectionRect: rect, screen: screen, frozenImage: frozenImage, flush: false)
            showSecondaryDimOverlays(excluding: screen)
            dismissSelectionOverlays()
        }
    }

    private func showAllInOneToolbar(
        selectionRect: CGRect,
        screen: NSScreen,
        frozenImage: CGImage? = nil,
        flush: Bool = true
    ) {
        dismissAllInOneToolbar()
        isAllInOneActionInFlight = false

        let visiblePresets = settings.capturePresetsEnabled ? settings.visiblePresets : [.freeform]
        let activePreset = settings.capturePresetsEnabled ? settings.capturePreset : .freeform
        let toolbar = CaptureAllInOneToolbarWindow(
            selectionRect: selectionRect,
            screen: screen,
            presets: visiblePresets,
            activePreset: activePreset,
            frozenImage: frozenImage
        )
        toolbar.onPresetChanged = { [weak self] preset in
            guard let self, self.settings.capturePresetsEnabled else { return }
            self.settings.capturePreset = preset
        }
        toolbar.onArea = { [weak self] _ in
            guard let self, !self.isAllInOneActionInFlight else { return }
            self.dismissAllInOneSession()
            self.captureAllInOne()
        }
        toolbar.canShareToCloud = shareCoordinator != nil
        toolbar.onImageAction = { [weak self] action, image, rect in
            guard let self,
                  !self.isAllInOneActionInFlight,
                  action != .share || self.shareCoordinator != nil else { return }
            self.settings.lastCaptureSelection = .area(rect: rect, screenID: screen.displayID)
            self.pendingAction = action == .share ? .share : .translate
            if let image {
                self.isAllInOneActionInFlight = true
                self.allInOneToolbarWindow?.setInteractionEnabled(false)
                let dismissOutgoing = self.makeOutgoingAllInOneDismissHandler()
                let topDown = CGRect(x: rect.minX, y: screen.frame.height - rect.maxY, width: rect.width, height: rect.height)
                self.handleCaptureResult(
                    CaptureResult(
                        image: image, mode: .area, captureRect: topDown, displayID: screen.displayID
                    ),
                    onDestinationPresented: dismissOutgoing
                )
            } else {
                self.dismissAllInOneSession()
                self.performAreaCapture(rect: rect, screen: screen)
            }
        }
        toolbar.onWindow = { [weak self] in
            guard let self, !self.isAllInOneActionInFlight else { return }
            self.dismissAllInOneSession()
            self.captureWindow()
        }
        toolbar.onScrolling = { [weak self] rect in
            guard let self, !self.isAllInOneActionInFlight else { return }
            self.settings.lastCaptureSelection = .area(rect: rect, screenID: screen.displayID)
            self.withAtomicWindowSwap {
                self.startScrollingCapture(rect: rect, screen: screen)
                self.dismissAllInOneSession(flush: false)
            }
        }
        if subtitleWindow == nil, !isOpeningSubtitles {
            toolbar.onSubtitles = { [weak self] rect in
                guard let self, !self.isAllInOneActionInFlight else { return }
                self.dismissAllInOneSession()
                self.settings.lastCaptureSelection = .area(rect: rect, screenID: screen.displayID)
                self.startSubtitleCapture(rect: rect, screen: screen, frozenImage: frozenImage)
            }
        }
        toolbar.onTimer = { [weak self] rect in
            guard let self, !self.isAllInOneActionInFlight else { return }
            self.settings.lastCaptureSelection = .area(rect: rect, screenID: screen.displayID)
            self.withAtomicWindowSwap {
                self.runSelfTimerThenCapture(
                    rect: rect,
                    screen: screen,
                    seconds: self.settings.selfTimerDurationSeconds
                )
                self.dismissAllInOneSession(flush: false)
            }
        }
        toolbar.onOCR = { [weak self] rect in
            self?.performAllInOneAreaAction(rect: rect, screen: screen, frozenImage: frozenImage, action: .ocr)
        }
        toolbar.onOCRRendered = { [weak self] image, _ in
            guard let self, !self.isAllInOneActionInFlight else { return }
            self.withAtomicWindowSwap {
                self.ocrCoordinator?.startVisualOCR(image: image, anchorScreen: screen)
                self.dismissAllInOneSession(flush: false)
            }
        }
        if recordingCoordinator?.canStartRecordingFlow == true {
            toolbar.onRecording = { [weak self] rect in
                guard let self, !self.isAllInOneActionInFlight, let recordingCoordinator, recordingCoordinator.canStartRecordingFlow else { return }
                self.dismissAllInOneSession()
                self.settings.lastCaptureSelection = .area(rect: rect, screenID: screen.displayID)
                recordingCoordinator.startRecordingFlow(withSelectedArea: rect, screen: screen)
            }
        }
        toolbar.onAnnotate = { [weak self] rect in
            self?.performAllInOneAreaAction(rect: rect, screen: screen, frozenImage: frozenImage, action: .inlineAnnotate)
        }
        toolbar.onCopy = { [weak self] rect in
            self?.performAllInOneAreaAction(rect: rect, screen: screen, frozenImage: frozenImage, action: .clipboard)
        }
        toolbar.onCopyRendered = { [weak self] image, rect in
            guard let self, !self.isAllInOneActionInFlight else { return }
            self.dismissAllInOneSession()
            self.settings.lastCaptureSelection = .area(rect: rect, screenID: screen.displayID)
            self.pendingSourceApplication = nil
            self.copyRenderedImageAsync(image)
        }
        toolbar.onSave = { [weak self] rect in
            self?.performAllInOneAreaAction(rect: rect, screen: screen, frozenImage: frozenImage, action: .save)
        }
        toolbar.onSaveRendered = { [weak self] image, rect in
            guard let self, !self.isAllInOneActionInFlight else { return }
            self.dismissAllInOneSession()
            self.settings.lastCaptureSelection = .area(rect: rect, screenID: screen.displayID)
            let sourceApp = self.pendingSourceApplication
            self.pendingSourceApplication = nil
            self.saveRenderedImageAsync(image, sourceAppName: sourceApp?.name)
        }
        toolbar.onPin = { [weak self] rect in
            self?.performAllInOneAreaAction(rect: rect, screen: screen, frozenImage: frozenImage, action: .pin)
        }
        toolbar.onPinRendered = { [weak self] image, rect in
            guard let self, !self.isAllInOneActionInFlight else { return }
            let sourceAppName = self.pendingSourceApplication?.name
            self.pendingSourceApplication = nil
            self.withAtomicWindowSwap {
                self.pinRenderedImage(
                    image,
                    anchor: self.globalRect(fromScreenLocalRect: rect, screen: screen),
                    sourceAppName: sourceAppName
                )
                self.dismissAllInOneSession(flush: false)
            }
        }
        toolbar.onCancel = { [weak self] in
            self?.pendingSourceApplication = nil
            self?.dismissAllInOneSession()
        }

        allInOneToolbarWindow = toolbar
        toolbar.show(flush: flush)
    }

    private func performAllInOneAreaAction(
        rect: CGRect,
        screen: NSScreen,
        frozenImage: CGImage?,
        action: PostCaptureAction
    ) {
        if handleFrozenAllInOneAction(
            rect: rect,
            screen: screen,
            frozenImage: frozenImage,
            action: action
        ) {
            return
        }
        dismissAllInOneSession()
        settings.lastCaptureSelection = .area(rect: rect, screenID: screen.displayID)
        pendingAction = action
        performAreaCapture(rect: rect, screen: screen)
    }

#if DEBUG
    @discardableResult
    func showAllInOneToolbarForTesting(
        selectionRect: CGRect,
        screen: NSScreen,
        frozenImage: CGImage?
    ) -> CaptureAllInOneToolbarWindow? {
        showAllInOneToolbar(selectionRect: selectionRect, screen: screen, frozenImage: frozenImage)
        return allInOneToolbarWindow
    }

    func dismissAllInOneForTesting() {
        dismissAllInOneSession()
    }
#endif

    /// Show the Self-Timer HUD on the screen the user just selected an area
    /// on, then fire the capture once the countdown finishes. Esc / click on
    /// the HUD cancels the capture entirely (no fallback capture).
    private func runSelfTimerThenCapture(rect: CGRect, screen: NSScreen, seconds: Int) {
        // Tear down any stale HUD first (defensive — there shouldn't be one).
        selfTimerHUD?.dismiss()

        let hud = SelfTimerHUD()
        selfTimerHUD = hud
        hud.show(
            on: screen,
            selectionRect: rect,
            duration: seconds,
            playTickSound: settings.selfTimerPlayTickSound,
            savedPosition: settings.selfTimerHUDPosition,
            persistPosition: { [weak self] origin in
                self?.settings.selfTimerHUDPosition = origin
            },
            onComplete: { [weak self] in
                self?.selfTimerHUD = nil
                self?.performAreaCapture(rect: rect, screen: screen)
            },
            onCancel: { [weak self] in
                self?.selfTimerHUD = nil
                // Reset pendingAction; the user explicitly bailed.
                self?.pendingAction = .default
            }
        )
    }

    /// Two-window freeze architecture for preserving popups/dropdowns:
    ///
    /// 1. Bottom window: OPAQUE, shows frozen image, completely replaces the
    ///    live desktop. isOpaque=true means no compositing with what's behind
    ///    → no sub-pixel mismatch → no shaking. Pre-rendered before showing.
    ///
    /// 2. Top window: TRANSPARENT overlay for crosshair + selection + dark tint.
    ///
    /// `areaSelected` is invoked when the user confirms an area selection for
    /// flows that should use the live desktop after selection, such as
    /// scrolling capture or the self-timer.
    private func showFrozenOverlay(
        mode: CaptureOverlayMode = .area,
        areaSelected: ((CGRect, NSScreen, CGImage?) -> Void)? = nil
    ) {
        // Starting a replacement overlay is not the end of capture. In
        // particular, posting `capsoCaptureDidEnd` here would briefly resume a
        // parked discard alert before the next freeze parks it again.
        let generation = beginSelectionFlow()
        pendingSelectionTask = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.captureAndPresentFrozenScreens(generation: generation) { frozenScreens in
                // Freeze first so an open system alert remains visible in the image
                // being selected. Only then end its modal event loop, which releases
                // pointer events for the overlay without removing the alert from the
                // already-frozen desktop.
                NotificationCenter.default.post(name: .capsoCaptureDidFreezeDesktop, object: nil)
                self.presentFrozenOverlay(
                    frozenScreens: frozenScreens,
                    mode: mode,
                    areaSelected: areaSelected
                )
                self.isSelectionFlowStarting = false
            }
        }
    }

    private func presentFrozenOverlay(
        frozenScreens: [(NSScreen, CGImage)],
        mode: CaptureOverlayMode,
        areaSelected: ((CGRect, NSScreen, CGImage?) -> Void)?
    ) {
        guard !frozenScreens.isEmpty else {
            showOverlay(mode: mode, resettingSelectionFlow: false, areaSelected: areaSelected)
            return
        }

        let generation = selectionGeneration
        var didCommitSelection = false
        let dismissOutgoing: @MainActor () -> Void = { [weak self] in
            guard let self, self.selectionGeneration == generation else { return }
            self.dismissOverlay()
        }

        CATransaction.begin()
        CATransaction.setDisableActions(true)

        showFreezeWindows(frozenScreens, flush: false)

        // Step 2: Create transparent overlay windows (top layer) for selection
        for (screen, frozenImage) in frozenScreens {
            let overlay = CaptureOverlayWindow(
                screen: screen,
                settings: settings,
                handlesGlobalKeyEvents: overlayWindows.isEmpty
            )
            overlay.onAreaSelected = { [weak self] rect, screen in
                guard let self, !didCommitSelection else { return }
                didCommitSelection = true
                self.lockSelectionOverlaysForHandoff()
                self.settings.lastCaptureSelection = .area(rect: rect, screenID: screen.displayID)
                if let areaSelected {
                    self.withAtomicWindowSwap {
                        areaSelected(rect, screen, frozenImage)
                        dismissOutgoing()
                    }
                } else if let result = self.frozenAreaResult(rect: rect, screen: screen, frozenImage: frozenImage) {
                    self.handleCaptureResult(result, onDestinationPresented: dismissOutgoing)
                } else {
                    dismissOutgoing()
                }
            }
            overlay.onWindowSelected = { [weak self] window in
                guard let self, !didCommitSelection else { return }
                didCommitSelection = true
                self.lockSelectionOverlaysForHandoff()
                if Self.shouldUseFrozenWindowCapture(windowLayer: window.windowLayer),
                   let result = self.frozenWindowResult(
                       window: window,
                       screen: screen,
                       frozenImage: frozenImage
                   ) {
                    self.handleCaptureResult(result, onDestinationPresented: dismissOutgoing)
                } else {
                    self.dismissOverlay()
                    self.performWindowCapture(windowID: window.id)
                }
            }
            overlay.onWindowsSelected = { [weak self] windowIDs in
                self?.dismissOverlay()
                self?.performMultiWindowCapture(windowIDs: windowIDs)
            }
            overlay.onCancelled = { [weak self] in
                self?.pendingSourceApplication = nil
                self?.dismissOverlay()
            }
            overlay.activate(mode: mode, makeKey: false, flush: false)
            overlayWindows.append(overlay)
        }
        CaptureOverlayWindow.focusOverlayUnderPointer(overlayWindows)

        CATransaction.commit()
        CATransaction.flush()
    }

    nonisolated static func shouldUseFrozenWindowCapture(windowLayer: Int) -> Bool {
        windowLayer != 0
    }

    nonisolated static func frozenWindowCaptureRect(
        windowRect: CGRect,
        screenSize: CGSize,
        windowLayer: Int,
        appName: String,
        appBundleIdentifier: String?,
        captureWindowShadow: Bool
    ) -> CGRect {
        let hasIdentifiedApplication = !appName.isEmpty
            || !(appBundleIdentifier?.isEmpty ?? true)
        let includesNativeShadow = captureWindowShadow
            && hasIdentifiedApplication
            && windowLayer > 0
            && windowLayer < Int(CGWindowLevelForKey(.screenSaverWindow))
            && windowLayer != Int(CGWindowLevelForKey(.mainMenuWindow))
        guard includesNativeShadow else { return windowRect }

        let shorterSide = min(windowRect.width, windowRect.height)
        let padding = max(30, shorterSide * 0.04) + 20
        let screenBounds = CGRect(origin: .zero, size: screenSize)
        let paddedRect = windowRect
            .insetBy(dx: -padding, dy: -padding)
            .intersection(screenBounds)
        return paddedRect.isNull || paddedRect.isEmpty ? windowRect : paddedRect
    }

    /// Keeps Quick Access hidden across BOTH display freeze capture and freeze
    /// window presentation so cards never blink back on screen right before the
    /// opaque freeze windows cover them.
    private func captureAndPresentFrozenScreens(
        generation: UInt64,
        onCaptured: @MainActor ([(NSScreen, CGImage)]) async -> Void
    ) async {
        await withQuickAccessHidden {
            let frozenScreens = await self.captureDisplaysForFreeze()
            guard !Task.isCancelled, self.selectionGeneration == generation else { return }
            await onCaptured(frozenScreens)
        }
    }

    private func captureDisplaysForFreeze() async -> [(NSScreen, CGImage)] {
        let screens = NSScreen.screens
        guard !screens.isEmpty else { return [] }
        let displayIDs = screens.map(\.displayID)

        let capturedImages = await Task.detached(priority: .userInitiated) {
            Self.captureDisplaysConcurrently(displayIDs)
        }.value

        var frozen: [(NSScreen, CGImage)] = []
        frozen.reserveCapacity(screens.count)
        for (screen, image) in zip(screens, capturedImages) {
            if let image {
                frozen.append((screen, image))
            }
        }
        return frozen
    }

    nonisolated private static func captureDisplaysConcurrently(
        _ displayIDs: [CGDirectDisplayID]
    ) -> [CGImage?] {
        guard displayIDs.count > 1 else {
            return displayIDs.map { syncCaptureDisplay($0) }
        }
        let images = OSAllocatedUnfairLock(initialState: [CGImage?](repeating: nil, count: displayIDs.count))
        DispatchQueue.concurrentPerform(iterations: displayIDs.count) { index in
            let captured = syncCaptureDisplay(displayIDs[index])
            images.withLock { $0[index] = captured }
        }
        return images.withLock { $0 }
    }

    /// Quick Access previews show the preceding capture and must be absent
    /// from any new screenshot. Reference-count hiding across overlapping
    /// captures so cards remain hidden until every active sampling interval
    /// finishes, and defer any newly created cards until then.
    func withQuickAccessHidden<T>(_ operation: @MainActor () async throws -> T) async rethrows -> T {
        quickAccessHideDepth += 1
        defer {
            quickAccessHideDepth -= 1
            if quickAccessHideDepth == 0 {
                quickAccessHideCommitTask = nil
                restoreQuickAccessAfterCapture()
            }
        }

        let newlyVisibleWindows = quickAccessWindows.filter { window in
            window.isVisibleOrTransitioning && !hiddenQuickAccessWindows.contains { $0 === window }
        }
        if !newlyVisibleWindows.isEmpty {
            needsOverlayDismissCommitWait = false
            hiddenQuickAccessWindows.append(contentsOf: newlyVisibleWindows)
            hideQuickAccessWindowsImmediately(newlyVisibleWindows)
            CATransaction.flush()
            // Wait one display frame asynchronously so WindowServer commits the
            // orderOut before display capture runs, without blocking the main thread.
            quickAccessHideCommitGeneration &+= 1
            let generation = quickAccessHideCommitGeneration
            let commitTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(16))
                if let self, self.quickAccessHideCommitGeneration == generation {
                    self.quickAccessHideCommitTask = nil
                }
            }
            quickAccessHideCommitTask = commitTask
            await commitTask.value
        } else if let pendingCommitTask = quickAccessHideCommitTask {
            // An earlier overlapping capture just ordered Quick Access out and
            // is still waiting for WindowServer to commit that frame.
            await pendingCommitTask.value
        } else if needsOverlayDismissCommitWait {
            // A capture overlay or freeze window was just dismissed; flush and
            // wait one frame so live screen capture never samples it.
            needsOverlayDismissCommitWait = false
            CATransaction.flush()
            try? await Task.sleep(for: .milliseconds(16))
        }

        return try await operation()
    }

    private func restoreQuickAccessAfterCapture() {
        let windowsToRestore = hiddenQuickAccessWindows
        hiddenQuickAccessWindows = []
        let deferredPresentations = deferredQuickAccessPresentations
        deferredQuickAccessPresentations = []

        for window in windowsToRestore where quickAccessWindows.contains(where: { $0 === window }) {
            window.restoreAfterCapture()
        }
        for presentation in deferredPresentations where quickAccessWindows.contains(where: { $0 === presentation.window }) {
            presentation.window.show(from: presentation.sourceFrame)
        }
    }

    /// Suppress window transitions and cancel any in-flight flying snapshot so
    /// Quick Access pixels cannot leak into the capture.
    private func hideQuickAccessWindowsImmediately(_ windows: [QuickAccessWindow]) {
        windows.forEach { $0.hideImmediatelyForCapture() }
    }

    private func showFreezeWindows(_ frozenScreens: [(NSScreen, CGImage)], flush: Bool = true) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for (screen, frozenImage) in frozenScreens {
            let freezeWin = NSWindow(
                contentRect: screen.frame,
                styleMask: [.borderless],
                backing: .buffered,
                defer: false
            )
            freezeWin.level = .screenSaver - 1
            freezeWin.isOpaque = true
            freezeWin.backgroundColor = .clear
            freezeWin.hasShadow = false
            freezeWin.animationBehavior = .none
            freezeWin.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
            freezeWin.hidesOnDeactivate = false
            freezeWin.setFrame(screen.frame, display: false)

            let contentView = NSView(frame: NSRect(origin: .zero, size: screen.frame.size))
            contentView.wantsLayer = true
            contentView.layer?.actions = [
                "contents": NSNull(),
                "bounds": NSNull(),
                "position": NSNull(),
                "contentsScale": NSNull()
            ]
            contentView.layer?.contentsScale = screen.backingScaleFactor
            contentView.layer?.contents = frozenImage
            contentView.layer?.contentsGravity = .resize
            freezeWin.contentView = contentView
            freezeWin.orderFrontRegardless()
            freezeWindows.append(freezeWin)
        }
        CATransaction.commit()
        if flush {
            CATransaction.flush()
        }
    }

    private func showSecondaryDimOverlays(excluding activeScreen: NSScreen) {
        dismissSecondaryDimWindows()
        let otherScreens = NSScreen.screens.filter { $0.displayID != activeScreen.displayID }
        guard !otherScreens.isEmpty else { return }

        let dimColor = NSColor.black.withAlphaComponent(0.38)
        for screen in otherScreens {
            let panel = NSPanel(
                contentRect: screen.frame,
                styleMask: [.borderless, .nonactivatingPanel],
                backing: .buffered,
                defer: false
            )
            panel.level = .screenSaver
            panel.isOpaque = false
            panel.backgroundColor = dimColor
            panel.hasShadow = false
            panel.animationBehavior = .none
            panel.ignoresMouseEvents = true
            panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
            panel.hidesOnDeactivate = false
            panel.setFrame(screen.frame, display: false)
            panel.orderFrontRegardless()
            secondaryDimWindows.append(panel)
        }
    }

    private func dismissSecondaryDimWindows() {
        let hadVisible = secondaryDimWindows.contains(where: \.isVisible)
        secondaryDimWindows.forEach { $0.orderOut(nil) }
        secondaryDimWindows.removeAll()
        if hadVisible {
            needsOverlayDismissCommitWait = true
        }
    }

    private func performWindowCapture(windowID: CGWindowID) {
        let showsCursor = settings.screenshotShowsCursor
        let captureWindowShadow = settings.captureWindowShadow
        Task {
            do {
                // Always capture without system shadow — we generate our own
                // uniform padding + frosted glass backdrop when the setting is on.
                // Uses a single SCShareableContent query and runs window +
                // desktop-backdrop captures concurrently.
                let bundle = try await self.withQuickAccessHidden {
                    try await ScreenCaptureManager.captureWindowWithDesktopBackground(
                        windowID: windowID,
                        includeShadow: false,
                        showsCursor: showsCursor,
                        captureDesktopBackground: captureWindowShadow
                    )
                }
                if let desktopBg = bundle.desktopBackground {
                    let windowImage = bundle.result.image
                    let composited = await Task.detached(priority: .userInitiated) {
                        Self.compositeWindowWithFrostedGlass(
                            windowImage: windowImage,
                            desktopBackground: desktopBg
                        )
                    }.value
                    if let composited {
                        let enhanced = CaptureResult(
                            image: composited,
                            mode: bundle.result.mode,
                            captureRect: bundle.result.captureRect,
                            windowName: bundle.result.windowName,
                            appName: bundle.result.appName,
                            appBundleIdentifier: bundle.result.appBundleIdentifier,
                            timestamp: bundle.result.timestamp,
                            displayID: bundle.result.displayID
                        )
                        handleCaptureResult(enhanced)
                        return
                    }
                }
                handleCaptureResult(bundle.result)
            } catch {
                print("Window capture failed: \(error)")
            }
        }
    }

    /// Capture multiple windows and composite them at their screen positions.
    /// Skips the single-window frosted-glass treatment — it doesn't apply to a scene.
    private func performMultiWindowCapture(windowIDs: [CGWindowID]) {
        Task {
            do {
                let result = try await self.withQuickAccessHidden {
                    try await ScreenCaptureManager.captureWindows(
                        windowIDs: windowIDs,
                        showsCursor: self.settings.screenshotShowsCursor
                    )
                }
                handleCaptureResult(result)
            } catch {
                print("Multi-window capture failed: \(error)")
            }
        }
    }

    /// Composite a window screenshot over a frosted-glass version of the real
    /// desktop background, with uniform padding, rounded corners, and a soft
    /// drop shadow.
    nonisolated private static func compositeWindowWithFrostedGlass(
        windowImage: CGImage,
        desktopBackground: CGImage
    ) -> CGImage? {
        let outW = desktopBackground.width
        let outH = desktopBackground.height
        guard outW > 0, outH > 0 else { return nil }

        let imgW = CGFloat(windowImage.width)
        let imgH = CGFloat(windowImage.height)
        let canvasSize = CGSize(width: outW, height: outH)
        let shadowRadius: CGFloat = 20
        let cornerRadius: CGFloat = 12

        // Centre the window in the canvas
        let offsetX = (CGFloat(outW) - imgW) / 2
        let offsetY = (CGFloat(outH) - imgH) / 2
        let imageRect = CGRect(x: offsetX, y: offsetY, width: imgW, height: imgH)
        let roundedPath = CGPath(roundedRect: imageRect, cornerWidth: cornerRadius, cornerHeight: cornerRadius, transform: nil)

        // --- Blur the desktop background via CoreImage ---
        guard let backdrop = frostedGlassBackdrop(from: desktopBackground, targetSize: canvasSize) else { return nil }

        // --- Composite ---
        guard let ctx = CGContext(
            data: nil,
            width: outW,
            height: outH,
            bitsPerComponent: 8,
            bytesPerRow: outW * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        ) else { return nil }

        let canvasRect = CGRect(x: 0, y: 0, width: outW, height: outH)

        // 1. Draw frosted desktop backdrop
        ctx.draw(backdrop, in: canvasRect)

        // 2. Draw soft shadow — clip to OUTSIDE the rounded rect so the
        //    white fill used to generate the shadow never bleeds into the
        //    corner area (which would show as white corner artifacts).
        ctx.saveGState()
        let outerPath = CGMutablePath()
        outerPath.addRect(canvasRect)
        outerPath.addPath(roundedPath)
        ctx.addPath(outerPath)
        ctx.clip(using: .evenOdd)
        ctx.setShadow(
            offset: CGSize(width: 0, height: -4),
            blur: shadowRadius,
            color: CGColor(gray: 0, alpha: 0.25)
        )
        ctx.addPath(roundedPath)
        ctx.setFillColor(CGColor(gray: 1, alpha: 1))
        ctx.fillPath()
        ctx.restoreGState()

        // 3. Draw window clipped to rounded corners
        ctx.saveGState()
        ctx.addPath(roundedPath)
        ctx.clip()
        ctx.draw(windowImage, in: imageRect)
        ctx.restoreGState()

        return ctx.makeImage()
    }

    /// Blur and slightly saturate a desktop background image for the frosted
    /// glass effect behind window captures.
    nonisolated private static func frostedGlassBackdrop(from image: CGImage, targetSize: CGSize) -> CGImage? {
        FrostedBackdropRenderer.render(
            from: image,
            targetSize: targetSize,
            overshoot: 1.05,
            saturation: 1.4,
            contrast: 0.98,
            blurRadius: 80.0
        )
    }

    private func withAtomicWindowSwap(_ body: () -> Void) {
        let wasInSwap = isInAtomicWindowSwap
        isInAtomicWindowSwap = true
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        body()
        CATransaction.commit()
        isInAtomicWindowSwap = wasInSwap
        if !wasInSwap {
            CATransaction.flush()
        }
    }

    private func lockSelectionOverlaysForHandoff() {
        for window in overlayWindows {
            window.lockForHandoff()
        }
    }

    private func dismissOverlay(notifyingCaptureEnd: Bool = true, flush: Bool = true) {
        selectionGeneration &+= 1
        pendingSelectionWorkItem?.cancel()
        pendingSelectionWorkItem = nil
        pendingSelectionTask?.cancel()
        pendingSelectionTask = nil
        windowEnumerationTask?.cancel()
        windowEnumerationTask = nil
        isSelectionFlowStarting = false
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        dismissSelectionOverlays()
        dismissSecondaryDimWindows()
        dismissFreezeWindows()
        CATransaction.commit()
        if flush && !isInAtomicWindowSwap && needsOverlayDismissCommitWait {
            CATransaction.flush()
        }
        if notifyingCaptureEnd {
            NotificationCenter.default.post(name: .capsoCaptureDidEnd, object: nil)
        }
    }

    private func dismissSelectionOverlays() {
        let hadVisible = overlayWindows.contains(where: \.isVisible)
        for window in overlayWindows {
            window.deactivate()
        }
        overlayWindows.removeAll()
        if hadVisible {
            needsOverlayDismissCommitWait = true
        }
    }

    private func dismissFreezeWindows() {
        // Fading a display-sized window blends through black instead of the
        // windows behind it; the frozen frame matches the live screen, so cut.
        let hadVisible = freezeWindows.contains(where: \.isVisible)
        freezeWindows.forEach { $0.orderOut(nil) }
        freezeWindows.removeAll()
        if hadVisible {
            needsOverlayDismissCommitWait = true
        }
    }

    private func dismissAllInOneToolbar() {
        isAllInOneActionInFlight = false
        let hadToolbar = allInOneToolbarWindow != nil
        allInOneToolbarWindow?.close()
        allInOneToolbarWindow = nil
        dismissSecondaryDimWindows()
        if hadToolbar {
            needsOverlayDismissCommitWait = true
        }
    }

    private func dismissOutgoingAllInOne(
        toolbar outgoingToolbar: CaptureAllInOneToolbarWindow?,
        secondaryDimWindows outgoingSecondaryDimWindows: [NSWindow],
        freezeWindows outgoingFreezeWindows: [NSWindow],
        flush: Bool = true
    ) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if let outgoingToolbar {
            if allInOneToolbarWindow === outgoingToolbar {
                allInOneToolbarWindow = nil
                isAllInOneActionInFlight = false
            }
            outgoingToolbar.close()
            needsOverlayDismissCommitWait = true
        } else if allInOneToolbarWindow == nil {
            isAllInOneActionInFlight = false
        }
        if !outgoingSecondaryDimWindows.isEmpty {
            let hadVisible = outgoingSecondaryDimWindows.contains(where: \.isVisible)
            outgoingSecondaryDimWindows.forEach { $0.orderOut(nil) }
            secondaryDimWindows.removeAll { win in
                outgoingSecondaryDimWindows.contains { $0 === win }
            }
            if hadVisible {
                needsOverlayDismissCommitWait = true
            }
        }
        if !outgoingFreezeWindows.isEmpty {
            let hadVisible = outgoingFreezeWindows.contains(where: \.isVisible)
            outgoingFreezeWindows.forEach { $0.orderOut(nil) }
            freezeWindows.removeAll { win in
                outgoingFreezeWindows.contains { $0 === win }
            }
            if hadVisible {
                needsOverlayDismissCommitWait = true
            }
        }
        CATransaction.commit()
        if flush && !isInAtomicWindowSwap {
            CATransaction.flush()
        }
    }

    private func dismissAllInOneSession(flush: Bool = true) {
        dismissOutgoingAllInOne(
            toolbar: allInOneToolbarWindow,
            secondaryDimWindows: secondaryDimWindows,
            freezeWindows: freezeWindows,
            flush: flush
        )
    }

    private func makeOutgoingAllInOneDismissHandler() -> @MainActor () -> Void {
        let outgoingToolbar = allInOneToolbarWindow
        let outgoingFreezeWindows = freezeWindows
        let outgoingSecondaryDimWindows = secondaryDimWindows
        return { [weak self] in
            self?.dismissOutgoingAllInOne(
                toolbar: outgoingToolbar,
                secondaryDimWindows: outgoingSecondaryDimWindows,
                freezeWindows: outgoingFreezeWindows
            )
        }
    }

    // MARK: - Scrolling Capture

    private func startScrollingCapture(rect: CGRect, screen: NSScreen) {
        guard longCaptureOverlay == nil else { return }
        let metadata = takeCaptureMetadataSnapshot()
        let selection = ScrollCaptureGeometry.clampedScreenLocalSelection(
            selectionRect: rect, screenFrame: screen.frame, visibleFrame: screen.visibleFrame
        )
        guard !selection.isNull, selection.width >= 2, selection.height >= 2 else { return }

        let config = ScrollCaptureConfig(
            captureRect: ScrollCaptureGeometry.topLeftCaptureRect(
                screenLocalSelection: selection, screenHeight: screen.frame.height
            ),
            displayID: screen.displayID
        )
        let overlay = LongCaptureOverlay()
        longCaptureOverlay = overlay
        overlay.model.onStart = { [weak self] in
            self?.beginScrollingCaptureLoop(config: config, metadata: metadata)
        }
        overlay.model.onDone = { [weak self] in self?.scrollCaptureController?.stop() }
        overlay.model.onCancel = { [weak self] in
            self?.scrollCaptureController?.cancel()
            self?.scrollCaptureController = nil
            self?.closeLongCaptureOverlay()
        }
        overlay.show(selectionRect: selection, screen: screen)
    }

    private func beginScrollingCaptureLoop(config: ScrollCaptureConfig, metadata: CaptureMetadataSnapshot) {
        let controller = makeScrollCaptureController(config)
        let schedule = scheduleScrollUpdate
        scrollCaptureController = controller
        controller.start(
            onProgress: { [weak self] progress in
                schedule { [weak self] in
                    guard let self, self.scrollCaptureController === controller,
                          let image = controller.currentPreviewImage else { return }
                    self.longCaptureOverlay?.model.updatePreview(
                        image: image, height: progress.currentHeight, frameCount: progress.frameCount
                    )
                }
            },
            onComplete: { [weak self] image in
                schedule { [weak self] in
                    // A cancelled worker can have a callback queued when another capture starts.
                    guard let self, self.scrollCaptureController === controller else { return }
                    self.scrollCaptureController = nil
                    self.closeLongCaptureOverlay()
                    guard let image else {
                        self.showToast(
                            String(localized: "Could not capture the screen. Try again."),
                            icon: "exclamationmark.triangle", iconColor: .systemOrange,
                            screen: NSScreen.screens.first { $0.displayID == config.displayID }
                        )
                        return
                    }
                    let result = CaptureResult(
                        image: image, mode: .scrolling,
                        captureRect: config.captureRect, displayID: config.displayID
                    )
                    self.handleCaptureResult(result, metadataSnapshot: metadata)
                }
            }
        )
    }

    private func closeLongCaptureOverlay() {
        longCaptureOverlay?.close()
        longCaptureOverlay = nil
    }

    private func performAreaCapture(rect: CGRect, screen: NSScreen) {
        Task {
            do {
                let screenFrame = screen.frame
                // rect is already in view-local coords (0..screenWidth, 0..screenHeight, bottom-left origin)
                // Only flip Y for ScreenCaptureKit (top-left origin)
                let screenRect = CGRect(
                    x: rect.origin.x,
                    y: screenFrame.height - rect.origin.y - rect.height,
                    width: rect.width,
                    height: rect.height
                )
                let displayID = screen.displayID
                let result = try await self.withQuickAccessHidden {
                    try await ScreenCaptureManager.captureArea(
                        rect: screenRect,
                        displayID: displayID,
                        showsCursor: self.settings.screenshotShowsCursor
                    )
                }
                handleCaptureResult(result)
            } catch {
                print("Area capture failed: \(error)")
            }
        }
    }

    private func quickAccessAnimationSourceFrame(for result: CaptureResult) -> NSRect? {
        guard let screen = screenFor(result: result) else { return nil }

        switch result.mode {
        case .area, .scrolling, .subtitles:
            // Region captures store a display-local, top-left
            // capture rect. Convert it back to AppKit's global bottom-left
            // coordinate space for the window animation.
            let localRect = CaptureDisplayGeometry.screenLocalRect(
                fromTopLeftCaptureRect: result.captureRect,
                screenHeight: screen.frame.height
            )
            guard localRect.width > 0, localRect.height > 0 else { return nil }
            return globalRect(fromScreenLocalRect: localRect, screen: screen)

        case .fullscreen:
            // Fullscreen results carry a global display frame. The AppKit
            // screen frame is already the exact animation source rectangle.
            return screen.frame

        case .window:
            // Window and multi-window results carry global ScreenCaptureKit
            // coordinates. First make them local to the originating display;
            // treating them as local (as area captures are) double-applies
            // the display origin on secondary monitors.
            let displayBounds = CGDisplayBounds(screen.displayID)
            let localTopLeftRect = CaptureDisplayGeometry.displayLocalRect(
                fromGlobalTopLeftRect: result.captureRect,
                displayBounds: displayBounds
            )
            guard !localTopLeftRect.isNull, !localTopLeftRect.isEmpty else { return nil }
            let localRect = CaptureDisplayGeometry.screenLocalRect(
                fromTopLeftCaptureRect: localTopLeftRect,
                screenHeight: displayBounds.height
            )
            return globalRect(fromScreenLocalRect: localRect, screen: screen)
        }
    }

    private func handleFrozenAllInOneAction(
        rect: CGRect,
        screen: NSScreen,
        frozenImage: CGImage?,
        action: PostCaptureAction
    ) -> Bool {
        if isAllInOneActionInFlight {
            return true
        }
        guard let frozenImage,
              let result = frozenAreaResult(rect: rect, screen: screen, frozenImage: frozenImage) else {
            return false
        }

        isAllInOneActionInFlight = true
        allInOneToolbarWindow?.setInteractionEnabled(false)
        let dismissOutgoing = makeOutgoingAllInOneDismissHandler()
        settings.lastCaptureSelection = .area(rect: rect, screenID: screen.displayID)
        pendingAction = action
        handleCaptureResult(result, onDestinationPresented: dismissOutgoing)
        return true
    }

    private func frozenAreaResult(
        rect: CGRect,
        screen: NSScreen,
        frozenImage: CGImage
    ) -> CaptureResult? {
        let cropRect = CaptureDisplayGeometry.frozenImageCropRect(
            screenLocalRect: rect,
            screenSize: screen.frame.size,
            imageSize: CGSize(width: frozenImage.width, height: frozenImage.height)
        )
        guard !cropRect.isEmpty,
              let cropped = frozenImage.cropping(to: cropRect) else {
            return nil
        }

        let captureRect = CGRect(
            x: rect.origin.x,
            y: screen.frame.height - rect.origin.y - rect.height,
            width: rect.width,
            height: rect.height
        )
        let image = cursorCompositedIfNeeded(
            on: cropped,
            selectionRect: rect,
            screen: screen
        ) ?? cropped

        return CaptureResult(
            image: image,
            mode: .area,
            captureRect: captureRect,
            displayID: screen.displayID
        )
    }

    private func frozenWindowResult(
        window: WindowInfo,
        screen: NSScreen,
        frozenImage: CGImage
    ) -> CaptureResult? {
        let displayBounds = CGDisplayBounds(screen.displayID)
        let displayLocalRect = CaptureDisplayGeometry.displayLocalRect(
            fromGlobalTopLeftRect: window.frame,
            displayBounds: displayBounds
        )
        guard !displayLocalRect.isNull, !displayLocalRect.isEmpty else {
            return nil
        }

        let screenLocalRect = CaptureDisplayGeometry.screenLocalRect(
            fromTopLeftCaptureRect: displayLocalRect,
            screenHeight: displayBounds.height
        )
        let captureRect = Self.frozenWindowCaptureRect(
            windowRect: screenLocalRect,
            screenSize: displayBounds.size,
            windowLayer: window.windowLayer,
            appName: window.appName,
            appBundleIdentifier: window.appBundleIdentifier,
            captureWindowShadow: settings.captureWindowShadow
        )
        guard let frozenResult = frozenAreaResult(
            rect: captureRect,
            screen: screen,
            frozenImage: frozenImage
        ) else {
            return nil
        }

        return CaptureResult(
            image: frozenResult.image,
            mode: .window,
            captureRect: window.frame,
            windowName: window.title,
            appName: window.appName.isEmpty ? nil : window.appName,
            appBundleIdentifier: window.appBundleIdentifier,
            displayID: screen.displayID
        )
    }

    private func cursorCompositedIfNeeded(
        on image: CGImage,
        selectionRect: CGRect,
        screen: NSScreen
    ) -> CGImage? {
        guard settings.screenshotShowsCursor else { return image }

        let mouseLocation = NSEvent.mouseLocation
        guard screen.frame.contains(mouseLocation) else { return image }

        let screenLocalMouse = CGPoint(
            x: mouseLocation.x - screen.frame.minX,
            y: mouseLocation.y - screen.frame.minY
        )
        guard selectionRect.contains(screenLocalMouse) else { return image }

        return Self.compositeCursor(
            on: image,
            cursorLocation: screenLocalMouse,
            selectionRect: selectionRect
        )
    }

    private static func compositeCursor(
        on image: CGImage,
        cursorLocation: CGPoint,
        selectionRect: CGRect
    ) -> CGImage? {
        let width = image.width
        let height = image.height
        guard width > 0, height > 0, selectionRect.width > 0, selectionRect.height > 0 else {
            return nil
        }

        guard let context = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return nil
        }

        let canvasRect = CGRect(x: 0, y: 0, width: width, height: height)
        context.draw(image, in: canvasRect)

        let cursor = NSCursor.arrow
        var cursorImageRect = NSRect(origin: .zero, size: cursor.image.size)
        guard let cursorImage = cursor.image.cgImage(
            forProposedRect: &cursorImageRect,
            context: nil,
            hints: nil
        ) else {
            return context.makeImage()
        }

        let scaleX = CGFloat(width) / selectionRect.width
        let scaleY = CGFloat(height) / selectionRect.height
        let cursorSize = cursor.image.size
        let cursorWidth = cursorSize.width * scaleX
        let cursorHeight = cursorSize.height * scaleY
        let pointX = (cursorLocation.x - selectionRect.minX) * scaleX
        let pointY = (cursorLocation.y - selectionRect.minY) * scaleY
        let hotSpot = cursor.hotSpot
        let drawRect = CGRect(
            x: pointX - hotSpot.x * scaleX,
            y: pointY - (cursorSize.height - hotSpot.y) * scaleY,
            width: cursorWidth,
            height: cursorHeight
        )

        context.draw(cursorImage, in: drawRect)
        return context.makeImage()
    }

    static func shouldDeferDismissalUntilDestinationPresented(
        for action: PostCaptureAction,
        showPreview: Bool
    ) -> Bool {
        _ = showPreview
        switch action {
        case .annotate, .inlineAnnotate, .pin, .ocr, .translate:
            return true
        case .default, .clipboard, .save, .share:
            return false
        }
    }

    func handleCaptureResult(
        _ capturedResult: CaptureResult,
        metadataSnapshot: CaptureMetadataSnapshot? = nil,
        onDestinationPresented: (@MainActor () -> Void)? = nil
    ) {
        let deadline: Date?
        let result: CaptureResult
        let action: PostCaptureAction

        if let metadataSnapshot {
            deadline = metadataSnapshot.automatedCaptureDeadline
            result = captureResult(capturedResult, applying: metadataSnapshot.sourceApplication)
            action = metadataSnapshot.action
        } else {
            deadline = automatedCaptureDeadline
            automatedCaptureDeadline = nil
            result = captureResultWithPendingSource(capturedResult)
            action = pendingAction
            pendingAction = .default
        }

        if let deadline, Date() < deadline {
            Self.postNotification(
                title: String(localized: "Screenshot taken by another app"),
                body: String(localized: "Another app used Capso to capture your screen.")
            )
        }

        if action == .clipboard, capturePasteboard !== NSPasteboard.general {
            // Preserve synchronous pasteboard inspection for tests injecting a
            // private NSPasteboard into CaptureCoordinator.
            deliverCaptureResult(result, action: action, onDestinationPresented: onDestinationPresented)
            return
        }
        deliverCaptureResultAsync(result, action: action, onDestinationPresented: onDestinationPresented)
    }

    @discardableResult
    func deliverCaptureResultAsync(
        _ result: CaptureResult,
        action: PostCaptureAction,
        captureID: UUID = UUID(),
        dragFileStore: QuickAccessDragFileStore = .shared,
        onDestinationPresented: (@MainActor () -> Void)? = nil,
        prepareDelivery: @escaping @Sendable (
            CaptureResult,
            UUID,
            ScreenshotDeliveryConfiguration
        ) -> PreparedDeliveryPayload = { result, captureID, config in
            CaptureCoordinator.prepareDeliveryPayload(for: result, captureID: captureID, config: config)
        }
    ) -> Task<Void, Never> {
        lastCaptureResult = result

        if settings.playShutterSound, action.playsShutterSound {
            Self.shutterSound?.stop()
            Self.shutterSound?.play()
        }

        let timestampOptions = settings.screenshotTimestampOptions
        let beautifyStyle = resolvedBeautifyStyle(for: action)
        let needsImageTransform = timestampOptions.isEnabled || beautifyStyle != nil

        // Fast path for immediate UI-only actions that need no image encoding
        // or disk I/O (and no timestamp/beautify transform).
        if !needsImageTransform {
            switch action {
            case .annotate:
                openAnnotationEditor(result, anchorScreen: screenFor(result: result))
                CATransaction.flush()
                onDestinationPresented?()
                return Task {}
            case .inlineAnnotate:
                withAtomicWindowSwap {
                    openInlineAnnotationEditor(result, anchorScreen: screenFor(result: result), flush: false)
                    onDestinationPresented?()
                }
                return Task {}
            case .translate:
                translationCoordinator?.translate(image: result.image, anchorScreen: screenFor(result: result))
                CATransaction.flush()
                onDestinationPresented?()
                return Task {}
            case .ocr:
                ocrCoordinator?.startVisualOCR(image: result.image, anchorScreen: screenFor(result: result))
                CATransaction.flush()
                onDestinationPresented?()
                return Task {}
            case .pin:
                pinToScreen(result, anchor: anchorRect(for: result))
                CATransaction.flush()
                onDestinationPresented?()
                return Task {}
            case .default, .clipboard, .save, .share:
                break
            }
        }

        let deliveryConfig = currentDeliveryConfiguration()
        let showPreview = settings.screenshotShowPreview
        let shouldAutoUpload = settings.cloudShareAutoUploadEnabled && shareCoordinator != nil
        let targetDisplayScale = quickAccessTargetScreen(for: result)?.backingScaleFactor ?? 2
        let pasteboard = capturePasteboard
        let willWriteClipboard = action == .clipboard || action == .default
        let clipboardRequest = willWriteClipboard ? beginClipboardWriteRequest(for: pasteboard) : nil

        let deferredDismissal: (@MainActor () -> Void)?
        if Self.shouldDeferDismissalUntilDestinationPresented(for: action, showPreview: showPreview) {
            deferredDismissal = onDestinationPresented
        } else {
            onDestinationPresented?()
            deferredDismissal = nil
        }

        return Task { @MainActor [weak self] in
            var didDismissOutgoing = false
            let dismissOutgoingOnce: @MainActor () -> Void = {
                guard !didDismissOutgoing else { return }
                didDismissOutgoing = true
                deferredDismissal?()
            }
            defer { dismissOutgoingOnce() }

            guard let self else { return }

            let (outputResult, precomputedThumbnail): (CaptureResult, CGImage?) = await Task.detached(
                priority: .userInitiated
            ) {
                let timestamped = Self.timestampedResultIfNeeded(result, options: timestampOptions)
                let transformed = Self.beautifiedResultIfNeeded(timestamped, style: beautifyStyle)
                let thumbnail: CGImage? = (action == .default && showPreview)
                    ? QuickAccessWindow.makeThumbnail(
                        from: transformed.image,
                        displayScale: targetDisplayScale
                    )
                    : nil
                return (transformed, thumbnail)
            }.value

            switch action {
            case .annotate:
                self.openAnnotationEditor(outputResult, anchorScreen: self.screenFor(result: result))
                CATransaction.flush()
                dismissOutgoingOnce()
            case .inlineAnnotate:
                self.withAtomicWindowSwap {
                    self.openInlineAnnotationEditor(outputResult, anchorScreen: self.screenFor(result: result), flush: false)
                    dismissOutgoingOnce()
                }
            case .translate:
                self.translationCoordinator?.translate(image: result.image, anchorScreen: self.screenFor(result: result))
                CATransaction.flush()
                dismissOutgoingOnce()
            case .ocr:
                self.ocrCoordinator?.startVisualOCR(image: result.image, anchorScreen: self.screenFor(result: result))
                CATransaction.flush()
                dismissOutgoingOnce()
            case .pin:
                self.pinToScreen(outputResult, anchor: self.anchorRect(for: result))
                CATransaction.flush()
                dismissOutgoingOnce()
            case .clipboard:
                let payload = await Task.detached(priority: .userInitiated) {
                    Self.prepareClipboardPayload(
                        for: outputResult,
                        captureID: captureID,
                        config: deliveryConfig,
                        dragFileStore: dragFileStore
                    )
                }.value
                _ = self.writeClipboardPayload(payload, to: pasteboard, request: clipboardRequest)
            case .save:
                let savedURL = await Task.detached(priority: .userInitiated) {
                    Self.encodeAndSaveScreenshot(
                        outputResult.image,
                        sourceAppName: outputResult.appName,
                        sourceWindowTitle: outputResult.windowName,
                        date: outputResult.timestamp,
                        config: deliveryConfig
                    ).savedFileURL
                }.value
                if savedURL == nil {
                    self.showToast(
                        String(localized: "Failed to save screenshot"),
                        icon: "exclamationmark.triangle.fill",
                        iconColor: .systemOrange,
                        screen: self.screenFor(result: result)
                    )
                }
            case .share:
                self.logDiagnostic("Cloud Share capture completed mode=\(outputResult.mode) displayID=\(outputResult.displayID)")
                if let coord = self.shareCoordinator {
                    await self.performShareAfterCapture(result: outputResult, coord: coord)
                } else {
                    self.logDiagnostic("Cloud Share capture completed but coordinator is nil")
                    Self.postNotification(
                        title: String(localized: "Cloud share failed"),
                        body: String(localized: "Cloud Share is not configured.")
                    )
                }
            case .default:
                if showPreview {
                    // Present Quick Access immediately with the background-generated
                    // thumbnail while auto-save & clipboard encoding finish off the
                    // main actor in parallel with the entrance animation.
                    let window = self.showQuickAccess(
                        for: outputResult,
                        captureID: captureID,
                        autoUpload: shouldAutoUpload,
                        preferredFileURL: nil,
                        pasteboard: pasteboard,
                        animationSourceFrame: self.quickAccessAnimationSourceFrame(for: outputResult),
                        precomputedThumbnail: precomputedThumbnail,
                        isAutoSavePending: deliveryConfig.autoSave,
                        dragFileStore: dragFileStore
                    )
                    CATransaction.flush()
                    dismissOutgoingOnce()
                    let payload = await Task.detached(priority: .userInitiated) {
                        prepareDelivery(outputResult, captureID, deliveryConfig)
                    }.value
                    if deliveryConfig.autoSave {
                        if let savedURL = payload.savedFileURL {
                            window.isAutoSavePending = false
                            window.preferredFileURL = savedURL
                        } else {
                            window.handleAutoSaveFailure()
                            self.showToast(
                                String(localized: "Failed to save screenshot"),
                                icon: "exclamationmark.triangle.fill",
                                iconColor: .systemOrange,
                                screen: window.targetScreen
                            )
                        }
                    }
                    _ = self.writeClipboardPayload(
                        payload.clipboardPayload,
                        to: pasteboard,
                        request: clipboardRequest
                    )
                } else {
                    let payload = await Task.detached(priority: .userInitiated) {
                        prepareDelivery(outputResult, captureID, deliveryConfig)
                    }.value
                    _ = self.writeClipboardPayload(
                        payload.clipboardPayload,
                        to: pasteboard,
                        request: clipboardRequest
                    )
                    if shouldAutoUpload, let coord = self.shareCoordinator {
                        await self.performShareAfterCapture(
                            result: outputResult,
                            coord: coord
                        )
                    } else if deliveryConfig.autoSave, payload.savedFileURL == nil {
                        self.showToast(
                            String(localized: "Failed to save screenshot"),
                            icon: "exclamationmark.triangle.fill",
                            iconColor: .systemOrange,
                            screen: self.screenFor(result: result)
                        )
                    }
                }
            }
        }
    }

    /// Synchronous delivery entry point for callers that require an immediate
    /// success/retry boolean (e.g., `SubtitleCaptureWindow.onOutput`) or test
    /// pasteboards. Still shares the single-encode delivery path.
    /// Returns false when the caller should keep the image available for retry.
    @discardableResult
    private func deliverCaptureResult(
        _ result: CaptureResult,
        action: PostCaptureAction,
        captureID: UUID = UUID(),
        onDestinationPresented: (@MainActor () -> Void)? = nil
    ) -> Bool {
        var didDismissOutgoing = false
        defer {
            if !didDismissOutgoing, onDestinationPresented != nil {
                CATransaction.flush()
                onDestinationPresented?()
            }
        }
        let outputResult = beautifiedResultIfNeeded(timestampedResultIfNeeded(result), action: action)
        lastCaptureResult = result

        if settings.playShutterSound, action.playsShutterSound {
            Self.shutterSound?.stop()
            Self.shutterSound?.play()
        }

        switch action {
        case .clipboard:
            copyScreenshotToClipboard(outputResult, captureID: captureID, pasteboard: capturePasteboard)
        case .annotate:
            // Open the editor on the same screen the capture came from.
            openAnnotationEditor(outputResult, anchorScreen: screenFor(result: result))
        case .inlineAnnotate:
            withAtomicWindowSwap {
                openInlineAnnotationEditor(outputResult, anchorScreen: screenFor(result: result), flush: false)
                didDismissOutgoing = true
                onDestinationPresented?()
            }
        case .translate:
            translationCoordinator?.translate(image: result.image, anchorScreen: screenFor(result: result))
        case .ocr:
            ocrCoordinator?.startVisualOCR(image: result.image, anchorScreen: screenFor(result: result))
        case .pin:
            pinToScreen(outputResult, anchor: anchorRect(for: result))
        case .save:
            saveImageToFile(outputResult)
        case .share:
            // Skip Quick Access and upload in the background.
            logDiagnostic("Cloud Share capture completed mode=\(outputResult.mode) displayID=\(outputResult.displayID)")
            if let coord = shareCoordinator {
                Task { await self.performShareAfterCapture(result: outputResult, coord: coord) }
            } else {
                logDiagnostic("Cloud Share capture completed but coordinator is nil")
                Self.postNotification(
                    title: String(localized: "Cloud share failed"),
                    body: String(localized: "Cloud Share is not configured.")
                )
            }
        case .default:
            let shouldAutoUpload = settings.cloudShareAutoUploadEnabled && shareCoordinator != nil
            let delivery = applyDefaultPostCaptureActions(
                outputResult,
                captureID: captureID,
                pasteboard: capturePasteboard
            )
            if settings.screenshotShowPreview {
                showQuickAccess(
                    for: outputResult,
                    captureID: captureID,
                    autoUpload: shouldAutoUpload,
                    preferredFileURL: delivery.savedFileURL,
                    animationSourceFrame: quickAccessAnimationSourceFrame(for: outputResult)
                )
            } else if shouldAutoUpload, let coord = shareCoordinator {
                Task {
                    await self.performShareAfterCapture(
                        result: outputResult,
                        coord: coord
                    )
                }
            } else if (settings.screenshotAutoSave && delivery.savedFileURL == nil)
                || (!delivery.copied && delivery.savedFileURL == nil) {
                return false
            }
        }

        return true
    }

    /// The real camera-shutter sound macOS itself plays for Cmd+Shift+3/4.
    /// Loaded from the built-in CoreAudio system sounds bundle. If the file
    /// ever moves or is renamed in a future macOS release we fall back to a
    /// subtler "Pop" alert sound (which is at least not the "Tink" error
    /// ding we used to use).
    private static let shutterSound: NSSound? = {
        let shutterPath = "/System/Library/Components/CoreAudio.component/Contents/SharedSupport/SystemSounds/system/Screen Capture.aif"
        if FileManager.default.fileExists(atPath: shutterPath),
           let sound = NSSound(contentsOf: URL(fileURLWithPath: shutterPath), byReference: true) {
            return sound
        }
        return NSSound(named: "Pop")
    }()

    private func quickAccessTargetScreen(for result: CaptureResult) -> NSScreen? {
        let screens = NSScreen.screens
        let pointerDisplayID = settings.quickAccessFollowsPointer
            ? QuickAccessStackGeometry.destinationDisplayID(
                for: pointerLocation(),
                displays: screens.map { ($0.displayID, $0.frame) },
                currentDisplayIDs: [result.displayID]
            )
            : nil
        let previewDisplayID = pointerDisplayID ?? result.displayID
        return screens.first { $0.displayID == previewDisplayID }
    }

    @discardableResult
    func showQuickAccess(
        for result: CaptureResult,
        captureID: UUID,
        autoUpload: Bool,
        preferredFileURL: URL? = nil,
        pasteboard: NSPasteboard = .general,
        animationSourceFrame: NSRect? = nil,
        precomputedThumbnail: CGImage? = nil,
        isAutoSavePending: Bool = false,
        dragFileStore: QuickAccessDragFileStore = .shared
    ) -> QuickAccessWindow {
        // If the stack is full, evict the oldest (the one anchored at the
        // bottom slot) with a slide-off-left animation. The remaining
        // previews will slide down one slot as part of the restack below.
        while quickAccessWindows.count >= maxQuickAccessStackSize {
            let oldest = quickAccessWindows.removeFirst()
            hiddenQuickAccessWindows.removeAll { $0 === oldest }
            deferredQuickAccessPresentations.removeAll { $0.window === oldest }
            oldest.onDismissedUnused?()
            oldest.slideOffLeftAndClose()
        }

        let screens = NSScreen.screens
        let pointerDisplayID = settings.quickAccessFollowsPointer
            ? QuickAccessStackGeometry.destinationDisplayID(
                for: pointerLocation(),
                displays: screens.map { ($0.displayID, $0.frame) },
                currentDisplayIDs: [result.displayID]
            )
            : nil
        let previewDisplayID = pointerDisplayID ?? result.displayID
        let previewScreen = screens.first { $0.displayID == previewDisplayID }
        let window = QuickAccessWindow(
            result: result,
            settings: settings,
            screen: previewScreen,
            shareCoordinator: shareCoordinator,
            autoUpload: autoUpload,
            precomputedThumbnail: precomputedThumbnail,
            preferredFileURL: preferredFileURL,
            isAutoSavePending: isAutoSavePending,
            dragFileStore: dragFileStore
        )

        // All callbacks capture the specific `window` weakly so the right
        // stack slot gets dismissed — not whichever one happens to be newest.
        window.onCopy = { [weak self, weak window] in
            guard let self, let window else { return }
            let preferred = window.preferredFileURL ?? preferredFileURL
            let clipboardRequest = self.beginClipboardWriteRequest(for: pasteboard)
            if self.settings.screenshotClipboardContent == .filePath,
               let preferred,
               FileManager.default.isReadableFile(atPath: preferred.path) {
                _ = self.writeClipboardPayload(.fileURL(preferred), to: pasteboard, request: clipboardRequest)
                self.dismissQuickAccessWindow(window)
                return
            }
            let config = self.currentDeliveryConfiguration()
            self.dismissQuickAccessWindow(window)
            Task { @MainActor [weak self] in
                guard let self else { return }
                let payload = await Task.detached(priority: .userInitiated) {
                    Self.prepareClipboardPayload(
                        for: result,
                        captureID: captureID,
                        preferredFileURL: preferred,
                        config: config,
                        dragFileStore: dragFileStore
                    )
                }.value
                _ = self.writeClipboardPayload(payload, to: pasteboard, request: clipboardRequest)
            }
        }
        var isSavingCard = false
        window.onSave = { [weak self, weak window] in
            guard let self, let window, !isSavingCard else { return }
            isSavingCard = true
            let config = self.currentDeliveryConfiguration()
            let clipboardRequest = (config.clipboardContent == .filePath)
                ? self.beginClipboardWriteRequest(for: pasteboard)
                : nil
            Task { @MainActor [weak self, weak window] in
                guard let self, let window else { return }
                let savedFileURL = await Task.detached(priority: .userInitiated) {
                    Self.encodeAndSaveScreenshot(
                        result.image,
                        sourceAppName: result.appName,
                        sourceWindowTitle: result.windowName,
                        date: result.timestamp,
                        config: config
                    ).savedFileURL
                }.value
                isSavingCard = false
                guard let savedFileURL else {
                    self.showToast(
                        String(localized: "Failed to save screenshot"),
                        icon: "exclamationmark.triangle.fill",
                        iconColor: .systemOrange,
                        screen: window.targetScreen
                    )
                    return
                }
                window.preferredFileURL = savedFileURL
                if self.settings.screenshotClipboardContent == .filePath {
                    _ = self.writeClipboardPayload(
                        .fileURL(savedFileURL),
                        to: pasteboard,
                        request: clipboardRequest
                    )
                }
                self.dismissQuickAccessWindow(window)
            }
        }
        window.onSaveAs = { [weak self, weak window] in
            guard let self, let window else { return }
            // The card's auto-dismiss timer does not fire during the modal
            // session, then becomes overdue and closes the card the moment
            // the panel returns. Hold it across Save As so Cancel leaves the
            // card up.
            window.suspendAutoDismiss()
            ScreenshotSavePanel.save(
                result.image,
                output: self.settings.screenshotOutputOptions,
                date: result.timestamp,
                sourceAppName: result.appName,
                sourceWindowTitle: result.windowName,
                template: self.settings.screenshotFilenameTemplate
            ) { [weak self, weak window] savedFileURL in
                guard let self, let window else { return }
                guard let savedFileURL else {
                    window.resumeAutoDismiss()
                    return
                }
                if self.settings.screenshotClipboardContent == .filePath {
                    self.copyScreenshotToClipboard(
                        result,
                        captureID: captureID,
                        preferredFileURL: savedFileURL,
                        pasteboard: pasteboard
                    )
                }
                self.dismissQuickAccessWindow(window)
            }
        }
        window.onAnnotate = { [weak self, weak window] in
            guard let self, let window else { return }
            let anchor = window.targetScreen
            self.dismissQuickAccessWindow(window)
            self.openAnnotationEditor(result, anchorScreen: anchor)
        }
        window.onPreview = { [weak self, weak window] in
            guard let self, let window else { return }
            self.openQuickAccessPreview(result, anchorScreen: window.targetScreen)
        }
        window.onPin = { [weak self, weak window] in
            guard let self, let window else { return }
            let anchor = window.frame
            self.dismissQuickAccessWindow(window)
            self.pinToScreen(result, anchor: anchor)
        }
        window.onOCR = { [weak self, weak window] in
            guard let self, let window else { return }
            let anchor = window.targetScreen
            self.dismissQuickAccessWindow(window)
            self.ocrCoordinator?.startVisualOCR(image: result.image, anchorScreen: anchor)
        }
        window.onTranslate = { [weak self, weak window] in
            guard let self, let window else { return }
            let anchor = window.targetScreen
            self.dismissQuickAccessWindow(window)
            self.translationCoordinator?.translate(image: result.image, anchorScreen: anchor)
        }
        window.onDismissedUnused = { [weak self, weak window] in
            let latestPreferredURL = window?.preferredFileURL ?? preferredFileURL
            self?.reopenLastClosedQuickAccess = { [weak self] in
                self?.showQuickAccess(
                    for: result,
                    captureID: captureID,
                    autoUpload: false,
                    preferredFileURL: latestPreferredURL,
                    pasteboard: pasteboard,
                    precomputedThumbnail: precomputedThumbnail,
                    dragFileStore: dragFileStore
                )
            }
        }
        window.onClose = { [weak self, weak window] in
            guard let self, let window else { return }
            window.onDismissedUnused?()
            self.dismissQuickAccessWindow(window)
        }

        quickAccessWindows.append(window)
        restackQuickAccessWindows(excluding: window)
        // A card on another display should animate in place.
        let sourceFrame = pointerDisplayID == nil ? animationSourceFrame : nil
        if quickAccessHideDepth > 0 {
            deferredQuickAccessPresentations.append((window: window, sourceFrame: sourceFrame))
        } else {
            window.show(from: sourceFrame)
        }
        if quickAccessDisplayChanges == nil {
            observeQuickAccessDisplayChanges()
        }
        refreshQuickAccessDisplayTracking()
        return window
    }

    var hasQuickAccess: Bool { !quickAccessWindows.isEmpty }
    var canReopenQuickAccess: Bool { reopenLastClosedQuickAccess != nil }

    func saveAllQuickAccess() {
        quickAccessWindows.forEach { $0.onSave?() }
    }

    func closeAllQuickAccess() {
        let windows = quickAccessWindows
        quickAccessWindows = []
        hiddenQuickAccessWindows = []
        deferredQuickAccessPresentations = []
        stopTrackingQuickAccessDisplay()
        windows.forEach { $0.close() }
    }

    func reopenQuickAccess() {
        let reopen = reopenLastClosedQuickAccess
        reopenLastClosedQuickAccess = nil
        reopen?()
    }

    private func openQuickAccessPreview(_ result: CaptureResult, anchorScreen: NSScreen?) {
        quickAccessPreviewWindow?.close()
        let previewWindow = QuickAccessPreviewWindow(image: result.image, anchorScreen: anchorScreen)
        previewWindow.onClose = { [weak self, weak previewWindow] in
            guard let self, self.quickAccessPreviewWindow === previewWindow else { return }
            self.quickAccessPreviewWindow = nil
        }
        quickAccessPreviewWindow = previewWindow
        previewWindow.show()
    }

    /// Remove a specific preview from the stack and close it, then slide the
    /// remaining previews on the same screen down to collapse the gap.
    private func dismissQuickAccessWindow(_ window: QuickAccessWindow) {
        guard let idx = quickAccessWindows.firstIndex(where: { $0 === window }) else {
            return
        }
        quickAccessWindows.remove(at: idx)
        hiddenQuickAccessWindows.removeAll { $0 === window }
        deferredQuickAccessPresentations.removeAll { $0.window === window }
        window.close()
        if quickAccessWindows.isEmpty {
            stopTrackingQuickAccessDisplay()
        }
        restackQuickAccessWindows()
    }

    private func observeQuickAccessDisplayChanges() {
        let notifications = NotificationCenter.default
        quickAccessDisplayChanges = notifications.publisher(for: .quickAccessPointerFollowingChanged, object: settings)
            .merge(with: notifications.publisher(for: NSApplication.didChangeScreenParametersNotification))
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.refreshQuickAccessDisplayTracking()
                }
            }
    }

    private func refreshQuickAccessDisplayTracking() {
        let screens = NSScreen.screens
        // With one display left, keep tracking just long enough to bring back
        // cards whose display was disconnected.
        let needsReanchor = screens.count == 1
            && quickAccessWindows.contains { $0.targetScreen.displayID != screens[0].displayID }
        guard settings.quickAccessFollowsPointer, !quickAccessWindows.isEmpty,
              screens.count > 1 || needsReanchor else {
            quickAccessDisplayTimer?.invalidate()
            quickAccessDisplayTimer = nil
            return
        }
        guard quickAccessDisplayTimer == nil else { return }

        let timer = Timer.scheduledTimer(withTimeInterval: 0.2, repeats: true) { [weak self] timer in
            let shouldRepeat = MainActor.assumeIsolated {
                guard let self else { return false }
                self.updateQuickAccessDisplay()
                return true
            }
            if !shouldRepeat {
                timer.invalidate()
            }
        }
        timer.tolerance = 0.05
        quickAccessDisplayTimer = timer
    }

    private func stopTrackingQuickAccessDisplay() {
        quickAccessDisplayChanges = nil
        quickAccessDisplayTimer?.invalidate()
        quickAccessDisplayTimer = nil
    }

    private func updateQuickAccessDisplay() {
        guard settings.quickAccessFollowsPointer,
              !isCaptureSelectionActive,
              NSEvent.pressedMouseButtons == 0,
              quickAccessWindows.allSatisfy(\.canFollowPointer) else { return }

        let screens = NSScreen.screens
        guard let destinationID = QuickAccessStackGeometry.destinationDisplayID(
            for: pointerLocation(),
            displays: screens.map { ($0.displayID, $0.frame) },
            currentDisplayIDs: quickAccessWindows.map { $0.targetScreen.displayID }
        ), let destination = screens.first(where: { $0.displayID == destinationID }) else { return }
        for (index, window) in quickAccessWindows.enumerated() {
            window.moveToDisplay(destination, index: index, count: quickAccessWindows.count)
        }
        if screens.count == 1 {
            refreshQuickAccessDisplayTracking()
        }
    }

    /// Reposition all preview windows using per-screen stacking: windows on
    /// the same screen share a stack (index 0 at the bottom, 1 above it, …),
    /// independent of windows on other screens.
    ///
    /// - Parameter skipAnimation: A window to position without animation
    ///   (used for the newly-created preview so it appears at the correct
    ///   slot immediately before its show() fade-in).
    private func restackQuickAccessWindows(excluding skipAnimation: QuickAccessWindow? = nil) {
        // Group windows by their target screen's displayID, preserving order
        // (oldest → newest within each group) so the oldest sits at index 0.
        var perScreen: [CGDirectDisplayID: [QuickAccessWindow]] = [:]
        for win in quickAccessWindows {
            let id = win.targetScreen.displayID
            perScreen[id, default: []].append(win)
        }
        for (_, windows) in perScreen {
            for (i, win) in windows.enumerated() {
                let animated = (win !== skipAnimation)
                win.repositionForStack(index: i, count: windows.count, animated: animated)
            }
        }
    }

    private func openAnnotationEditor(
        _ result: CaptureResult,
        anchorScreen: NSScreen? = nil,
        openedFileURL: URL? = nil
    ) {
        let screen = anchorScreen ?? screenFor(result: result)

        inlineAnnotationWindow?.close()
        inlineAnnotationWindow = nil
        let overwriteState = OverwriteOperationState()
        let editorWindow = AnnotationEditorWindow(
            image: result.image,
            anchorScreen: screen,
            sourceAppName: result.appName,
            sourceWindowTitle: result.windowName,
            captureDate: result.timestamp,
            screenshotOutput: settings.screenshotOutputOptions,
            screenshotFilenameTemplate: settings.screenshotFilenameTemplate,
            onSave: { [weak self] (rendered: CGImage) -> Bool in
                guard let self else { return false }
                if let openedFileURL {
                    let shouldCloseImmediately = self.handleOpenedFileSaveAsync(
                        rendered,
                        originalURL: openedFileURL,
                        sourceAppName: result.appName,
                        sourceWindowTitle: result.windowName,
                        date: result.timestamp,
                        overwriteState: overwriteState
                    ) { [weak self] didOverwrite in
                        guard didOverwrite, let editorWindow = overwriteState.editorWindow else { return }
                        if self?.annotationWindow === editorWindow {
                            self?.annotationWindow = nil
                        }
                        if editorWindow.isVisible {
                            editorWindow.close()
                        }
                    }
                    if shouldCloseImmediately {
                        self.annotationWindow = nil
                    }
                    return shouldCloseImmediately
                } else {
                    self.saveRenderedImageAsync(
                        rendered,
                        sourceAppName: result.appName,
                        sourceWindowTitle: result.windowName,
                        date: result.timestamp
                    )
                    self.annotationWindow = nil
                    return true
                }
            },
            onCopy: { [weak self] (rendered: CGImage) in
                self?.copyRenderedImageAsync(rendered)
                self?.annotationWindow = nil
            },
            onPin: { [weak self] (rendered: CGImage, anchor: CGRect?) in
                self?.pinRenderedImage(
                    rendered,
                    anchor: anchor,
                    sourceAppName: result.appName,
                    sourceWindowTitle: result.windowName,
                    date: result.timestamp
                )
                self?.annotationWindow = nil
            },
            onClose: { [weak self] in
                self?.annotationWindow = nil
            }
        )
        overwriteState.editorWindow = editorWindow
        annotationWindow = editorWindow
        editorWindow.show()
    }

    private func openInlineAnnotationEditor(
        _ result: CaptureResult,
        anchorScreen: NSScreen? = nil,
        flush: Bool = true
    ) {
        let screen = anchorScreen ?? screenFor(result: result)
        guard result.mode == .area,
              let screen,
              openInlineAnnotationEditor(result, screen: screen, flush: flush) else {
            openAnnotationEditor(result, anchorScreen: screen)
            return
        }
    }

    private func openInlineAnnotationEditor(
        _ result: CaptureResult,
        screen: NSScreen,
        flush: Bool = true
    ) -> Bool {
        let screenLocalRect = CaptureDisplayGeometry.screenLocalRect(
            fromTopLeftCaptureRect: result.captureRect,
            screenHeight: screen.frame.height
        )
        guard screenLocalRect.width > 0,
              screenLocalRect.height > 0,
              CaptureDisplayGeometry.displayScale(
                imageSize: CGSize(width: result.image.width, height: result.image.height),
                screenRect: screenLocalRect
              ) != nil else {
            return false
        }

        annotationWindow?.close()
        annotationWindow = nil
        inlineAnnotationWindow?.close()
        inlineAnnotationWindow = InlineAnnotationEditorWindow(
            image: result.image,
            screen: screen,
            screenLocalRect: screenLocalRect,
            onSave: { [weak self] rendered in
                self?.saveRenderedImageAsync(
                    rendered,
                    sourceAppName: result.appName,
                    sourceWindowTitle: result.windowName,
                    date: result.timestamp
                )
                self?.inlineAnnotationWindow = nil
            },
            onCopy: { [weak self] rendered in
                self?.copyRenderedImageAsync(rendered)
                self?.inlineAnnotationWindow = nil
            },
            onPin: { [weak self] rendered, anchor in
                self?.pinRenderedImage(
                    rendered,
                    anchor: anchor,
                    sourceAppName: result.appName,
                    sourceWindowTitle: result.windowName,
                    date: result.timestamp
                )
                self?.inlineAnnotationWindow = nil
            },
            onClose: { [weak self] in
                self?.inlineAnnotationWindow = nil
            }
        )
        inlineAnnotationWindow?.show(flush: flush)
        return true
    }

    /// Look up the NSScreen whose displayID matches the capture. Returns nil
    /// if the originating display is no longer connected (rare — user
    /// unplugged the monitor between capture and action).
    private func screenFor(result: CaptureResult) -> NSScreen? {
        NSScreen.screens.first { $0.displayID == result.displayID }
    }

    func anchorRect(for result: CaptureResult) -> CGRect {
        guard let screen = screenFor(result: result) else {
            return result.captureRect
        }
        return Self.anchorRect(
            for: result,
            screenFrame: screen.frame,
            displayBounds: CGDisplayBounds(screen.displayID)
        )
    }

    nonisolated static func anchorRect(
        for result: CaptureResult,
        screenFrame: CGRect,
        displayBounds: CGRect
    ) -> CGRect {
        switch result.mode {
        case .area, .scrolling, .subtitles:
            let screenLocalRect = CaptureDisplayGeometry.screenLocalRect(
                fromTopLeftCaptureRect: result.captureRect,
                screenHeight: screenFrame.height
            )
            return CGRect(
                x: screenLocalRect.origin.x + screenFrame.origin.x,
                y: screenLocalRect.origin.y + screenFrame.origin.y,
                width: screenLocalRect.width,
                height: screenLocalRect.height
            )

        case .fullscreen:
            return screenFrame

        case .window:
            let localTopLeftRect = CaptureDisplayGeometry.displayLocalRect(
                fromGlobalTopLeftRect: result.captureRect,
                displayBounds: displayBounds
            )
            guard !localTopLeftRect.isNull, !localTopLeftRect.isEmpty else {
                return screenFrame
            }
            let screenLocalRect = CaptureDisplayGeometry.screenLocalRect(
                fromTopLeftCaptureRect: localTopLeftRect,
                screenHeight: displayBounds.height
            )
            return CGRect(
                x: screenLocalRect.origin.x + screenFrame.origin.x,
                y: screenLocalRect.origin.y + screenFrame.origin.y,
                width: screenLocalRect.width,
                height: screenLocalRect.height
            )
        }
    }

    private func globalRect(fromScreenLocalRect rect: CGRect, screen: NSScreen) -> CGRect {
        CGRect(
            x: rect.origin.x + screen.frame.origin.x,
            y: rect.origin.y + screen.frame.origin.y,
            width: rect.width,
            height: rect.height
        )
    }

    /// If the currently-focused Quick Access panel can handle the Translate
    /// action, fire it and return true. Otherwise return false so the caller
    /// (a global shortcut handler) can fall through to its default behavior.
    ///
    /// This exists because the `KeyboardShortcuts` package registers a
    /// SYSTEM-wide hotkey for the Capture & Translate shortcut, which always
    /// wins over a SwiftUI `.keyboardShortcut` attached to the Translate button
    /// in the Quick Access panel. Without this fall-through, pressing the
    /// global shortcut while hovering a Quick Access preview would trigger a
    /// fresh capture-and-translate flow instead of translating the capture the
    /// user was already looking at.
    @discardableResult
    func invokeQuickAccessTranslateIfKey() -> Bool {
        guard let key = NSApp.keyWindow as? QuickAccessWindow,
              quickAccessWindows.contains(where: { $0 === key }),
              let handler = key.onTranslate else {
            return false
        }
        handler()
        return true
    }

    private func pinToScreen(_ result: CaptureResult, anchor: CGRect) {
        pinRenderedImage(
            result.image,
            anchor: anchor,
            sourceAppName: result.appName,
            sourceWindowTitle: result.windowName,
            date: result.timestamp
        )
    }

    private func pinRenderedImage(
        _ image: CGImage,
        anchor: CGRect?,
        sourceAppName: String? = nil,
        sourceWindowTitle: String? = nil,
        date: Date = Date(),
        activatesApp: Bool = true
    ) {
        let controller = PinnedScreenshotController(
            image: image,
            anchorRect: anchor,
            activatesApp: activatesApp,
            onCopy: { [weak self] in
                self?.copyRenderedImageAsync(image)
            },
            onSave: { [weak self] in
                self?.saveRenderedImageAsync(
                    image,
                    sourceAppName: sourceAppName,
                    sourceWindowTitle: sourceWindowTitle,
                    date: date
                )
            },
            onDidClose: { [weak self] controllerID in
                self?.pinnedControllers.removeAll { $0.id == controllerID }
            }
        )
        pinnedControllers.append(controller)
        controller.show()
    }

    var hasPins: Bool { !pinnedControllers.isEmpty }
    var arePinsHidden: Bool { !pinnedControllers.isEmpty && pinnedControllers.allSatisfy(\.isHidden) }

    /// Hides every pin if any is showing, otherwise shows them all again.
    func togglePinsVisibility() {
        let hide = !arePinsHidden
        pinnedControllers.forEach { $0.setHidden(hide) }
    }

    struct ScreenshotDeliveryConfiguration: Sendable {
        let autoSave: Bool
        let clipboardContent: ScreenshotClipboardContent
        let clipboardFormat: ScreenshotClipboardFormat
        let outputOptions: ScreenshotOutputOptions
        let exportDirectory: URL
        let filenameTemplate: String
    }

    enum DeliveryClipboardPayload: Sendable {
        case image(PreparedClipboardPayload)
        case fileURL(URL)
    }

    struct PreparedDeliveryPayload: Sendable {
        let savedFileURL: URL?
        let clipboardPayload: DeliveryClipboardPayload?
    }

    private struct ClipboardWriteRequest {
        let generation: UInt64
        let initialChangeCount: Int
    }

    private func beginClipboardWriteRequest(for pasteboard: NSPasteboard) -> ClipboardWriteRequest {
        clipboardWriteGeneration &+= 1
        return ClipboardWriteRequest(
            generation: clipboardWriteGeneration,
            initialChangeCount: pasteboard.changeCount
        )
    }

    private func isClipboardWriteRequestCurrent(
        _ request: ClipboardWriteRequest,
        for pasteboard: NSPasteboard
    ) -> Bool {
        request.generation == clipboardWriteGeneration
            && pasteboard.changeCount == request.initialChangeCount
    }

    private func currentDeliveryConfiguration() -> ScreenshotDeliveryConfiguration {
        let directory = settings.screenshotMonthlyFolders
            ? FileNaming.monthlyDirectory(in: settings.exportLocation)
            : settings.exportLocation
        return ScreenshotDeliveryConfiguration(
            autoSave: settings.screenshotAutoSave,
            clipboardContent: settings.screenshotClipboardContent,
            clipboardFormat: settings.screenshotClipboardFormat,
            outputOptions: settings.screenshotOutputOptions,
            exportDirectory: directory,
            filenameTemplate: settings.screenshotFilenameTemplate
        )
    }

    nonisolated private static func encodeAndSaveScreenshot(
        _ image: CGImage,
        sourceAppName: String? = nil,
        sourceWindowTitle: String? = nil,
        date: Date = Date(),
        config: ScreenshotDeliveryConfiguration,
        preEncodedData: Data? = nil,
        encodeOutput: (CGImage, ScreenshotOutputFormat, Double) -> Data? = { image, format, quality in
            ImageEncoders.default.encode(image, format: format, quality: quality)
        }
    ) -> (savedFileURL: URL?, encodedData: Data?) {
        guard let data = preEncodedData ?? encodeOutput(
            image, config.outputOptions.format, config.outputOptions.quality
        ) else {
            return (nil, nil)
        }
        let url = FileNaming.generateFileURL(
            in: config.exportDirectory,
            type: .screenshot,
            format: config.outputOptions.format.fileFormat,
            date: date,
            sourceAppName: sourceAppName,
            sourceWindowTitle: sourceWindowTitle,
            template: config.filenameTemplate
        )
        do {
            try FileManager.default.createDirectory(at: config.exportDirectory, withIntermediateDirectories: true)
            try data.write(to: url, options: .atomic)
            return (url, data)
        } catch {
            return (nil, data)
        }
    }

    nonisolated static func prepareClipboardPayload(
        for result: CaptureResult,
        captureID: UUID,
        preferredFileURL: URL? = nil,
        preEncodedOutputData: Data? = nil,
        config: ScreenshotDeliveryConfiguration,
        dragFileStore: QuickAccessDragFileStore = .shared,
        encodeClipboard: (CGImage, ScreenshotClipboardFormat) -> PreparedClipboardPayload? = { image, format in
            ScreenshotClipboard.prepareImagePayload(from: image, format: format)
        }
    ) -> DeliveryClipboardPayload? {
        switch config.clipboardContent {
        case .image:
            if let preEncodedOutputData,
               let matchingType = ScreenshotClipboard.matchingPasteboardType(
                forEncodedFormat: config.outputOptions.format,
                clipboardFormat: config.clipboardFormat
               ) {
                return .image(PreparedClipboardPayload(data: preEncodedOutputData, pasteboardType: matchingType))
            }
            guard let payload = encodeClipboard(result.image, config.clipboardFormat) else {
                return nil
            }
            return .image(payload)
        case .filePath:
            if let preferredFileURL,
               FileManager.default.isReadableFile(atPath: preferredFileURL.path) {
                return .fileURL(preferredFileURL)
            }
            guard let fileURL = try? dragFileStore.fileURL(
                for: result.image,
                id: captureID,
                output: config.outputOptions,
                date: result.timestamp,
                sourceAppName: result.appName,
                sourceWindowTitle: result.windowName,
                template: config.filenameTemplate,
                preEncodedData: preEncodedOutputData
            ),
                  fileURL.isFileURL,
                  FileManager.default.isReadableFile(atPath: fileURL.path) else {
                return nil
            }
            return .fileURL(fileURL)
        }
    }

    /// Runs auto-save and prepares the clipboard payload off the main actor,
    /// encoding at most once when Auto-Save and Clipboard `.image` (or
    /// `.filePath`) share the same output format.
    nonisolated static func prepareDeliveryPayload(
        for result: CaptureResult,
        captureID: UUID,
        config: ScreenshotDeliveryConfiguration,
        dragFileStore: QuickAccessDragFileStore = .shared,
        encodeOutput: (CGImage, ScreenshotOutputFormat, Double) -> Data? = { image, format, quality in
            ImageEncoders.default.encode(image, format: format, quality: quality)
        },
        encodeClipboard: (CGImage, ScreenshotClipboardFormat) -> PreparedClipboardPayload? = { image, format in
            ScreenshotClipboard.prepareImagePayload(from: image, format: format)
        }
    ) -> PreparedDeliveryPayload {
        var savedFileURL: URL?
        var encodedOutputData: Data?

        if config.autoSave {
            let saveOutcome = encodeAndSaveScreenshot(
                result.image,
                sourceAppName: result.appName,
                sourceWindowTitle: result.windowName,
                date: result.timestamp,
                config: config,
                encodeOutput: encodeOutput
            )
            savedFileURL = saveOutcome.savedFileURL
            encodedOutputData = saveOutcome.encodedData
        }

        let clipboardPayload = prepareClipboardPayload(
            for: result,
            captureID: captureID,
            preferredFileURL: savedFileURL,
            preEncodedOutputData: encodedOutputData,
            config: config,
            dragFileStore: dragFileStore,
            encodeClipboard: encodeClipboard
        )

        return PreparedDeliveryPayload(
            savedFileURL: savedFileURL,
            clipboardPayload: clipboardPayload
        )
    }

    @discardableResult
    private func writeClipboardPayload(
        _ payload: DeliveryClipboardPayload?,
        to pasteboard: NSPasteboard,
        request: ClipboardWriteRequest? = nil
    ) -> Bool {
        if let request, !isClipboardWriteRequestCurrent(request, for: pasteboard) {
            return false
        }
        guard let payload else { return false }
        switch payload {
        case .image(let imagePayload):
            return ScreenshotClipboard.writePreparedPayload(imagePayload, to: pasteboard)
        case .fileURL(let fileURL):
            return ScreenshotClipboard.writeFilePath(fileURL, to: pasteboard)
        }
    }

    @discardableResult
    func copyScreenshotToClipboard(
        _ result: CaptureResult,
        captureID: UUID,
        preferredFileURL: URL? = nil,
        pasteboard: NSPasteboard = .general
    ) -> Bool {
        let request = beginClipboardWriteRequest(for: pasteboard)
        let payload = Self.prepareClipboardPayload(
            for: result,
            captureID: captureID,
            preferredFileURL: preferredFileURL,
            config: currentDeliveryConfiguration()
        )
        return writeClipboardPayload(payload, to: pasteboard, request: request)
    }

    @discardableResult
    func applyDefaultPostCaptureActions(
        _ result: CaptureResult,
        captureID: UUID,
        pasteboard: NSPasteboard = .general
    ) -> (savedFileURL: URL?, copied: Bool) {
        let config = currentDeliveryConfiguration()
        let request = beginClipboardWriteRequest(for: pasteboard)
        let payload = Self.prepareDeliveryPayload(
            for: result,
            captureID: captureID,
            config: config
        )
        let copied = writeClipboardPayload(payload.clipboardPayload, to: pasteboard, request: request)
        return (payload.savedFileURL, copied)
    }

    @discardableResult
    private func saveImageToFile(_ result: CaptureResult) -> URL? {
        saveImageToFile(
            result.image,
            sourceAppName: result.appName,
            sourceWindowTitle: result.windowName,
            date: result.timestamp
        )
    }

    @discardableResult
    private func saveImageToFile(
        _ image: CGImage,
        sourceAppName: String? = nil,
        sourceWindowTitle: String? = nil,
        date: Date = Date()
    ) -> URL? {
        Self.encodeAndSaveScreenshot(
            image,
            sourceAppName: sourceAppName,
            sourceWindowTitle: sourceWindowTitle,
            date: date,
            config: currentDeliveryConfiguration()
        ).savedFileURL
    }

    private func saveRenderedImage(
        _ image: CGImage,
        sourceAppName: String? = nil,
        sourceWindowTitle: String? = nil,
        date: Date = Date()
    ) {
        saveImageToFile(
            image,
            sourceAppName: sourceAppName,
            sourceWindowTitle: sourceWindowTitle,
            date: date
        )
    }

    private func saveRenderedImageAsync(
        _ image: CGImage,
        sourceAppName: String? = nil,
        sourceWindowTitle: String? = nil,
        date: Date = Date()
    ) {
        let config = currentDeliveryConfiguration()
        Task.detached(priority: .userInitiated) {
            _ = Self.encodeAndSaveScreenshot(
                image,
                sourceAppName: sourceAppName,
                sourceWindowTitle: sourceWindowTitle,
                date: date,
                config: config
            )
        }
    }

    @discardableResult
    func copyRenderedImageAsync(_ image: CGImage) -> Task<Void, Never> {
        let config = currentDeliveryConfiguration()
        let pasteboard = capturePasteboard
        let clipboardRequest = beginClipboardWriteRequest(for: pasteboard)
        let result = CaptureResult(
            image: image,
            mode: .area,
            captureRect: CGRect(x: 0, y: 0, width: image.width, height: image.height),
            displayID: CGMainDisplayID()
        )
        return Task { @MainActor [weak self] in
            guard let self else { return }
            let payload = await Task.detached(priority: .userInitiated) {
                Self.prepareClipboardPayload(
                    for: result,
                    captureID: UUID(),
                    config: config
                )
            }.value
            _ = self.writeClipboardPayload(payload, to: pasteboard, request: clipboardRequest)
        }
    }

    private func showToast(
        _ message: String,
        icon: String = "checkmark.circle.fill",
        iconColor: NSColor = .systemGreen,
        screen: NSScreen? = nil
    ) {
        toastWindow?.close()
        toastWindow = ToastWindow(message: message, icon: icon, iconColor: iconColor, screen: screen)
        toastWindow?.show()
    }

    // MARK: - Cloud Share Upload

    private func performShareAfterCapture(
        result: CaptureResult,
        coord: ShareCoordinator
    ) async {
        let image = result.image
        let output = settings.screenshotOutputOptions

        // Encode + write off the main actor so large images don't block the UI.
        logDiagnostic("Cloud Share encode starting size=\(image.width)x\(image.height)")
        let tempURL: URL? = await Task.detached(priority: .userInitiated) { () -> URL? in
            let url = FileManager.default.temporaryDirectory
                .appendingPathComponent(UUID().uuidString)
                .appendingPathExtension(output.format.fileFormat.rawValue)
            guard let data = ImageEncoders.default.encode(
                image, format: output.format, quality: output.quality
            ) else { return nil }
            do {
                try data.write(to: url)
                return url
            } catch {
                return nil
            }
        }.value

        guard let tempURL else {
            logDiagnostic("Cloud Share encode failed")
            Self.postNotification(
                title: String(localized: "Cloud share failed"),
                body: String(localized: "Couldn't encode capture for upload.")
            )
            return
        }
        defer { try? FileManager.default.removeItem(at: tempURL) }

        do {
            logDiagnostic("Cloud Share upload starting")
            let url = try await coord.upload(file: tempURL, contentType: output.format.mimeType)
            // ShareCoordinator already copied the URL to clipboard on success.
            logDiagnostic("Cloud Share upload succeeded host=\(url.host ?? "unknown")")
            Self.postNotification(
                title: String(localized: "Cloud share ready"),
                body: String(localized: "Link copied to clipboard.")
            )
        } catch let err as ShareError {
            logDiagnostic("Cloud Share upload failed shareError=\(err.localizedSummary)")
            Self.postNotification(
                title: String(localized: "Cloud share failed"),
                body: err.localizedSummary
            )
        } catch {
            logDiagnostic("Cloud Share upload failed error=\(error.localizedDescription)")
            Self.postNotification(
                title: String(localized: "Cloud share failed"),
                body: error.localizedDescription
            )
        }
    }

    private func logDiagnostic(_ message: String) {
        guard settings.diagnosticLoggingEnabled else { return }
        DiagnosticLogger.append(message, category: "Capture")
    }

    /// Post a macOS user notification. Requests authorization on the first call.
    static func postNotification(title: String, body: String) {
        let center = UNUserNotificationCenter.current()
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        let request = UNNotificationRequest(
            identifier: UUID().uuidString,
            content: content,
            trigger: nil
        )
        center.requestAuthorization(options: [.alert, .sound]) { granted, _ in
            guard granted else { return }
            center.add(request, withCompletionHandler: nil)
        }
    }

    // MARK: - Synchronous Display Capture

    /// Synchronously capture a display using CGDisplayCreateImage.
    /// Deprecated in macOS 14+ but still functional — loaded via dlsym
    /// to bypass the compile-time unavailability annotation.
    /// Required for freeze-screen: must capture before any window appears.
    // Create rule: the image comes back +1, and a function pointer carries no
    // ownership annotation, so it must be taken as retained or it leaks along
    // with its display-sized IOSurface.
    private typealias CGDisplayCreateImageFunc = @convention(c) (CGDirectDisplayID) -> Unmanaged<CGImage>?

    nonisolated private static let cgDisplayCreateImage: CGDisplayCreateImageFunc? = {
        guard let handle = dlopen("/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics", RTLD_LAZY),
              let sym = dlsym(handle, "CGDisplayCreateImage") else {
            return nil
        }
        return unsafeBitCast(sym, to: CGDisplayCreateImageFunc.self)
    }()

    nonisolated private static func syncCaptureDisplay(_ displayID: CGDirectDisplayID) -> CGImage? {
        cgDisplayCreateImage?(displayID)?.takeRetainedValue()
    }
}

extension NSScreen {
    var displayID: CGDirectDisplayID {
        let key = NSDeviceDescriptionKey("NSScreenNumber")
        return deviceDescription[key] as? CGDirectDisplayID ?? CGMainDisplayID()
    }
}
