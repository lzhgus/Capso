// App/Sources/Capture/SelectionFlash.swift
import AppKit
import QuartzCore

/// When an area is chosen, a streak of white light runs once around its
/// edge and the edge glows and fades. It is shown only once the image is
/// taken and comes down before the next capture, so it never lands in one.
@MainActor
enum SelectionFlash {
    /// Windows still animating; each removes itself when done.
    private static var live: [NSWindow] = []

    private static let runDuration: CFTimeInterval = 0.42
    private static let fadeDuration: CFTimeInterval = 0.3
    /// Room around the rect for the glow.
    private static let margin: CGFloat = 24

    /// Takes any light still showing off the screen at once, before the
    /// next capture.
    static func dismissAll() {
        guard !live.isEmpty else { return }
        for window in live { window.orderOut(nil) }
        live.removeAll()
        CATransaction.flush()
    }

    /// `rect` is in screen coordinates.
    static func show(around rect: CGRect) {
        guard rect.width >= 4, rect.height >= 4,
              NSScreen.screens.contains(where: { $0.frame.intersects(rect) }) else { return }
        let frame = rect.insetBy(dx: -margin, dy: -margin)
        let window = NSPanel(
            contentRect: frame,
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

        let view = NSView(frame: CGRect(origin: .zero, size: frame.size))
        view.wantsLayer = true
        window.contentView = view
        guard let root = view.layer else { return }

        live.append(window)
        window.orderFrontRegardless()
        let local = CGRect(x: margin, y: margin, width: rect.width, height: rect.height)
        let total = animate(around: local, in: root, scale: window.backingScaleFactor)
        DispatchQueue.main.asyncAfter(deadline: .now() + total + 0.05) {
            window.orderOut(nil)
            live.removeAll { $0 === window }
        }
    }

    /// Adds the running light and the glow around `rect` (in `root`'s
    /// space) and returns how long they take.
    @discardableResult
    static func animate(around rect: CGRect, in root: CALayer, scale: CGFloat) -> CFTimeInterval {
        // Clockwise from the top-left corner.
        let edge = CGMutablePath()
        edge.move(to: CGPoint(x: rect.minX, y: rect.maxY))
        edge.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY))
        edge.addLine(to: CGPoint(x: rect.maxX, y: rect.minY))
        edge.addLine(to: CGPoint(x: rect.minX, y: rect.minY))
        edge.closeSubpath()

        // The running streak, a dark pass under a glowing white pass.
        let shade = shadeLayer(edge, scale: scale)
        let light = strokeLayer(edge, scale: scale, width: 2.5)
        light.strokeColor = NSColor.white.cgColor
        light.shadowColor = NSColor.white.cgColor
        light.shadowOpacity = 1
        light.shadowRadius = 8
        // The whole edge lighting up once the streak has gone round.
        let glow = strokeLayer(edge, scale: scale, width: 2)
        glow.strokeColor = NSColor.white.cgColor
        glow.shadowColor = NSColor.white.cgColor
        glow.shadowOpacity = 1
        glow.shadowRadius = 10
        glow.strokeEnd = 1
        glow.opacity = 0
        let glowShade = shadeLayer(edge, scale: scale)
        glowShade.strokeEnd = 1
        glowShade.opacity = 0
        let layers = [shade, light, glowShade, glow]
        for layer in layers { root.addSublayer(layer) }

        let start = CACurrentMediaTime()
        for layer in [shade, light] {
            layer.add(run(start: start), forKey: "run")
        }
        let fade = CAKeyframeAnimation(keyPath: "opacity")
        fade.values = [0, 1, 0]
        fade.keyTimes = [0, 0.25, 1]
        fade.beginTime = start + runDuration * 0.8
        fade.duration = fadeDuration
        glow.add(fade, forKey: "fade")
        glowShade.add(fade, forKey: "fade")

        let total = runDuration * 0.8 + fadeDuration
        DispatchQueue.main.asyncAfter(deadline: .now() + total) {
            for layer in layers { layer.removeFromSuperlayer() }
        }
        return total
    }

    /// A segment of the edge that runs once round it: the head draws on,
    /// the tail follows a beat behind.
    private static func run(start: CFTimeInterval) -> CAAnimationGroup {
        let head = CABasicAnimation(keyPath: "strokeEnd")
        head.fromValue = 0
        head.toValue = 1
        head.duration = runDuration * 0.75
        head.fillMode = .forwards
        let tail = CABasicAnimation(keyPath: "strokeStart")
        tail.fromValue = 0
        tail.toValue = 1
        tail.beginTime = runDuration * 0.25
        tail.duration = runDuration * 0.75
        tail.fillMode = .backwards
        let group = CAAnimationGroup()
        group.animations = [head, tail]
        group.beginTime = start
        group.duration = runDuration
        group.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        group.fillMode = .forwards
        group.isRemovedOnCompletion = false
        return group
    }

    /// A dark pass under the light, so it still reads over white.
    private static func shadeLayer(_ path: CGPath, scale: CGFloat) -> CAShapeLayer {
        let layer = strokeLayer(path, scale: scale, width: 3.5)
        layer.strokeColor = NSColor.black.withAlphaComponent(0.5).cgColor
        layer.shadowColor = NSColor.black.cgColor
        layer.shadowOpacity = 0.7
        layer.shadowRadius = 4
        return layer
    }

    private static func strokeLayer(_ path: CGPath, scale: CGFloat, width: CGFloat) -> CAShapeLayer {
        let layer = CAShapeLayer()
        layer.path = path
        layer.fillColor = nil
        layer.lineWidth = width
        layer.lineCap = .round
        layer.lineJoin = .round
        layer.strokeEnd = 0
        layer.shadowOffset = .zero
        layer.contentsScale = scale
        return layer
    }
}
