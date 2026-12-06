import AppKit
import SwiftUI
import SharedKit

@MainActor
final class RecordingPreviewWindow: NSPanel {
    var onCopy: (() -> Void)?
    var onSave: (() -> Void)?
    var onClose: (() -> Void)?

    /// Reactive state for the in-place "Saving…" progress indicator. The
    /// coordinator mutates `state.isSaving` / `state.saveProgress` during
    /// export and the SwiftUI view re-renders automatically.
    let state: RecordingPreviewState

    private var autoDismissTimer: Timer?
    private var isClosing = false
    private let settings: AppSettings

    init(
        thumbnail: NSImage?,
        duration: String,
        fileSize: String,
        state: RecordingPreviewState,
        settings: AppSettings,
        dragFileURL: @escaping () -> URL? = { nil }
    ) {
        self.state = state
        self.settings = settings

        let windowWidth: CGFloat = 340
        let windowHeight: CGFloat = 140

        let screen = NSScreen.main ?? NSScreen.screens.first!
        let contentRect = QuickAccessStackGeometry.frame(
            position: settings.quickAccessPosition,
            screenFrame: screen.frame,
            visibleFrame: screen.visibleFrame,
            windowSize: CGSize(width: windowWidth, height: windowHeight),
            stackIndex: 0,
            stackCount: 1
        )

        super.init(
            contentRect: contentRect,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )

        self.level = .floating
        self.isOpaque = false
        self.backgroundColor = .clear
        self.hasShadow = false
        self.collectionBehavior = [.canJoinAllSpaces, .transient]
        self.isMovableByWindowBackground = true
        self.animationBehavior = .utilityWindow
        self.hidesOnDeactivate = false

        let view = RecordingPreviewView(
            thumbnail: thumbnail,
            duration: duration,
            fileSize: fileSize,
            state: state,
            onCopy: { [weak self] in self?.onCopy?() },
            onSave: { [weak self] in self?.onSave?() },
            onClose: { [weak self] in self?.onClose?() },
            dragFileURL: dragFileURL
        )

        let hostingView = HoverTrackingHostingView(rootView: view)
        hostingView.onHoverChanged = { [weak self] hovering in self?.hoverChanged(hovering) }
        self.contentView = hostingView
    }

    /// Cancel the auto-dismiss timer for the duration of an in-progress
    /// save. Without this, the timer might fire mid-export and silently
    /// pull the preview window out from under the user even though the
    /// save flow is still running.
    func cancelAutoDismissForSave() {
        autoDismissTimer?.invalidate()
        autoDismissTimer = nil
    }

    func show() {
        let finalFrame = frame
        var startFrame = finalFrame
        startFrame.origin.y -= 20
        setFrame(startFrame, display: false)
        alphaValue = 0

        makeKeyAndOrderFront(nil)

        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.3
            ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
            self.animator().setFrame(finalFrame, display: true)
            self.animator().alphaValue = 1
        }

        scheduleAutoDismiss()
    }

    private func scheduleAutoDismiss() {
        autoDismissTimer?.invalidate()
        autoDismissTimer = nil
        // A hover-exit can arrive while the panel fades out; a timer started
        // then would close whichever preview is current by that time.
        guard settings.quickAccessAutoClose, !isClosing else { return }
        autoDismissTimer = Timer.scheduledTimer(
            withTimeInterval: TimeInterval(settings.quickAccessAutoCloseInterval),
            repeats: false
        ) { [weak self] _ in
            Task { @MainActor in
                self?.onClose?()
            }
        }
    }

    /// Keep the preview up while the pointer is on it (to drag or click),
    /// and restart the full auto-close countdown once it leaves.
    private func hoverChanged(_ hovering: Bool) {
        guard !state.isSaving else { return }
        if hovering {
            autoDismissTimer?.invalidate()
            autoDismissTimer = nil
        } else {
            scheduleAutoDismiss()
        }
    }

    override func close() {
        isClosing = true
        autoDismissTimer?.invalidate()
        autoDismissTimer = nil
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.2
            self.animator().alphaValue = 0
        }, completionHandler: {
            super.close()
        })
    }
}

/// Hosting view that reports pointer enter/exit even while Capso is not the
/// active app. SwiftUI's `onHover` only fires in the active app, and this
/// non-activating panel usually sits over another app's window.
private final class HoverTrackingHostingView<Content: View>: NSHostingView<Content> {
    var onHoverChanged: ((Bool) -> Void)?
    private var hoverTrackingArea: NSTrackingArea?

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverTrackingArea { removeTrackingArea(hoverTrackingArea) }
        let area = NSTrackingArea(
            rect: .zero,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        hoverTrackingArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        super.mouseEntered(with: event)
        onHoverChanged?(true)
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        onHoverChanged?(false)
    }
}
