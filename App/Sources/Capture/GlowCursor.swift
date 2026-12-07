// App/Sources/Capture/GlowCursor.swift
import AppKit
import QuartzCore

/// The pointer on the area-capture overlay: a white cross whose four arms
/// are slim pointed ovals, glowing white. Moving it leaves a white streak
/// of light that chases it along its path. A dark rim and shadow under the
/// light keep both readable over white.
@MainActor
final class GlowCursor: NSObject {
    private let container = CALayer()
    private let streakShade = CAShapeLayer()
    private let streak = CAShapeLayer()
    private let head = CALayer()
    private let crossShade = CAShapeLayer()
    private let cross = CAShapeLayer()

    private struct Sample {
        let point: CGPoint
        let time: CFTimeInterval
    }

    /// Recent pointer positions, oldest first.
    private var samples: [Sample] = []
    private var displayLink: CADisplayLink?
    private weak var hostView: NSView?
    private var headPoint: CGPoint?
    /// False for a streak with no cross at its head, as behind a drag.
    private let showsHead: Bool

    /// How long a point of the streak lives behind the pointer.
    private static let streakDuration: CFTimeInterval = 0.28
    private static let streakWidth: CGFloat = 5
    /// Length of each arm, how far it swells, and the gap at the centre.
    private static let armLength: CGFloat = 16
    private static let armSwell: CGFloat = 2.3
    private static let centerGap: CGFloat = 3
    private static let headSize: CGFloat = (armLength + centerGap) * 2 + 24

    init(showsHead: Bool = true) {
        self.showsHead = showsHead
        super.init()
        container.masksToBounds = false
        container.zPosition = 1000

        // Streak: a dark shadow pass under a glowing white pass.
        Self.styleShade(streakShade)
        Self.styleLight(streak)
        container.addSublayer(streakShade)
        container.addSublayer(streak)

        // Head: the cross, drawn the same two ways.
        let size = Self.headSize
        head.bounds = CGRect(x: 0, y: 0, width: size, height: size)
        head.isHidden = true
        let path = Self.crossPath(center: CGPoint(x: size / 2, y: size / 2))
        for layer in [crossShade, cross] {
            layer.frame = head.bounds
            layer.path = path
            layer.shadowPath = path
        }
        Self.styleShade(crossShade)
        Self.styleLight(cross)
        // A hairline dark rim, so the white arms keep their edge on white.
        cross.strokeColor = NSColor.black.withAlphaComponent(0.4).cgColor
        cross.lineWidth = 0.5
        head.addSublayer(crossShade)
        head.addSublayer(cross)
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
        withoutAnimation { container.frame = view.bounds }
        let scale = view.window?.backingScaleFactor ?? 2
        for layer in [container, streakShade, streak, head, crossShade, cross] {
            layer.contentsScale = scale
        }
    }

    /// Moves the cursor to `point` in the host view, or hides it for nil.
    func move(to point: CGPoint?) {
        guard point != headPoint else { return }
        headPoint = point
        guard let point else {
            withoutAnimation { head.isHidden = true }
            samples.removeAll()
            redrawStreak()
            return
        }
        withoutAnimation {
            head.isHidden = !showsHead
            head.position = point
        }
        samples.append(Sample(point: point, time: CACurrentMediaTime()))
        startTicking()
        redrawStreak()
    }

    /// Stops the frame clock; call when the overlay goes away.
    func stop() {
        displayLink?.invalidate()
        displayLink = nil
        samples.removeAll()
    }

    // MARK: - Look

    /// White light with a white bloom around it.
    static func styleLight(_ layer: CAShapeLayer) {
        layer.fillColor = NSColor.white.cgColor
        layer.shadowColor = NSColor.white.cgColor
        layer.shadowOpacity = 1
        layer.shadowRadius = 6
        layer.shadowOffset = .zero
    }

    /// A soft dark halo under the light, for white backgrounds.
    static func styleShade(_ layer: CAShapeLayer) {
        layer.fillColor = NSColor.black.withAlphaComponent(0.35).cgColor
        layer.shadowColor = NSColor.black.cgColor
        layer.shadowOpacity = 0.6
        layer.shadowRadius = 3
        layer.shadowOffset = .zero
    }

    /// Four slim pointed ovals around `center`, with a small gap there.
    private static func crossPath(center: CGPoint) -> CGPath {
        let path = CGMutablePath()
        let start = CGPoint(x: centerGap, y: 0)
        let end = CGPoint(x: centerGap + armLength, y: 0)
        let mid = centerGap + armLength / 2
        for quarter in 0..<4 {
            let transform = CGAffineTransform(translationX: center.x, y: center.y)
                .rotated(by: CGFloat(quarter) * .pi / 2)
            path.move(to: start, transform: transform)
            path.addQuadCurve(to: end, control: CGPoint(x: mid, y: armSwell), transform: transform)
            path.addQuadCurve(to: start, control: CGPoint(x: mid, y: -armSwell), transform: transform)
            path.closeSubpath()
        }
        return path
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
        redrawStreak()
        if samples.isEmpty {
            displayLink?.invalidate()
            displayLink = nil
        }
    }

    private func redrawStreak() {
        let body = Self.taperedPath(samples, now: CACurrentMediaTime(), width: Self.streakWidth)
        withoutAnimation {
            for layer in [streakShade, streak] {
                layer.path = body
                layer.shadowPath = body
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
            let half = width * pow(life, 1.4) / 2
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
}
