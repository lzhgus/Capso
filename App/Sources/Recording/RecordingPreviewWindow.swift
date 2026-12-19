import AppKit
import SwiftUI
import SharedKit

@MainActor
final class RecordingPreviewWindow: NSPanel {
    var onCopy: (() -> Void)?
    var onSave: (() -> Void)?
    var onEdit: (() -> Void)?
    var onClose: (() -> Void)?

    /// Reactive state for the in-place "Saving…" progress indicator and inline playback.
    let state: RecordingPreviewState

    private var autoDismissTimer: Timer?
    private let settings: AppSettings
    private let allowsAutoDismiss: Bool
    private static let windowWidth: CGFloat = 340
    private static let windowHeight: CGFloat = 148

    init(
        thumbnail: NSImage?,
        videoURL: URL? = nil,
        duration: String,
        fileSize: String,
        state: RecordingPreviewState,
        settings: AppSettings,
        allowsAutoDismiss: Bool = false,
        stackIndex: Int = 0,
        stackCount: Int = 1
    ) {
        self.state = state
        self.settings = settings
        self.allowsAutoDismiss = allowsAutoDismiss

        let screen = NSScreen.main ?? NSScreen.screens.first!
        let contentRect = QuickAccessStackGeometry.frame(
            position: settings.quickAccessPosition,
            screenFrame: screen.frame,
            visibleFrame: screen.visibleFrame,
            windowSize: CGSize(width: Self.windowWidth, height: Self.windowHeight),
            stackIndex: stackIndex,
            stackCount: stackCount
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
            videoURL: videoURL,
            duration: duration,
            fileSize: fileSize,
            state: state,
            onCopy: { [weak self] in self?.onCopy?() },
            onSave: { [weak self] in self?.onSave?() },
            onEdit: { [weak self] in self?.onEdit?() },
            onClose: { [weak self] in self?.onClose?() }
        )

        self.contentView = NSHostingView(rootView: view)
    }

    /// Cancel the auto-dismiss timer for the duration of an in-progress
    /// save. Without this, the timer might fire mid-export and silently
    /// pull the preview window out from under the user even though the
    /// save flow is still running.
    func cancelAutoDismissForSave() {
        autoDismissTimer?.invalidate()
        autoDismissTimer = nil
    }

    func updateStackPosition(index: Int, count: Int, animated: Bool = true) {
        let screen = self.screen ?? NSScreen.main ?? NSScreen.screens.first!
        let newFrame = QuickAccessStackGeometry.frame(
            position: settings.quickAccessPosition,
            screenFrame: screen.frame,
            visibleFrame: screen.visibleFrame,
            windowSize: CGSize(width: Self.windowWidth, height: Self.windowHeight),
            stackIndex: index,
            stackCount: count
        )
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

    func show() {
        let finalFrame = frame
        var startFrame = finalFrame
        startFrame.origin.y -= 20
        setFrame(startFrame, display: false)
        alphaValue = 0

        orderFrontRegardless()

        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.3
            ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
            self.animator().setFrame(finalFrame, display: true)
            self.animator().alphaValue = 1
        }

        if allowsAutoDismiss && settings.quickAccessAutoClose {
            autoDismissTimer = Timer.scheduledTimer(
                withTimeInterval: TimeInterval(settings.quickAccessAutoCloseInterval),
                repeats: false
            ) { [weak self] _ in
                Task { @MainActor in
                    self?.onClose?()
                }
            }
        }
    }

    override func close() {
        state.stopPlayback()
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
