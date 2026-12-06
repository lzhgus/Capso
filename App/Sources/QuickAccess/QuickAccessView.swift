// App/Sources/QuickAccess/QuickAccessView.swift
import SwiftUI
import AppKit
import CaptureKit
import SharedKit
import ShareKit

struct QuickAccessView: View {
    let thumbnail: NSImage
    let captureImage: CGImage           // used for cloud upload (temp-file write)
    let dimensions: String           // e.g. "1920×1080"
    let capturedAt: Date
    let sourceAppName: String?
    let sourceWindowTitle: String?
    let screenshotOutput: ScreenshotOutputOptions
    let screenshotFilenameTemplate: String
    let targetLanguageDisplay: String?  // e.g. "Simplified Chinese"
    let shareCoordinator: ShareCoordinator?
    let autoUpload: Bool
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

    @State private var isHovering = false
    @State private var visualState: PanelUploadState = .idle
    @State private var uploadAttemptGate = UploadAttemptGate()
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
        case uploading
        case succeeded
        case failed(ShareError)
    }

    private var isRevealed: Bool { isHovering || isFocused }
    private static let thumbnailSize = CGSize(width: 268, height: 142)
    private static let thumbnailCornerRadius: CGFloat = 12

    private var reduceMotion: Bool {
        NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    }

    var body: some View {
        // The capture itself is the card: a rounded thumbnail on a soft
        // shadow, with no caption or toolbar. Annotate and close appear on
        // hover as small native-glass controls.
        thumbnailFrame
            .padding(.horizontal, 10)
            .padding(.vertical, 12)
            .background(hiddenEscapeButton)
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
            .overlay(alignment: .bottom) {
                if case .failed(let err) = visualState {
                    FailureToast(error: err) {
                        Task { await performUpload() }  // retry
                    } onDismiss: {
                        visualState = .idle
                    }
                    .padding(.bottom, 8)
                }
            }
    }

    // MARK: - Thumbnail

    private var thumbnailShape: RoundedRectangle {
        RoundedRectangle(cornerRadius: Self.thumbnailCornerRadius, style: .continuous)
    }

    private var thumbnailFrame: some View {
        Image(nsImage: thumbnail)
            .resizable()
            .aspectRatio(contentMode: .fill)
            .frame(width: Self.thumbnailSize.width, height: Self.thumbnailSize.height)
            .background(Color.black.opacity(0.12))
            .clipShape(thumbnailShape)
            .overlay(thumbnailShape.stroke(Color.primary.opacity(0.14), lineWidth: 0.5))
            .contentShape(thumbnailShape)
            // The whole card is a drag source, so the capture can be dropped
            // straight into a chat or another app. Double-click opens the
            // preview.
            .overlay {
                QuickAccessDragSourceView(
                    thumbnail: thumbnail,
                    dragImageSize: Self.thumbnailSize,
                    fileURLProvider: dragFileURL,
                    dragImageProvider: { ImageUtilities.nsImage(from: captureImage) },
                    onDragStarted: onDragStarted,
                    onDragEnded: { dropped in
                        if dropped { didDropDragFile = true }
                        onDragEnded(dropped)
                    },
                    onDoubleClick: onPreview
                )
                // Not disabled on drag errors: the provider then returns
                // nil (no drag) and double-click must keep working.
                .accessibilityHidden(true)
            }
            .shadow(color: .black.opacity(0.28), radius: 7, y: 3)
            .help("Drag to drop into another app. Double-click to preview")
            .accessibilityLabel(Text("Screenshot preview"))
            .accessibilityHint(Text("Double-click to enlarge preview"))
            .overlay(alignment: .topTrailing) {
                if isRevealed {
                    GlassCloseButton(action: onClose)
                        .padding(7)
                        .transition(.opacity)
                }
            }
            .overlay(alignment: .bottomTrailing) {
                if isRevealed {
                    annotateButton
                        .padding(7)
                        .transition(.opacity)
                }
            }
    }

    private var annotateButton: some View {
        Button(action: onAnnotate) {
            Label("Annotate", systemImage: "pencil")
                .font(.system(size: 12, weight: .semibold))
                .labelStyle(.titleAndIcon)
                .padding(.horizontal, 11)
                .frame(height: 28)
                .liquidGlass(in: Capsule())
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .keyboardShortcut("e", modifiers: [.command])
        .help("Annotate")
        .accessibilityHint(Text("Open annotation editor"))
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
                template: screenshotFilenameTemplate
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
                        template: template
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

    private func performUpload() async {
        guard let coord = shareCoordinator else { return }
        guard uploadAttemptGate.begin() else { return }
        visualState = .uploading
        defer { uploadAttemptGate.finish() }

        let image = captureImage  // capture into local for the detached closure
        let output = screenshotOutput

        // Encode + write off main actor — large images block UI for hundreds of ms otherwise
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
            // Encode/write failed — show as failure
            visualState = .failed(.unknown("Failed to encode capture for upload"))
            return
        }
        defer { try? FileManager.default.removeItem(at: tempURL) }

        do {
            let cloudURL = try await coord.upload(file: tempURL, contentType: output.format.mimeType)
            onUploadSucceeded?(cloudURL.absoluteString)
            visualState = .succeeded
            try? await Task.sleep(for: .seconds(3))
            if case .succeeded = visualState {
                visualState = .idle
            }
        } catch let err as ShareError {
            visualState = .failed(err)
        } catch {
            visualState = .failed(.unknown(error.localizedDescription))
        }
    }

    private func startAutoUploadIfNeeded() {
        guard autoUpload, !didStartAutoUpload, shareCoordinator != nil else { return }
        didStartAutoUpload = true
        Task { await performUpload() }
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
}

// MARK: - Failure toast

private struct FailureToast: View {
    let error: ShareError
    let onRetry: () -> Void
    let onDismiss: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.red)
            Text(message)
                .font(.system(size: 12))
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
        .padding(.vertical, 6)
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
        case .unknown(let detail):
            return String(localized: "Upload failed: \(detail)")
        }
    }
}
