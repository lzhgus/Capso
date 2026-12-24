import AppKit
import CaptureKit
import SharedKit

/// Shared frozen-desktop area selector used by `OCRCoordinator` and
/// `TranslationCoordinator` so open menus/popovers remain intact during selection
/// and Quick Access cards are excluded before display capture.
@MainActor
final class FrozenAreaSelector {
    private var freezeWindows: [NSWindow] = []
    private var overlayWindows: [CaptureOverlayWindow] = []
    private var captureTask: Task<Void, Never>?
    private var generation: UInt64 = 0
    private weak var lastCaptureCoordinator: CaptureCoordinator?

    /// Optional test seam overriding display freeze capture.
    var captureFrozenScreensForTesting: (@MainActor () async -> [(NSScreen, CGImage)])?

    /// Captures all displays via `captureCoordinator` inside `withQuickAccessHidden`,
    /// presents frozen backdrops + `CaptureOverlayWindow`s with magnifier context,
    /// and invokes `onSelected(croppedImage, screenLocalRect, screen)` when an area
    /// is confirmed, or `onCancelled()` on Escape/cancel.
    ///
    /// If frozen display capture returns empty, falls back cleanly to live
    /// `CaptureOverlayWindow` selection with `croppedImage == nil`.
    func start(
        settings: AppSettings,
        captureCoordinator: CaptureCoordinator,
        onSelected: @escaping @MainActor (CGImage?, CGRect, NSScreen) -> Void,
        onCancelled: @escaping @MainActor () -> Void
    ) {
        dismiss()
        lastCaptureCoordinator = captureCoordinator
        generation &+= 1
        let currentGen = generation
        captureTask = Task { @MainActor [weak self, weak captureCoordinator] in
            guard let self else { return }
            guard let captureCoordinator else {
                self.captureTask = nil
                if self.generation == currentGen {
                    onCancelled()
                }
                return
            }
            await captureCoordinator.withQuickAccessHidden {
                guard !Task.isCancelled, self.generation == currentGen else { return }
                let frozenScreens: [(NSScreen, CGImage)]
                if let override = self.captureFrozenScreensForTesting {
                    frozenScreens = await override()
                } else {
                    frozenScreens = await captureCoordinator.captureDisplaysForExternalFreeze()
                }
                guard !Task.isCancelled, self.generation == currentGen else { return }
                self.captureTask = nil
                self.present(
                    frozenScreens: frozenScreens,
                    settings: settings,
                    generation: currentGen,
                    onSelected: onSelected,
                    onCancelled: onCancelled
                )
            }
        }
    }

    /// Presents live (non-frozen) selection overlays synchronously across all displays.
    /// Used when no `CaptureCoordinator` is attached or when a custom `captureArea` test
    /// seam bypasses frozen cropping.
    func startLive(
        settings: AppSettings,
        onSelected: @escaping @MainActor (CGRect, NSScreen) -> Void,
        onCancelled: @escaping @MainActor () -> Void
    ) {
        dismiss()
        generation &+= 1
        let currentGen = generation
        present(
            frozenScreens: [],
            settings: settings,
            generation: currentGen,
            onSelected: { _, rect, screen in onSelected(rect, screen) },
            onCancelled: onCancelled
        )
    }

    func dismiss() {
        generation &+= 1
        captureTask?.cancel()
        captureTask = nil
        let hadVisible = overlayWindows.contains(where: \.isVisible) || freezeWindows.contains(where: \.isVisible)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for overlay in overlayWindows {
            overlay.deactivate()
        }
        overlayWindows.removeAll()
        for freezeWin in freezeWindows {
            freezeWin.orderOut(nil)
        }
        freezeWindows.removeAll()
        CATransaction.commit()
        if hadVisible {
            CATransaction.flush()
            lastCaptureCoordinator?.markOverlayDismissNeedsCommitWait()
        }
    }

    private func present(
        frozenScreens: [(NSScreen, CGImage)],
        settings: AppSettings,
        generation currentGen: UInt64,
        onSelected: @escaping @MainActor (CGImage?, CGRect, NSScreen) -> Void,
        onCancelled: @escaping @MainActor () -> Void
    ) {
        let targets: [(NSScreen, CGImage?)] = frozenScreens.isEmpty
            ? NSScreen.screens.map { ($0, nil) }
            : frozenScreens.map { ($0.0, $0.1) }

        guard !targets.isEmpty else {
            onCancelled()
            return
        }

        var didCommit = false
        CATransaction.begin()
        CATransaction.setDisableActions(true)

        for (screen, frozenImage) in targets {
            if let frozenImage {
                freezeWindows.append(makeFreezeWindow(screen: screen, image: frozenImage))
            }

            let overlay = CaptureOverlayWindow(
                screen: screen,
                settings: settings,
                handlesGlobalKeyEvents: overlayWindows.isEmpty,
                dimAreaSelection: settings.dimScreenWhileSelecting,
                presetsDisabled: true
            )
            overlay.onAreaSelected = { [weak self] rect, selectedScreen in
                guard let self, self.generation == currentGen, !didCommit else { return }
                didCommit = true
                let cropped = frozenImage.flatMap {
                    Self.cropFrozenImage($0, screenLocalRect: rect, screenSize: selectedScreen.frame.size)
                }
                self.dismiss()
                onSelected(cropped, rect, selectedScreen)
            }
            overlay.onCancelled = { [weak self] in
                guard let self, self.generation == currentGen, !didCommit else { return }
                didCommit = true
                self.dismiss()
                onCancelled()
            }
            if let frozenImage {
                overlay.setFrozenBackground(frozenImage)
                overlay.onColorPicked = { [weak self] value, color in
                    guard let self, self.generation == currentGen, !didCommit else { return }
                    didCommit = true
                    self.dismiss()
                    onCancelled()
                    ToastPresenter.shared.show(
                        message: String(localized: "Copied \(value)"),
                        icon: "circle.fill",
                        iconColor: color,
                        screen: screen
                    )
                }
            }
            overlay.activate(mode: .area, makeKey: false, flush: false)
            overlayWindows.append(overlay)
        }

        CaptureOverlayWindow.focusOverlayUnderPointer(overlayWindows)
        CATransaction.commit()
        CATransaction.flush()
    }

    private func makeFreezeWindow(screen: NSScreen, image: CGImage) -> NSWindow {
        let freezeWin = NSWindow(
            contentRect: screen.frame,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        freezeWin.level = OverlayWindowLevel.freezeBackdrop
        freezeWin.isOpaque = true
        freezeWin.backgroundColor = .clear
        freezeWin.hasShadow = false
        freezeWin.animationBehavior = .none
        freezeWin.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        freezeWin.hidesOnDeactivate = false
        freezeWin.setFrame(screen.frame, display: false)

        let contentView = NSView(frame: NSRect(origin: .zero, size: screen.frame.size))
        contentView.wantsLayer = true
        contentView.layer?.actions = [
            "contents": NSNull(),
            "bounds": NSNull(),
            "position": NSNull(),
            "contentsScale": NSNull(),
        ]
        contentView.layer?.contentsScale = screen.backingScaleFactor
        contentView.layer?.contents = image
        contentView.layer?.contentsGravity = .resize
        freezeWin.contentView = contentView
        freezeWin.orderFrontRegardless()
        return freezeWin
    }

    private static func cropFrozenImage(
        _ frozenImage: CGImage,
        screenLocalRect: CGRect,
        screenSize: CGSize
    ) -> CGImage? {
        let cropRect = CaptureDisplayGeometry.frozenImageCropRect(
            screenLocalRect: screenLocalRect,
            screenSize: screenSize,
            imageSize: CGSize(width: frozenImage.width, height: frozenImage.height)
        )
        guard !cropRect.isEmpty, let cropped = frozenImage.cropping(to: cropRect) else {
            return nil
        }
        let (parentArea, overflow) = frozenImage.width.multipliedReportingOverflow(by: frozenImage.height)
        return CaptureImageProcessing.compactImageIfNeeded(
            cropped,
            parentPixelArea: overflow ? nil : parentArea
        )
    }
}
