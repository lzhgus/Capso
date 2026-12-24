import AppKit
import SharedKit

@MainActor
final class RecordingPreviewWindow: CaptureResultPanel {
    var onEdit: (() -> Void)?
    var onUpload: (() -> Void)?
    var onSaveAs: (() -> Void)?
    var onDiscard: (() -> Void)?
    let state: RecordingPreviewState

    init(
        thumbnail: NSImage?,
        videoURL: URL? = nil,
        duration: String,
        fileSize: String,
        state: RecordingPreviewState,
        settings: AppSettings,
        screen: NSScreen? = nil,
        supportsUpload: Bool = false
    ) {
        self.state = state
        super.init(
            settings: settings,
            screen: screen,
            allowsAutoDismiss: false,
            cardSize: settings.quickAccessCardSize
        )
        onClose = { [weak self] in self?.requestClose() }
        host(RecordingPreviewView(
            cardSize: settings.quickAccessCardSize,
            thumbnail: thumbnail,
            videoURL: videoURL,
            duration: duration,
            fileSize: fileSize,
            state: state,
            onCopy: { [weak self] in self?.onCopy?() },
            onSave: { [weak self] in self?.onSave?() },
            onEdit: { [weak self] in self?.onEdit?() },
            onUpload: supportsUpload ? { [weak self] in self?.onUpload?() } : nil,
            onClose: { [weak self] in self?.requestClose() },
            onDiscard: { [weak self] in self?.onDiscard?() },
            page: page,
            onSaveAs: { [weak self] in self?.onSaveAs?() }
        ))
    }

    func requestClose() {
        guard !isClosing, !state.isSaving, !state.isUploading else { return }
        state.stopPlayback()
        state.isConfirmingDiscard = true
    }

    override func performClose(_ sender: Any?) {
        requestClose()
    }

    override func moveOffPage(on screen: NSScreen) {
        state.stopPlayback()
        super.moveOffPage(on: screen)
    }

    override func close() {
        state.stopPlayback()
        super.close()
    }
}
