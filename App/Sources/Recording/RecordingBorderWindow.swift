// App/Sources/Recording/RecordingBorderWindow.swift
import AppKit
import QuartzCore

/// Rainbow light that keeps circling the recorded area while recording.
///
/// The window is excluded from the capture (`sharingType` and the
/// SCContentFilter exclusion), so the glow never ends up in the video.
@MainActor
final class RecordingBorderWindow: NSPanel {
    static let borderWidth: CGFloat = 3
    // Gap between the stroke's inner edge and the capture rect so anti-aliasing
    // can't bleed into the recorded video when the area sits inside the screen.
    static let safetyMargin: CGFloat = 2
    static var outset: CGFloat { borderWidth + safetyMargin }

    // `frame` is the capture rect. The window is expanded outward by
    // `outset` on each side so the light sits outside the capture rect. Where
    // that would leave the screen (full-screen recording), the window is
    // clipped to the screen so the light runs along the screen edge instead.
    init(frame: CGRect, screen: NSScreen) {
        let outsetFrame = frame.insetBy(dx: -Self.outset, dy: -Self.outset)
        let visibleFrame = outsetFrame.intersection(screen.frame)
        let windowFrame = visibleFrame.isNull ? outsetFrame : visibleFrame
        super.init(
            contentRect: windowFrame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )

        self.level = .statusBar
        self.isOpaque = false
        self.backgroundColor = .clear
        self.hasShadow = false
        self.ignoresMouseEvents = true
        self.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        // Prevent ScreenCaptureKit from capturing this window (macOS 14.2+).
        self.sharingType = RecordingOverlayCapture.sharingType
        // Avoid the default panel fade-in so the first captured frame never
        // sees a half-rendered border.
        self.animationBehavior = .none

        let borderView = RecordingBorderView(frame: NSRect(origin: .zero, size: windowFrame.size))
        self.contentView = borderView
    }

    func show() {
        orderFrontRegardless()
    }
    func hide() { orderOut(nil) }
}

private final class RecordingBorderView: NSView {
    private static let rainbow: [CGColor] = [
        NSColor(srgbRed: 0.20, green: 0.55, blue: 1.00, alpha: 1),
        NSColor(srgbRed: 0.55, green: 0.35, blue: 1.00, alpha: 1),
        NSColor(srgbRed: 1.00, green: 0.25, blue: 0.60, alpha: 1),
        NSColor(srgbRed: 1.00, green: 0.45, blue: 0.20, alpha: 1),
        NSColor(srgbRed: 1.00, green: 0.80, blue: 0.20, alpha: 1),
        NSColor(srgbRed: 0.30, green: 0.85, blue: 0.55, alpha: 1),
        NSColor(srgbRed: 0.20, green: 0.55, blue: 1.00, alpha: 1),
    ].map(\.cgColor)

    /// One lap around the frame.
    private static let lapDuration: CFTimeInterval = 4

    private let sharpLight = CALayer()
    private let softLight = CALayer()
    private let sharpMask = CAShapeLayer()
    private let softMask = CAShapeLayer()
    private let sharpGradient = CAGradientLayer()
    private let softGradient = CAGradientLayer()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = .clear

        configure(light: softLight, gradient: softGradient, mask: softMask)
        configure(light: sharpLight, gradient: sharpGradient, mask: sharpMask)
        // The soft layer is a wide, blurred copy that reads as a glow.
        softLight.opacity = 0.55
        softMask.shadowColor = .black
        softMask.shadowOpacity = 1
        softMask.shadowRadius = 7
        softMask.shadowOffset = .zero

        layoutLights()
        startCircling()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func layout() {
        super.layout()
        layoutLights()
    }

    private func configure(light: CALayer, gradient: CAGradientLayer, mask: CAShapeLayer) {
        gradient.type = .conic
        gradient.colors = Self.rainbow
        gradient.startPoint = CGPoint(x: 0.5, y: 0.5)
        gradient.endPoint = CGPoint(x: 0.5, y: 0)
        light.addSublayer(gradient)

        mask.fillColor = nil
        mask.strokeColor = NSColor.black.cgColor
        light.mask = mask
        layer?.addSublayer(light)
    }

    private func layoutLights() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let width = RecordingBorderWindow.borderWidth
        // Keep the stroke in the outer `borderWidth` of the window.
        let path = CGPath(rect: bounds.insetBy(dx: width / 2, dy: width / 2), transform: nil)
        // A square that covers the frame at any angle, so rotating it never
        // shows a corner.
        let side = hypot(bounds.width, bounds.height)
        let square = CGRect(x: bounds.midX - side / 2, y: bounds.midY - side / 2, width: side, height: side)

        for (light, gradient, mask, lineWidth) in [
            (softLight, softGradient, softMask, width * 3),
            (sharpLight, sharpGradient, sharpMask, width),
        ] {
            light.frame = bounds
            mask.frame = bounds
            mask.path = path
            mask.lineWidth = lineWidth
            gradient.bounds = CGRect(origin: .zero, size: square.size)
            gradient.position = CGPoint(x: square.midX, y: square.midY)
        }
        CATransaction.commit()
    }

    private func startCircling() {
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
        for gradient in [softGradient, sharpGradient] {
            let spin = CABasicAnimation(keyPath: "transform.rotation.z")
            spin.fromValue = 0
            spin.toValue = -2 * Double.pi
            spin.duration = Self.lapDuration
            spin.repeatCount = .infinity
            spin.isRemovedOnCompletion = false
            gradient.add(spin, forKey: "circling")
        }
    }
}
