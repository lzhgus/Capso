// App/Sources/Recording/CountdownWindow.swift
import AppKit
import SwiftUI

@MainActor
final class CountdownWindow: NSPanel {
    private let value: ValueHolder
    private var countdownTask: Task<Void, Never>?
    var onCancel: (() -> Void)?

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    /// Computes the countdown panel frame above `selectionRect`, clamped strictly inside `visibleFrame`.
    static func targetFrame(
        forSelectionRect selectionRect: CGRect,
        screenFrame: CGRect,
        visibleFrame: CGRect,
        size: CGSize = CountdownView.size
    ) -> CGRect {
        // Position centered horizontally on the selection, just above it.
        // selectionRect uses CG (top-left origin) coordinates relative to the screen.
        let viewY = screenFrame.height - selectionRect.minY  // top of selection in NS coords
        let x = screenFrame.origin.x + selectionRect.midX - size.width / 2
        let y = screenFrame.origin.y + viewY + 20  // 20pt above selection top

        // Clamp strictly inside visibleFrame so the HUD never overlaps the menu bar, notch, or Dock.
        let margin: CGFloat = 8
        let minX = visibleFrame.minX + margin
        let maxX = max(minX, visibleFrame.maxX - size.width - margin)
        let minY = visibleFrame.minY + margin
        let maxY = max(minY, visibleFrame.maxY - size.height - margin)

        let clampedX = max(minX, min(x, maxX))
        let clampedY = max(minY, min(y, maxY))
        return CGRect(x: clampedX, y: clampedY, width: size.width, height: size.height)
    }

    /// Create a countdown window positioned above the given selection rectangle on the given screen.
    init(selectionRect: CGRect, screen: NSScreen, onCancel: (() -> Void)? = nil) {
        self.value = ValueHolder(value: 3)
        self.onCancel = onCancel

        let frame = Self.targetFrame(
            forSelectionRect: selectionRect,
            screenFrame: screen.frame,
            visibleFrame: screen.visibleFrame,
            size: CountdownView.size
        )

        super.init(
            contentRect: frame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )

        self.animationBehavior = .none
        self.level = OverlayWindowLevel.countdownHUD
        self.isOpaque = false
        self.backgroundColor = .clear
        self.hasShadow = false
        self.ignoresMouseEvents = false
        self.acceptsMouseMovedEvents = true
        self.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        self.sharingType = .none
        self.hidesOnDeactivate = false

        let view = CountdownContent(holder: value) { [weak self] in
            self?.cancelByUserClick()
        }
        installContent(NSHostingView(rootView: view))
    }

    /// Run the countdown 3 → 2 → 1 then call `completion`.
    /// Each tick takes ~1 second.
    func runCountdown(completion: @escaping @MainActor () -> Void) {
        countdownTask?.cancel()
        value.startDate = Date()
        value.value = 3
        self.orderFrontRegardless()

        countdownTask = Task { @MainActor [weak self] in
            guard let self else { return }

            do {
                for number in [3, 2, 1] {
                    self.value.value = number
                    try await Task.sleep(for: .seconds(1))
                }
            } catch {
                self.countdownTask = nil
                return
            }

            guard !Task.isCancelled else { return }
            self.countdownTask = nil
            self.close()
            completion()
        }
    }

    func cancelByUserClick() {
        let handler = onCancel
        onCancel = nil
        cancel()
        handler?()
    }

    func cancel() {
        countdownTask?.cancel()
        countdownTask = nil
        close()
    }

    @MainActor
    final class ValueHolder: ObservableObject {
        @Published var startDate = Date()
        @Published var value: Int
        init(value: Int) { self.value = value }
    }
}

private struct CountdownContent: View {
    @ObservedObject var holder: CountdownWindow.ValueHolder
    let onCancel: () -> Void
    @State private var isHovering = false

    var body: some View {
        CountdownView(
            value: holder.value,
            startDate: holder.startDate,
            isRecording: true,
            showCancel: isHovering
        )
        .overlay(CountdownCancelClickOverlay(onTap: onCancel))
        .onHover { isHovering = $0 }
        .accessibilityAddTraits(.isButton)
        .accessibilityHint("Click to cancel")
        .accessibilityAction { onCancel() }
    }
}

/// First-mouse click handler so clicking the non-activating countdown HUD cancels immediately
/// without stealing focus or requiring a second click.
private struct CountdownCancelClickOverlay: NSViewRepresentable {
    let onTap: () -> Void

    func makeNSView(context: Context) -> CountdownCancelNSView {
        let view = CountdownCancelNSView()
        view.onTap = onTap
        return view
    }

    func updateNSView(_ nsView: CountdownCancelNSView, context: Context) {
        nsView.onTap = onTap
    }
}

@MainActor
private final class CountdownCancelNSView: NSView {
    var onTap: (() -> Void)?

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {
        // Claim the press so mouseUp arrives even on a non-activating panel.
    }

    override func mouseUp(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        if bounds.contains(point) {
            onTap?()
        }
    }
}
