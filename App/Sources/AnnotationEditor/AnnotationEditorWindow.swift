// App/Sources/AnnotationEditor/AnnotationEditorWindow.swift
import AppKit
import Observation
import SwiftUI
import AnnotationKit
import SharedKit

extension NSWindow {
    /// Shared shortcut routing for annotation editor windows.
    /// Returns `true` when the event was handled.
    func handleAnnotationKeyEquivalent(_ event: NSEvent) -> Bool {
        if event.isInjectedCopyShortcut {
            return true
        }
        return routeAnnotationClipboardShortcutToCanvas(event) || routeUndoShortcutToTextEditing(event)
    }

    /// Shared `sendEvent` pre-filter for annotation editor windows. Returns `true`
    /// when the event was consumed and should not be forwarded to `super.sendEvent`.
    func handleAnnotationSendEvent(_ event: NSEvent) -> Bool {
        if event.isInjectedCopyShortcut {
            return true
        }
        return event.type == .keyDown && routeAnnotationClipboardShortcutToCanvas(event)
    }
}

/// Non-modal in-window close confirmation state for `AnnotationEditorWindow`.
@MainActor
@Observable
final class AnnotationEditorClosePromptState {
    var isShowingDiscardConfirmation = false
}

@MainActor
final class AnnotationEditorWindow: NSPanel, NSWindowDelegate {
    /// Internal (not private) so tests can assert on document state.
    let document: AnnotationDocument
    private(set) lazy var autoRedactor = AutoRedactor(screen: { [weak self] in self?.screen })
    /// Centered frame for this capture, resolved once the SwiftUI tree's own
    /// minimum size is known. Re-applied on first `show()` because AppKit can
    /// still nudge `.titled` panels between init and presentation.
    private var preferredFrame: NSRect
    /// `visibleFrame` of the screen the editor was sized against.
    private let anchorVisibleFrame: NSRect
    private var hasAppliedPreferredFrame = false
    private var alphaValueBeforeDrag: CGFloat?
    private let onCloseCallback: () -> Void
    /// Non-modal in-window discard confirmation banner state.
    let closePromptState = AnnotationEditorClosePromptState()

    private static let style: NSWindow.StyleMask = [.titled, .closable, .resizable, .miniaturizable]
    private static let chromeHeight: CGFloat = 110

    private struct ToolbarWidthCacheKey: Equatable {
        let localeIdentifier: String
        let toolOrderRaw: String
        let hiddenToolsRaw: String
        let showsOCR: Bool
    }
    private static var cachedRedactionToolbarWidth: (key: ToolbarWidthCacheKey, width: CGFloat)?

    /// Shared export/save lock controller passed to `AnnotationEditorView` so
    /// asynchronous post-render saves (e.g. Overwrite Original) can keep
    /// editing disabled until disk persistence completes.
    let exportController = AnnotationExportController()

    func beginExternalSave() {
        exportController.beginExternalSave()
    }

    func endExternalSave() {
        exportController.endExternalSave()
    }

    init(
        image: CGImage,
        initialDocument: AnnotationDocument? = nil,
        anchorScreen: NSScreen? = nil,
        sourceAppName: String? = nil,
        sourceWindowTitle: String? = nil,
        captureDate: Date = Date(),
        pixelScale: CGFloat = 1,
        screenshotOutput: ScreenshotOutputOptions,
        screenshotFilenameTemplate: String,
        onSave: @escaping (CGImage) -> Bool,
        onCopy: @escaping (CGImage) -> Void,
        onPin: @escaping (CGImage, CGRect?) -> Void,
        beginOCR: ((NSScreen?) -> (CGImage) -> Void)? = nil,
        onUpload: @escaping (CGImage) async -> Bool = { _ in false },
        onClose: @escaping () -> Void
    ) {
        let imgW = CGFloat(image.width)
        let imgH = CGFloat(image.height)
        self.document = initialDocument ?? AnnotationDocument(imageSize: CGSize(width: imgW, height: imgH))
        self.onCloseCallback = onClose

        // Prefer the screen where the capture originated (the one the user was
        // focused on). Falling back to NSScreen.main unconditionally would
        // always open the editor on the primary display, even when the capture
        // came from a secondary one.
        let screen = anchorScreen ?? NSScreen.main ?? NSScreen.screens.first!
        let visibleFrame = screen.visibleFrame
        let imageContentSize = AnnotationEditorWindowGeometry.contentSize(
            imagePixelSize: CGSize(width: imgW, height: imgH),
            backingScaleFactor: screen.backingScaleFactor,
            visibleSize: visibleFrame.size,
            chromeHeight: Self.chromeHeight
        )
        // Provisional frame. The final one is resolved after the SwiftUI tree is
        // installed, once it can report how much width the toolbar needs.
        let initialFrame = Self.centeredFrame(
            contentSize: imageContentSize,
            in: visibleFrame
        )
        self.anchorVisibleFrame = visibleFrame
        self.preferredFrame = initialFrame

        super.init(
            contentRect: Self.contentRect(forFrameRect: initialFrame, styleMask: Self.style),
            styleMask: Self.style,
            backing: .buffered,
            defer: false
        )
        identifier = DockPresenceController.windowIdentifier

        self.title = String(localized: "Annotate")
        self.isReleasedWhenClosed = false
        // Use .normal level so the window stays visible when app loses focus
        self.level = .normal
        // Keep the panel visible when the app loses focus — without this,
        // clicking another app's window hides the annotation editor.
        self.hidesOnDeactivate = false
        // Ensure tooltip tracking and key-window behaviour work correctly.
        self.becomesKeyOnlyIfNeeded = false
        self.acceptsMouseMovedEvents = true
        // AppKit re-applies window restoration + may snap `.titled` panels
        // back to main display on multi-monitor setups, ignoring the
        // contentRect passed to init. Disable restoration so the frame we
        // compute is the one that sticks.
        self.isRestorable = false

        self.delegate = self

        let initialBeautify = BeautifySettings.saved()
        let previewContentPixelSize = initialBeautify.isEnabled
            ? CGSize(width: imgW + initialBeautify.outerInset * 2, height: imgH + initialBeautify.outerInset * 2)
            : CGSize(width: imgW, height: imgH)
        let initialCanvasViewport = CGSize(
            width: max(imageContentSize.width, 1),
            height: max(imageContentSize.height - Self.chromeHeight, 1)
        )
        let initialZoomScale = AnnotationEditorWindowGeometry.fitZoomScale(
            contentPixelSize: previewContentPixelSize,
            availableViewportSize: initialCanvasViewport
        )

        let view = AnnotationEditorView(
            sourceImage: image,
            document: document,
            autoRedactor: autoRedactor,
            sourceAppName: sourceAppName,
            sourceWindowTitle: sourceWindowTitle,
            captureDate: captureDate,
            pixelScale: pixelScale,
            screenshotOutput: screenshotOutput,
            screenshotFilenameTemplate: screenshotFilenameTemplate,
            exportController: exportController,
            closePromptState: closePromptState,
            initialZoomScale: initialZoomScale,
            onSave: { [weak self] rendered in
                // `onSave` may cancel (e.g. the user dismisses an "overwrite
                // vs. save a copy" prompt) — only close the window when a
                // save actually happened, otherwise the editor should stay open.
                guard onSave(rendered) else { return }
                MainActor.assumeIsolated {
                    self?.close()
                }
            },
            onSaveAs: { [weak self] rendered in
                MainActor.assumeIsolated {
                    ScreenshotSavePanel.save(
                        rendered,
                        output: screenshotOutput,
                        pixelScale: pixelScale,
                        date: captureDate,
                        sourceAppName: sourceAppName,
                        sourceWindowTitle: sourceWindowTitle,
                        template: screenshotFilenameTemplate
                    ) { url in
                        guard url != nil else { return }
                        self?.close()
                    }
                }
            },
            onCopy: { [weak self] rendered in
                onCopy(rendered)
                MainActor.assumeIsolated {
                    self?.close()
                }
            },
            onPin: { [weak self] rendered in
                MainActor.assumeIsolated {
                    onPin(rendered, self?.frame)
                    self?.close()
                }
            },
            beginOCR: beginOCR,
            onUpload: onUpload,
            onUploadFinished: { [weak self] in
                // Closing the editor would cancel a newer export, including OCR.
                guard let self, self.isVisible || self.isMiniaturized,
                      !self.exportController.isInteractionLocked else { return }
                self.close()
            },
            onDragStarted: { [weak self] in
                MainActor.assumeIsolated {
                    self?.hideDuringExternalDrag()
                }
            },
            onDragEnded: { [weak self] in
                MainActor.assumeIsolated {
                    self?.showAfterExternalDrag()
                }
            },
            onCancel: { [weak self] in
                self?.requestClose()
            },
            onConfirmDiscard: { [weak self] in
                self?.discardAndClose()
            }
        )

        let hostingView = NSHostingView(rootView: view)
        // AppKit owns this panel's frame and minSize; disabling hostingView
        // sizingOptions prevents SwiftUI from overriding window bounds or
        // dragging the panel off-center on a subsequent layout pass.
        hostingView.sizingOptions = []
        self.contentView = hostingView
        let defaults = UserDefaults.standard
        let widthCacheKey = ToolbarWidthCacheKey(
            localeIdentifier: Locale.current.identifier,
            toolOrderRaw: defaults.string(forKey: AppSettings.annotationToolOrderKey) ?? "",
            hiddenToolsRaw: defaults.string(forKey: AppSettings.annotationHiddenToolsKey) ?? "",
            showsOCR: beginOCR != nil
        )
        let minimumToolbarWidth: CGFloat
        if let cached = Self.cachedRedactionToolbarWidth, cached.key == widthCacheKey {
            minimumToolbarWidth = cached.width
        } else {
            var redactionToolbar = view
            redactionToolbar.measuresRedactionToolbar = true
            let measured = NSHostingView(rootView: redactionToolbar).fittingSize.width
            Self.cachedRedactionToolbarWidth = (widthCacheKey, measured)
            minimumToolbarWidth = measured
        }
        resizeAndCenter(
            preferredContentSize: imageContentSize,
            minimumToolbarWidth: minimumToolbarWidth,
            hostingView: hostingView
        )
    }

    /// Grows the window to whatever the SwiftUI tree wants before centering it.
    ///
    /// The toolbar is a row of fixed-width controls, so the hosting view has a
    /// wide fitting size that AppKit applies on a later runloop pass — widening
    /// the window from its existing origin and dragging it off-center. Sizing
    /// to it up front means the frame we center is the frame that survives
    /// (issue #236).
    ///
    /// The toolbar's width follows the current tool, and the window doesn't grow when
    /// the tool changes. `minimumToolbarWidth` leaves room for the Pixelate options.
    private func resizeAndCenter(
        preferredContentSize: CGSize,
        minimumToolbarWidth: CGFloat,
        hostingView: NSHostingView<AnnotationEditorView>
    ) {
        // `contentMinSize` is still zero at this point; the hosting view's own
        // fitting size is what AppKit will eventually derive the window's
        // preferred width from.
        hostingView.layoutSubtreeIfNeeded()
        var fittingSize = hostingView.fittingSize
        fittingSize.width = max(fittingSize.width, minimumToolbarWidth)
        let resolvedContentSize = AnnotationEditorWindowGeometry.resolvedContentSize(
            preferred: preferredContentSize,
            fitting: fittingSize,
            visibleSize: anchorVisibleFrame.size
        )
        contentMinSize = NSSize(
            width: min(480, resolvedContentSize.width),
            height: min(320, resolvedContentSize.height)
        )
        preferredFrame = Self.centeredFrame(contentSize: resolvedContentSize, in: anchorVisibleFrame)
        setFrame(preferredFrame, display: false)
        hostingView.layoutSubtreeIfNeeded()
    }

    /// Converts a content-area size into a full window frame (titlebar chrome
    /// included) centered inside `visibleFrame`, so what ends up mid-screen is
    /// the window the user sees rather than just its content rect.
    private static func centeredFrame(contentSize: CGSize, in visibleFrame: NSRect) -> NSRect {
        let frameSize = frameRect(
            forContentRect: NSRect(origin: .zero, size: contentSize),
            styleMask: style
        ).size
        return AnnotationEditorWindowGeometry.centeredFrame(size: frameSize, in: visibleFrame)
    }

    /// Closes if there's nothing to lose, otherwise shows the non-modal
    /// in-window discard confirmation banner. Used by the toolbar's Close
    /// button and the red titlebar button — never by Save/Copy/Pin, which call
    /// `close()` directly and should never prompt.
    func requestClose() {
        guard canCloseOrPromptDiscard() else { return }
        close()
    }

    func discardAndClose() {
        closePromptState.isShowingDiscardConfirmation = false
        close()
    }

    private func canCloseOrPromptDiscard() -> Bool {
        guard document.hasUnsavedChanges else {
            closePromptState.isShowingDiscardConfirmation = false
            return true
        }
        closePromptState.isShowingDiscardConfirmation = true
        makeFirstResponder(nil)
        return false
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        canCloseOrPromptDiscard()
    }

    func windowWillClose(_ notification: Notification) {
        closePromptState.isShowingDiscardConfirmation = false
        autoRedactor.cancel()
        onCloseCallback()
    }

    private func hideDuringExternalDrag() {
        guard alphaValueBeforeDrag == nil else { return }
        alphaValueBeforeDrag = alphaValue
        alphaValue = 0
        ignoresMouseEvents = true
    }

    private func showAfterExternalDrag() {
        alphaValue = alphaValueBeforeDrag ?? 1
        alphaValueBeforeDrag = nil
        ignoresMouseEvents = false
    }

    func show() {
        // Re-apply the centered frame on first presentation only. Some AppKit
        // path repositions titled panels between init and ordering front, which
        // left the Annotate window off-center (issue #236). Doing this on every
        // `show()` would yank a window the user has since moved back to center.
        if !hasAppliedPreferredFrame {
            hasAppliedPreferredFrame = true
            setFrame(preferredFrame, display: false)
        }
        makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    /// Handles Escape at window priority so held key repeats never bleed across
    /// state transitions and an open discard confirmation banner always dismisses
    /// before Crop or Annotation escape handlers run.
    private func handleEscapeKeyEventIfNeeded(_ event: NSEvent) -> Bool {
        guard event.type == .keyDown,
              event.keyCode == 53,
              event.modifierFlags.intersection([.command, .control, .option]).isEmpty,
              attachedSheet == nil else {
            return false
        }
        if event.isARepeat {
            return true
        }
        if closePromptState.isShowingDiscardConfirmation {
            closePromptState.isShowingDiscardConfirmation = false
            return true
        }
        return false
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if handleEscapeKeyEventIfNeeded(event) {
            return true
        }
        if closePromptState.isShowingDiscardConfirmation {
            return super.performKeyEquivalent(with: event)
        }
        return handleAnnotationKeyEquivalent(event) || super.performKeyEquivalent(with: event)
    }

    override func sendEvent(_ event: NSEvent) {
        if handleEscapeKeyEventIfNeeded(event) {
            return
        }
        if !closePromptState.isShowingDiscardConfirmation, handleAnnotationSendEvent(event) {
            return
        }
        super.sendEvent(event)
    }
}
