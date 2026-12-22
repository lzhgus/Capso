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
    var dragPreparationRequestCount: UInt64 = 0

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
    var canShowInFinder: () -> Bool = { true }
    var onShowInFinder: (() -> Void)? {
        didSet { updateShowInFinderMenuVisibility() }
    }
    var onDismissedUnused: (() -> Void)?

    let delivery = CaptureDelivery()
    private let preferredFileState: QuickAccessPreferredFileState
    private var showInFinderMenuItem: NSMenuItem?
    private var showInFinderSeparator: NSMenuItem?
    private var closeMenuItem: NSMenuItem?
    private var isShowingFinderMenuItem = false

    var preferredFileURL: URL? {
        get { preferredFileState.url }
        set { preferredFileState.url = newValue }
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
        if interpolationQuality == .high || interpolationQuality == .medium,
           let fast = twoStageCGThumbnail(
               thumbnail,
               maxWidth: maxWidth,
               maxHeight: maxHeight,
               finalQuality: interpolationQuality
           ) {
            return fast
        }
        return ImageUtilities.scaled(
            thumbnail,
            maxWidth: maxWidth,
            maxHeight: maxHeight,
            interpolationQuality: interpolationQuality
        ) ?? thumbnail
    }

    /// Fast 2-stage CoreGraphics downsampler for large high-quality thumbnail
    /// reductions (e.g. 5K 5120×2880 → 536×284): stage 1 uses strided `.low`
    /// decimation to 2× target size (avoiding the massive 10× Lanczos tap footprint
    /// over 15M pixels), and stage 2 applies `.high` Lanczos resampling across the
    /// tiny 2× intermediate to produce a crisp, anti-aliased thumbnail.
    private nonisolated static func twoStageCGThumbnail(
        _ cgImage: CGImage,
        maxWidth: Int,
        maxHeight: Int,
        finalQuality: CGInterpolationQuality
    ) -> CGImage? {
        guard maxWidth > 0, maxHeight > 0 else { return nil }
        let srcW = cgImage.width
        let srcH = cgImage.height
        guard srcW > 0, srcH > 0 else { return nil }

        let widthRatio = Double(maxWidth) / Double(srcW)
        let heightRatio = Double(maxHeight) / Double(srcH)
        let scale = min(widthRatio, heightRatio, 1.0)
        guard scale < 1 else { return cgImage }

        // Only use 2-stage when downsampling by > 3.5x; smaller reductions are already fast in 1 pass.
        guard (1.0 / scale) > 3.5 else { return nil }

        let newWidth = max(1, Int(Double(srcW) * scale))
        let newHeight = max(1, Int(Double(srcH) * scale))
        let midMaxWidth = min(srcW, maxWidth * 2)
        let midMaxHeight = min(srcH, maxHeight * 2)

        guard let intermediate = ImageUtilities.scaled(
            cgImage,
            maxWidth: midMaxWidth,
            maxHeight: midMaxHeight,
            interpolationQuality: .low
        ) else {
            return nil
        }

        // Draw stage 2 directly to exact (newWidth, newHeight) so rounding always
        // matches single-pass ImageUtilities.scaled pixel-for-pixel.
        let colorSpace = intermediate.colorSpace ?? CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: newWidth,
            height: newHeight,
            bitsPerComponent: intermediate.bitsPerComponent,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: intermediate.bitmapInfo.rawValue
        ) ?? CGContext(
            data: nil,
            width: newWidth,
            height: newHeight,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        ) else {
            return nil
        }
        ctx.interpolationQuality = finalQuality
        ctx.draw(intermediate, in: CGRect(x: 0, y: 0, width: newWidth, height: newHeight))
        return ctx.makeImage()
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
        self.preferredFileState = QuickAccessPreferredFileState(
            url: preferredFileURL,
            isAutoSavePending: isAutoSavePending
        )
        super.init(settings: settings, screen: screen, allowsAutoDismiss: true, cardSize: resolvedCardSize)
        // Prefer a background-generated thumbnail so init never blocks the main
        // thread with full-resolution `.high` downsampling. When callers omit a
        // precomputed thumbnail (e.g. direct construction in tests), fall back
        // to lightweight low-interpolation downsampling.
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
        let targetDisplay = Self.targetLanguageDisplay(settings: settings)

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
            targetLanguageDisplay: targetDisplay,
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
            onDragStarted: { [weak self] in self?.hideDuringExternalDrag() },
            onDragEnded:   { [weak self] dropped in self?.finishExternalDrag(dropped: dropped) },
            onHoverChanged: { [weak self] hovering in self?.hoverChanged(hovering) },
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

    private func rebuildContextMenu() {
        guard let menu = contentView?.menu else { return }
        if closeMenuItem != nil {
            updateShowInFinderMenuVisibility()
            return
        }
        menu.removeAllItems()
        func add(_ title: String, _ action: Selector) -> NSMenuItem {
            let item = menu.addItem(withTitle: title, action: action, keyEquivalent: "")
            item.target = self
            return item
        }

        _ = add(String(localized: "Copy"), #selector(menuCopy))
        _ = add(String(localized: "Save"), #selector(menuSave))
        _ = add(String(localized: "Save As…"), #selector(menuSaveAs))
        menu.addItem(.separator())
        _ = add(String(localized: "Annotate"), #selector(menuAnnotate))
        _ = add(String(localized: "Extract Text"), #selector(menuOCR))
        _ = add(String(localized: "Translate"), #selector(menuTranslate))
        _ = add(String(localized: "Pin to Screen"), #selector(menuPin))
        menu.addItem(.separator())

        let finderItem = NSMenuItem(title: String(localized: "Show in Finder"), action: #selector(menuShowInFinder), keyEquivalent: "")
        finderItem.target = self
        self.showInFinderMenuItem = finderItem
        self.showInFinderSeparator = NSMenuItem.separator()
        self.isShowingFinderMenuItem = false

        self.closeMenuItem = add(String(localized: "Close"), #selector(menuClose))
        updateShowInFinderMenuVisibility()
    }

    private func updateShowInFinderMenuVisibility() {
        guard let menu = contentView?.menu,
              let finderItem = showInFinderMenuItem,
              let finderSep = showInFinderSeparator,
              let closeItem = closeMenuItem else { return }
        let shouldShow = onShowInFinder != nil && canShowInFinder()
        guard shouldShow != isShowingFinderMenuItem else { return }
        if shouldShow {
            let closeIndex = menu.index(of: closeItem)
            guard closeIndex >= 0 else { return }
            menu.insertItem(finderItem, at: closeIndex)
            menu.insertItem(finderSep, at: closeIndex + 1)
        } else {
            if finderItem.menu === menu { menu.removeItem(finderItem) }
            if finderSep.menu === menu { menu.removeItem(finderSep) }
        }
        isShowingFinderMenuItem = shouldShow
    }

    @objc private func menuCopy() { onCopy?() }
    @objc private func menuSave() { onSave?() }
    @objc private func menuSaveAs() { onSaveAs?() }
    @objc private func menuAnnotate() { onAnnotate?() }
    @objc private func menuOCR() { onOCR?() }
    @objc private func menuTranslate() { onTranslate?() }
    @objc private func menuPin() { onPin?() }
    @objc private func menuShowInFinder() { onShowInFinder?() }
    @objc private func menuClose() { onClose?() }

    func menuNeedsUpdate(_ menu: NSMenu) {
        updateShowInFinderMenuVisibility()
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
