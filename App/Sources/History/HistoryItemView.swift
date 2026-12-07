// App/Sources/History/HistoryItemView.swift
import AVFoundation
import SwiftUI
import HistoryKit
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
    /// Lets the grid around the card decide what a drag carries: every
    /// selected card when this one is among them.
    var dragsWithSelection = false
    @State private var isHovered = false
    @State private var thumbnailImage: NSImage?

    // Cloud upload state for this item
    @State private var isUploading = false
    @State private var showCloudFailureToast = false
    @State private var cloudFailureMessage = ""

    // Delete confirmation
    @State private var showDeleteConfirm = false

    @State private var durationText: String?

    private static let cornerRadius: CGFloat = 12

    private var shape: RoundedRectangle {
        RoundedRectangle(cornerRadius: Self.cornerRadius, style: .continuous)
    }

    private var timeString: String {
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .abbreviated
        return formatter.localizedString(for: entry.createdAt, relativeTo: Date())
    }

    private var isScreenshot: Bool {
        switch entry.captureMode {
        case .area, .fullscreen, .window, .pdfPage:
            return true
        case .recording, .gif:
            return false
        }
    }

    /// The picture is the card: no caption row. Time and actions float on
    /// it as glass while the pointer is over it; the selected card carries
    /// the circling white light.
    var body: some View {
        ZStack {
            Color.clear
                .aspectRatio(16.0 / 10.0, contentMode: .fit)
                .overlay { thumbnailView }
                .overlay {
                    if isHovered, entry.captureMode == .recording, let url = coordinator.fullImageURL(for: entry) {
                        LoopingVideoView(url: url)
                            .transition(.opacity)
                            .allowsHitTesting(false)
                    }
                }
                .clipShape(shape)
                .overlay(shape.strokeBorder(Color.primary.opacity(0.10), lineWidth: 0.5))

            // Page number badge when shown inside a PDF collection
            if let pageNumber {
                glassPill { Text("\(pageNumber)").monospacedDigit() }
                    .padding(7)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            } else if isHovered {
                glassPill { Text(timeString) }
                    .padding(7)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    .transition(.opacity)
            }

            if !isScreenshot {
                glassPill {
                    HStack(spacing: 4) {
                        Circle().fill(.red).frame(width: 6, height: 6)
                        Text(durationText ?? (entry.captureMode == .gif ? "GIF" : String(localized: "Recording")))
                            .monospacedDigit()
                    }
                }
                .padding(7)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
            }

            if isHovered {
                hoverActionButtons
                    .padding(7)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
                    .transition(.opacity)
            }

            // Cloud upload failure toast overlay
            if showCloudFailureToast {
                cloudFailureToast
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
                    .padding(.bottom, 4)
                    .transition(.opacity)
            }
        }
        .shadow(color: .black.opacity(isHovered ? 0.32 : 0.18), radius: isHovered ? 12 : 5, y: isHovered ? 6 : 2)
        .overlay {
            if isSelected {
                LightRing(shape: RoundedRectangle(cornerRadius: Self.cornerRadius + 4, style: .continuous))
                    .padding(-4)
                    .transition(.opacity)
            }
        }
        .scaleEffect(isHovered ? 1.035 : 1.0)
        .offset(y: isHovered ? -2 : 0)
        .animation(.spring(duration: 0.3, bounce: 0.3), value: isHovered)
        .animation(.easeOut(duration: 0.2), value: isSelected)
        .onHover { isHovered = $0 }
        // Drag the card itself to drop the file into another app.
        .modifier(HistoryCardDrag(
            entryID: entry.id,
            withSelection: dragsWithSelection,
            url: { coordinator.dragURL(for: entry) }
        ))
        .onAppear {
            coordinator.prepareDragFile(for: entry)
            loadThumbnail()
            loadDurationIfNeeded()
        }
        .onChange(of: entry.fileSize) { _, _ in loadThumbnail() }
        .onChange(of: entry.imageWidth) { _, _ in loadThumbnail() }
        .onChange(of: entry.imageHeight) { _, _ in loadThumbnail() }
        .contextMenu { contextMenu }
        .sheet(isPresented: $showDeleteConfirm) {
            DeleteConfirmSheet(
                entry: entry,
                onDelete: { alsoDeleteCloud in
                    showDeleteConfirm = false
                    Task {
                        if alsoDeleteCloud {
                            await coordinator.deleteCloudCopy(for: entry)
                        }
                        coordinator.deleteEntry(entry)
                    }
                },
                onCancel: { showDeleteConfirm = false }
            )
        }
    }

    private func glassPill<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        content()
            .font(.system(size: 11, weight: .semibold))
            .padding(.horizontal, 8)
            .frame(height: 22)
            .liquidGlass(in: Capsule())
    }

    // MARK: - Hover Action Buttons

    private var hoverActionButtons: some View {
        HStack(spacing: 5) {
            actionButton("doc.on.doc") { coordinator.copyToClipboard(entry) }
                .help(String(localized: "Copy to Clipboard"))

            actionButton("pencil") { coordinator.editEntry(entry) }
                .help(String(localized: "Edit"))

            if let onRemoveFromCollection {
                actionButton("minus.circle", action: onRemoveFromCollection)
                    .help(String(localized: "Remove from PDF Collection"))
            }
        }
    }

    /// The file a drag carries: a ready-to-share copy of a screenshot, the
    /// recording file itself.
    private func performUpload() async {
        guard !isUploading else { return }
        isUploading = true
        showCloudFailureToast = false
        do {
            _ = try await coordinator.uploadEntry(entry)
        } catch let err as ShareError {
            cloudFailureMessage = shareErrorMessage(err)
            showCloudFailureToast = true
            Task {
                try? await Task.sleep(for: .seconds(4))
                withAnimation { showCloudFailureToast = false }
            }
        } catch {
            cloudFailureMessage = error.localizedDescription
            showCloudFailureToast = true
            Task {
                try? await Task.sleep(for: .seconds(4))
                withAnimation { showCloudFailureToast = false }
            }
        }
        isUploading = false
    }

    private func shareErrorMessage(_ err: ShareError) -> String {
        switch err {
        case .invalidCredentials: return String(localized: "Cloud credentials are invalid.")
        case .network(let u): return String(localized: "Network error: \(u)")
        case .quotaExceeded: return String(localized: "Cloud quota exceeded.")
        case .publicAccessUnreachable: return String(localized: "Upload OK but public URL unreachable.")
        case .invalidURLPrefix(let r): return String(localized: "Invalid URL prefix: \(r)")
        case .notConfigured: return String(localized: "Cloud sharing is not configured.")
        case .unknown(let d): return String(localized: "Upload failed: \(d)")
        }
    }

    // MARK: - Cloud Failure Toast

    private var cloudFailureToast: some View {
        HStack(spacing: 6) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 10))
                .foregroundStyle(.red)
            Text(cloudFailureMessage)
                .font(.system(size: 10))
                .lineLimit(2)
            Button {
                withAnimation { showCloudFailureToast = false }
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 9))
            }
            .buttonStyle(.plain)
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
                .aspectRatio(contentMode: .fill)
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
    }

    private func actionButtonFace(_ systemImage: String) -> some View {
        Image(systemName: systemImage)
            .font(.system(size: 11, weight: .semibold))
            .frame(width: 26, height: 26)
            .liquidGlass(in: Circle())
            .contentShape(Circle())
    }

    @ViewBuilder
    private var contextMenu: some View {
        Button("Copy to Clipboard") { coordinator.copyToClipboard(entry) }
        Button("Save to...") { coordinator.saveToFile(entry) }
        Button("Edit") { coordinator.editEntry(entry) }

        if let onMoveEarlier {
            Divider()
            Button("Move Earlier", action: onMoveEarlier)
        }
        if let onMoveLater {
            Button("Move Later", action: onMoveLater)
        }

        if onRemoveFromCollection == nil {
            if let cloudURL = entry.cloudURL {
                Button(String(localized: "Copy Cloud Link")) {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(cloudURL, forType: .string)
                }
            } else if coordinator.shareCoordinator != nil {
                Button(String(localized: "Upload to Cloud")) {
                    Task { await performUpload() }
                }
            }
        }

        Divider()
        Button("Show in Finder") { coordinator.showInFinder(entry) }
        Divider()
        if let onRemoveFromCollection {
            Button("Remove from PDF Collection", role: .destructive, action: onRemoveFromCollection)
        } else {
            Button("Delete from History", role: .destructive) {
                showDeleteConfirm = true
            }
        }
    }

    private func loadDurationIfNeeded() {
        guard !isScreenshot, durationText == nil,
              let url = coordinator.fullImageURL(for: entry) else { return }
        Task {
            let seconds = (try? await AVURLAsset(url: url).load(.duration).seconds) ?? 0
            guard seconds.isFinite, seconds > 0 else { return }
            let total = Int(seconds.rounded())
            durationText = String(format: "%d:%02d", total / 60, total % 60)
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
/// Shows a "Also delete from cloud" toggle only when the entry has a cloud URL.
private struct DeleteConfirmSheet: View {
    let entry: HistoryEntry
    let onDelete: (Bool) -> Void
    let onCancel: () -> Void

    @State private var alsoDeleteFromCloud: Bool

    init(entry: HistoryEntry, onDelete: @escaping (Bool) -> Void, onCancel: @escaping () -> Void) {
        self.entry = entry
        self.onDelete = onDelete
        self.onCancel = onCancel
        // Default to true (delete cloud copy) if one exists
        _alsoDeleteFromCloud = State(initialValue: entry.cloudURL != nil)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 6) {
                Text("Delete capture?")
                    .font(.system(size: 14, weight: .semibold))

                if entry.cloudURL != nil {
                    Text("This will remove the capture from this Mac. You can also remove the cloud copy.")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                } else {
                    Text("This will remove the capture from this Mac.")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                }
            }

            if entry.cloudURL != nil {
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

// MARK: - Hover video

/// Plays a recording silently on a loop, for the card under the pointer.
private struct LoopingVideoView: NSViewRepresentable {
    let url: URL

    func makeNSView(context: Context) -> PlayerView {
        let view = PlayerView()
        view.play(url)
        return view
    }

    func updateNSView(_ nsView: PlayerView, context: Context) {}

    static func dismantleNSView(_ nsView: PlayerView, coordinator: ()) {
        nsView.stop()
    }

    final class PlayerView: NSView {
        private let playerLayer = AVPlayerLayer()
        private var player: AVQueuePlayer?
        private var looper: AVPlayerLooper?

        override init(frame frameRect: NSRect) {
            super.init(frame: frameRect)
            wantsLayer = true
            playerLayer.videoGravity = .resizeAspectFill
            layer?.addSublayer(playerLayer)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

        override func layout() {
            super.layout()
            playerLayer.frame = bounds
        }

        func play(_ url: URL) {
            let player = AVQueuePlayer()
            player.isMuted = true
            looper = AVPlayerLooper(player: player, templateItem: AVPlayerItem(url: url))
            playerLayer.player = player
            self.player = player
            player.play()
        }

        func stop() {
            player?.pause()
            looper = nil
            player = nil
            playerLayer.player = nil
        }
    }
}

/// How a history card is dragged out. In a grid that can carry the whole
/// selection (macOS 26), the card only names itself and the grid hands
/// over the files; otherwise it hands over its own file.
private struct HistoryCardDrag: ViewModifier {
    let entryID: UUID
    let withSelection: Bool
    let url: () -> URL?

    func body(content: Content) -> some View {
        if #available(macOS 26.0, *), withSelection {
            content.draggable(containerItemID: entryID)
        } else {
            content.onDrag {
                guard let url = url() else { return NSItemProvider() }
                // The same white streak that follows a card dragged out
                // of the corner.
                DragTrail.followPointerUntilRelease()
                return NSItemProvider(object: url as NSURL)
            }
        }
    }
}
