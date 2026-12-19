import AppKit
import AVFoundation
import Observation
import SwiftUI

/// Reactive state for the recording preview window. The coordinator
/// flips `isSaving = true` when Save is clicked and feeds `saveProgress`
/// from the export pipeline. Also manages inline AVPlayer playback when
/// the user clicks the preview thumbnail.
@MainActor
@Observable
final class RecordingPreviewState {
    var isSaving: Bool = false
    var saveProgress: Double = 0
    var progressLabel: String = String(localized: "Saving…")
    var isPlaying: Bool = false
    private(set) var player: AVPlayer?

    @ObservationIgnored nonisolated(unsafe) private var playbackEndObserver: NSObjectProtocol?
    @ObservationIgnored private var loadedURL: URL?

    deinit {
        if let observer = playbackEndObserver {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    func togglePlayback(url: URL?) {
        guard !isSaving, let url else { return }

        if isPlaying {
            player?.pause()
            isPlaying = false
            return
        }

        if player == nil || loadedURL != url {
            stopPlayback()
            let item = AVPlayerItem(url: url)
            let newPlayer = AVPlayer(playerItem: item)
            player = newPlayer
            loadedURL = url
            playbackEndObserver = NotificationCenter.default.addObserver(
                forName: .AVPlayerItemDidPlayToEndTime,
                object: item,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.player?.seek(to: .zero)
                    self.isPlaying = false
                }
            }
        }

        player?.play()
        isPlaying = true
    }

    func stopPlayback() {
        player?.pause()
        isPlaying = false
        if let observer = playbackEndObserver {
            NotificationCenter.default.removeObserver(observer)
            playbackEndObserver = nil
        }
        player = nil
        loadedURL = nil
    }
}

struct RecordingPreviewView: View {
    let thumbnail: NSImage?
    let videoURL: URL?
    let duration: String
    let fileSize: String
    let state: RecordingPreviewState
    let onCopy: () -> Void
    let onSave: () -> Void
    let onEdit: (() -> Void)?
    let onClose: () -> Void

    @State private var isHoveringMedia = false

    init(
        thumbnail: NSImage?,
        videoURL: URL? = nil,
        duration: String,
        fileSize: String,
        state: RecordingPreviewState,
        onCopy: @escaping () -> Void,
        onSave: @escaping () -> Void,
        onEdit: (() -> Void)? = nil,
        onClose: @escaping () -> Void
    ) {
        self.thumbnail = thumbnail
        self.videoURL = videoURL
        self.duration = duration
        self.fileSize = fileSize
        self.state = state
        self.onCopy = onCopy
        self.onSave = onSave
        self.onEdit = onEdit
        self.onClose = onClose
    }

    var body: some View {
        HStack(spacing: 0) {
            ZStack(alignment: .bottomLeading) {
                mediaPreview
                    .frame(maxWidth: 200, maxHeight: 120)

                if videoURL != nil && (!state.isPlaying || isHoveringMedia) {
                    ZStack {
                        Circle()
                            .fill(.black.opacity(0.58))
                            .frame(width: 34, height: 34)
                        Image(systemName: state.isPlaying ? "pause.fill" : "play.fill")
                            .font(.system(size: 13, weight: .bold))
                            .foregroundStyle(.white)
                            .offset(x: state.isPlaying ? 0 : 1)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .allowsHitTesting(false)
                }

                HStack(spacing: 6) {
                    HStack(spacing: 3) {
                        Image(systemName: "record.circle.fill")
                            .font(.system(size: 8))
                            .foregroundStyle(.red)
                        Text(duration)
                    }
                    Text(fileSize)
                }
                .font(.system(size: 10, weight: .medium, design: .monospaced))
                .foregroundStyle(.white)
                .padding(.horizontal, 6)
                .padding(.vertical, 3)
                .background(.black.opacity(0.6))
                .clipShape(RoundedRectangle(cornerRadius: 4))
                .padding(6)
                .allowsHitTesting(false)
            }
            .clipShape(RoundedRectangle(cornerRadius: 6))
            .contentShape(RoundedRectangle(cornerRadius: 6))
            .onHover { isHoveringMedia = $0 }
            .onTapGesture {
                state.togglePlayback(url: videoURL)
            }
            .help(videoURL != nil ? (state.isPlaying ? "Click to pause" : "Click to play") : "")
            .padding(8)

            // Right column: either action buttons (idle) or a progress
            // indicator (saving). We never display both at once so the user
            // can't accidentally double-click Save mid-export and end up
            // with two output files.
            Group {
                if state.isSaving {
                    savingOverlay
                } else {
                    VStack(spacing: 5) {
                        if let onEdit {
                            quickActionButton("Edit", systemImage: "slider.horizontal.3", action: onEdit)
                        }
                        quickActionButton("Copy", systemImage: "doc.on.doc", action: onCopy)
                        quickActionButton("Save", systemImage: "square.and.arrow.down", action: onSave)
                    }
                }
            }
            .frame(width: 90)
            .padding(.trailing, 8)
            .padding(.vertical, 8)

            // Close button hidden during save — closing mid-export would
            // orphan the temp file with no UI to retry from.
            if !state.isSaving {
                Button(action: onClose) {
                    Image(systemName: "xmark")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .padding(.trailing, 6)
                .padding(.top, 6)
                .frame(maxHeight: .infinity, alignment: .top)
            }
        }
        .background(.ultraThinMaterial)
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .shadow(color: .black.opacity(0.3), radius: 8, y: 4)
    }

    @ViewBuilder
    private var mediaPreview: some View {
        ZStack {
            if let thumb = thumbnail {
                Image(nsImage: thumb)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
            } else {
                Rectangle()
                    .fill(Color.black.opacity(0.3))
                    .frame(width: 160, height: 100)
                    .overlay(
                        Image(systemName: "video.fill")
                            .font(.system(size: 24))
                            .foregroundStyle(.white.opacity(0.5))
                    )
            }

            if let player = state.player {
                InlinePreviewPlayerView(player: player)
            }
        }
    }

    @ViewBuilder
    private var savingOverlay: some View {
        VStack(spacing: 6) {
            ProgressView(value: state.saveProgress)
                .progressViewStyle(.linear)
                .controlSize(.small)
                .tint(.accentColor)
            Text("\(state.progressLabel) \(Int(state.saveProgress * 100))%")
                .font(.system(size: 11, weight: .medium, design: .monospaced))
                .foregroundStyle(.secondary)
                .monospacedDigit()
        }
    }

    private func quickActionButton(_ title: LocalizedStringKey, systemImage: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: systemImage)
                .font(.system(size: 12))
                .frame(maxWidth: .infinity)
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
    }
}

private struct InlinePreviewPlayerView: NSViewRepresentable {
    let player: AVPlayer

    func makeNSView(context: Context) -> PreviewPlayerLayerHostView {
        let view = PreviewPlayerLayerHostView()
        view.playerLayer.player = player
        return view
    }

    func updateNSView(_ nsView: PreviewPlayerLayerHostView, context: Context) {
        if nsView.playerLayer.player !== player {
            nsView.playerLayer.player = player
        }
    }
}

private final class PreviewPlayerLayerHostView: NSView {
    let playerLayer = AVPlayerLayer()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        playerLayer.videoGravity = .resizeAspect
        layer?.addSublayer(playerLayer)
    }

    required init?(coder: NSCoder) { fatalError() }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        playerLayer.frame = bounds
        CATransaction.commit()
    }
}
