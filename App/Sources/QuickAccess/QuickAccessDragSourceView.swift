// App/Sources/QuickAccess/QuickAccessDragSourceView.swift
import AppKit
import SwiftUI

struct QuickAccessDragSourceView: NSViewRepresentable {
    let thumbnail: NSImage
    let dragImageSize: CGSize
    let fileURLProvider: () -> URL?
    let dragImageProvider: () -> NSImage?
    let onDragStarted: () -> Void
    /// Called with `true` when the file was dropped somewhere, `false` when the drag was cancelled.
    let onDragEnded: (Bool) -> Void
    /// Called on a double-click that did not turn into a drag. Lets the view
    /// cover a thumbnail without swallowing its double-click action.
    let onDoubleClick: (() -> Void)?

    init(
        thumbnail: NSImage,
        dragImageSize: CGSize,
        fileURLProvider: @escaping () -> URL?,
        dragImageProvider: @escaping () -> NSImage? = { nil },
        onDragStarted: @escaping () -> Void,
        onDragEnded: @escaping (Bool) -> Void,
        onDoubleClick: (() -> Void)? = nil
    ) {
        self.thumbnail = thumbnail
        self.dragImageSize = dragImageSize
        self.fileURLProvider = fileURLProvider
        self.dragImageProvider = dragImageProvider
        self.onDragStarted = onDragStarted
        self.onDragEnded = onDragEnded
        self.onDoubleClick = onDoubleClick
    }

    func makeNSView(context: Context) -> DragSourceNSView {
        DragSourceNSView(
            thumbnail: thumbnail,
            dragImageSize: dragImageSize,
            fileURLProvider: fileURLProvider,
            dragImageProvider: dragImageProvider,
            onDragStarted: onDragStarted,
            onDragEnded: onDragEnded,
            onDoubleClick: onDoubleClick
        )
    }

    func updateNSView(_ nsView: DragSourceNSView, context: Context) {
        nsView.thumbnail = thumbnail
        nsView.dragImageSize = dragImageSize
        nsView.fileURLProvider = fileURLProvider
        nsView.dragImageProvider = dragImageProvider
        nsView.onDragStarted = onDragStarted
        nsView.onDragEnded = onDragEnded
        nsView.onDoubleClick = onDoubleClick
    }
}

final class DragSourceNSView: NSView, NSDraggingSource {
    private static let dragStartThreshold: CGFloat = 4

    var thumbnail: NSImage
    var dragImageSize: CGSize
    var fileURLProvider: () -> URL?
    var dragImageProvider: () -> NSImage?
    var onDragStarted: () -> Void
    var onDragEnded: (Bool) -> Void
    var onDoubleClick: (() -> Void)?

    private var mouseDownEvent: NSEvent?
    private var isDragging = false
    /// The streak of white light behind the pointer while dragging.
    private let trail = DragTrail()
    /// Catches a drag let go back over the cards' column.
    private var dropGuard: DropGuard?

    init(
        thumbnail: NSImage,
        dragImageSize: CGSize,
        fileURLProvider: @escaping () -> URL?,
        dragImageProvider: @escaping () -> NSImage?,
        onDragStarted: @escaping () -> Void,
        onDragEnded: @escaping (Bool) -> Void,
        onDoubleClick: (() -> Void)? = nil
    ) {
        self.thumbnail = thumbnail
        self.dragImageSize = dragImageSize
        self.fileURLProvider = fileURLProvider
        self.dragImageProvider = dragImageProvider
        self.onDragStarted = onDragStarted
        self.onDragEnded = onDragEnded
        self.onDoubleClick = onDoubleClick
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var acceptsFirstResponder: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {
        mouseDownEvent = event
    }

    override func mouseDragged(with event: NSEvent) {
        guard let mouseDownEvent else { return }
        guard dragDistance(from: mouseDownEvent, to: event) >= Self.dragStartThreshold else { return }
        guard let fileURL = fileURLProvider() else { return }

        self.mouseDownEvent = nil
        beginDrag(for: fileURL, from: mouseDownEvent, previewImage: dragImageProvider() ?? thumbnail)
    }

    override func mouseUp(with event: NSEvent) {
        let wasClick = mouseDownEvent != nil
        mouseDownEvent = nil
        if wasClick, event.clickCount == 2 {
            onDoubleClick?()
        }
    }

    func draggingSession(
        _ session: NSDraggingSession,
        sourceOperationMaskFor context: NSDraggingContext
    ) -> NSDragOperation {
        .copy
    }

    func ignoreModifierKeys(for session: NSDraggingSession) -> Bool { true }

    func draggingSession(_ session: NSDraggingSession, movedTo screenPoint: NSPoint) {
        trail.move(to: screenPoint)
    }

    /// The column the cards stand in, top to bottom of their screen and
    /// one and a half cards wide, measured from the screen edge the cards
    /// sit at (or centred on them when they sit mid-screen). The pile is
    /// only ever one column, so this holds every card's place.
    private func guardArea() -> CGRect? {
        guard let card = window as? any StackedCaptureCard else { return nil }
        let place = card.stackFrame.isEmpty ? card.frame : card.stackFrame
        let screen = card.stackScreen.frame
        let width = place.width * 1.5
        let x: CGFloat
        if place.midX > screen.midX + 1 {
            x = screen.maxX - width
        } else if place.midX < screen.midX - 1 {
            x = screen.minX
        } else {
            x = place.midX - width / 2
        }
        return CGRect(x: x, y: screen.minY, width: width, height: screen.height)
    }

    func draggingSession(
        _ session: NSDraggingSession,
        endedAt screenPoint: NSPoint,
        operation: NSDragOperation
    ) {
        trail.finish()
        dropGuard?.remove()
        dropGuard = nil
        guard isDragging else { return }
        isDragging = false
        onDragEnded(!operation.isEmpty)
    }

    private func beginDrag(for fileURL: URL, from event: NSEvent, previewImage: NSImage) {
        let draggingItem = NSDraggingItem(pasteboardWriter: fileURL as NSURL)
        draggingItem.setDraggingFrame(draggingFrame, contents: dragImage(previewImage: previewImage))

        let session = beginDraggingSession(with: [draggingItem], event: event, source: self)
        session.animatesToStartingPositionsOnCancelOrFail = true
        session.draggingFormation = .none
        // The card hides while it is dragged, so letting go over its place
        // would drop the file into whatever window is behind it. Within
        // the cards' column the drag comes to nothing and the card comes
        // back; anywhere else it drops as usual.
        if let area = guardArea() {
            dropGuard?.remove()
            dropGuard = DropGuard(over: area)
        }
        isDragging = true
        onDragStarted()
    }

    private var draggingFrame: NSRect {
        let size = NSSize(width: dragImageSize.width, height: dragImageSize.height)
        let origin = NSPoint(x: bounds.midX - size.width / 2, y: bounds.midY - size.height / 2)
        return NSRect(origin: origin, size: size)
    }

    private func dragImage(previewImage: NSImage) -> NSImage {
        let size = NSSize(width: dragImageSize.width, height: dragImageSize.height)
        let image = NSImage(size: size)
        image.lockFocus()
        defer { image.unlockFocus() }

        let rect = NSRect(origin: .zero, size: size)
        let clipPath = NSBezierPath(roundedRect: rect, xRadius: 7, yRadius: 7)
        clipPath.addClip()

        NSColor.black.withAlphaComponent(0.12).setFill()
        rect.fill()

        previewImage.draw(
            in: aspectFitRect(for: previewImage.size, in: rect),
            from: .zero,
            operation: .sourceOver,
            fraction: 1,
            respectFlipped: true,
            hints: [.interpolation: NSImageInterpolation.high]
        )

        NSColor.black.withAlphaComponent(0.18).setStroke()
        clipPath.lineWidth = 1
        clipPath.stroke()
        return image
    }

    private func aspectFitRect(for imageSize: NSSize, in bounds: NSRect) -> NSRect {
        guard imageSize.width > 0, imageSize.height > 0 else { return bounds }
        let scale = min(bounds.width / imageSize.width, bounds.height / imageSize.height)
        let size = NSSize(width: imageSize.width * scale, height: imageSize.height * scale)
        return NSRect(
            x: bounds.midX - size.width / 2,
            y: bounds.midY - size.height / 2,
            width: size.width,
            height: size.height
        )
    }

    private func dragDistance(from startEvent: NSEvent, to currentEvent: NSEvent) -> CGFloat {
        let start = startEvent.locationInWindow
        let current = currentEvent.locationInWindow
        let dx = current.x - start.x
        let dy = current.y - start.y
        return sqrt(dx * dx + dy * dy)
    }
}


/// White light streaming behind the pointer while a capture is dragged
/// out of its card: the same streak that follows the pointer while an area
/// is chosen, drawn in a clear, click-through window over the screen the
/// pointer is on. It is kept out of screen captures.
@MainActor
final class DragTrail {
    private var window: NSPanel?
    private var cursor: GlowCursor?
    private var screenFrame: CGRect = .zero

    /// Draws the streak on to `screenPoint` (screen coordinates), moving to
    /// a fresh window when the pointer crosses to another screen.
    func move(to screenPoint: CGPoint) {
        if window == nil || !screenFrame.contains(screenPoint) {
            finish()
            guard let screen = NSScreen.screens.first(where: { $0.frame.contains(screenPoint) }) else { return }
            start(on: screen)
        }
        cursor?.move(to: CGPoint(x: screenPoint.x - screenFrame.minX, y: screenPoint.y - screenFrame.minY))
    }

    /// The trail following a drag AppKit runs by itself, as SwiftUI's
    /// `onDrag` does, which tells no one where the pointer goes.
    private static var following: DragTrail?
    private static var followTimer: Timer?

    /// Follows the pointer with a trail until the mouse button comes up,
    /// for a drag whose moves this app is not told about.
    static func followPointerUntilRelease() {
        guard following == nil else { return }
        following = DragTrail()
        let timer = Timer(timeInterval: 1.0 / 120, repeats: true) { _ in
            MainActor.assumeIsolated { followPointer() }
        }
        followTimer = timer
        // Common modes, so it keeps firing while the drag tracks the mouse.
        RunLoop.main.add(timer, forMode: .common)
    }

    private static func followPointer() {
        guard let trail = following else { return }
        // The drag is over once the button comes up, or once Esc cancels
        // it while the button is still held.
        let escapeDown = CGEventSource.keyState(.combinedSessionState, key: 53)
        guard NSEvent.pressedMouseButtons & 1 != 0, !escapeDown else {
            followTimer?.invalidate()
            followTimer = nil
            trail.finish()
            following = nil
            return
        }
        trail.move(to: NSEvent.mouseLocation)
    }

    /// Lets the streak shrink away into the pointer's last place, then
    /// takes its window off the screen.
    func finish() {
        guard let window, let cursor else { return }
        self.window = nil
        self.cursor = nil
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
            cursor.stop()
            window.orderOut(nil)
        }
    }

    private func start(on screen: NSScreen) {
        let window = NSPanel(
            contentRect: screen.frame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = false
        window.ignoresMouseEvents = true
        window.sharingType = .none
        window.level = NSWindow.Level(rawValue: NSWindow.Level.screenSaver.rawValue + 1)
        window.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenAuxiliary]
        window.isReleasedWhenClosed = false
        window.animationBehavior = .none
        let view = NSView(frame: CGRect(origin: .zero, size: screen.frame.size))
        view.wantsLayer = true
        window.contentView = view
        window.orderFrontRegardless()
        let cursor = GlowCursor(showsHead: false)
        cursor.attach(to: view)
        self.window = window
        self.cursor = cursor
        screenFrame = screen.frame
    }
}

/// An invisible window over a card's place while the card is dragged: it
/// takes any drag let go over it and turns it down, so nothing is dropped
/// into the window behind and the card slides back.
@MainActor
final class DropGuard {
    private let window: NSPanel

    init(over rect: CGRect) {
        window = NSPanel(
            contentRect: rect,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        window.isOpaque = false
        // Not quite clear, so the window server counts it as there.
        window.backgroundColor = NSColor(white: 0, alpha: 0.01)
        window.hasShadow = false
        window.sharingType = .none
        window.level = .floating
        window.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenAuxiliary]
        window.isReleasedWhenClosed = false
        window.animationBehavior = .none
        window.contentView = RefusingDropView(frame: CGRect(origin: .zero, size: rect.size))
        window.orderFrontRegardless()
    }

    func remove() {
        window.orderOut(nil)
    }
}

/// Accepts every drag to hover and lets none drop.
private final class RefusingDropView: NSView {
    override init(frame: NSRect) {
        super.init(frame: frame)
        registerForDraggedTypes([.fileURL, .URL, .png, .tiff, .string])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation { [] }
    override func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation { [] }
    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool { false }
}
