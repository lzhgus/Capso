// App/Sources/QuickAccess/QuickAccessDragSourceView.swift
import AppKit
import SwiftUI

struct QuickAccessDragSourceView: NSViewRepresentable {
    let thumbnail: NSImage
    let dragImageSize: CGSize
    let fileURLProvider: () -> URL?
    let readyFileURLProvider: (() -> URL?)?
    let asyncFileURLProvider: (() async -> URL?)?
    let onPrepareDrag: (() -> Void)?
    let dragImageProvider: () -> NSImage?
    /// Called on a double click that did not turn into a drag.
    let onDoubleClick: (() -> Void)?
    let onDragStarted: () -> Void
    /// Called with `true` when the file was dropped somewhere, `false` when the drag was cancelled.
    let onDragEnded: (Bool) -> Void

    init(
        thumbnail: NSImage,
        dragImageSize: CGSize,
        fileURLProvider: @escaping () -> URL?,
        readyFileURLProvider: (() -> URL?)? = nil,
        asyncFileURLProvider: (() async -> URL?)? = nil,
        onPrepareDrag: (() -> Void)? = nil,
        dragImageProvider: @escaping () -> NSImage? = { nil },
        onDoubleClick: (() -> Void)? = nil,
        onDragStarted: @escaping () -> Void,
        onDragEnded: @escaping (Bool) -> Void
    ) {
        self.thumbnail = thumbnail
        self.dragImageSize = dragImageSize
        self.fileURLProvider = fileURLProvider
        self.readyFileURLProvider = readyFileURLProvider
        self.asyncFileURLProvider = asyncFileURLProvider
        self.onPrepareDrag = onPrepareDrag
        self.dragImageProvider = dragImageProvider
        self.onDoubleClick = onDoubleClick
        self.onDragStarted = onDragStarted
        self.onDragEnded = onDragEnded
    }

    func makeNSView(context: Context) -> DragSourceNSView {
        let view = DragSourceNSView(
            thumbnail: thumbnail,
            dragImageSize: dragImageSize,
            fileURLProvider: fileURLProvider,
            readyFileURLProvider: readyFileURLProvider,
            asyncFileURLProvider: asyncFileURLProvider,
            onPrepareDrag: onPrepareDrag,
            dragImageProvider: dragImageProvider,
            onDragStarted: onDragStarted,
            onDragEnded: onDragEnded
        )
        view.onDoubleClick = onDoubleClick
        return view
    }

    func updateNSView(_ nsView: DragSourceNSView, context: Context) {
        nsView.thumbnail = thumbnail
        nsView.dragImageSize = dragImageSize
        nsView.fileURLProvider = fileURLProvider
        nsView.readyFileURLProvider = readyFileURLProvider
        nsView.asyncFileURLProvider = asyncFileURLProvider
        nsView.onPrepareDrag = onPrepareDrag
        nsView.dragImageProvider = dragImageProvider
        nsView.onDoubleClick = onDoubleClick
        nsView.onDragStarted = onDragStarted
        nsView.onDragEnded = onDragEnded
    }
}

final class DragSourceNSView: NSView, NSDraggingSource {
    private static let dragStartThreshold: CGFloat = 4

    var thumbnail: NSImage
    var dragImageSize: CGSize
    var fileURLProvider: () -> URL?
    var readyFileURLProvider: (() -> URL?)?
    var asyncFileURLProvider: (() async -> URL?)?
    var onPrepareDrag: (() -> Void)?
    var dragImageProvider: () -> NSImage?
    var onDoubleClick: (() -> Void)?
    var onDragStarted: () -> Void
    var onDragEnded: (Bool) -> Void

    private var mouseDownEvent: NSEvent?
    private var isMouseDown = false
    private var isDragging = false
    private var dragAttemptID: UInt64 = 0
    private var pendingAsyncDragTask: Task<Void, Never>?
    private var dragPreviewCache = DragPreviewCache()

    init(
        thumbnail: NSImage,
        dragImageSize: CGSize,
        fileURLProvider: @escaping () -> URL?,
        readyFileURLProvider: (() -> URL?)? = nil,
        asyncFileURLProvider: (() async -> URL?)? = nil,
        onPrepareDrag: (() -> Void)? = nil,
        dragImageProvider: @escaping () -> NSImage?,
        onDragStarted: @escaping () -> Void,
        onDragEnded: @escaping (Bool) -> Void
    ) {
        self.thumbnail = thumbnail
        self.dragImageSize = dragImageSize
        self.fileURLProvider = fileURLProvider
        self.readyFileURLProvider = readyFileURLProvider
        self.asyncFileURLProvider = asyncFileURLProvider
        self.onPrepareDrag = onPrepareDrag
        self.dragImageProvider = dragImageProvider
        self.onDragStarted = onDragStarted
        self.onDragEnded = onDragEnded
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

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        if newWindow == nil {
            cancelPendingDrag()
        }
    }

    override func mouseDown(with event: NSEvent) {
        cancelPendingDrag()
        if event.modifierFlags.contains(.control) {
            super.mouseDown(with: event)
            return
        }
        mouseDownEvent = event
        isMouseDown = true
        onPrepareDrag?()
    }

    override func mouseDragged(with event: NSEvent) {
        guard let mouseDownEvent, !isDragging else { return }
        guard DragPreviewCache.dragDistance(from: mouseDownEvent, to: event) >= Self.dragStartThreshold else { return }

        if let readyFileURLProvider, let asyncFileURLProvider {
            if let readyURL = readyFileURLProvider() {
                self.mouseDownEvent = nil
                pendingAsyncDragTask?.cancel()
                pendingAsyncDragTask = nil
                beginDrag(for: readyURL, from: mouseDownEvent, previewImage: dragImageProvider() ?? thumbnail)
                return
            }

            guard pendingAsyncDragTask == nil else { return }
            let attemptID = dragAttemptID
            let startEvent = mouseDownEvent
            pendingAsyncDragTask = Task { @MainActor [weak self] in
                guard let self else { return }
                let resolvedURL = await asyncFileURLProvider()
                guard self.dragAttemptID == attemptID, !Task.isCancelled else { return }
                self.pendingAsyncDragTask = nil
                guard let resolvedURL,
                      self.isMouseDown,
                      !self.isDragging,
                      let window = self.window,
                      window.isVisible,
                      (NSEvent.pressedMouseButtons & 1) != 0 else {
                    self.cancelPendingDrag()
                    return
                }
                self.mouseDownEvent = nil
                self.beginDrag(for: resolvedURL, from: startEvent, previewImage: self.dragImageProvider() ?? self.thumbnail)
            }
            return
        }

        guard let fileURL = fileURLProvider() else { return }

        self.mouseDownEvent = nil
        beginDrag(for: fileURL, from: mouseDownEvent, previewImage: dragImageProvider() ?? thumbnail)
    }

    override func mouseUp(with event: NSEvent) {
        // A drag clears `mouseDownEvent`, so only a still click counts here.
        let wasClick = mouseDownEvent != nil
        cancelPendingDrag()
        if wasClick, event.clickCount == 2 {
            onDoubleClick?()
        }
    }

    private func cancelPendingDrag() {
        isMouseDown = false
        mouseDownEvent = nil
        dragAttemptID &+= 1
        pendingAsyncDragTask?.cancel()
        pendingAsyncDragTask = nil
    }

    func draggingSession(
        _ session: NSDraggingSession,
        sourceOperationMaskFor context: NSDraggingContext
    ) -> NSDragOperation {
        .copy
    }

    func ignoreModifierKeys(for session: NSDraggingSession) -> Bool { true }

    func draggingSession(
        _ session: NSDraggingSession,
        endedAt screenPoint: NSPoint,
        operation: NSDragOperation
    ) {
        guard isDragging else { return }
        isDragging = false
        onDragEnded(!operation.isEmpty)
    }

    private func beginDrag(for fileURL: URL, from event: NSEvent, previewImage: NSImage) {
        let draggingItem = NSDraggingItem(pasteboardWriter: fileURL as NSURL)
        draggingItem.setDraggingFrame(
            DragPreviewCache.draggingFrame(in: bounds, size: dragImageSize),
            contents: dragImage(previewImage: previewImage)
        )

        isDragging = true
        onDragStarted()
        let session = beginDraggingSession(with: [draggingItem], event: event, source: self)
        session.animatesToStartingPositionsOnCancelOrFail = true
        session.draggingFormation = .none
    }

    func dragImage(previewImage: NSImage) -> NSImage {
        dragPreviewCache.dragImage(previewImage: previewImage, size: dragImageSize, window: window)
    }
}

/// Shared drag-preview image renderer, cache, and geometry helpers used by
/// both Quick Access and Annotation Editor drag sources.
@MainActor
struct DragPreviewCache {
    private final class WeakImageBox {
        weak var image: NSImage?

        init(_ image: NSImage) {
            self.image = image
        }
    }

    private struct CachedEntry {
        let source: WeakImageBox
        let size: CGSize
        let scale: CGFloat
        let image: NSImage
    }

    private var cached: CachedEntry?

    mutating func dragImage(previewImage: NSImage, size: CGSize, window: NSWindow?) -> NSImage {
        let scale = max(1, window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2)
        if let cached,
           let cachedSource = cached.source.image,
           cachedSource === previewImage,
           cached.size == size,
           cached.scale == scale {
            return cached.image
        }

        let targetSize = NSSize(width: size.width, height: size.height)
        let rendered = Self.renderDragImage(previewImage: previewImage, size: targetSize, scale: scale)
        cached = CachedEntry(
            source: WeakImageBox(previewImage),
            size: size,
            scale: scale,
            image: rendered
        )
        return rendered
    }

    static func draggingFrame(in bounds: NSRect, size: CGSize) -> NSRect {
        let targetSize = NSSize(width: size.width, height: size.height)
        let origin = NSPoint(x: bounds.midX - targetSize.width / 2, y: bounds.midY - targetSize.height / 2)
        return NSRect(origin: origin, size: targetSize)
    }

    static func dragDistance(from startEvent: NSEvent, to currentEvent: NSEvent) -> CGFloat {
        let start = startEvent.locationInWindow
        let current = currentEvent.locationInWindow
        let dx = current.x - start.x
        let dy = current.y - start.y
        return sqrt(dx * dx + dy * dy)
    }

    private static func renderDragImage(previewImage: NSImage, size: NSSize, scale: CGFloat) -> NSImage {
        let pixelWidth = max(1, Int((size.width * scale).rounded()))
        let pixelHeight = max(1, Int((size.height * scale).rounded()))

        if let cgPreview = previewImage.cgImage(forProposedRect: nil, context: nil, hints: nil),
           let context = CGContext(
               data: nil,
               width: pixelWidth,
               height: pixelHeight,
               bitsPerComponent: 8,
               bytesPerRow: pixelWidth * 4,
               space: CGColorSpaceCreateDeviceRGB(),
               bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
           ) {
            context.scaleBy(x: scale, y: scale)
            let rect = CGRect(origin: .zero, size: size)
            let clipPath = CGPath(roundedRect: rect, cornerWidth: 7, cornerHeight: 7, transform: nil)
            context.addPath(clipPath)
            context.clip()

            context.setFillColor(CGColor(gray: 0, alpha: 0.12))
            context.fill(rect)

            context.interpolationQuality = .medium
            let drawRect = aspectFitRect(for: previewImage.size, in: rect)
            context.draw(cgPreview, in: drawRect)

            context.setStrokeColor(CGColor(gray: 0, alpha: 0.18))
            context.setLineWidth(1)
            context.addPath(clipPath)
            context.strokePath()

            if let output = context.makeImage() {
                return NSImage(cgImage: output, size: size)
            }
        }

        return NSImage(size: size, flipped: false) { rect in
            let clipPath = NSBezierPath(roundedRect: rect, xRadius: 7, yRadius: 7)
            clipPath.addClip()

            NSColor.black.withAlphaComponent(0.12).setFill()
            rect.fill()

            previewImage.draw(
                in: Self.aspectFitRect(for: previewImage.size, in: rect),
                from: .zero,
                operation: .sourceOver,
                fraction: 1,
                respectFlipped: true,
                hints: [.interpolation: NSImageInterpolation.medium]
            )

            NSColor.black.withAlphaComponent(0.18).setStroke()
            clipPath.lineWidth = 1
            clipPath.stroke()
            return true
        }
    }

    private static func aspectFitRect(for imageSize: NSSize, in bounds: NSRect) -> NSRect {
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
}
