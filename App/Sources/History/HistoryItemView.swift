// App/Sources/History/HistoryItemView.swift
import SwiftUI
import HistoryKit
import SharedKit
import ShareKit

struct HistoryItemView: View {
    let entry: HistoryEntry
    let coordinator: HistoryCoordinator
    var isSelected = false
    var pageNumber: Int? = nil
    var entriesForCollectionAction: [HistoryEntry]? = nil
    var onRemoveFromCollection: (() -> Void)? = nil
    var onMoveEarlier: (() -> Void)? = nil
    var onMoveLater: (() -> Void)? = nil
    var copyLink: @MainActor (String) -> Void = { CloudAccess.shared.copyHistoryLink($0, to: .general) }
    @State private(set) var isHovered = false
    @State private var thumbnailImage: NSImage?

    // Cloud upload state for this item
    private var upload: UploadActivity? { coordinator.uploadActivity(for: entry) }
    @GestureState private var pressedUpload: HistoryEntry?
    private struct PendingDelivery: Identifiable {
        let warning: BlurExportWarning
        let deliver: () -> Void
        var id: UUID { warning.id }
    }

    @State private var pendingDelivery: PendingDelivery?
    @State private var showReplaceConfirm = false
    @State private var deletePrevious = true
    @State private var hoveringProgress = false

    private var phase: HistoryRecordingExports.Phase? { coordinator.recordingExports.phases[entry.id] }
    private var stale: Bool { coordinator.hasOlderLink(entry) }
    private var busy: Bool { phase != nil || upload != nil }
    private var uploadBusy: Bool { busy && coordinator.replaceableRecordingTransfer(entry) == nil }
    private var linkHelp: String { String(localized: "This link contains an earlier version.") }

    // Delete confirmation
    @State private var showDeleteConfirm = false

    private var modeBadge: (String, Color) {
        switch entry.captureMode {
        case .area: ("Area", .blue)
        case .fullscreen: ("Full", .blue)
        case .window: ("Window", .blue)
        case .recording: ("Video", .red)
        case .gif: ("GIF", .orange)
        case .pdfPage: ("PDF", .purple)
        }
    }

    private var timeString: String {
        CaptureRelativeTime.string(for: entry.createdAt)
    }

    var dimensionString: String? {
        if entry.isRecording && (entry.imageWidth <= 0 || entry.imageHeight <= 0) { return nil }
        return "\(entry.imageWidth) × \(entry.imageHeight)"
    }

    private var displayName: String {
        if entry.captureMode == .pdfPage {
            if let page = entry.sourceWindowTitle, !page.isEmpty {
                return page
            }
            if let name = entry.sourceAppName, !name.isEmpty {
                return name
            }
            return String(localized: "PDF Page")
        }
        if let name = entry.sourceAppName, !name.isEmpty {
            return name
        }
        switch entry.captureMode {
        case .area: return String(localized: "Area Capture")
        case .fullscreen: return String(localized: "Fullscreen")
        case .window: return String(localized: "Window")
        case .recording: return String(localized: "Recording")
        case .gif: return String(localized: "GIF")
        case .pdfPage: return String(localized: "PDF Page")
        }
    }

    private var isScreenshot: Bool {
        switch entry.captureMode {
        case .area, .fullscreen, .window, .pdfPage:
            return true
        case .recording, .gif:
            return false
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            ZStack {
                Color.clear
                    .aspectRatio(16.0 / 10.0, contentMode: .fit)
                    .overlay {
                        thumbnailView
                    }

                // Page number badge when shown inside a PDF collection
                if let pageNumber {
                    Text("\(pageNumber)")
                        .font(.system(size: 10, weight: .bold, design: .rounded))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(.black.opacity(0.68))
                        .clipShape(RoundedRectangle(cornerRadius: 4))
                        .padding(6)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                }

                // Mode badge
                let (label, color) = modeBadge
                Text(label)
                    .font(.system(size: 9, weight: .semibold))
                    .textCase(.uppercase)
                    .tracking(0.3)
                    .foregroundStyle(.white)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(color.opacity(0.85))
                    .clipShape(RoundedRectangle(cornerRadius: 4))
                    .padding(6)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)

                if entry.isRecording {
                    editBadge
                        .padding(6)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                }

                // Hover action buttons
                if isHovered || busy {
                    hoverActionButtons
                        .transition(.opacity.combined(with: .scale(scale: 0.9)))
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
                }

                if let upload, upload.waiting, !upload.dismissedWait {
                    UploadWaitBadge { upload.dismissedWait = true }
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
                        .padding(4)
                } else if let notice = coordinator.recordingExports.notices[entry.id] {
                    deliveryToast(notice)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
                        .padding(.bottom, 4)
                        .transition(.opacity)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 6))
            .overlay(
                RoundedRectangle(cornerRadius: 6)
                    .strokeBorder(.white.opacity(isHovered ? 0.1 : 0.04), lineWidth: 0.5)
            )

            // Info row
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 4) {
                    Text(displayName)
                        .font(.system(size: 11.5, weight: .medium))
                        .lineLimit(1)
                        .truncationMode(.tail)

                    if let agent = entry.agentName {
                        Text(verbatim: agent)
                            .font(.system(size: 9, weight: .medium))
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .foregroundStyle(.primary)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 2)
                            .background(.quaternary, in: RoundedRectangle(cornerRadius: 4))
                            .help(agent)
                            .accessibilityLabel(String(localized: "Captured by \(agent)"))
                    }

                    Spacer(minLength: 0)

                    // Persistent cloud indicator when URL is saved
                    if entry.cloudURL != nil {
                        Image(systemName: "checkmark.icloud.fill")
                            .font(.system(size: 9))
                            .foregroundStyle(.blue.opacity(0.7))
                            .overlay(alignment: .bottomTrailing) { staleDot }
                            .help(stale ? linkHelp : String(localized: "Uploaded to cloud"))
                    }
                }

                HStack(spacing: 4) {
                    Text(timeString)
                    if let dimensionString {
                        Circle()
                            .fill(.tertiary)
                            .frame(width: 2, height: 2)
                        Text(dimensionString)
                    }
                }
                .font(.system(size: 10.5))
                .foregroundStyle(.tertiary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 8)
            .padding(.vertical, 7)
        }
        .background(.white.opacity(isHovered ? 0.06 : 0.03))
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .strokeBorder(.white.opacity(isHovered ? 0.1 : 0.04), lineWidth: 0.5)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .strokeBorder(Color.accentColor, lineWidth: isSelected ? 2 : 0)
        )
        .shadow(color: .black.opacity(isHovered ? 0.2 : 0), radius: 8, y: 2)
        .scaleEffect(isHovered ? 1.02 : 1.0)
        .animation(.easeInOut(duration: 0.15), value: isHovered)
        .onHover { isHovered = $0 }
        .onAppear { loadThumbnail() }
        .onChange(of: entry.fileSize) { _, _ in loadThumbnail() }
        .onChange(of: entry.imageWidth) { _, _ in loadThumbnail() }
        .onChange(of: entry.imageHeight) { _, _ in loadThumbnail() }
        .contextMenu { contextMenu }
        .popover(item: $pendingDelivery) { pending in
            BlurWarningPopover(warning: pending.warning, review: {
                pendingDelivery = nil
                coordinator.reviewBlur(entry, warning: pending.warning)
            }) {
                pendingDelivery = nil
                pending.deliver()
            }
        }
        .sheet(isPresented: $showReplaceConfirm) {
            VStack(alignment: .leading, spacing: 16) {
                Text("Upload the current version and replace the link?")
                    .font(.headline)
                Toggle("Also delete the previous cloud file (the old link will stop working)", isOn: $deletePrevious)
                    .toggleStyle(.checkbox)
                    .fixedSize(horizontal: false, vertical: true)
                HStack {
                    Spacer()
                    Button("Cancel") { showReplaceConfirm = false }.keyboardShortcut(.cancelAction)
                    Button("Upload Current Version") {
                        showReplaceConfirm = false
                        performUpload(deleteOld: deletePrevious)
                    }
                    .buttonStyle(.borderedProminent)
                }
            }
            .padding(20)
            .frame(width: 350)
        }
        .sheet(isPresented: $showDeleteConfirm) {
            DeleteConfirmSheet(
                canDeleteFromCloud: entry.cloudURL != nil && coordinator.shareCoordinator != nil,
                onDelete: { alsoDeleteCloud in
                    showDeleteConfirm = false
                    coordinator.recordingExports.cancel(entry.id)
                    Task { await coordinator.deleteEntries([entry], alsoDeleteCloud: alsoDeleteCloud) }
                },
                onCancel: { showDeleteConfirm = false }
            )
        }
    }

    // MARK: - Hover Action Buttons

    private var hoverActionButtons: some View {
        HStack(spacing: 4) {
            if onRemoveFromCollection == nil, isScreenshot, let thumbnailImage {
                dragActionButton(thumbnail: thumbnailImage)
            }

            actionButton("doc.on.doc") { checkBlur(.copy) { coordinator.copyToClipboard(entry) } }
                .disabled(busy)
                .help(String(localized: "Copy to Clipboard"))

            actionButton("square.and.arrow.down") { checkBlur(.save) { coordinator.saveToFile(entry) } }
                .disabled(busy)
                .help(String(localized: "Save to..."))

            actionButton("pencil.tip.crop.circle") { coordinator.editEntry(entry) }
                .help(String(localized: "Edit"))

            if let onRemoveFromCollection {
                actionButton("minus.circle", action: onRemoveFromCollection)
                    .help(String(localized: "Remove from PDF Collection"))
            } else {
                cloudActionButton
            }
        }
    }

    private func dragActionButton(thumbnail: NSImage) -> some View {
        ZStack {
            actionButtonFace("hand.draw")
            QuickAccessDragSourceView(
                thumbnail: thumbnail,
                dragImageSize: CGSize(width: 180, height: 112),
                fileURLProvider: { coordinator.dragFileURL(for: entry) },
                onDragStarted: {},
                onDragEnded: { _ in }
            )
            .frame(width: 30, height: 30)
            .accessibilityHidden(true)
        }
        .help(String(localized: "Drag Screenshot"))
        .onAppear { coordinator.prepareDragFile(for: entry) }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text("Drag Screenshot"))
    }

    @ViewBuilder
    private var editBadge: some View {
        let state = coordinator.recordingState(entry)
        if state != .untouched {
            let unreadable = state == .unreadable
            Text(unreadable ? String(localized: "Edits unreadable") : String(localized: "Edited"))
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(unreadable ? Color.black : Color.white)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(unreadable ? Color.orange : Color.black.opacity(0.72), in: RoundedRectangle(cornerRadius: 4))
                .help(unreadable ? RecordingDeliveryError.recovery : String(localized: "The preview shows the original recording."))
        }
    }

    @ViewBuilder
    private var staleDot: some View {
        if stale {
            Circle().fill(.orange).frame(width: 6, height: 6).offset(x: 1, y: 1)
        }
    }

    @ViewBuilder
    private func linkActions(_ url: String) -> some View {
        if stale {
            Button("Upload Current Version") {
                deletePrevious = true
                showReplaceConfirm = true
            }
            .disabled(uploadBusy || coordinator.shareCoordinator == nil)
        }
        Button(stale ? String(localized: "Copy Old Link") : String(localized: "Copy Cloud Link")) {
            copyLink(url)
        }
    }

    @ViewBuilder
    private var cloudActionButton: some View {
        if case .exporting(let fraction) = phase {
            let label = String(localized: "Exporting… \(fraction.formatted(.percent.precision(.fractionLength(0))))")
            let cancel = { coordinator.recordingExports.cancel(entry.id) }
            Button { handleUploadClick(cancelling: true, cancel) } label: {
                ZStack {
                    if hoveringProgress {
                        Image(systemName: "xmark")
                    } else {
                        Circle().stroke(.white.opacity(0.3), lineWidth: 2)
                        Circle().trim(from: 0, to: fraction).stroke(.white, lineWidth: 2)
                            .rotationEffect(.degrees(-90))
                    }
                }
                .foregroundStyle(.white)
                .frame(width: 16, height: 16)
                .frame(width: 30, height: 30)
                .background(.black.opacity(0.55), in: RoundedRectangle(cornerRadius: 7))
            }
            .buttonStyle(.plain)
            .cardActionKeys(cancel)
            .onHover { hoveringProgress = $0 }
            .help(label)
            .accessibilityLabel(String(localized: "Cancel Export"))
            .accessibilityValue(label)
        } else if let upload {
            UploadProgressButton(activity: upload, size: CGSize(width: 30, height: 30))
                .cardActionKeys(upload.cancel)
                .foregroundStyle(.white)
                .background(.black.opacity(0.55), in: RoundedRectangle(cornerRadius: 7))
        } else if let cloudURL = entry.cloudURL, pressedUpload == nil {
            if stale {
                Menu { linkActions(cloudURL) } label: {
                    actionButtonFace("link").overlay(alignment: .bottomTrailing) { staleDot.padding(3) }
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .focusedValue(\.historyCardControl, true)
                .help(linkHelp)
            } else {
                actionButton("link") { copyLink(cloudURL) }
                    .help(String(localized: "Copy cloud link"))
            }
        } else if coordinator.shareCoordinator != nil {
            // Capture the entry before release resets the gesture. An automatic
            // upload can publish a raw link while this button is held down.
            let initialEntry = pressedUpload ?? entry
            actionButton("icloud.and.arrow.up") {
                handleUploadClick { performUpload(from: initialEntry) }
            }
            .simultaneousGesture(DragGesture(minimumDistance: 0).updating($pressedUpload) { _, held, _ in
                if held == nil { held = entry }
            }, isEnabled: entry.isRecording)
            .help(String(localized: "Upload to cloud"))
        }
    }

    private func checkBlur(_ action: RecordingDeliveryError.Action, deliver: @escaping () -> Void) {
        if entry.isRecording && coordinator.blurAnalysisInProgress(for: entry.id) {
            coordinator.recordingExports.notify(entry.id, RecordingDeliveryError.analyzingBlur.localizedDescription)
            return
        }
        if entry.isRecording, let project = try? coordinator.recordingSnapshot(entry, action: action).project,
           let warning = BlurExportWarning(project) {
            pendingDelivery = PendingDelivery(warning: warning, deliver: deliver)
        } else {
            deliver()
        }
    }

    private func performUpload(from pressed: HistoryEntry? = nil, deleteOld: Bool = false) {
        guard !uploadBusy else { return }
        checkBlur(.upload) {
            coordinator.startUpload(pressed ?? entry, deleteOld: deleteOld) { error in
                let message = (error as? ShareError).map(shareErrorMessage) ?? error.localizedDescription
                coordinator.recordingExports.notify(entry.id, message)
            }
        }
    }

    private func shareErrorMessage(_ err: ShareError) -> String {
        switch err {
        case .invalidCredentials: return String(localized: "Cloud credentials are invalid.")
        case .network(let u): return String(localized: "Network error: \(u)")
        case .quotaExceeded: return String(localized: "Cloud quota exceeded.")
        case .publicAccessUnreachable: return String(localized: "Upload OK but public URL unreachable.")
        case .invalidURLPrefix(let r): return String(localized: "Invalid URL prefix: \(r)")
        case .notConfigured: return String(localized: "Cloud sharing is not configured.")
        case .offline: return String(localized: "Cloud Share is disabled in Offline Mode.")
        case .unknown(let d): return String(localized: "Upload failed: \(d)")
        }
    }

    // MARK: - Delivery feedback

    private func deliveryToast(_ notice: HistoryRecordingExports.Notice) -> some View {
        HStack(spacing: 6) {
            Image(systemName: notice.warning ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                .font(.system(size: 10))
                .foregroundStyle(notice.warning ? Color.red : Color.green)
            Text(notice.text)
                .font(.system(size: 10))
                .fixedSize(horizontal: false, vertical: true)
            let dismiss = { withAnimation { coordinator.recordingExports.notices[entry.id] = nil } }
            Button(action: dismiss) {
                Image(systemName: "xmark")
                    .font(.system(size: 9))
            }
            .buttonStyle(.plain)
            .cardActionKeys(dismiss)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 6))
        .padding(.horizontal, 4)
    }

    // MARK: - Thumbnail

    @ViewBuilder
    private var thumbnailView: some View {
        if let thumbnailImage {
            Image(nsImage: thumbnailImage)
                .resizable()
                .aspectRatio(contentMode: .fit)
        } else {
            Rectangle()
                .fill(.quaternary.opacity(0.3))
                .overlay {
                    Image(systemName: "photo")
                        .font(.system(size: 20))
                        .foregroundStyle(.quaternary)
                }
        }
    }

    private func actionButton(_ systemImage: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            actionButtonFace(systemImage)
        }
        .buttonStyle(.plain)
        .cardActionKeys(action)
    }

    private func actionButtonFace(_ systemImage: String) -> some View {
        Image(systemName: systemImage)
            .font(.system(size: 12, weight: .medium))
            .foregroundStyle(.white.opacity(0.9))
            .frame(width: 30, height: 30)
            .background(.black.opacity(0.55))
            .clipShape(RoundedRectangle(cornerRadius: 7))
            .overlay(
                RoundedRectangle(cornerRadius: 7)
                    .strokeBorder(.white.opacity(0.12), lineWidth: 0.5)
            )
    }

    @ViewBuilder
    var contextMenu: some View {
        Button("Copy to Clipboard") { checkBlur(.copy) { coordinator.copyToClipboard(entry) } }.disabled(busy)
        Button("Save to...") { checkBlur(.save) { coordinator.saveToFile(entry) } }.disabled(busy)
        Button("Edit") { coordinator.editEntry(entry) }

        if onRemoveFromCollection == nil, isScreenshot, !coordinator.collections.isEmpty {
            let targets = entriesForCollectionAction ?? [entry]
            Menu("Add to PDF Collection") {
                ForEach(coordinator.collections) { summary in
                    Button(summary.collection.title) {
                        coordinator.addEntries(targets, toCollection: summary.id)
                    }
                }
            }
        }

        if let onMoveEarlier {
            Divider()
            Button("Move Earlier", action: onMoveEarlier)
        }
        if let onMoveLater {
            Button("Move Later", action: onMoveLater)
        }

        if onRemoveFromCollection == nil {
            if upload == nil, let earlier = coordinator.uploads[entry.id] {
                Button("Cancel Upload") { earlier.cancel() }
            }
            if let cloudURL = entry.cloudURL {
                linkActions(cloudURL)
            } else if coordinator.shareCoordinator != nil {
                Button(String(localized: "Upload to Cloud")) {
                    performUpload()
                }
                .disabled(uploadBusy)
            }
        }

        Divider()
        Button(coordinator.recordingState(entry) == .untouched
               ? String(localized: "Show in Finder") : String(localized: "Show Original Recording in Finder")) {
            coordinator.showInFinder(entry)
        }
        Divider()
        if let onRemoveFromCollection {
            Button("Remove from PDF Collection", role: .destructive, action: onRemoveFromCollection)
        } else {
            Button("Delete from History", role: .destructive) {
                showDeleteConfirm = true
            }
        }
    }

    private func loadThumbnail() {
        guard let url = coordinator.thumbnailURL(for: entry) else { return }
        thumbnailImage = NSImage(contentsOf: url)
    }
}

// MARK: - Delete Confirmation Sheet

/// A custom sheet used for delete confirmation because SwiftUI's `.alert`
/// does not support `Toggle` in its action builder.
/// Shows a "Also delete from cloud" toggle only when the entry has a cloud URL
/// and Cloud Share is active (not offline / unconfigured).
private struct DeleteConfirmSheet: View {
    let canDeleteFromCloud: Bool
    let onDelete: (Bool) -> Void
    let onCancel: () -> Void

    @State private var alsoDeleteFromCloud: Bool

    init(canDeleteFromCloud: Bool, onDelete: @escaping (Bool) -> Void, onCancel: @escaping () -> Void) {
        self.canDeleteFromCloud = canDeleteFromCloud
        self.onDelete = onDelete
        self.onCancel = onCancel
        // Default to true (delete cloud copy) only when cloud deletion is available
        _alsoDeleteFromCloud = State(initialValue: canDeleteFromCloud)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 6) {
                Text("Delete capture?")
                    .font(.system(size: 14, weight: .semibold))

                if canDeleteFromCloud {
                    Text("This will remove the capture from this Mac. You can also remove the cloud copy.")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                } else {
                    Text("This will remove the capture from this Mac.")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                }
            }

            if canDeleteFromCloud {
                Toggle(isOn: $alsoDeleteFromCloud) {
                    Text("Also delete from cloud")
                        .font(.system(size: 12))
                }
                .toggleStyle(.checkbox)
            }

            HStack {
                Spacer()
                Button(String(localized: "Cancel")) {
                    onCancel()
                }
                .keyboardShortcut(.defaultAction)

                Button(String(localized: "Delete")) {
                    onDelete(alsoDeleteFromCloud)
                }
                .keyboardShortcut(.return, modifiers: .command)
                .foregroundStyle(.red)
                .buttonStyle(.borderedProminent)
                .tint(.red.opacity(0.85))
            }
        }
        .padding(20)
        .frame(width: 320)
    }
}

// Grid focus can also be true when a descendant has focus. The outer
// Space handler gets first refusal, so explicitly yield to card controls.
private extension FocusedValues {
    @Entry var historyCardControl: Bool?
}

private struct HistoryQuickLook: ViewModifier {
    @FocusedValue(\.historyCardControl) private var control
    let preview: () -> Void

    func body(content: Content) -> some View {
        content.onKeyPress(.space) {
            guard control != true else { return .ignored }
            preview()
            return .handled
        }
    }
}

private struct CardActionKeys: ViewModifier {
    @Environment(\.isEnabled) private var enabled
    let action: () -> Void

    func body(content: Content) -> some View {
        content.onKeyPress(keys: [.space, .return], phases: .down) { press in
            guard enabled, press.modifiers.intersection([.command, .control, .option, .shift]).isEmpty
            else { return .ignored }
            action()
            return .handled
        }
    }
}

extension View {
    func cardActionKeys(_ action: @escaping () -> Void) -> some View {
        modifier(CardActionKeys(action: action))
            .focusedValue(\.historyCardControl, true)
    }

    func historyQuickLook(_ preview: @escaping () -> Void) -> some View {
        modifier(HistoryQuickLook(preview: preview))
    }
}
