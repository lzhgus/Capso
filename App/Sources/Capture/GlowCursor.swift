// App/Sources/Capture/GlowCursor.swift
import AppKit
import QuartzCore

/// The pointer on the area-capture overlay: a crisp point of light in a
/// circling rainbow ring. Moving it draws a rainbow streak that chases the
/// pointer along its path and throws off sparks; pressing pops a ring.
@MainActor
final class GlowCursor: NSObject {
    private let container = CALayer()
    private let streakGlow = CAShapeLayer()
    private let streakColor = CAGradientLayer()
    private let streakMask = CAShapeLayer()
    private let streakCore = CAShapeLayer()
    private let sparks = CAEmitterLayer()
    private let head = CALayer()
    private let ring = CAGradientLayer()
    private let ringMask = CAShapeLayer()
    private let dot = CALayer()

    private struct Sample {
        let point: CGPoint
        let time: CFTimeInterval
    }

    /// Recent pointer positions, oldest first.
    private var samples: [Sample] = []
    private var displayLink: CADisplayLink?
    private weak var hostView: NSView?
    private var headPoint: CGPoint?

    /// How long a point of the streak lives behind the pointer.
    private static let streakDuration: CFTimeInterval = 0.32
    private static let streakWidth: CGFloat = 9
    private static let ringDiameter: CGFloat = 22
    private static let dotDiameter: CGFloat = 5
    /// Pointer speed (points per second) at which sparks fly at full rate.
    private static let fullSparkSpeed: CGFloat = 900

    private static let rainbow: [CGColor] = RecordingRainbow.nsColors.map(\.cgColor)

    override init() {
        super.init()
        container.masksToBounds = false
        container.zPosition = 1000

        // Streak: a soft coloured glow, the rainbow body, and a hot white core.
        streakGlow.fillColor = NSColor.white.withAlphaComponent(0.18).cgColor
        streakGlow.shadowColor = NSColor(srgbRed: 1.0, green: 0.3, blue: 0.75, alpha: 1).cgColor
        streakGlow.shadowRadius = 9
        streakGlow.shadowOpacity = 0.9
        streakGlow.shadowOffset = .zero
        container.addSublayer(streakGlow)

        streakColor.type = .axial
        streakColor.colors = Self.rainbow
        streakColor.mask = streakMask
        container.addSublayer(streakColor)

        streakCore.fillColor = NSColor.white.withAlphaComponent(0.85).cgColor
        container.addSublayer(streakCore)

        // Sparks thrown off while moving.
        sparks.emitterShape = .point
        // Drawn normally, not added, so the sparks show on white too.
        sparks.renderMode = .oldestLast
        sparks.birthRate = 0
        sparks.emitterCells = Self.rainbow.dropLast().enumerated().map { index, color in
            let cell = CAEmitterCell()
            cell.name = "spark\(index)"
            cell.contents = Self.sparkImage
            cell.color = color
            cell.birthRate = 45
            cell.lifetime = 0.6
            cell.lifetimeRange = 0.2
            cell.velocity = 55
            cell.velocityRange = 45
            cell.emissionRange = .pi * 2
            cell.scale = 0.3
            cell.scaleRange = 0.14
            cell.scaleSpeed = -0.45
            cell.alphaSpeed = -1.6
            return cell
        }
        container.addSublayer(sparks)

        // Head: the exact point, in a circling rainbow ring.
        let ringBounds = CGRect(x: 0, y: 0, width: Self.ringDiameter, height: Self.ringDiameter)
        head.bounds = ringBounds
        head.isHidden = true
        ring.type = .conic
        ring.colors = Self.rainbow
        ring.startPoint = CGPoint(x: 0.5, y: 0.5)
        ring.endPoint = CGPoint(x: 0.5, y: 0)
        ring.frame = ringBounds
        ringMask.path = CGPath(ellipseIn: ringBounds.insetBy(dx: 1.5, dy: 1.5), transform: nil)
        ringMask.fillColor = nil
        ringMask.strokeColor = NSColor.black.cgColor
        ringMask.lineWidth = 2.2
        ring.mask = ringMask
        ring.shadowColor = NSColor.black.cgColor
        ring.shadowOpacity = 0.35
        ring.shadowRadius = 2
        ring.shadowOffset = .zero
        head.addSublayer(ring)

        let spin = CABasicAnimation(keyPath: "transform.rotation.z")
        spin.fromValue = 0
        spin.toValue = -2 * Double.pi
        spin.duration = 1.6
        spin.repeatCount = .infinity
        spin.isRemovedOnCompletion = false
        ring.add(spin, forKey: "circling")

        dot.bounds = CGRect(x: 0, y: 0, width: Self.dotDiameter, height: Self.dotDiameter)
        dot.position = CGPoint(x: ringBounds.midX, y: ringBounds.midY)
        dot.cornerRadius = Self.dotDiameter / 2
        dot.backgroundColor = NSColor.white.cgColor
        // A dark rim keeps the point visible on white.
        dot.borderColor = NSColor.black.withAlphaComponent(0.45).cgColor
        dot.borderWidth = 0.5
        dot.shadowColor = NSColor.white.cgColor
        dot.shadowOpacity = 0.9
        dot.shadowRadius = 4
        dot.shadowOffset = .zero
        head.addSublayer(dot)
        container.addSublayer(head)
    }

    /// Puts the cursor's layers on top of `view`'s own drawing.
    func attach(to view: NSView) {
        hostView = view
        view.wantsLayer = true
        view.layer?.addSublayer(container)
        layout()
    }

    func layout() {
        guard let view = hostView else { return }
        withoutAnimation {
            container.frame = view.bounds
            streakColor.frame = view.bounds
            streakMask.frame = view.bounds
            sparks.frame = view.bounds
        }
        let scale = view.window?.backingScaleFactor ?? 2
        for layer in [container, streakGlow, streakColor, streakMask, streakCore, sparks, head, ring, ringMask, dot] {
            layer.contentsScale = scale
        }
    }

    /// Moves the cursor to `point` in the host view, or hides it for nil.
    func move(to point: CGPoint?) {
        guard point != headPoint else { return }
        headPoint = point
        guard let point else {
            // Sparks already in the air go too, not just new ones.
            withoutAnimation {
                head.isHidden = true
                sparks.isHidden = true
            }
            samples.removeAll()
            sparks.birthRate = 0
            redrawStreak()
            return
        }
        withoutAnimation {
            if sparks.isHidden {
                // Start the sparks afresh rather than showing old ones again.
                sparks.emitterCells = sparks.emitterCells
                sparks.isHidden = false
            }
            head.isHidden = false
            head.position = point
            sparks.emitterPosition = point
        }
        let now = CACurrentMediaTime()
        if let last = samples.last {
            let elapsed = max(now - last.time, 1.0 / 240)
            let speed = hypot(point.x - last.point.x, point.y - last.point.y) / CGFloat(elapsed)
            sparks.birthRate = Float(min(1, speed / Self.fullSparkSpeed))
        }
        samples.append(Sample(point: point, time: now))
        startTicking()
        redrawStreak()
    }

    /// A ring of light bursting out from `point`, for a press.
    func burst(at point: CGPoint) {
        let pop = CAShapeLayer()
        let size = Self.ringDiameter
        pop.bounds = CGRect(x: 0, y: 0, width: size, height: size)
        pop.position = point
        pop.path = CGPath(ellipseIn: pop.bounds.insetBy(dx: 1, dy: 1), transform: nil)
        pop.fillColor = nil
        pop.strokeColor = NSColor.white.cgColor
        pop.lineWidth = 2
        pop.shadowColor = NSColor(srgbRed: 0.55, green: 0.35, blue: 1.0, alpha: 1).cgColor
        pop.shadowOpacity = 1
        pop.shadowRadius = 6
        pop.shadowOffset = .zero
        pop.contentsScale = container.contentsScale
        container.addSublayer(pop)

        let grow = CABasicAnimation(keyPath: "transform.scale")
        grow.fromValue = 0.5
        grow.toValue = 2.6
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 1
        fade.toValue = 0
        let group = CAAnimationGroup()
        group.animations = [grow, fade]
        group.duration = 0.38
        group.timingFunction = CAMediaTimingFunction(name: .easeOut)
        group.fillMode = .forwards
        group.isRemovedOnCompletion = false
        CATransaction.begin()
        CATransaction.setCompletionBlock { pop.removeFromSuperlayer() }
        pop.add(group, forKey: "pop")
        CATransaction.commit()
    }

    /// Stops the frame clock; call when the overlay goes away.
    func stop() {
        displayLink?.invalidate()
        displayLink = nil
        samples.removeAll()
        sparks.birthRate = 0
    }

    // MARK: - Streak

    private func startTicking() {
        guard displayLink == nil, let view = hostView else { return }
        let link = view.displayLink(target: self, selector: #selector(tick))
        link.add(to: .main, forMode: .common)
        displayLink = link
    }

    @objc private func tick() {
        let now = CACurrentMediaTime()
        samples.removeAll { now - $0.time > Self.streakDuration }
        // Sparks only fly while the pointer is actually moving.
        if let last = samples.last, now - last.time > 0.05 {
            sparks.birthRate = 0
        }
        redrawStreak()
        if samples.isEmpty {
            sparks.birthRate = 0
            displayLink?.invalidate()
            displayLink = nil
        }
    }

    private func redrawStreak() {
        let now = CACurrentMediaTime()
        let body = Self.taperedPath(samples, now: now, width: Self.streakWidth)
        let core = Self.taperedPath(samples, now: now, width: Self.streakWidth * 0.35)
        withoutAnimation {
            streakGlow.path = body
            streakGlow.shadowPath = body
            streakMask.path = body
            streakCore.path = core
            // Run the rainbow from the tail to the head.
            if let tail = samples.first?.point, let tip = samples.last?.point,
               let bounds = hostView?.bounds, bounds.width > 0, bounds.height > 0 {
                streakColor.startPoint = CGPoint(x: tail.x / bounds.width, y: tail.y / bounds.height)
                streakColor.endPoint = CGPoint(x: tip.x / bounds.width, y: tip.y / bounds.height)
            }
        }
    }

    /// A ribbon through `samples` that is `width` wide at the newest point
    /// and narrows to nothing as points age out.
    private static func taperedPath(_ samples: [Sample], now: CFTimeInterval, width: CGFloat) -> CGPath? {
        guard samples.count >= 2 else { return nil }
        var left: [CGPoint] = []
        var right: [CGPoint] = []
        for (index, sample) in samples.enumerated() {
            let previous = samples[max(index - 1, 0)].point
            let next = samples[min(index + 1, samples.count - 1)].point
            var dx = next.x - previous.x
            var dy = next.y - previous.y
            let length = hypot(dx, dy)
            if length < 0.001 { dx = 1; dy = 0 } else { dx /= length; dy /= length }
            let life = max(0, 1 - CGFloat((now - sample.time) / streakDuration))
            let half = width * pow(life, 1.3) / 2
            left.append(CGPoint(x: sample.point.x - dy * half, y: sample.point.y + dx * half))
            right.append(CGPoint(x: sample.point.x + dy * half, y: sample.point.y - dx * half))
        }
        let path = CGMutablePath()
        path.move(to: left[0])
        for point in left.dropFirst() { path.addLine(to: point) }
        for point in right.reversed() { path.addLine(to: point) }
        path.closeSubpath()
        return path
    }

    private func withoutAnimation(_ changes: () -> Void) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        changes()
        CATransaction.commit()
    }

    /// A soft round spark: white in the middle, fading out to the edge.
    private static let sparkImage: CGImage? = {
        let size = 32
        guard let context = CGContext(
            data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ), let gradient = CGGradient(
            colorsSpace: CGColorSpaceCreateDeviceRGB(),
            colors: [CGColor(gray: 1, alpha: 1), CGColor(gray: 1, alpha: 0.35), CGColor(gray: 1, alpha: 0)] as CFArray,
            locations: [0, 0.35, 1]
        ) else { return nil }
        let center = CGPoint(x: CGFloat(size) / 2, y: CGFloat(size) / 2)
        context.drawRadialGradient(
            gradient, startCenter: center, startRadius: 0,
            endCenter: center, endRadius: CGFloat(size) / 2, options: []
        )
        return context.makeImage()
    }()
}
