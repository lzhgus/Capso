import SwiftUI
import Observation

/// Reactive state for the recording preview window.
@MainActor
@Observable
final class RecordingPreviewState {
    /// Set once `recordingAutoSave` has written the recording to the export
    /// folder; drag uses this file.
    var savedURL: URL?
    var autoSaveFailed: Bool = false
    private(set) var wasEvicted = false

    func markEvicted() {
        wasEvicted = true
    }
    /// Pointer over the card; shows the close button.
    var isHovering: Bool = false
}

struct RecordingPreviewView: View {
    let thumbnail: NSImage?
    let duration: String
    let state: RecordingPreviewState
    let onClose: () -> Void
    /// File handed to drag-and-drop: the auto-saved export when available,
    /// otherwise the temp capture.
    var dragFileURL: () -> URL? = { nil }
    /// Called with `true` when the recording was dropped into another app.
    var onDragEnded: (Bool) -> Void = { _ in }

    /// Same card as a screenshot: the frame itself, rounded, on a shadow.
    static let thumbnailSize = CGSize(width: 268, height: 142)
    private static let cornerRadius: CGFloat = 12

    private var shape: RoundedRectangle {
        RoundedRectangle(cornerRadius: Self.cornerRadius, style: .continuous)
    }

    var body: some View {
        thumbnailView
            .frame(width: Self.thumbnailSize.width, height: Self.thumbnailSize.height)
            .clipShape(shape)
            .overlay(shape.stroke(Color.primary.opacity(0.14), lineWidth: 0.5))
            .contentShape(shape)
            // Drag anywhere on the card to drop the recording file into
            // another app (chat, Finder, mail).
            .overlay {
                QuickAccessDragSourceView(
                    thumbnail: dragThumbnail,
                    dragImageSize: Self.thumbnailSize,
                    fileURLProvider: dragFileURL,
                    onDragStarted: {},
                    onDragEnded: onDragEnded
                )
                .help("Drag to drop the recording into another app")
            }
            .shadow(color: .black.opacity(0.28), radius: 7, y: 3)
            .overlay(alignment: .bottomLeading) {
                durationBadge.padding(7)
            }
            .overlay(alignment: .topTrailing) {
                if state.isHovering {
                    GlassCloseButton(action: onClose)
                        .padding(7)
                        .transition(.opacity)
                }
            }
            .animation(.easeOut(duration: 0.2), value: state.isHovering)
            .padding(.horizontal, 10)
            .padding(.vertical, 12)
    }

    @ViewBuilder
    private var thumbnailView: some View {
        if let thumb = thumbnail {
            Image(nsImage: thumb)
                .resizable()
                .aspectRatio(contentMode: .fill)
                .background(Color.black.opacity(0.12))
        } else {
            Rectangle()
                .fill(Color.black.opacity(0.3))
                .overlay(
                    Image(systemName: "video.fill")
                        .font(.system(size: 24))
                        .foregroundStyle(.white.opacity(0.5))
                )
        }
    }

    private var durationBadge: some View {
        HStack(spacing: 4) {
            Circle()
                .fill(.red)
                .frame(width: 6, height: 6)
            Text(duration)
                .monospacedDigit()
        }
        .font(.system(size: 11, weight: .semibold))
        .padding(.horizontal, 9)
        .frame(height: 22)
        .liquidGlass(in: Capsule())
        .allowsHitTesting(false)
        .accessibilityLabel(Text(duration))
    }

    private var dragThumbnail: NSImage {
        thumbnail
            ?? NSImage(systemSymbolName: "video.fill", accessibilityDescription: nil)
            ?? NSImage(size: Self.thumbnailSize)
    }
}
