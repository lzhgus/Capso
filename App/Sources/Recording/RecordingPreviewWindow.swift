import AppKit
import SwiftUI
import SharedKit

@MainActor
final class RecordingPreviewWindow: NSPanel, StackedCaptureCard {
    var onClose: (() -> Void)?
    var onDeleteCapture: (() -> Void)?
    private(set) var stackFrame: CGRect = .zero
    var isDeletingCapture = false

    /// Reactive state shared with the card view.
    let state: RecordingPreviewState

    private var autoDismissTimer: Timer?
    private var isClosing = false
    private let fileURL: () -> URL?
    private var alphaBeforePileDrag: CGFloat?
    /// The copy made for the clipboard, standing in while the recording
    /// is still being saved.
    var copiedFileURL: URL?
    var captureFileURL: URL? { fileURL() ?? copiedFileURL }
    /// Set when the recording was copied as it was taken, before its card
    /// was shown.
    var joinsClipboard = false
    /// A recording is copied as its file.
    func copyAlone() -> Bool {
        guard let url = captureFileURL else { return false }
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        return pasteboard.writeObjects([url as NSURL])
    }
    private let settings: AppSettings
    let stackScreen: NSScreen

    init(
        thumbnail: NSImage?,
        duration: String,
        state: RecordingPreviewState,
        settings: AppSettings,
        dragFileURL: @escaping () -> URL? = { nil }
    ) {
        self.state = state
        self.settings = settings
        self.fileURL = dragFileURL

        // Same size as a screenshot card.
        let windowWidth: CGFloat = 288
        let windowHeight: CGFloat = 166

        let screen = NSScreen.main ?? NSScreen.screens.first!
        self.stackScreen = screen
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
            state: state,
            onClose: { [weak self] in self?.onClose?() },
            dragFileURL: dragFileURL,
            // Dropped into another app, the card goes like a screenshot's
            // does; the recording stays in the history.
            onDragEnded: { [weak self] dropped in
                guard let self, dropped, self.settings.quickAccessCloseAfterDrag,
                      !CaptureCardStack.shared.isLocked else { return }
                self.onClose?()
            }
        )

        let hostingView = HoverTrackingHostingView(rootView: view)
        hostingView.onHoverChanged = { [weak self] hovering in self?.hoverChanged(hovering) }
        self.contentView = hostingView
    }

    func show() {
        let finalFrame = frame
        var startFrame = finalFrame
        startFrame.origin.y -= 20
        setFrame(startFrame, display: false)
        alphaValue = 0

        makeKeyAndOrderFront(nil)

        // The pile's frame stretches to take the card as it arrives.
        CaptureCardStack.shared.lightUp(landing: self, at: finalFrame, after: 0.3)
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
        guard settings.quickAccessAutoClose, !isClosing, alphaBeforePileDrag == nil,
              !CaptureCardStack.shared.isLocked else { return }
        autoDismissTimer = Timer.scheduledTimer(
            withTimeInterval: TimeInterval(settings.quickAccessAutoCloseInterval),
            repeats: false
        ) { [weak self] _ in
            Task { @MainActor in
                guard !CaptureCardStack.shared.isLocked else { return }
                self?.onClose?()
            }
        }
    }

    func repositionForStack(index: Int, count: Int, animated: Bool) {
        guard !isClosing else { return }
        let newFrame = QuickAccessStackGeometry.frame(
            position: settings.quickAccessPosition,
            screenFrame: stackScreen.frame,
            visibleFrame: stackScreen.visibleFrame,
            windowSize: frame.size,
            stackIndex: index,
            stackCount: count
        )
        stackFrame = newFrame
        if animated {
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.25
                ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
                self.animator().setFrame(newFrame, display: true)
            }
        } else {
            setFrame(newFrame, display: true)
        }
    }

    func beginPileDrag() {
        guard !isClosing, alphaBeforePileDrag == nil else { return }
        autoDismissTimer?.invalidate()
        autoDismissTimer = nil
        alphaBeforePileDrag = alphaValue
        alphaValue = 0
        ignoresMouseEvents = true
    }

    func endPileDrag(dropped: Bool) {
        guard let alpha = alphaBeforePileDrag else { return }
        alphaBeforePileDrag = nil
        if dropped, settings.quickAccessCloseAfterDrag, !CaptureCardStack.shared.isLocked {
            onClose?()
            return
        }
        alphaValue = alpha
        ignoresMouseEvents = false
        scheduleAutoDismiss()
    }

    func lockChanged() {
        if CaptureCardStack.shared.isLocked {
            autoDismissTimer?.invalidate()
            autoDismissTimer = nil
        } else if !isClosing, alphaBeforePileDrag == nil, !state.isHovering {
            scheduleAutoDismiss()
        }
    }

    func restartAutoDismissIfRunning() {
        guard autoDismissTimer != nil else { return }
        scheduleAutoDismiss()
    }

    /// Keep the preview up while the pointer is on it (to drag or click),
    /// and restart the full auto-close countdown once it leaves.
    private func hoverChanged(_ hovering: Bool) {
        state.isHovering = hovering
        if hovering {
            autoDismissTimer?.invalidate()
            autoDismissTimer = nil
        } else {
            scheduleAutoDismiss()
        }
    }

    override func close() {
        guard !isClosing else { return }
        isClosing = true
        CaptureCardStack.shared.remove(self)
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
