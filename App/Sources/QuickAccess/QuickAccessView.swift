// App/Sources/QuickAccess/QuickAccessView.swift
import SwiftUI
import AppKit
import CaptureKit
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
    let uploadHandle: UploadRegistry.Handle
    /// Called with the public URL string when a cloud upload succeeds.
    /// Use this to persist the URL to the history entry.
    let onUploadSucceeded: ((String) -> Void)?
    let onCopy: () -> Void
    let onSave: () -> Void
    let onSaveAs: () -> Void
    let onAnnotate: () -> Void
    let onOCR: () -> Void
    let onTranslate: () -> Void
    let onPin: () -> Void
    let onPreview: () -> Void
    let onDragStarted: () -> Void
    let onDragEnded: (Bool) -> Void
    let onHoverChanged: (Bool) -> Void
    let onClose: () -> Void
    let onExpand: () -> Void
    /// The window only shows the top of the card.
    var isCollapsed = false

    @State private var isHovering = false
    @State private var hoveredAction: HoverAction?
    @State private var visualState: PanelUploadState = .idle
    @State private var cloudTransfer = false
    @State private var didStartAutoUpload = false
    @State private var dragFileStore = QuickAccessDragFileStore()
    @State private var dragFileID = UUID()
    @State private var preparedDragFileURL: URL?
    @State private var dragPreparationTask: Task<Void, Never>?
    @State private var dragError: QuickAccessDragFileStoreError?
    @State private var didDropDragFile = false
    @FocusState private var isFocused: Bool

    private typealias DragPreparationResult = Result<URL, QuickAccessDragFileStoreError>

    private enum PanelUploadState: Equatable {
        case idle
        case succeeded
        case failed(ShareError, CloudUploadProblem?)
    }

    private enum HoverAction: Hashable {
        case copy, save, drag, annotate, ocr, translate, pin, upload, linkCopied, overflow
    }

    private var isRevealed: Bool { (isHovering || isFocused) && !isCollapsed }
    private static let panelCornerRadius: CGFloat = 14

    private var reduceMotion: Bool {
        NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    }

    var body: some View {
        VStack(spacing: 8) {
            thumbnailFrame

            if cardSize == .default {
                ZStack {
                    captionRow.opacity(isRevealed ? 0 : 1)
                    toolbar.opacity(isRevealed ? 1 : 0)
                }
                .frame(height: 34)
            }
        }
        .padding(8)
        .accessibilityHidden(isCollapsed)
        .frame(width: cardSize.panelSize.width, height: cardSize.panelSize.height)
        .background(hiddenEscapeButton)
        .background(
            .ultraThinMaterial,
            in: RoundedRectangle(cornerRadius: Self.panelCornerRadius, style: .continuous)
        )
        .clipShape(RoundedRectangle(cornerRadius: Self.panelCornerRadius, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: Self.panelCornerRadius, style: .continuous)
                .stroke(panelStroke, lineWidth: 0.5)
        )
        .overlay(alignment: .top) {
            if isCollapsed {
                collapsedGrabber
            }
        }
        .shadow(color: .black.opacity(0.24), radius: 18, y: 8)
        .shadow(color: .black.opacity(0.12), radius: 3, y: 1)
        .offset(y: isRevealed ? -2 : 0)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.26), value: isRevealed)
        .onHover { hovering in
            isHovering = hovering
            onHoverChanged(hovering)
        }
        .onAppear {
            prepareDragFileIfNeeded()
            startAutoUploadIfNeeded()
        }
        .onDisappear { cleanupPreparedDragFile() }
        .focusable()
        .focusEffectDisabled()
        .focused($isFocused)
        .background {
            if !isCollapsed {
                if let activity = uploadHandle.activity {
                    if activity.waiting, !activity.dismissedWait {
                        UploadCallout {
                            UploadWaitBadge { activity.dismissedWait = true }
                                .onHover(perform: onHoverChanged)
                        }
                    }
                } else if case .failed(_, let problem?) = visualState, !problem.markerOnly {
                    UploadCallout {
                        CloudFailureBadge(problem: problem, retry: { startUpload() }, dismiss: { visualState = .idle })
                            .onHover(perform: onHoverChanged)
                    }
                } else if visualState == .succeeded, cloudTransfer {
                    UploadCallout { CloudCopiedBadge() }
                }
            }
        }
        .overlay(alignment: .bottom) {
            if case .failed(let err, nil) = visualState, uploadHandle.activity == nil {
                FailureToast(error: err, compact: cardSize == .small) {
                    startUpload()  // retry
                } onDismiss: {
                    visualState = .idle
                }
                .padding(.bottom, cardSize == .small ? 3 : 8)
            }
        }
        .frame(minHeight: 0, maxHeight: .infinity, alignment: .top)
    }

    private var collapsedGrabber: some View {
        Button(action: onExpand) {
            Capsule()
                .fill(Color.primary.opacity(0.35))
                .frame(width: 36, height: 4)
                .frame(maxWidth: .infinity)
                .frame(height: QuickAccessWindow.collapsedPeekHeight, alignment: .top)
                .padding(.top, 2)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("Click or swipe up to show")
        .accessibilityLabel(Text("Show screenshot"))
    }

    private var panelStroke: Color {
        isRevealed ? Color.primary.opacity(0.14) : Color.primary.opacity(0.08)
    }

    // MARK: - Thumbnail

    private var thumbnailFrame: some View {
        ZStack(alignment: .topTrailing) {
            Image(nsImage: thumbnail)
                .resizable()
                .aspectRatio(contentMode: .fill)
                .frame(width: cardSize.thumbnailSize.width, height: cardSize.thumbnailSize.height)
                .background(Color.black.opacity(0.12))
                .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .stroke(Color.primary.opacity(0.12), lineWidth: 0.5)
                )
                .contentShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                .onTapGesture(count: 2, perform: onPreview)
                .overlay {
                    if dragError == nil {
                        dragSource(onDoubleClick: onPreview)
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

            if cardSize == .small {
                compactToolbar
                    .opacity(isRevealed ? 1 : 0)
                    .allowsHitTesting(isRevealed)
                    .frame(
                        width: cardSize.thumbnailSize.width,
                        height: cardSize.thumbnailSize.height,
                        alignment: .topLeading
                    )
            }

            if isRevealed {
                Button(action: onClose) {
                    Image(systemName: "xmark")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(.primary.opacity(0.78))
                        .frame(width: 24, height: 24)
                        .background(.regularMaterial, in: Circle())
                        .overlay(Circle().stroke(Color.primary.opacity(0.10), lineWidth: 0.5))
                }
                .buttonStyle(.plain)
                .padding(cardSize == .small ? 3 : 7)
                .transition(.opacity)
                .help("Close")
            }
        }
        .overlay {
            if case .failed(_, let problem?) = visualState, problem.markerOnly,
               !isCollapsed, uploadHandle.activity == nil {
                UploadRetryMarker(message: problem.message, cardSize: cardSize) {
                    handleUploadClick { startUpload() }
                }
            }
        }
    }

    // MARK: - Caption (at rest)

    private var captionRow: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Label {
                Text("Captured")
                    .font(.system(size: 13, weight: .semibold))
            } icon: {
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.green)
            }
            Spacer()
            Text(metaLine)
                .font(.system(size: 10, weight: .medium, design: .monospaced))
                .foregroundStyle(.secondary)
                .textCase(.uppercase)
        }
        .padding(.horizontal, 6)
    }

    private var metaLine: String {
        "\(dimensions) · \(relativeTime)"
    }

    private var relativeTime: String {
        CaptureRelativeTime.string(for: capturedAt)
    }

    // MARK: - Chrome (revealed on hover/focus)

    private var compactToolbar: some View {
        let actions = visibleActions
        return VStack(spacing: 2) {
            HStack(spacing: 2) {
                ForEach(actions.prefix(4), id: \.self) { visibleTool($0) }
            }
            HStack(spacing: 2) {
                ForEach(actions.dropFirst(4), id: \.self) { visibleTool($0) }
                overflowMenu
            }
        }
        .padding(3)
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
            overflowMenu
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text("Quick Access actions"))
        .padding(.horizontal, 4)
        .padding(.vertical, 3)
        .background(Color.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    private var visibleActions: [QuickAccessActionKind] {
        QuickAccessActionLayout.visibleActions(sharingAvailable: shareCoordinator != nil)
    }

    private func startsNewGroup(_ action: QuickAccessActionKind) -> Bool {
        switch action {
        case .upload, .annotate, .pin:
            return true
        case .drag, .copy, .save, .ocr, .translate:
            return false
        }
    }

    @ViewBuilder
    private func visibleTool(_ action: QuickAccessActionKind) -> some View {
        switch action {
        case .drag:
            dragTool
        case .copy:
            toolButton(.copy, icon: "doc.on.doc", action: onCopy)
        case .save:
            toolButton(.save, icon: "square.and.arrow.down", isPrimary: true) {
                NSEvent.modifierFlags.contains(.option) ? onSaveAs() : onSave()
            }
        case .upload:
            if shareCoordinator != nil {
                uploadButton
            }
        case .annotate:
            toolButton(.annotate, icon: "pencil.tip.crop.circle", action: onAnnotate)
        case .pin:
            toolButton(.pin, icon: "pin", action: onPin)
        case .ocr, .translate:
            EmptyView()
        }
    }

    private var overflowMenu: some View {
        Menu {
            Button(action: onSaveAs) {
                Label("Save As…", systemImage: "square.and.arrow.down.on.square")
            }
            .keyboardShortcut("s", modifiers: [.command, .shift])
            ForEach(QuickAccessActionLayout.overflowActions, id: \.rawValue) { action in
                overflowTool(action)
            }
        } label: {
            toolFace(.overflow, icon: "ellipsis", isPrimary: false)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .onHover { hoveredAction = $0 ? .overflow : nil }
        .help("More actions")
        .accessibilityLabel(Text("More actions"))
    }

    @ViewBuilder
    private func overflowTool(_ action: QuickAccessActionKind) -> some View {
        switch action {
        case .ocr:
            Button(action: onOCR) {
                Label("Extract Text", systemImage: "text.viewfinder")
            }
            .keyboardShortcut("o", modifiers: [.command, .shift])
        case .translate:
            Button(action: onTranslate) {
                if let targetLanguageDisplay, !targetLanguageDisplay.isEmpty {
                    Label("Translate to \(targetLanguageDisplay)", systemImage: "character.bubble")
                } else {
                    Label("Translate", systemImage: "character.bubble")
                }
            }
            .keyboardShortcut("t", modifiers: [.command, .shift])
        case .drag, .copy, .save, .upload, .annotate, .pin:
            EmptyView()
        }
    }

    @ViewBuilder
    private var uploadButton: some View {
        if shareCoordinator != nil {
            if let activity = uploadHandle.activity {
                UploadProgressButton(activity: activity, size: CGSize(width: 28, height: 26))
                    .foregroundStyle(Color.accentColor)
            } else if visualState == .succeeded {
                toolButton(.linkCopied, icon: "checkmark.circle.fill", action: {})
                    .foregroundStyle(.green)
                    .disabled(true)
            } else {
                toolButton(.upload, icon: "icloud.and.arrow.up", action: { handleUploadClick { startUpload() } })
            }
        }
    }

    private func dragSource(onDoubleClick: (() -> Void)? = nil) -> QuickAccessDragSourceView {
        QuickAccessDragSourceView(
            thumbnail: thumbnail,
            dragImageSize: cardSize.thumbnailSize,
            fileURLProvider: dragFileURL,
            dragImageProvider: { ImageUtilities.nsImage(from: captureImage) },
            onDoubleClick: onDoubleClick,
            onDragStarted: onDragStarted,
            onDragEnded: { dropped in
                if dropped { didDropDragFile = true }
                onDragEnded(dropped)
            }
        )
    }

    private var dragTool: some View {
        ZStack {
            dragToolFace
            dragSource()
                .frame(width: 29, height: 28)
                .disabled(dragError != nil)
                .accessibilityHidden(true)
        }
        .onHover { hovering in
            hoveredAction = hovering ? .drag : nil
            if hovering {
                prepareDragFileIfNeeded()
            }
        }
        .help(Text(dragError == nil ? label(.drag) : dragUnavailableHelp))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(label(.drag)))
        .accessibilityHint(Text(dragError == nil ? hintForAccessibility(.drag) : dragUnavailableHelp))
    }

    private var dragToolFace: some View {
        let unavailable = dragError != nil
        return toolFace(
            .drag,
            icon: "hand.draw",
            isPrimary: false
        )
        .opacity(unavailable ? 0.45 : 1)
    }

    private var dragUnavailableHelp: String {
        String(localized: "Drag unavailable because the temporary screenshot file could not be created")
    }

    private func dragFileURL() -> URL? {
        if let preparedDragFileURL,
           FileManager.default.isReadableFile(atPath: preparedDragFileURL.path) {
            return preparedDragFileURL
        }

        prepareDragFileIfNeeded()

        do {
            let url = try dragFileStore.fileURL(
                for: captureImage,
                id: dragFileID,
                output: screenshotOutput,
                date: capturedAt,
                sourceAppName: sourceAppName,
                sourceWindowTitle: sourceWindowTitle,
                template: screenshotFilenameTemplate,
                pixelScale: pixelScale
            )
            preparedDragFileURL = url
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

    private func prepareDragFileIfNeeded() {
        guard preparedDragFileURL == nil, dragPreparationTask == nil else { return }

        let image = captureImage
        let pixelScale = pixelScale
        let id = dragFileID
        let output = screenshotOutput
        let date = capturedAt
        let sourceAppName = sourceAppName
        let sourceWindowTitle = sourceWindowTitle
        let template = screenshotFilenameTemplate

        dragPreparationTask = Task { @MainActor in
            let result = await Task.detached(priority: .utility) { () -> DragPreparationResult in
                let store = QuickAccessDragFileStore()
                do {
                    let url = try store.fileURL(
                        for: image,
                        id: id,
                        output: output,
                        date: date,
                        sourceAppName: sourceAppName,
                        sourceWindowTitle: sourceWindowTitle,
                        template: template,
                        pixelScale: pixelScale
                    )
                    return .success(url)
                } catch let error as QuickAccessDragFileStoreError {
                    return .failure(error)
                } catch {
                    return .failure(.storageUnavailable)
                }
            }.value

            dragPreparationTask = nil
            if Task.isCancelled {
                if case .success(let url) = result {
                    try? FileManager.default.removeItem(at: url)
                }
                return
            }

            switch result {
            case .success(let url):
                if let preparedDragFileURL, preparedDragFileURL != url {
                    try? FileManager.default.removeItem(at: url)
                    return
                }
                preparedDragFileURL = url
                dragError = nil
            case .failure(let error):
                dragError = error
            }
        }
    }

    private func cleanupPreparedDragFile() {
        dragPreparationTask?.cancel()
        dragPreparationTask = nil

        // The app that received a dropped file may read it long after the card closes; stale-file pruning removes it later.
        guard !didDropDragFile else { return }

        if let preparedDragFileURL {
            try? FileManager.default.removeItem(at: preparedDragFileURL)
            self.preparedDragFileURL = nil
        }

        try? dragFileStore.removeFile(for: dragFileID)
    }

    private func startUpload(automatic: Bool = false) {
        let current = AppDelegate.shared
        guard let coord = automatic || current == nil ? shareCoordinator : current?.shareCoordinator, uploadHandle.activity == nil, visualState != .succeeded else { return }
        visualState = .idle
        cloudTransfer = coord.destination is CloudDestination
        let activity = uploadHandle.start(automatic: automatic) { activity in
            try await EditedImageUpload.upload(
                captureImage, pixelScale: pixelScale, output: screenshotOutput,
                using: coord, progress: activity.report
            ) { url in
                onUploadSucceeded?(url.absoluteString)
            }
        }
        Task {
            do {
                _ = try await activity.value()
                guard !activity.publishedAfterCancel else { return }
                visualState = .succeeded
                try? await Task.sleep(for: .seconds(3))
                if visualState == .succeeded { visualState = .idle }
            } catch is CancellationError {
                visualState = .idle
            } catch {
                visualState = .failed((error as? ShareError) ?? .unknown(error.localizedDescription), activity.cloudProblem)
            }
        }
    }

    private func startAutoUploadIfNeeded() {
        guard autoUpload, !didStartAutoUpload, shareCoordinator != nil else { return }
        didStartAutoUpload = true
        startUpload(automatic: true)
    }

    @ViewBuilder
    private func toolButton(
        _ kind: HoverAction,
        icon: String,
        isPrimary: Bool = false,
        action: @escaping () -> Void
    ) -> some View {
        let button = Button(action: action) {
            toolFace(kind, icon: icon, isPrimary: isPrimary)
        }
        .buttonStyle(.plain)
        .onHover { hoveredAction = $0 ? kind : nil }
        .help(Text(label(kind)))
        .accessibilityLabel(Text(label(kind)))
        .accessibilityHint(Text(hintForAccessibility(kind)))

        // Apply local keyboard shortcut so pressing the hinted key activates the action
        // whenever the Quick Access panel is key. `.nonactivatingPanel` + canBecomeKey=true
        // means shortcuts work while the panel is frontmost in our app, without stealing
        // focus from other apps.
        if let shortcut = shortcut(for: kind) {
            button.keyboardShortcut(shortcut.key, modifiers: shortcut.modifiers)
        } else {
            button
        }
    }

    private func toolFace(_ kind: HoverAction, icon: String, isPrimary: Bool) -> some View {
        Image(systemName: icon)
            .font(.system(size: 14, weight: .medium))
            .symbolRenderingMode(.monochrome)
            .foregroundStyle(toolForeground(kind, isPrimary: isPrimary))
            .frame(width: 29, height: 28)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(toolBackground(kind, isPrimary: isPrimary))
            )
    }

    private func toolForeground(_ kind: HoverAction, isPrimary: Bool) -> Color {
        if isPrimary { return .white }
        if kind == .linkCopied { return .green }
        return Color.primary.opacity(hoveredAction == kind ? 0.96 : 0.78)
    }

    private func toolBackground(_ kind: HoverAction, isPrimary: Bool) -> Color {
        if isPrimary {
            return Color.accentColor.opacity(hoveredAction == kind ? 0.92 : 0.78)
        }
        return hoveredAction == kind ? Color.primary.opacity(0.12) : Color.clear
    }

    private func shortcut(for kind: HoverAction) -> (key: KeyEquivalent, modifiers: EventModifiers)? {
        switch kind {
        case .copy:      return ("c", [.command])
        case .save:      return ("s", [.command])
        case .drag:      return nil
        case .annotate:  return ("e", [.command])
        case .ocr:       return ("o", [.command, .shift])
        case .translate: return ("t", [.command, .shift])
        case .pin:       return ("p", [.command])
        case .upload, .linkCopied, .overflow: return nil
        }
    }

    private var hiddenEscapeButton: some View {
        Button {
            // Holding Escape would otherwise beep once the card is gone (#356).
            EscapeKeyPressSwallower.shared.swallowRemainder(of: NSApp.currentEvent)
            onClose()
        } label: { EmptyView() }
            .keyboardShortcut(.escape, modifiers: [])
            .opacity(0)
            .frame(width: 0, height: 0)
            .allowsHitTesting(false)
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
        case .drag: return String(localized: "Drag Screenshot")
        case .annotate: return String(localized: "Annotate")
        case .ocr: return String(localized: "Extract Text")
        case .translate: return String(localized: "Translate")
        case .pin: return String(localized: "Pin")
        case .upload: return String(localized: "Upload to Cloud")
        case .linkCopied: return String(localized: "Link Copied!")
        case .overflow: return String(localized: "More actions")
        }
    }

    private func hintForAccessibility(_ kind: HoverAction) -> String {
        switch kind {
        case .copy: return String(localized: "Copy to clipboard")
        case .save: return String(localized: "Save screenshot")
        case .drag: return String(localized: "Drag this screenshot into another app using your screenshot export settings")
        case .annotate: return String(localized: "Open annotation editor")
        case .ocr: return String(localized: "Extract text from screenshot")
        case .translate: return String(localized: "Translate text in screenshot")
        case .pin: return String(localized: "Pin to screen")
        case .upload: return String(localized: "Upload screenshot to cloud and copy link")
        case .linkCopied: return String(localized: "Link has been copied to clipboard")
        case .overflow: return String(localized: "Show extract text and translation actions")
        }
    }
}

// MARK: - Upload failures

/// Keep the button outside the thumbnail's preview and drag gestures.
private struct UploadRetryMarker: View {
    let message: String
    let cardSize: QuickAccessCardSize
    let retry: () -> Void

    var body: some View {
        let description = String(localized: "Upload failed: \(message)") + " — " + String(localized: "Retry")
        Button(action: retry) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.red)
                .frame(width: 24, height: 24)
                .background(.regularMaterial, in: Circle())
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(Text(description))
        .accessibilityLabel(Text(description))
        .padding(cardSize == .small ? 3 : 7)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
    }
}

private struct FailureToast: View {
    let error: ShareError
    let compact: Bool
    let onRetry: () -> Void
    let onDismiss: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            let warning = Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.red)
            if compact {
                warning.accessibilityLabel(Text(message)).help(Text(message))
            } else {
                warning
                Text(message)
                    .font(.system(size: 12))
            }
            Button(String(localized: "Retry"), action: onRetry)
                .controlSize(.small)
            Button {
                onDismiss()
            } label: {
                Image(systemName: "xmark")
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, compact ? 2 : 6)
        .background(.regularMaterial, in: Capsule())
    }

    private var message: String {
        switch error {
        case .invalidCredentials:
            return String(localized: "Cloud credentials are invalid. Open Settings to fix.")
        case .network(let underlying):
            return String(localized: "Upload failed — network error: \(underlying)")
        case .quotaExceeded:
            return String(localized: "Cloud quota exceeded.")
        case .publicAccessUnreachable:
            return String(localized: "Upload OK but public URL unreachable. Check bucket settings.")
        case .invalidURLPrefix(let reason):
            return String(localized: "Cloud URL prefix is invalid: \(reason)")
        case .notConfigured:
            return String(localized: "Cloud sharing is not configured.")
        case .offline:
            return String(localized: "Cloud Share is disabled in Offline Mode.")
        case .unknown(let detail):
            return String(localized: "Upload failed: \(detail)")
        }
    }
}
