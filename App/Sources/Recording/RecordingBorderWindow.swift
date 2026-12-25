// App/Sources/Recording/RecordingBorderWindow.swift
import AppKit
import QuartzCore

@MainActor
final class RecordingBorderWindow: NSPanel {
    static let borderWidth: CGFloat = 3
    // Gap between the stroke's inner edge and the capture rect so anti-aliasing
    // can't bleed red into the recorded video.
    static let safetyMargin: CGFloat = 2
    static var outset: CGFloat { borderWidth + safetyMargin }

    // `frame` is the capture rect. The window is expanded outward by
    // `outset` on each side; the stroke is drawn in the outer `borderWidth`
    // of the window, so the red pixels sit entirely outside the capture rect.
    init(frame: CGRect, screen: NSScreen) {
        let outsetFrame = frame.insetBy(dx: -Self.outset, dy: -Self.outset)
        super.init(
            contentRect: outsetFrame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )

        self.level = OverlayWindowLevel.recordingBorder
        self.isOpaque = false
        self.backgroundColor = .clear
        self.hasShadow = false
        self.ignoresMouseEvents = true
        self.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        // Prevent ScreenCaptureKit from capturing this window (macOS 14.2+).
        self.sharingType = .none
        // Avoid the default panel fade-in so the first captured frame never
        // sees a half-rendered border.
        self.animationBehavior = .none
        self.hidesOnDeactivate = false

        let borderView = RecordingBorderView(frame: NSRect(origin: .zero, size: outsetFrame.size))
        self.contentView = borderView
    }

    func show() {
        orderFrontRegardless()
    }
    func hide() { orderOut(nil) }
}

/// Pure GPU 4-strip border (zero full-screen CPU RGBA backing store allocation).
private final class RecordingBorderView: NSView {
    private static let disabledActions: [String: CAAction] = [
        "position": NSNull(),
        "bounds": NSNull(),
        "frame": NSNull(),
        "backgroundColor": NSNull(),
        "hidden": NSNull(),
    ]

    private let edgeLayers: [CALayer] = (0..<4).map { _ in CALayer() }
    private var lastLayoutSize: CGSize = .zero

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layerContentsRedrawPolicy = .never
        setupEdgeLayers()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        syncEdgeLayers()
    }

    override func layout() {
        super.layout()
        syncEdgeLayers()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let color = NSColor.systemRed.cgColor
            for edge in edgeLayers {
                edge.backgroundColor = color
            }
        }
    }

    private func setupEdgeLayers() {
        guard let rootLayer = layer else { return }
        rootLayer.actions = Self.disabledActions
        let color = NSColor.systemRed.cgColor
        for edge in edgeLayers {
            edge.actions = Self.disabledActions
            edge.backgroundColor = color
            rootLayer.addSublayer(edge)
        }
        syncEdgeLayers()
    }

    private func syncEdgeLayers() {
        let size = bounds.size
        guard size != lastLayoutSize else { return }
        lastLayoutSize = size
        let w = RecordingBorderWindow.borderWidth
        let sideHeight = max(0, size.height - w * 2)
        let frames: [CGRect] = [
            CGRect(x: 0, y: max(0, size.height - w), width: size.width, height: min(w, size.height)),
            CGRect(x: 0, y: 0, width: size.width, height: min(w, size.height)),
            CGRect(x: 0, y: w, width: min(w, size.width), height: sideHeight),
            CGRect(x: max(0, size.width - w), y: w, width: min(w, size.width), height: sideHeight),
        ]
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for (edge, rect) in zip(edgeLayers, frames) {
            edge.isHidden = rect.width <= 0 || rect.height <= 0
            edge.frame = rect
        }
        CATransaction.commit()
    }
}
