import AppKit
import SharedKit

@MainActor
final class RecordingPreviewWindow: CaptureResultPanel, NSMenuDelegate {
    var onEdit: (() -> Void)?
    var onUpload: (() -> Void)?
    var onSaveAs: (() -> Void)?
    var onDiscard: (() -> Void)?
    let state: RecordingPreviewState
    private let supportsUpload: Bool

    override var canDismissBySwipe: Bool {
        !state.isSaving && !state.isUploading
    }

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
        self.supportsUpload = supportsUpload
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
        let menu = NSMenu()
        menu.autoenablesItems = false
        menu.delegate = self
        contentView?.menu = menu
        rebuildContextMenu()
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

    func menuNeedsUpdate(_ menu: NSMenu) {
        rebuildContextMenu()
    }

    func menuWillOpen(_ menu: NSMenu) {
        isContextMenuOpen = true
    }

    func menuDidClose(_ menu: NSMenu) {
        isContextMenuOpen = false
    }

    private func rebuildContextMenu() {
        guard let menu = contentView?.menu else { return }
        menu.removeAllItems()

        let busy = state.isSaving || state.isConfirmingDiscard
        let uploading = state.isUploading

        let copyItem = makeMenuItem(
            title: String(localized: "Copy"),
            symbol: "doc.on.doc",
            action: #selector(menuCopy),
            keyEquivalent: "c",
            modifiers: [.command],
            enabled: !busy
        )
        let saveItem = makeMenuItem(
            title: String(localized: "Save"),
            symbol: "square.and.arrow.down",
            action: #selector(menuSave),
            keyEquivalent: "s",
            modifiers: [.command],
            enabled: !state.isSaving && !uploading
        )
        let saveAsItem = makeMenuItem(
            title: String(localized: "Save As…"),
            symbol: "square.and.arrow.down.on.square",
            action: #selector(menuSaveAs),
            keyEquivalent: "s",
            modifiers: [.command, .shift],
            enabled: !state.isSaving && !uploading
        )
        menu.addItem(copyItem)
        menu.addItem(saveItem)
        menu.addItem(saveAsItem)

        if supportsUpload {
            let canUpload = !busy && !uploading && state.uploadState != .succeeded
            menu.addItem(makeMenuItem(
                title: String(localized: "Upload to Cloud"),
                symbol: "icloud.and.arrow.up",
                action: #selector(menuUpload),
                keyEquivalent: "u",
                modifiers: [.command],
                enabled: canUpload
            ))
        }

        menu.addItem(.separator())
        menu.addItem(makeMenuItem(
            title: String(localized: "Edit"),
            symbol: "pencil.tip.crop.circle",
            action: #selector(menuEdit),
            keyEquivalent: "e",
            modifiers: [.command],
            enabled: !busy && !uploading
        ))

        menu.addItem(.separator())
        menu.addItem(makeMenuItem(
            title: String(localized: "Close"),
            symbol: "xmark",
            action: #selector(menuClose),
            keyEquivalent: "",
            modifiers: [],
            enabled: !busy && !uploading
        ))
    }

    private func makeMenuItem(
        title: String,
        symbol: String,
        action: Selector,
        keyEquivalent: String,
        modifiers: NSEvent.ModifierFlags,
        enabled: Bool
    ) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: keyEquivalent)
        item.keyEquivalentModifierMask = modifiers
        item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
        item.target = self
        item.isEnabled = enabled
        return item
    }

    @objc private func menuCopy() { onCopy?() }
    @objc private func menuSave() {
        guard !state.isUploading else { return }
        onSave?()
    }
    @objc private func menuSaveAs() {
        guard !state.isUploading else { return }
        onSaveAs?()
    }
    @objc private func menuUpload() {
        guard !state.isUploading, state.uploadState != .succeeded else { return }
        onUpload?()
    }
    @objc private func menuEdit() {
        guard !state.isUploading else { return }
        onEdit?()
    }
    @objc private func menuClose() { requestClose() }
}
