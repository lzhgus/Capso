// App/Sources/QuickAccess/QuickAccessWindow.swift
import AppKit
import Observation
import SwiftUI
import CaptureKit
import SharedKit
import ShareKit

@MainActor
@Observable
final class QuickAccessPreferredFileState {
    var url: URL?
    var isAutoSavePending: Bool
    var canShowInFinder: Bool = false
    var dragPreparationRequestCount: UInt64 = 0
    var uploadRequestCount: UInt64 = 0

    init(url: URL?, isAutoSavePending: Bool) {
        self.url = url
        self.isAutoSavePending = isAutoSavePending
    }
}

@MainActor
final class QuickAccessWindow: CaptureResultPanel, NSMenuDelegate {
    var onSaveAs: (() -> Void)?
    var onAnnotate: (() -> Void)?
    var onOCR: (() -> Void)?
    var onTranslate: (() -> Void)?
    var onPin: (() -> Void)?
    var onPreview: (() -> Void)?
    var canShowInFinder: () -> Bool = { true } {
        didSet { syncShowInFinderAvailability() }
    }
    var onShowInFinder: (() -> Void)? {
        didSet { syncShowInFinderAvailability() }
    }
    var onDismissedUnused: (() -> Void)?

    let delivery = CaptureDelivery()
    private let preferredFileState: QuickAccessPreferredFileState
    private let sharingAvailable: Bool
    private let targetLanguageDisplay: String?

    var preferredFileURL: URL? {
        get { preferredFileState.url }
        set {
            preferredFileState.url = newValue
            syncShowInFinderAvailability()
        }
    }

    func triggerUpload() {
        guard sharingAvailable else { return }
        preferredFileState.uploadRequestCount &+= 1
    }

    func finishAutoSave(url: URL?, failureReason: String?) {
        preferredFileState.isAutoSavePending = false
        guard !isClosing else { return }
        if let url {
            preferredFileURL = url
            delivery.finish(showSuccess: false)
            resumeAutoDismiss()
        } else {
            delivery.fail(failureReason)
            preferredFileState.dragPreparationRequestCount &+= 1
        }
    }

    /// Preserve the full frame, including subtitles. Crop only extreme aspect
    /// ratios that would otherwise produce an unreadable strip.
    nonisolated static func makeThumbnail(
        from image: CGImage,
        displayScale: CGFloat,
        cardSize: QuickAccessCardSize = .default,
        interpolationQuality: CGInterpolationQuality = .high
    ) -> CGImage {
        let clampedScale = max(2, displayScale)
        let imageWidth = CGFloat(image.width)
        let imageHeight = CGFloat(image.height)
        guard imageWidth > 0, imageHeight > 0 else { return image }

        let media = cardSize.thumbnailSize
        let fit = min(media.width / imageWidth, media.height / imageHeight)
        let thumbnail: CGImage
        if min(imageWidth, imageHeight) * fit < 32 {
            let width = min(imageWidth, imageHeight * media.width / media.height)
            let height = min(imageHeight, imageWidth * media.height / media.width)
            thumbnail = image.cropping(to: CGRect(
                x: (imageWidth - width) / 2, y: (imageHeight - height) / 2, width: width, height: height
            )) ?? image
        } else {
            thumbnail = image
        }

        let maxWidth = Int(media.width * clampedScale)
        let maxHeight = Int(media.height * clampedScale)
        return ImageUtilities.scaled(
            thumbnail,
            maxWidth: maxWidth,
            maxHeight: maxHeight,
            interpolationQuality: interpolationQuality
        ) ?? thumbnail
    }

    init(
        result: CaptureResult,
        settings: AppSettings,
        stackCardSize: QuickAccessCardSize? = nil,
        screen: NSScreen?,
        shareCoordinator: ShareCoordinator?,
        autoUpload: Bool,
        precomputedThumbnail: CGImage? = nil,
        preferredFileURL: URL? = nil,
        isAutoSavePending: Bool = false,
        dragFileStore: QuickAccessDragFileStore = .shared
    ) {
        let resolvedCardSize = stackCardSize ?? settings.quickAccessCardSize
        self.sharingAvailable = shareCoordinator != nil
        self.targetLanguageDisplay = Self.targetLanguageDisplay(settings: settings)
        self.preferredFileState = QuickAccessPreferredFileState(
            url: preferredFileURL,
            isAutoSavePending: isAutoSavePending
        )
        super.init(settings: settings, screen: screen, allowsAutoDismiss: true, cardSize: resolvedCardSize)
        let displayScale = max(2, targetScreen.backingScaleFactor)
        let thumbnail = precomputedThumbnail ?? Self.makeThumbnail(
            from: result.image,
            displayScale: displayScale,
            cardSize: resolvedCardSize,
            interpolationQuality: .low
        )
        let nsImage = NSImage(cgImage: thumbnail, size: NSSize(
            width: thumbnail.width,
            height: thumbnail.height
        ))

        let dimensions = "\(result.image.width) × \(result.image.height) px"

        let view = QuickAccessView(
            cardSize: resolvedCardSize,
            thumbnail: nsImage,
            captureImage: result.image,
            pixelScale: result.pixelScale,
            dimensions: dimensions,
            capturedAt: result.timestamp,
            sourceAppName: result.appName,
            sourceWindowTitle: result.windowName,
            screenshotOutput: settings.screenshotOutputOptions,
            screenshotFilenameTemplate: settings.screenshotFilenameTemplate,
            targetLanguageDisplay: targetLanguageDisplay,
            shareCoordinator: shareCoordinator,
            autoUpload: autoUpload,
            onCopy:      { [weak self] in self?.onCopy?() },
            onSave:      { [weak self] in self?.onSave?() },
            onSaveAs:    { [weak self] in self?.onSaveAs?() },
            onAnnotate:  { [weak self] in self?.onAnnotate?() },
            onOCR:       { [weak self] in self?.onOCR?() },
            onTranslate: { [weak self] in self?.onTranslate?() },
            onPin:       { [weak self] in self?.onPin?() },
            onPreview:   { [weak self] in self?.onPreview?() },
            onShowInFinder: { [weak self] in self?.onShowInFinder?() },
            onDragStarted: { [weak self] in self?.hideDuringExternalDrag() },
            onDragEnded:   { [weak self] dropped in self?.finishExternalDrag(dropped: dropped) },
            onHoverChanged: { [weak self] hovering in self?.hoverChanged(hovering) },
            onUploadAutoDismissHoldChanged: { [weak self] held in
                self?.setUploadAutoDismissHeld(held)
            },
            onClose:     { [weak self] in self?.onClose?() },
            dragFileStore: dragFileStore,
            preferredFileState: preferredFileState,
            preferredFileURLProvider: { [preferredFileState] in preferredFileState.url },
            isAutoSavePendingProvider: { [preferredFileState] in preferredFileState.isAutoSavePending },
            delivery: delivery,
            page: page,
            onFailureDismissed: { [weak self] in self?.resumeAutoDismiss() }
        )

        if isAutoSavePending {
            delivery.begin(.save)
            suspendAutoDismiss()
        }
        host(view)
        let menu = NSMenu()
        menu.delegate = self
        contentView?.menu = menu
        rebuildContextMenu()
    }

    private func syncShowInFinderAvailability() {
        preferredFileState.canShowInFinder = onShowInFinder != nil && canShowInFinder()
        rebuildContextMenu()
    }

    private func rebuildContextMenu() {
        guard let menu = contentView?.menu else { return }
        let canReveal = onShowInFinder != nil && canShowInFinder()
        preferredFileState.canShowInFinder = canReveal
        let sections = QuickAccessMenuAction.contextMenuSections(
            sharingAvailable: sharingAvailable,
            canShowInFinder: canReveal
        )

        menu.removeAllItems()
        for (sectionIndex, section) in sections.enumerated() {
            if sectionIndex > 0 {
                menu.addItem(.separator())
            }
            for action in section {
                let item = NSMenuItem(
                    title: action.title(targetLanguageDisplay: targetLanguageDisplay, includeTargetLanguage: false),
                    action: selector(for: action),
                    keyEquivalent: action.keyEquivalent
                )
                item.keyEquivalentModifierMask = action.nsModifiers
                item.image = NSImage(systemSymbolName: action.symbol, accessibilityDescription: nil)
                item.target = self
                menu.addItem(item)
            }
        }
    }

    private func selector(for action: QuickAccessMenuAction) -> Selector {
        switch action {
        case .copy: #selector(menuCopy)
        case .save: #selector(menuSave)
        case .saveAs: #selector(menuSaveAs)
        case .upload: #selector(menuUpload)
        case .annotate: #selector(menuAnnotate)
        case .ocr: #selector(menuOCR)
        case .translate: #selector(menuTranslate)
        case .pin: #selector(menuPin)
        case .showInFinder: #selector(menuShowInFinder)
        case .close: #selector(menuClose)
        }
    }

    @objc private func menuCopy() { onCopy?() }
    @objc private func menuSave() { onSave?() }
    @objc private func menuSaveAs() { onSaveAs?() }
    @objc private func menuUpload() { triggerUpload() }
    @objc private func menuAnnotate() { onAnnotate?() }
    @objc private func menuOCR() { onOCR?() }
    @objc private func menuTranslate() { onTranslate?() }
    @objc private func menuPin() { onPin?() }
    @objc private func menuShowInFinder() { onShowInFinder?() }
    @objc private func menuClose() { onClose?() }

    func menuNeedsUpdate(_ menu: NSMenu) {
        rebuildContextMenu()
    }

    func menuWillOpen(_ menu: NSMenu) {
        isContextMenuOpen = true
        stopAutoDismissTimer()
    }

    func menuDidClose(_ menu: NSMenu) {
        isContextMenuOpen = false
        refreshAutoDismissAfterInteraction()
    }

    private static func targetLanguageDisplay(settings: AppSettings) -> String? {
        let target = settings.translationTargetLanguage
        return Locale.current.localizedString(forIdentifier: target) ?? target
    }
}
