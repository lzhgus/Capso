// App/Sources/QuickAccess/QuickAccessView.swift
import SwiftUI
import AppKit
import CaptureKit
import os
import SharedKit
import ShareKit

extension QuickAccessCardSize {
    var thumbnailSize: CGSize {
        switch self {
        case .small: CGSize(width: 160, height: 85)
        case .default: CGSize(width: 268, height: 142)
        }
    }

    var panelSize: CGSize {
        let captionHeight: CGFloat = self == .small ? 0 : 34 + 8
        return CGSize(width: thumbnailSize.width + 20, height: thumbnailSize.height + 16 + captionHeight)
    }
}

struct QuickAccessView: View {
    let cardSize: QuickAccessCardSize
    let thumbnail: NSImage
    let captureImage: CGImage           // used for cloud upload (temp-file write)
    let pixelScale: CGFloat             // pixels per point, written to files as DPI
    let dimensions: String           // e.g. "1920×1080"
    let capturedAt: Date
    let sourceAppName: String?
    let sourceWindowTitle: String?
    let screenshotOutput: ScreenshotOutputOptions
    let screenshotFilenameTemplate: String
    let targetLanguageDisplay: String?  // e.g. "Simplified Chinese"
    let shareCoordinator: ShareCoordinator?
    let autoUpload: Bool
    let onCopy: () -> Void
    let onSave: () -> Void
    let onSaveAs: () -> Void
    let onAnnotate: () -> Void
    let onOCR: () -> Void
    let onTranslate: () -> Void
    let onPin: () -> Void
    let onPreview: () -> Void
    var onShowInFinder: (() -> Void)? = nil
    let onDragStarted: () -> Void
    let onDragEnded: (Bool) -> Void
    let onHoverChanged: (Bool) -> Void
    var onUploadAutoDismissHoldChanged: (Bool) -> Void = { _ in }
    var onUploadingChanged: (Bool) -> Void = { _ in }
    let onClose: () -> Void
    var dragFileStore: QuickAccessDragFileStore = .shared
    var preferredFileState: QuickAccessPreferredFileState? = nil
    var preferredFileURLProvider: () -> URL? = { nil }
    var isAutoSavePendingProvider: () -> Bool = { false }

    var delivery = CaptureDelivery()
    var page: CapturePreviewPage?
    var onFailureDismissed: () -> Void = {}
    @State private var visualState: PanelUploadState = .idle
    @State private var isCardHovered = false
    @State private var uploadAttemptGate = UploadAttemptGate()
    @State private var didStartAutoUpload = false
    @State private var dragFileID = UUID()
    @State private var preparedDragFileURL: URL?
    @State private var ownsPreparedDragFile = false
    @State private var dragPreparationTask: Task<URL?, Never>?
    @State private var cardHoverPreparationTask: Task<Void, Never>?
    @State private var dragError: QuickAccessDragFileStoreError?
    @State private var didDropDragFile = false
    @State private var didCleanupDragFile = false

    private typealias DragPreparationResult = Result<URL, QuickAccessDragFileStoreError>

    private enum PanelUploadState: Equatable {
        case idle
        case uploading
        case succeeded
        case failed(ShareError)
    }

    private enum HoverAction: Hashable {
        case copy, save, annotate, pin, upload, linkCopied
    }

    private var canShowInFinder: Bool {
        guard onShowInFinder != nil else { return false }
        if let state = preferredFileState {
            return state.canShowInFinder
        }
        guard let url = preferredFileURLProvider() else { return false }
        return FileManager.default.isReadableFile(atPath: url.path)
    }

    private var isUploading: Bool {
        visualState == .uploading
    }

    var body: some View {
        CaptureResultCard(
            cardSize: cardSize,
            delivery: delivery,
            page: page,
            isUploading: isUploading,
            uploadFailure: uploadFailure,
            onSaveAs: onSaveAs,
            onBack: onFailureDismissed,
            onHoverChanged: { hovering in
                isCardHovered = hovering
                onHoverChanged(hovering)
                handleCardHoverChanged(hovering)
            },
            onCopy: onCopy,
            onSave: onSave,
            onClose: {
                guard !isUploading else { return }
                onClose()
            }
        ) {
            Image(nsImage: thumbnail)
                .resizable()
                .scaledToFit()
                .frame(width: cardSize.thumbnailSize.width, height: cardSize.thumbnailSize.height)
                .background(Color.black)
                .contentShape(Rectangle())
                .onTapGesture(count: 2, perform: onPreview)
                .overlay {
                    if dragError == nil {
                        dragSource(onDoubleClick: onPreview)
                    }
                }
                .overlay(alignment: .bottom) {
                    if isCardHovered && dragError == nil && cardSize == .default {
                        Capsule()
                            .fill(Color.white.opacity(0.65))
                            .frame(width: 28, height: 3)
                            .shadow(color: .black.opacity(0.45), radius: 2, y: 1)
                            .padding(.bottom, 5)
                            .allowsHitTesting(false)
                            .accessibilityHidden(true)
                    }
                }
                .help(Text(dragError == nil
                    ? "Drag into another app, or double-click to preview"
                    : "Double-click to preview"))
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(Text("Screenshot preview"))
                .accessibilityHint(Text(dragError == nil
                    ? "Double-click to enlarge preview, or drag it into another app"
                    : "Double-click to enlarge preview"))
                .accessibilityAction(named: Text("Preview"), onPreview)
        } caption: {
            if page?.isVisible ?? true {
                TimelineView(.periodic(from: capturedAt, by: 15)) { context in
                    let time = Self.relativeTime(for: capturedAt, now: context.date)
                    CaptureResultCaption(saved: true, metadata: "\(dimensions) · \(time)")
                }
            } else {
                let time = Self.relativeTime(for: capturedAt, now: Date())
                CaptureResultCaption(saved: true, metadata: "\(dimensions) · \(time)")
            }
        } actions: {
            if cardSize == .small {
                compactToolbar
            } else {
                toolbar
            }
        }
        .onAppear {
            startAutoUploadIfNeeded()
            if (preferredFileState?.dragPreparationRequestCount ?? 0) > 0 {
                prepareDragFileIfNeeded()
            }
        }
        .onChange(of: preferredFileState?.dragPreparationRequestCount ?? 0) { _, count in
            if count > 0 {
                prepareDragFileIfNeeded()
            }
        }
        .onChange(of: preferredFileState?.uploadRequestCount ?? 0) { _, count in
            if count > 0 {
                Task { await performUpload() }
            }
        }
        .onDisappear {
            onUploadingChanged(false)
            onUploadAutoDismissHoldChanged(false)
            cleanupPreparedDragFile()
        }
    }

    private var uploadFailure: UploadFailureToast? {
        guard case .failed(let error) = visualState, !delivery.isBusy, delivery.failed == nil else { return nil }
        return UploadFailureToast(message: error.localizedSummary) {
            Task { await performUpload() }
        } onDismiss: {
            visualState = .idle
            onUploadAutoDismissHoldChanged(false)
            onFailureDismissed()
        }
    }

    private struct RelativeTimeCacheKey: Hashable, Sendable {
        let localeID: String
        let unitKind: UInt8
        let value: Int
    }

    private struct RelativeTimeCacheState {
        let formatter: RelativeDateTimeFormatter
        var entries: [RelativeTimeCacheKey: String] = [:]
    }

    private nonisolated static let relativeTimeCache = OSAllocatedUnfairLock<RelativeTimeCacheState>(
        uncheckedState: {
            let formatter = RelativeDateTimeFormatter()
            formatter.unitsStyle = .abbreviated
            return RelativeTimeCacheState(formatter: formatter)
        }()
    )

    static func relativeTime(for date: Date, now: Date) -> String {
        let elapsed = now.timeIntervalSince(date)
        guard elapsed >= 15 else { return String(localized: "Just now") }

        let totalSeconds = Int(elapsed)
        let unitKind: UInt8
        let bucketValue: Int
        let quantizedDelta: TimeInterval
        if totalSeconds < 60 {
            unitKind = 0
            bucketValue = totalSeconds
            quantizedDelta = TimeInterval(totalSeconds)
        } else if totalSeconds < 3600 {
            unitKind = 1
            bucketValue = totalSeconds / 60
            quantizedDelta = TimeInterval(bucketValue * 60)
        } else if totalSeconds < 86_400 {
            unitKind = 2
            bucketValue = totalSeconds / 3600
            quantizedDelta = TimeInterval(bucketValue * 3600)
        } else {
            unitKind = 3
            bucketValue = totalSeconds / 86_400
            quantizedDelta = TimeInterval(bucketValue * 86_400)
        }

        let key = RelativeTimeCacheKey(
            localeID: Locale.current.identifier,
            unitKind: unitKind,
            value: bucketValue
        )
        return relativeTimeCache.withLockUnchecked { state in
            if let cached = state.entries[key] {
                return cached
            }
            if state.entries.count >= 256 {
                state.entries.removeAll(keepingCapacity: true)
            }
            let formatted = state.formatter.localizedString(fromTimeInterval: -quantizedDelta)
            state.entries[key] = formatted
            return formatted
        }
    }

    private var compactToolbar: some View {
        let actions = visibleActions
        let compactSize = actions.count >= 5 ? CGSize(width: 24, height: 24) : CGSize(width: 26, height: 26)
        return HStack(spacing: 1) {
            ForEach(actions, id: \.self) { visibleTool($0, buttonSize: compactSize) }
            overflowMenu(buttonSize: compactSize)
        }
        .padding(2)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text("Quick Access actions"))
    }

    private var toolbar: some View {
        HStack(spacing: 2) {
            ForEach(visibleActions, id: \.self) { action in
                if startsNewGroup(action) {
                    toolDivider
                }
                visibleTool(action)
            }
            toolDivider
            overflowMenu()
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text("Quick Access actions"))
    }

    private var visibleActions: [QuickAccessActionKind] {
        QuickAccessMenuAction.visibleToolbarActions(sharingAvailable: shareCoordinator != nil)
    }

    private func startsNewGroup(_ action: QuickAccessActionKind) -> Bool {
        switch action {
        case .pin, .upload:
            return true
        case .annotate, .copy, .save, .ocr, .translate, .drag:
            return false
        }
    }

    @ViewBuilder
    private func visibleTool(
        _ action: QuickAccessActionKind,
        buttonSize: CGSize = CGSize(width: 29, height: 28)
    ) -> some View {
        switch action {
        case .copy:
            toolButton(.copy, icon: "doc.on.doc", buttonSize: buttonSize) {
                guard !isUploading else { return }
                onCopy()
            }
            .disabled(isUploading)
            .opacity(isUploading ? 0.4 : 1)
        case .save:
            toolButton(.save, icon: "square.and.arrow.down", isPrimary: true, buttonSize: buttonSize) {
                guard !isUploading else { return }
                NSEvent.modifierFlags.contains(.option) ? onSaveAs() : onSave()
            }
            .disabled(isUploading)
            .opacity(isUploading ? 0.4 : 1)
        case .upload:
            if shareCoordinator != nil {
                uploadButton(buttonSize: buttonSize)
            }
        case .annotate:
            toolButton(.annotate, icon: "pencil.tip.crop.circle", buttonSize: buttonSize) {
                guard !isUploading else { return }
                onAnnotate()
            }
            .disabled(isUploading)
            .opacity(isUploading ? 0.4 : 1)
        case .pin:
            toolButton(.pin, icon: "pin", buttonSize: buttonSize) {
                guard !isUploading else { return }
                onPin()
            }
            .disabled(isUploading)
            .opacity(isUploading ? 0.4 : 1)
        case .drag, .ocr, .translate:
            EmptyView()
        }
    }

    private func overflowMenu(buttonSize: CGSize = CGSize(width: 29, height: 28)) -> some View {
        let sections = QuickAccessMenuAction.overflowMenuSections(
            sharingAvailable: shareCoordinator != nil,
            canShowInFinder: canShowInFinder,
            includeUpload: !visibleActions.contains(.upload)
        )
        return QuickAccessHoverMenu(
            icon: "ellipsis",
            helpText: String(localized: "More actions"),
            buttonSize: buttonSize
        ) {
            ForEach(Array(sections.enumerated()), id: \.offset) { sectionIndex, section in
                if sectionIndex > 0 {
                    Divider()
                }
                ForEach(section) { action in
                    overflowItem(for: action)
                }
            }
        }
    }

    @ViewBuilder
    private func overflowItem(for action: QuickAccessMenuAction) -> some View {
        let title = action.title(
            targetLanguageDisplay: targetLanguageDisplay,
            includeTargetLanguage: action == .translate
        )
        let button = Button {
            performMenuAction(action)
        } label: {
            Label(title, systemImage: action.symbol)
        }
        .disabled(isUploading)
        if let shortcut = action.swiftUIShortcut {
            button.keyboardShortcut(shortcut.key, modifiers: shortcut.modifiers)
        } else {
            button
        }
    }

    private func performMenuAction(_ action: QuickAccessMenuAction) {
        guard !isUploading else { return }
        switch action {
        case .copy: onCopy()
        case .save: onSave()
        case .saveAs: onSaveAs()
        case .upload:
            Task { await performUpload() }
        case .annotate:
            onAnnotate()
        case .ocr: onOCR()
        case .translate: onTranslate()
        case .pin: onPin()
        case .showInFinder: onShowInFinder?()
        case .close:
            onClose()
        }
    }

    @ViewBuilder
    private func uploadButton(buttonSize: CGSize = CGSize(width: 29, height: 28)) -> some View {
        if shareCoordinator != nil {
            switch visualState {
            case .idle, .failed:
                toolButton(
                    .upload,
                    icon: "icloud.and.arrow.up",
                    buttonSize: buttonSize,
                    action: { Task { await performUpload() } }
                )
            case .uploading:
                ProgressView()
                    .controlSize(.small)
                    .scaleEffect(buttonSize.width < 27 ? 0.65 : 0.75)
                    .frame(width: buttonSize.width, height: buttonSize.height)
                    .help(String(localized: "Uploading…"))
                    .accessibilityLabel(String(localized: "Uploading…"))
            case .succeeded:
                toolButton(.linkCopied, icon: "checkmark.circle.fill", buttonSize: buttonSize, action: {})
                    .foregroundStyle(.green)
                    .disabled(true)
            }
        }
    }

    private func dragSource(onDoubleClick: (() -> Void)? = nil) -> QuickAccessDragSourceView {
        QuickAccessDragSourceView(
            thumbnail: thumbnail,
            dragImageSize: cardSize.thumbnailSize,
            fileURLProvider: dragFileURL,
            readyFileURLProvider: readyDragFileURL,
            asyncFileURLProvider: asyncDragFileURL,
            onPrepareDrag: { prepareDragFileIfNeeded() },
            dragImageProvider: { thumbnail },
            onDoubleClick: onDoubleClick,
            onDragStarted: onDragStarted,
            onDragEnded: { dropped in
                if dropped { didDropDragFile = true }
                onDragEnded(dropped)
            }
        )
    }

    private func reusablePreferredFileURL() -> URL? {
        guard let preferredURL = preferredFileURLProvider(),
              QuickAccessDragFileStore.fileURLMatchesOutput(preferredURL, output: screenshotOutput) else {
            return nil
        }
        return preferredURL
    }

    private func handleCardHoverChanged(_ hovering: Bool) {
        cardHoverPreparationTask?.cancel()
        cardHoverPreparationTask = nil
        guard hovering else { return }
        // Avoid synchronous `FileManager.default.isReadableFile` syscalls on
        // hover transitions; check only in-memory state here and defer any disk
        // validation/preparation to the debounced task or actual drag start.
        guard preparedDragFileURL == nil, dragPreparationTask == nil else { return }
        cardHoverPreparationTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled else { return }
            cardHoverPreparationTask = nil
            prepareDragFileIfNeeded()
        }
    }

    private func readyDragFileURL() -> URL? {
        if let preferredURL = reusablePreferredFileURL() {
            if preparedDragFileURL != preferredURL {
                preparedDragFileURL = preferredURL
                ownsPreparedDragFile = false
            }
            dragError = nil
            return preferredURL
        }
        if let currentPreparedURL = preparedDragFileURL {
            if FileManager.default.isReadableFile(atPath: currentPreparedURL.path) {
                return currentPreparedURL
            }
            // Clear stale cached URL and ownership when the file disappeared (e.g. moved
            // auto-save or removed temp file) so subsequent drag preparation regenerates it.
            preparedDragFileURL = nil
            ownsPreparedDragFile = false
            dragFileStore.releaseCacheEntry(for: dragFileID)
        }
        if let cachedURL = dragFileStore.cachedFileURL(for: dragFileID, output: screenshotOutput) {
            preparedDragFileURL = cachedURL
            ownsPreparedDragFile = true
            dragError = nil
            return cachedURL
        }
        return nil
    }

    private func asyncDragFileURL() async -> URL? {
        if let ready = readyDragFileURL() {
            return ready
        }
        if let existingTask = dragPreparationTask {
            return await existingTask.value
        }
        prepareDragFileIfNeeded(ignoreAutoSavePending: true)
        if let task = dragPreparationTask {
            return await task.value
        }
        return readyDragFileURL()
    }

    private func dragFileURL() -> URL? {
        if let ready = readyDragFileURL() {
            return ready
        }

        do {
            let preferredURL = preferredFileURLProvider()
            let url = try dragFileStore.fileURL(
                for: captureImage,
                id: dragFileID,
                output: screenshotOutput,
                date: capturedAt,
                sourceAppName: sourceAppName,
                sourceWindowTitle: sourceWindowTitle,
                template: screenshotFilenameTemplate,
                preferredFileURL: preferredURL,
                pixelScale: pixelScale
            )
            let isReusedPreferred = preferredURL.map { $0.standardizedFileURL == url.standardizedFileURL } ?? false
            preparedDragFileURL = url
            ownsPreparedDragFile = !isReusedPreferred
            dragError = nil
            return url
        } catch let error as QuickAccessDragFileStoreError {
            dragError = error
            return nil
        } catch {
            dragError = .storageUnavailable
            return nil
        }
    }

    private func prepareDragFileIfNeeded(ignoreAutoSavePending: Bool = false) {
        if let preferredURL = reusablePreferredFileURL() {
            preparedDragFileURL = preferredURL
            ownsPreparedDragFile = false
            dragError = nil
            return
        }
        if let currentPreparedURL = preparedDragFileURL,
           !FileManager.default.isReadableFile(atPath: currentPreparedURL.path) {
            preparedDragFileURL = nil
            ownsPreparedDragFile = false
            dragFileStore.releaseCacheEntry(for: dragFileID)
        }
        guard ignoreAutoSavePending || !isAutoSavePendingProvider() else { return }
        guard preparedDragFileURL == nil, dragPreparationTask == nil else { return }

        let store = dragFileStore
        let image = captureImage
        let pixelScale = pixelScale
        let id = dragFileID
        let output = screenshotOutput
        let date = capturedAt
        let sourceAppName = sourceAppName
        let sourceWindowTitle = sourceWindowTitle
        let template = screenshotFilenameTemplate
        let preferredURL = preferredFileURLProvider()

        dragPreparationTask = Task { @MainActor in
            let result: DragPreparationResult
            do {
                let url = try await store.prepareFileURL(
                    for: image,
                    id: id,
                    output: output,
                    date: date,
                    sourceAppName: sourceAppName,
                    sourceWindowTitle: sourceWindowTitle,
                    template: template,
                    preferredFileURL: preferredURL,
                    pixelScale: pixelScale
                )
                result = .success(url)
            } catch is CancellationError {
                dragPreparationTask = nil
                if !didCleanupDragFile, !didDropDragFile {
                    Task(priority: .utility) {
                        try? await store.removeFileAsync(for: id)
                    }
                }
                return nil
            } catch let error as QuickAccessDragFileStoreError {
                result = .failure(error)
            } catch {
                result = .failure(.storageUnavailable)
            }

            dragPreparationTask = nil
            let latestPreferred = preferredFileURLProvider()
            if Task.isCancelled {
                if !didCleanupDragFile, !didDropDragFile, case .success(let url) = result {
                    let isReused = latestPreferred.map { $0.standardizedFileURL == url.standardizedFileURL } ?? false
                    if !isReused {
                        Task(priority: .utility) {
                            try? await store.removeFileAsync(for: id)
                        }
                    }
                }
                return nil
            }

            switch result {
            case .success(let url):
                let isReused = latestPreferred.map { $0.standardizedFileURL == url.standardizedFileURL } ?? false
                if let preparedDragFileURL, preparedDragFileURL != url {
                    if !isReused {
                        Task(priority: .utility) {
                            try? await store.removeFileAsync(for: id)
                        }
                    }
                    return preparedDragFileURL
                }
                preparedDragFileURL = url
                ownsPreparedDragFile = !isReused
                dragError = nil
                return url
            case .failure(let error):
                dragError = error
                return nil
            }
        }
    }

    private func cleanupPreparedDragFile() {
        didCleanupDragFile = true
        cardHoverPreparationTask?.cancel()
        cardHoverPreparationTask = nil
        let hadPendingPreparation = dragPreparationTask != nil
        dragPreparationTask?.cancel()
        dragPreparationTask = nil

        if didDropDragFile {
            preparedDragFileURL = nil
            ownsPreparedDragFile = false
            dragFileStore.releaseCacheEntry(for: dragFileID)
            return
        }

        let shouldRemoveManagedFile = ownsPreparedDragFile || hadPendingPreparation
        preparedDragFileURL = nil
        ownsPreparedDragFile = false
        guard shouldRemoveManagedFile else { return }

        let store = dragFileStore
        let id = dragFileID
        Task(priority: .utility) {
            try? await store.removeFileAsync(for: id)
        }
    }

    private func performUpload() async {
        guard let coord = shareCoordinator else { return }
        guard uploadAttemptGate.begin() else { return }
        visualState = .uploading
        onUploadingChanged(true)
        onUploadAutoDismissHoldChanged(true)
        defer {
            uploadAttemptGate.finish()
            onUploadingChanged(false)
        }

        let image = captureImage  // capture into local for the detached closure
        let pixelScale = pixelScale
        let output = screenshotOutput

        // Encode + write off main actor — large images block UI for hundreds of ms otherwise
        let tempURL: URL? = await Task.detached(priority: .userInitiated) { () -> URL? in
            let url = FileManager.default.temporaryDirectory
                .appendingPathComponent(UUID().uuidString)
                .appendingPathExtension(output.format.fileFormat.rawValue)
            guard let data = ImageEncoders.default.encode(
                image, format: output.format, quality: output.quality, pixelScale: pixelScale
            ) else { return nil }
            do {
                try data.write(to: url)
                return url
            } catch {
                return nil
            }
        }.value

        guard let tempURL else {
            // Keep auto-dismiss suspended while the failure bar is displayed.
            visualState = .failed(.unknown("Failed to encode capture for upload"))
            onUploadingChanged(false)
            return
        }
        defer { try? FileManager.default.removeItem(at: tempURL) }

        do {
            _ = try await coord.upload(file: tempURL, contentType: output.format.mimeType)
            visualState = .succeeded
            onUploadingChanged(false)
            onUploadAutoDismissHoldChanged(false)
            try? await Task.sleep(for: .seconds(3))
            if case .succeeded = visualState {
                visualState = .idle
            }
        } catch let err as ShareError {
            // Keep auto-dismiss suspended until the user retries or dismisses the error.
            visualState = .failed(err)
            onUploadingChanged(false)
        } catch {
            visualState = .failed(.unknown(error.localizedDescription))
            onUploadingChanged(false)
        }
    }

    private func startAutoUploadIfNeeded() {
        guard autoUpload, !didStartAutoUpload, shareCoordinator != nil else { return }
        didStartAutoUpload = true
        Task { await performUpload() }
    }

    @ViewBuilder
    private func toolButton(
        _ kind: HoverAction,
        icon: String,
        isPrimary: Bool = false,
        buttonSize: CGSize = CGSize(width: 29, height: 28),
        action: @escaping () -> Void
    ) -> some View {
        let button = QuickAccessToolButton(
            icon: icon,
            isPrimary: isPrimary,
            isSucceeded: kind == .linkCopied,
            buttonSize: buttonSize,
            helpText: label(kind),
            accessibilityHintText: hintForAccessibility(kind),
            action: action
        )

        // Apply local keyboard shortcuts so pressing the hinted key activates the action
        // once the user explicitly clicks or focuses the Quick Access panel.
        if let shortcut = shortcut(for: kind) {
            button.keyboardShortcut(shortcut.key, modifiers: shortcut.modifiers)
        } else {
            button
        }
    }

    private func shortcut(for kind: HoverAction) -> (key: KeyEquivalent, modifiers: EventModifiers)? {
        switch kind {
        case .copy:      return QuickAccessMenuAction.copy.swiftUIShortcut
        case .save:      return QuickAccessMenuAction.save.swiftUIShortcut
        case .annotate:  return QuickAccessMenuAction.annotate.swiftUIShortcut
        case .pin:       return QuickAccessMenuAction.pin.swiftUIShortcut
        case .upload:    return QuickAccessMenuAction.upload.swiftUIShortcut
        case .linkCopied: return nil
        }
    }

    private var toolDivider: some View {
        Rectangle()
            .fill(Color.primary.opacity(0.10))
            .frame(width: 1, height: 14)
    }

    private func label(_ kind: HoverAction) -> String {
        switch kind {
        case .copy: return String(localized: "Copy")
        case .save: return String(localized: "Save")
        case .annotate: return String(localized: "Annotate")
        case .pin: return String(localized: "Pin")
        case .upload: return String(localized: "Upload to Cloud")
        case .linkCopied: return String(localized: "Link Copied!")
        }
    }

    private func hintForAccessibility(_ kind: HoverAction) -> String {
        switch kind {
        case .copy: return String(localized: "Copy to clipboard")
        case .save: return String(localized: "Save screenshot")
        case .annotate: return String(localized: "Open annotation editor")
        case .pin: return String(localized: "Pin to screen")
        case .upload: return String(localized: "Upload screenshot to cloud and copy link")
        case .linkCopied: return String(localized: "Link has been copied to clipboard")
        }
    }
}

// MARK: - Leaf Hover Controls

/// Leaf toolbar button owning its own hover `@State` so moving the cursor across
/// Quick Access actions does not re-evaluate `QuickAccessView`, `CaptureResultCard`,
/// `Image(nsImage: thumbnail)`, `TimelineView`, or `QuickAccessDragSourceView`.
private struct QuickAccessToolButton: View {
    let icon: String
    let isPrimary: Bool
    let isSucceeded: Bool
    var buttonSize: CGSize = CGSize(width: 29, height: 28)
    let helpText: String
    let accessibilityHintText: String
    let action: () -> Void

    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            CaptureResultTool(
                icon: icon,
                primary: isPrimary,
                succeeded: isSucceeded,
                hovered: isHovered,
                buttonSize: buttonSize
            )
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .help(Text(helpText))
        .accessibilityLabel(Text(helpText))
        .accessibilityHint(Text(accessibilityHintText))
    }
}

private struct QuickAccessHoverMenu<Content: View>: View {
    let icon: String
    let helpText: String
    var buttonSize: CGSize = CGSize(width: 29, height: 28)
    @ViewBuilder let content: () -> Content

    @State private var isHovered = false

    var body: some View {
        Menu {
            content()
        } label: {
            CaptureResultTool(
                icon: icon,
                primary: false,
                succeeded: false,
                hovered: isHovered,
                buttonSize: buttonSize
            )
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .onHover { isHovered = $0 }
        .help(Text(helpText))
        .accessibilityLabel(Text(helpText))
    }
}

// MARK: - Upload Failure Adapter

/// Source-compatible upload failure descriptor rendered by the unified `DeliveryFailureBar`.
struct UploadFailureToast: View {
    let message: String
    let onRetry: () -> Void
    let onDismiss: () -> Void

    var body: some View {
        DeliveryFailureBar(
            model: DeliveryFailureBar.Model(
                title: String(localized: "Upload failed"),
                reason: message,
                secondaryTitle: nil,
                onSecondary: nil,
                onRetry: onRetry,
                dismissLabel: String(localized: "Dismiss upload error"),
                usesCloseIconForDismiss: true,
                onDismiss: onDismiss
            )
        )
    }
}
