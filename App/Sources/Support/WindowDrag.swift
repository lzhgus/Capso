// App/Sources/Support/WindowDrag.swift
import AppKit
import SwiftUI

/// Drags its window with the native window drag once the pointer moves; a press that never moves is a tap.
struct WindowDragHandle: NSViewRepresentable {
    var onTap: (() -> Void)?
    /// Receives the window's new origin in screen coordinates.
    var onDragEnded: ((NSPoint) -> Void)?

    final class HandleView: NSView {
        var onTap: (() -> Void)?
        var onDragEnded: ((NSPoint) -> Void)?
        /// Seam for unit tests to exercise drag completion without entering
        /// AppKit's live modal window-drag tracking loop.
        var performWindowDrag: (NSWindow, NSEvent) -> Void = { window, event in
            window.performDrag(with: event)
        }
        private var mouseDownEvent: NSEvent?
        private var isDragging = false

        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

        override func mouseDown(with event: NSEvent) {
            mouseDownEvent = event
            isDragging = false
        }

        override func mouseDragged(with event: NSEvent) {
            guard !isDragging, let mouseDownEvent, let window else { return }
            let start = mouseDownEvent.locationInWindow
            let current = event.locationInWindow
            guard hypot(current.x - start.x, current.y - start.y) >= 4 else { return }
            isDragging = true
            // `NSWindow.performDrag(with:)` runs a synchronous modal tracking loop
            // that consumes the terminating `mouseUp`, so `mouseUp(with:)` will
            // not fire after a drag completes.
            performWindowDrag(window, mouseDownEvent)
            isDragging = false
            self.mouseDownEvent = nil
            if window.isVisible {
                onDragEnded?(window.frame.origin)
            }
        }

        override func mouseUp(with event: NSEvent) {
            defer {
                mouseDownEvent = nil
                isDragging = false
            }
            guard mouseDownEvent != nil, !isDragging, let window, window.isVisible else { return }
            onTap?()
        }
    }

    func makeNSView(context: Context) -> HandleView {
        let view = HandleView()
        updateNSView(view, context: context)
        return view
    }

    func updateNSView(_ nsView: HandleView, context: Context) {
        nsView.onTap = onTap
        nsView.onDragEnded = onDragEnded
    }
}

extension View {
    /// Lets the empty space of this view drag its window; controls on top keep their clicks.
    func dragsWindow() -> some View {
        background(WindowDragHandle())
    }
}
