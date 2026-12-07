// App/Sources/Capture/SelectionFlash.swift
import AppKit
import QuartzCore

/// White light that marks a capture on its way: a streak that runs once
/// around a chosen area, a comet tail behind the card as it flies to the
/// corner, and the same running light around the card when it lands. It is
/// shown only once the image is taken and comes down before the next
/// capture, so it never lands in one.
@MainActor
enum SelectionFlash {
    /// Windows still animating; each removes itself when done.
    private static var live: [NSWindow] = []

    private static let runDuration: CFTimeInterval = 0.32
    private static let fadeDuration: CFTimeInterval = 0.3
    /// Room around the light for its glow.
    private static let margin: CGFloat = 24

    /// Takes any light still showing off the screen at once, before the
    /// next capture.
    static func dismissAll() {
        guard !live.isEmpty else { return }
        for window in live { remove(window) }
        live.removeAll()
        CATransaction.flush()
    }

    /// Runs the light once around `rect` (screen coordinates), then lights
    /// the whole edge and fades it, starting `delay` seconds from now. The
    /// timing is set on the layers up front, so a busy main thread cannot
    /// make the light late.
    static func show(around rect: CGRect, cornerRadius: CGFloat = 0, delay: CFTimeInterval = 0) {
        guard let (window, root, local) = makeWindow(around: rect) else { return }
        let total = animate(around: local, cornerRadius: cornerRadius, in: root, scale: window.backingScaleFactor, delay: delay)
        finish(window, after: delay + total)
    }

    /// Takes one light off the screen now, as when its card goes early.
    static func cancel(_ window: NSWindow?) {
        guard let window, live.contains(where: { $0 === window }) else { return }
        remove(window)
        live.removeAll { $0 === window }
    }

    /// A comet tail from `start` to `end` (screen coordinates) that keeps
    /// pace with a card flying the same way over `duration` with `timing`.
    /// It sits just under `card`, so the card hides the head and the tail
    /// streams out behind it, shrinking into the card as it lands.
    @discardableResult
    static func trail(
        from start: CGPoint,
        to end: CGPoint,
        duration: CFTimeInterval,
        timing: CAMediaTimingFunction,
        under card: NSWindow
    ) -> NSWindow? {
        guard hypot(end.x - start.x, end.y - start.y) > 20 else { return nil }
        let bounds = CGRect(
            x: min(start.x, end.x), y: min(start.y, end.y),
            width: abs(end.x - start.x), height: abs(end.y - start.y)
        )
        guard let (window, root, local) = makeWindow(around: bounds, level: card.level) else { return nil }
        window.order(.below, relativeTo: card.windowNumber)
        let path = CGMutablePath()
        path.move(to: CGPoint(x: start.x - bounds.minX + local.minX, y: start.y - bounds.minY + local.minY))
        path.addLine(to: CGPoint(x: end.x - bounds.minX + local.minX, y: end.y - bounds.minY + local.minY))

        // Thick and short near the card, thin and long further back, so the
        // tail tapers. A dark pass under it keeps it readable over white.
        let strands: [(width: CGFloat, lag: CFTimeInterval)] = [(8, 0.07), (4.5, 0.12), (2, 0.18)]
        let scale = window.backingScaleFactor
        let shade = strokeLayer(path, scale: scale, width: 10)
        styleShade(shade)
        var layers = [shade]
        for strand in strands {
            let light = strokeLayer(path, scale: scale, width: strand.width)
            styleLight(light, radius: 6)
            layers.append(light)
        }
        for layer in layers { root.addSublayer(layer) }

        let begin = CACurrentMediaTime()
        shade.add(comet(begin: begin, duration: duration, lag: strands[1].lag, timing: timing), forKey: "comet")
        for (layer, strand) in zip(layers.dropFirst(), strands) {
            layer.add(comet(begin: begin, duration: duration, lag: strand.lag, timing: timing), forKey: "comet")
        }
        finish(window, after: duration + (strands.map(\.lag).max() ?? 0))
        return window
    }

    /// Adds the running light and the glow around `rect` (in `root`'s
    /// space) and returns how long they take after `delay`.
    @discardableResult
    static func animate(
        around rect: CGRect,
        cornerRadius: CGFloat = 0,
        in root: CALayer,
        scale: CGFloat,
        delay: CFTimeInterval = 0
    ) -> CFTimeInterval {
        let edge = edgePath(rect, cornerRadius: cornerRadius)

        // The running streak, a dark pass under a glowing white pass.
        let shade = strokeLayer(edge, scale: scale, width: 3.5)
        styleShade(shade)
        let light = strokeLayer(edge, scale: scale, width: 2.5)
        styleLight(light, radius: 8)
        // The whole edge lighting up once the streak has gone round.
        let glow = glowLayers(edge, scale: scale)
        let layers = [shade, light] + glow
        for layer in layers { root.addSublayer(layer) }

        let start = CACurrentMediaTime() + delay
        for layer in [shade, light] {
            layer.add(run(start: start), forKey: "run")
        }
        let fade = fadeAnimation(begin: start + runDuration * 0.8, peak: 1)
        for layer in glow { layer.add(fade, forKey: "fade") }

        let total = runDuration * 0.8 + fadeDuration
        DispatchQueue.main.asyncAfter(deadline: .now() + delay + total) {
            for layer in layers { layer.removeFromSuperlayer() }
        }
        return total
    }

    // MARK: - Windows

    /// A clear, click-through window over `rect` (screen coordinates) with
    /// room for the glow, and `rect` in its root layer's space.
    private static func makeWindow(
        around rect: CGRect,
        level: NSWindow.Level = NSWindow.Level(rawValue: NSWindow.Level.screenSaver.rawValue + 1)
    ) -> (NSWindow, CALayer, CGRect)? {
        guard rect.width >= 4 || rect.height >= 4,
              NSScreen.screens.contains(where: { $0.frame.intersects(rect.insetBy(dx: -1, dy: -1)) }) else { return nil }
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
        window.level = level
        window.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenAuxiliary]
        window.isReleasedWhenClosed = false
        // Off the screen at once when hidden, with no fade that a capture could catch.
        window.animationBehavior = .none

        let view = NSView(frame: CGRect(origin: .zero, size: frame.size))
        view.wantsLayer = true
        window.contentView = view
        guard let root = view.layer else { return nil }

        live.append(window)
        window.orderFrontRegardless()
        return (window, root, CGRect(x: margin, y: margin, width: rect.width, height: rect.height))
    }

    private static func finish(_ window: NSWindow, after seconds: CFTimeInterval) {
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds + 0.05) {
            remove(window)
            live.removeAll { $0 === window }
        }
    }

    private static func remove(_ window: NSWindow) {
        window.parent?.removeChildWindow(window)
        window.orderOut(nil)
    }

    // MARK: - Paths and animations

    /// Clockwise from the top-left corner, with rounded corners when
    /// `cornerRadius` is above zero.
    static func edgePath(_ rect: CGRect, cornerRadius: CGFloat) -> CGPath {
        let radius = max(0, min(cornerRadius, rect.width / 2, rect.height / 2))
        let topLeft = CGPoint(x: rect.minX, y: rect.maxY)
        let topRight = CGPoint(x: rect.maxX, y: rect.maxY)
        let bottomRight = CGPoint(x: rect.maxX, y: rect.minY)
        let bottomLeft = CGPoint(x: rect.minX, y: rect.minY)
        let path = CGMutablePath()
        path.move(to: CGPoint(x: rect.minX + radius, y: rect.maxY))
        path.addArc(tangent1End: topRight, tangent2End: bottomRight, radius: radius)
        path.addArc(tangent1End: bottomRight, tangent2End: bottomLeft, radius: radius)
        path.addArc(tangent1End: bottomLeft, tangent2End: topLeft, radius: radius)
        path.addArc(tangent1End: topLeft, tangent2End: topRight, radius: radius)
        path.closeSubpath()
        return path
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

    /// The line drawing on along its path while its tail follows `lag`
    /// seconds behind, both on `timing`.
    private static func comet(
        begin: CFTimeInterval,
        duration: CFTimeInterval,
        lag: CFTimeInterval,
        timing: CAMediaTimingFunction
    ) -> CAAnimationGroup {
        let head = CABasicAnimation(keyPath: "strokeEnd")
        head.fromValue = 0
        head.toValue = 1
        head.duration = duration
        head.timingFunction = timing
        // Hold the head at the card while the tail catches up.
        head.fillMode = .forwards
        head.isRemovedOnCompletion = false
        let tail = CABasicAnimation(keyPath: "strokeStart")
        tail.fromValue = 0
        tail.toValue = 1
        tail.beginTime = lag
        tail.duration = duration
        tail.timingFunction = timing
        tail.fillMode = .both
        let group = CAAnimationGroup()
        group.animations = [head, tail]
        group.beginTime = begin
        group.duration = duration + lag
        group.fillMode = .forwards
        group.isRemovedOnCompletion = false
        return group
    }

    private static func fadeAnimation(begin: CFTimeInterval, peak: Float) -> CAKeyframeAnimation {
        let fade = CAKeyframeAnimation(keyPath: "opacity")
        fade.values = [0, peak, 0]
        fade.keyTimes = [0, 0.25, 1]
        fade.beginTime = begin
        fade.duration = fadeDuration
        return fade
    }

    // MARK: - Layers

    /// The whole edge drawn in light over a dark pass, hidden until faded in.
    private static func glowLayers(_ path: CGPath, scale: CGFloat) -> [CAShapeLayer] {
        let glowShade = strokeLayer(path, scale: scale, width: 3.5)
        styleShade(glowShade)
        let glow = strokeLayer(path, scale: scale, width: 2)
        styleLight(glow, radius: 10)
        for layer in [glowShade, glow] {
            layer.strokeEnd = 1
            layer.opacity = 0
        }
        return [glowShade, glow]
    }

    /// White light with a white bloom.
    private static func styleLight(_ layer: CAShapeLayer, radius: CGFloat) {
        layer.strokeColor = NSColor.white.cgColor
        layer.shadowColor = NSColor.white.cgColor
        layer.shadowOpacity = 1
        layer.shadowRadius = radius
    }

    /// A dark pass under the light, so it still reads over white.
    private static func styleShade(_ layer: CAShapeLayer) {
        layer.strokeColor = NSColor.black.withAlphaComponent(0.5).cgColor
        layer.shadowColor = NSColor.black.cgColor
        layer.shadowOpacity = 0.7
        layer.shadowRadius = 4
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
