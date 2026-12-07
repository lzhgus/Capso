// App/Sources/QuickAccess/PileDragImage.swift
import AppKit
import QuartzCore

/// What the pointer carries while the whole pile is dragged by its frame.
/// The cards lift off from where they stand and squeeze into one small,
/// tidy pile under the pointer, each a little turned, with the count on
/// top. Dropped somewhere, the pile pops into the pointer and is gone; let
/// go where it cannot land, the cards fly back to their places.
///
/// AppKit's own drag images are left blank for this: drawn by AppKit, the
/// cards would stay spread out the size they are on the frame.
@MainActor
final class PileDragImage {
    /// One card: its picture and where it stands, in screen coordinates.
    struct Card {
        let image: NSImage
        let frame: CGRect
    }

    /// How small each card gets in the pile.
    private static let pileScale: CGFloat = 0.42
    /// How far the pile sits from the pointer, so the pointer stays on its
    /// top-left corner rather than hiding the picture.
    private static let pileOffset = CGPoint(x: 18, y: -18)
    /// Turns for the cards from the top down; the cards under the fourth
    /// lie hidden right beneath it.
    private static let turns: [CGFloat] = [0, -8, 7, -4]
    private static let steps: [CGPoint] = [
        CGPoint(x: 0, y: 0), CGPoint(x: -7, y: -4), CGPoint(x: 7, y: -7), CGPoint(x: -2, y: -10),
    ]

    private let window: NSPanel
    private let container = CALayer()
    private var cardLayers: [CALayer] = []
    private let cards: [Card]
    private var badge: CALayer?
    /// The screen the cards stand on, where they fly back to.
    private let homeFrame: CGRect
    /// How far the gathered pile, count included, reaches around the
    /// pointer; the pile is kept inside the screen by it.
    private var pileExtent: CGRect = .null

    /// Shows `cards` (oldest first) where they stand and gathers them under
    /// `pointer` (screen coordinates).
    init(cards: [Card], pointer: CGPoint) {
        self.cards = cards
        let screen = NSScreen.screens.first(where: { $0.frame.contains(pointer) })
            ?? NSScreen.main ?? NSScreen.screens[0]
        window = Self.makeWindow(on: screen)
        homeFrame = screen.frame
        let root = CALayer()
        window.contentView?.layer = root
        window.contentView?.wantsLayer = true

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        container.bounds = .zero
        container.position = local(pointer)
        root.addSublayer(container)
        for card in cards {
            let layer = CALayer()
            layer.contents = card.image
            layer.contentsGravity = .resize
            layer.bounds = CGRect(origin: .zero, size: card.frame.size)
            layer.position = offset(of: card.frame, from: pointer)
            layer.shadowColor = NSColor.black.cgColor
            layer.shadowOpacity = 0.35
            layer.shadowRadius = 10
            layer.shadowOffset = CGSize(width: 0, height: -3)
            container.addSublayer(layer)
            cardLayers.append(layer)
        }
        CATransaction.commit()
        window.orderFrontRegardless()
        gather()
    }

    /// Carries the pile to `screenPoint`, moving to another screen with it.
    func move(to screenPoint: CGPoint) {
        if !window.frame.contains(screenPoint),
           let screen = NSScreen.screens.first(where: { $0.frame.contains(screenPoint) }) {
            window.setFrame(screen.frame, display: false)
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        // The slide inside the screen's edge from `gather()` would keep the
        // pile on its way there and leave the pointer behind: the pointer
        // leads from its first move on.
        container.removeAnimation(forKey: "position")
        container.position = keptOnScreen(local(screenPoint))
        CATransaction.commit()
    }

    /// `point` (inside the window) moved just far enough that the whole
    /// pile, count included, stays on the screen near its edges.
    private func keptOnScreen(_ point: CGPoint) -> CGPoint {
        guard !pileExtent.isNull else { return point }
        let size = window.frame.size
        let margin: CGFloat = 4
        func clamp(_ value: CGFloat, _ low: CGFloat, _ high: CGFloat) -> CGFloat {
            low <= high ? min(max(value, low), high) : value
        }
        return CGPoint(
            x: clamp(point.x, margin - pileExtent.minX, size.width - margin - pileExtent.maxX),
            y: clamp(point.y, margin - pileExtent.minY, size.height - margin - pileExtent.maxY)
        )
    }

    /// The pile landed somewhere: it swells for a moment, then pops into
    /// the pointer and is gone.
    func pop(then done: @escaping () -> Void) {
        let duration = 0.24
        let shrink = CAKeyframeAnimation(keyPath: "transform.scale")
        shrink.values = [1, 1.1, 0.08]
        shrink.keyTimes = [0, 0.3, 1]
        shrink.timingFunctions = [
            CAMediaTimingFunction(name: .easeOut),
            CAMediaTimingFunction(name: .easeIn),
        ]
        let fade = CAKeyframeAnimation(keyPath: "opacity")
        fade.values = [1, 1, 0]
        fade.keyTimes = [0, 0.45, 1]
        let group = CAAnimationGroup()
        group.animations = [shrink, fade]
        group.duration = duration
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        container.opacity = 0
        CATransaction.commit()
        container.add(group, forKey: "pop")
        done()
        close(after: duration + 0.05)
    }

    /// The pile came to nothing: the cards fly back to where they stood,
    /// and `done` runs as they get there.
    func returnHome(then done: @escaping () -> Void) {
        // Let go on another screen, the pile comes back on the cards' own
        // screen, setting off from its nearest edge, so the whole way home
        // shows.
        if window.frame != homeFrame {
            let seen = screenPoint(of: container.position)
            window.setFrame(homeFrame, display: false)
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            container.position = keptOnScreen(local(seen))
            CATransaction.commit()
        }
        let pointer = screenPoint(of: container.position)
        // Cancelled while the cards were still gathering: they set off home
        // from where they are seen, not from where the gathering was going.
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for layer in cardLayers {
            if let seen = layer.presentation() {
                layer.position = seen.position
                layer.transform = seen.transform
            }
            layer.removeAllAnimations()
        }
        badge?.removeAllAnimations()
        CATransaction.commit()
        let duration = 0.32
        CATransaction.begin()
        CATransaction.setAnimationDuration(duration)
        CATransaction.setAnimationTimingFunction(CAMediaTimingFunction(controlPoints: 0.2, 0.9, 0.3, 1))
        for (layer, card) in zip(cardLayers, cards) {
            layer.position = offset(of: card.frame, from: pointer)
            layer.transform = CATransform3DIdentity
        }
        badge?.opacity = 0
        CATransaction.commit()
        DispatchQueue.main.asyncAfter(deadline: .now() + duration) { [self] in
            done()
            close(after: 0.06)
        }
    }

    // MARK: - Gathering

    private func gather() {
        let count = cardLayers.count
        let now = CACurrentMediaTime()
        // Top of the pile first: the newest card is the last one.
        for (index, layer) in cardLayers.enumerated() {
            let depth = min(count - 1 - index, Self.turns.count - 1)
            let step = Self.steps[depth]
            let target = CGPoint(x: Self.pileOffset.x + step.x, y: Self.pileOffset.y + step.y)
            let angle = Self.turns[depth] * .pi / 180
            var transform = CATransform3DMakeScale(Self.pileScale, Self.pileScale, 1)
            transform = CATransform3DRotate(transform, angle, 0, 0, 1)
            let delay = Double(count - 1 - index) * 0.025

            let move = CASpringAnimation(keyPath: "position")
            move.fromValue = NSValue(point: layer.position)
            move.toValue = NSValue(point: target)
            let turn = CASpringAnimation(keyPath: "transform")
            turn.fromValue = NSValue(caTransform3D: layer.transform)
            turn.toValue = NSValue(caTransform3D: transform)
            for spring in [move, turn] {
                spring.damping = 20
                spring.stiffness = 320
                spring.mass = 1
                spring.duration = spring.settlingDuration
                spring.beginTime = now + delay
                spring.fillMode = .backwards
            }
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer.position = target
            layer.transform = transform
            layer.shadowRadius = 6
            CATransaction.commit()
            layer.add(move, forKey: "gather.position")
            layer.add(turn, forKey: "gather.transform")
            // Turned a little, a card reaches a few points past its box.
            let size = CGSize(width: layer.bounds.width * Self.pileScale, height: layer.bounds.height * Self.pileScale)
            let box = CGRect(x: target.x - size.width / 2, y: target.y - size.height / 2, width: size.width, height: size.height)
            pileExtent = pileExtent.union(box.insetBy(dx: -10, dy: -10))
        }
        if count > 1, let top = cards.last {
            addBadge(count: count, over: top.frame.size)
        }
        // Gathered near the screen's edge, the pile slides inside it
        // without waiting for the pointer to move. It slides while the
        // cards fly, so each still lifts off from where it stood.
        CATransaction.begin()
        CATransaction.setAnimationDuration(0.3)
        CATransaction.setAnimationTimingFunction(CAMediaTimingFunction(name: .easeOut))
        container.position = keptOnScreen(container.position)
        CATransaction.commit()
    }

    /// A small white pill with how many cards the pile holds, on the top
    /// card's corner.
    private func addBadge(count: Int, over cardSize: CGSize) {
        let text = CATextLayer()
        text.string = "\(count)"
        text.font = NSFont.systemFont(ofSize: 12, weight: .bold)
        text.fontSize = 12
        text.foregroundColor = NSColor.black.cgColor
        text.alignmentMode = .center
        text.contentsScale = window.backingScaleFactor
        let width = max(22, CGFloat(String(count).count) * 8 + 14)
        let pill = CALayer()
        pill.bounds = CGRect(x: 0, y: 0, width: width, height: 22)
        pill.cornerRadius = 11
        pill.backgroundColor = NSColor.white.cgColor
        pill.shadowColor = NSColor.black.cgColor
        pill.shadowOpacity = 0.3
        pill.shadowRadius = 4
        pill.shadowOffset = CGSize(width: 0, height: -1)
        text.frame = pill.bounds.offsetBy(dx: 0, dy: -3)
        pill.addSublayer(text)
        let half = CGSize(width: cardSize.width * Self.pileScale / 2, height: cardSize.height * Self.pileScale / 2)
        pill.position = CGPoint(x: Self.pileOffset.x + half.width - 4, y: Self.pileOffset.y + half.height - 4)
        container.addSublayer(pill)
        pileExtent = pileExtent.union(pill.frame)
        badge = pill

        let pop = CASpringAnimation(keyPath: "transform.scale")
        pop.fromValue = 0.2
        pop.toValue = 1
        pop.damping = 12
        pop.stiffness = 300
        pop.duration = pop.settlingDuration
        pop.beginTime = CACurrentMediaTime() + 0.12
        pop.fillMode = .backwards
        pill.add(pop, forKey: "pop")
    }

    // MARK: - Window

    private func close(after delay: Double) {
        let window = window
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
            window.orderOut(nil)
        }
    }

    /// `point` (screen coordinates) inside the window.
    private func local(_ point: CGPoint) -> CGPoint {
        CGPoint(x: point.x - window.frame.minX, y: point.y - window.frame.minY)
    }

    private func screenPoint(of localPoint: CGPoint) -> CGPoint {
        CGPoint(x: localPoint.x + window.frame.minX, y: localPoint.y + window.frame.minY)
    }

    /// Where a card standing at `frame` sits from the pile's centre at
    /// `pointer`, both in screen coordinates.
    private func offset(of frame: CGRect, from pointer: CGPoint) -> CGPoint {
        CGPoint(x: frame.midX - pointer.x, y: frame.midY - pointer.y)
    }

    private static func makeWindow(on screen: NSScreen) -> NSPanel {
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
        // Above the trail of light the drag draws behind the pointer.
        window.level = NSWindow.Level(rawValue: NSWindow.Level.screenSaver.rawValue + 2)
        window.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenAuxiliary]
        window.isReleasedWhenClosed = false
        window.setFrame(screen.frame, display: false)
        return window
    }
}
