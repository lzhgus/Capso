// App/Sources/AnnotationEditor/AnnotationEditorWindow.swift
import AppKit
import SwiftUI
import AnnotationKit
import SharedKit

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
    private let onCloseUnchanged: () -> Void
    private var didExport = false
    /// Injectable so tests never present a real modal alert.
    var savePanelPresentation = SavePanelPresentation.live
    var confirmDiscard: () -> Bool = { false }

    private static let style: NSWindow.StyleMask = [.titled, .closable, .resizable, .miniaturizable]
    /// Measured content outside the canvas: 108 pt toolbar and 24 pt zoom bar.
    static let chromeHeight: CGFloat = 132

    init(
        image: CGImage,
        anchorScreen: NSScreen? = nil,
        sourceAppName: String? = nil,
        sourceWindowTitle: String? = nil,
        captureDate: Date = Date(),
        pixelScale: CGFloat = 1,
        screenshotOutput: ScreenshotOutputOptions,
        screenshotFilenameTemplate: String,
        includeAnnotations: Bool = false,
        transfers: EditorUploads = .init(),
        onExternalExport: @escaping (AnnotationExport) -> Void = { _ in },
        onCloseUnchanged: @escaping () -> Void = {},
        onSave: @escaping (AnnotationExport) -> Bool,
        onCopy: @escaping (AnnotationExport) -> Void,
        onPin: @escaping (AnnotationExport, CGRect?) -> Void,
        onUpload: @escaping (AnnotationExport) async -> Bool = { _ in false },
        onClose: @escaping () -> Void
    ) {
        let imgW = CGFloat(image.width)
        let imgH = CGFloat(image.height)
        self.document = AnnotationDocument(imageSize: CGSize(width: imgW, height: imgH))
        let document = self.document
        self.onCloseCallback = onClose
        self.onCloseUnchanged = onCloseUnchanged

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

        self.title = "Annotate"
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

        self.confirmDiscard = { [weak self] in
            AnnotationEditorCloseGuard.presentDiscardAlert(above: self)
        }
        self.delegate = self

        let view = AnnotationEditorView(
            sourceImage: image,
            transfers: transfers,
            document: document,
            autoRedactor: autoRedactor,
            sourceAppName: sourceAppName,
            sourceWindowTitle: sourceWindowTitle,
            captureDate: captureDate,
            pixelScale: pixelScale,
            screenshotOutput: screenshotOutput,
            screenshotFilenameTemplate: screenshotFilenameTemplate,
            onSave: { [weak self] rendered in
                // `onSave` may cancel (e.g. the user dismisses an "overwrite
                // vs. save a copy" prompt) — only close the window when a
                // save actually happened, otherwise the editor should stay open.
                guard onSave(rendered) else { return }
                MainActor.assumeIsolated {
                    self?.closeAfterExport()
                }
            },
            onSaveAs: { [weak self] rendered in
                MainActor.assumeIsolated {
                    ScreenshotSavePanel.save(
                        rendered.renderedImage,
                        output: screenshotOutput,
                        pixelScale: pixelScale,
                        date: captureDate,
                        sourceAppName: sourceAppName,
                        sourceWindowTitle: sourceWindowTitle,
                        template: screenshotFilenameTemplate,
                        presentation: self?.savePanelPresentation ?? .live
                    ) { url in
                        guard url != nil else { return }
                        onExternalExport(rendered)
                        self?.closeAfterExport()
                    }
                }
            },
            onCopy: { [weak self] rendered in
                onCopy(rendered)
                MainActor.assumeIsolated {
                    self?.closeAfterExport()
                }
            },
            onPin: { [weak self] rendered in
                MainActor.assumeIsolated {
                    onPin(rendered, self?.frame)
                    self?.closeAfterExport()
                }
            },
            onUpload: { [weak self] export in
                guard await onUpload(export) else { return false }
                self?.didExport = true
                return true
            },
            onUploadFinished: { [weak self] in
                // The user may have closed the editor while the upload was running.
                guard let self, self.isVisible || self.isMiniaturized else { return }
                self.close()
            },
            includeAnnotations: includeAnnotations,
            onDragStarted: { [weak self] export in
                onExternalExport(export)
                MainActor.assumeIsolated {
                    self?.didExport = true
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
            }
        )

        let hostingView = NSHostingView(rootView: view)
        self.contentView = hostingView
        resizeAndCenter(preferredContentSize: imageContentSize, hostingView: hostingView)
    }

    /// Measure both toolbar rows before centering. Otherwise AppKit can widen
    /// the window from its original origin on a later runloop pass (issue #236).
    private func resizeAndCenter(
        preferredContentSize: CGSize,
        hostingView: NSHostingView<AnnotationEditorView>
    ) {
        hostingView.layoutSubtreeIfNeeded()
        let resolvedContentSize = AnnotationEditorWindowGeometry.resolvedContentSize(
            preferred: preferredContentSize,
            fitting: hostingView.fittingSize,
            visibleSize: anchorVisibleFrame.size
        )
        preferredFrame = Self.centeredFrame(contentSize: resolvedContentSize, in: anchorVisibleFrame)
        setFrame(preferredFrame, display: false)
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

    /// Closes if there's nothing to lose, otherwise confirms with the user
    /// first. Used by the toolbar's Close button and the red titlebar button
    /// — never by Save/Copy/Pin, which call `close()` directly and should
    /// never prompt. Esc never reaches this; see `AnnotationEscapePolicy`.
    func requestClose() {
        guard AnnotationEditorCloseGuard.shouldClose(
            hasUnsavedChanges: document.hasUnsavedChanges,
            confirmDiscard: confirmDiscard
        ) else { return }
        close()
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        AnnotationEditorCloseGuard.shouldClose(
            hasUnsavedChanges: document.hasUnsavedChanges,
            confirmDiscard: confirmDiscard
        )
    }

    private func closeAfterExport() {
        didExport = true
        close()
    }

    func windowWillClose(_ notification: Notification) {
        autoRedactor.cancel()
        // An export while history is off must leave the editing marker intact.
        if !didExport && !document.objects.contains(where: { $0 is PixelateObject }) {
            onCloseUnchanged()
        }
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

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.isInjectedCopyShortcut {
            return true
        }
        if routeAnnotationClipboardShortcutToCanvas(event) || routeUndoShortcutToTextEditing(event) {
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    override func sendEvent(_ event: NSEvent) {
        if event.isInjectedCopyShortcut {
            return
        }
        if event.type == .keyDown,
           routeAnnotationClipboardShortcutToCanvas(event) {
            return
        }
        super.sendEvent(event)
    }
}
