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
final class QuickAccessWindow: CaptureResultPanel {
    var onSaveAs: (() -> Void)?
    var onAnnotate: (() -> Void)?
    var onOCR: (() -> Void)?
    var onTranslate: (() -> Void)?
    var onPin: (() -> Void)?
    var onPreview: (() -> Void)?
    var onDismissedUnused: (() -> Void)?

    let delivery = CaptureDelivery()
    private let preferredFileState: QuickAccessPreferredFileState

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
        interpolationQuality: CGInterpolationQuality = .high
    ) -> CGImage {
        let clampedScale = max(2, displayScale)
        let imageWidth = CGFloat(image.width)
        let imageHeight = CGFloat(image.height)
        guard imageWidth > 0, imageHeight > 0 else { return image }

        let media = CaptureResultMetrics.mediaSize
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

        let maxWidth = Int(CaptureResultMetrics.mediaSize.width * clampedScale)
        let maxHeight = Int(CaptureResultMetrics.mediaSize.height * clampedScale)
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
        screen: NSScreen?,
        shareCoordinator: ShareCoordinator?,
        autoUpload: Bool,
        precomputedThumbnail: CGImage? = nil,
        preferredFileURL: URL? = nil,
        isAutoSavePending: Bool = false,
        dragFileStore: QuickAccessDragFileStore = .shared
    ) {
        self.preferredFileState = QuickAccessPreferredFileState(
            url: preferredFileURL,
            isAutoSavePending: isAutoSavePending
        )
        super.init(settings: settings, screen: screen, allowsAutoDismiss: true)
        // Prefer a background-generated thumbnail so init never blocks the main
        // thread with full-resolution `.high` downsampling. When callers omit a
        // precomputed thumbnail (e.g. direct construction in tests), fall back
        // to lightweight low-interpolation downsampling.
        let displayScale = max(2, targetScreen.backingScaleFactor)
        let thumbnail = precomputedThumbnail ?? Self.makeThumbnail(
            from: result.image,
            displayScale: displayScale,
            interpolationQuality: .low
        )
        let nsImage = NSImage(cgImage: thumbnail, size: NSSize(
            width: thumbnail.width,
            height: thumbnail.height
        ))

        let dimensions = "\(result.image.width) × \(result.image.height) px"
        let targetDisplay = Self.targetLanguageDisplay(settings: settings)

        let view = QuickAccessView(
            thumbnail: nsImage,
            captureImage: result.image,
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
    }

    private static func targetLanguageDisplay(settings: AppSettings) -> String? {
        let target = settings.translationTargetLanguage
        return Locale.current.localizedString(forIdentifier: target) ?? target
    }
}
