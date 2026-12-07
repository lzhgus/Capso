// App/Sources/QuickAccess/CardTray.swift
import AppKit
import QuartzCore

/// A frame of soft white light around the pile of capture cards on one
/// screen, with a fainter white edge round each photo so it is clear
/// where every photo ends. It holds exactly the photos in the pile: it
/// stretches up as a card flies in and shrinks back as cards leave, and
/// while any card is there it keeps glowing quietly, flashing when a new
/// photo lands. A photo that flies in is chased by its own edge, which
/// follows it from where it was taken and closes round it just after.
@MainActor
final class CardTray {
    /// Space between the photos and the frame.
    static let padding: CGFloat = 16
    /// Space between a photo and its own edge of light.
    static let photoGap: CGFloat = 3

    typealias Photo = (id: ObjectIdentifier, rect: CGRect)

    private let window: NSPanel
    private let shade = CAShapeLayer()
    private let line = CAShapeLayer()
    /// The edge round each photo, drawn the same two ways but fainter.
    /// Each photo has its own pair, so each can move from where it is shown.
    private var photoEdges: [ObjectIdentifier: (shade: CAShapeLayer, line: CAShapeLayer)] = [:]
    /// The photos the edges were last set to, in screen coordinates.
    private var photos: [Photo] = []
    /// Afterimages still chasing each photo in.
    private var afterimages: [ObjectIdentifier: [CAShapeLayer]] = [:]
    private let root: CALayer
    private let scale: CGFloat
    private let screenOrigin: CGPoint
    /// The screen's frame when the tray was made; a tray for a screen whose
    /// size or place has since changed is replaced.
    let screenFrame: CGRect
    /// The frame's outline in screen coordinates; empty until first set.
    private(set) var rect: CGRect = .zero
    private var isClosing = false
    /// True while a capture is taken: the frame stays off the screen.
    private var isHidden = false
    /// Changes with every close and every new arrival, so a late fade-out
    /// finish from an earlier close does nothing.
    private var closeID = UUID()
    /// The streaks of the latest flash, dropped if the frame changes shape
    /// before they run.
    private var streaks: [CAShapeLayer] = []

    private static let restOpacity: Float = 0.85
    private static let restWidth: CGFloat = 2
    private static let restBloom: CGFloat = 8
    private static var cornerRadius: CGFloat { CaptureCardStack.photoCornerRadius + padding }
    private static let photoOpacity: Float = 0.6
    private static let photoWidth: CGFloat = 1.2
    private static var photoRadius: CGFloat { CaptureCardStack.photoCornerRadius + photoGap }
    /// How far behind its photo a chasing edge runs.
    private static let chaseLag: CFTimeInterval = 0.12

    init(screen: NSScreen) {
        screenOrigin = screen.frame.origin
        screenFrame = screen.frame
        window = NSPanel(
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
        // Just under the cards, so the frame never covers a photo.
        window.level = NSWindow.Level(rawValue: NSWindow.Level.floating.rawValue - 1)
        window.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenAuxiliary]
        window.isReleasedWhenClosed = false
        // Off the screen at once when hidden, with no fade that a capture could catch.
        window.animationBehavior = .none

        let view = NSView(frame: CGRect(origin: .zero, size: screen.frame.size))
        view.wantsLayer = true
        window.contentView = view
        root = view.layer ?? CALayer()
        scale = screen.backingScaleFactor

        // A dark pass under the light keeps it readable over white.
        shade.strokeColor = NSColor.black.withAlphaComponent(0.4).cgColor
        shade.lineWidth = Self.restWidth + 1.5
        shade.shadowColor = NSColor.black.cgColor
        shade.shadowOpacity = 0.5
        shade.shadowRadius = 3
        line.strokeColor = NSColor.white.cgColor
        line.lineWidth = Self.restWidth
        line.shadowColor = NSColor.white.cgColor
        line.shadowOpacity = 1
        line.shadowRadius = Self.restBloom
        for layer in [shade, line] {
            layer.fillColor = nil
            layer.shadowOffset = .zero
            layer.contentsScale = scale
            layer.opacity = Self.restOpacity
            root.addSublayer(layer)
        }
    }

    private var photoLayers: [CAShapeLayer] {
        photoEdges.values.flatMap { [$0.shade, $0.line] }
    }

    private func makePhotoEdge() -> (shade: CAShapeLayer, line: CAShapeLayer) {
        let shade = CAShapeLayer()
        shade.strokeColor = NSColor.black.withAlphaComponent(0.3).cgColor
        shade.lineWidth = Self.photoWidth + 1.5
        shade.shadowColor = NSColor.black.cgColor
        shade.shadowOpacity = 0.4
        shade.shadowRadius = 2
        let line = CAShapeLayer()
        line.strokeColor = NSColor.white.cgColor
        line.lineWidth = Self.photoWidth
        line.shadowColor = NSColor.white.cgColor
        line.shadowOpacity = 1
        line.shadowRadius = 4
        for layer in [shade, line] {
            layer.fillColor = nil
            layer.shadowOffset = .zero
            layer.contentsScale = scale
            layer.opacity = Self.photoOpacity
            root.addSublayer(layer)
        }
        return (shade, line)
    }

    /// Moves the frame to `newRect` (the photos' union, screen coordinates)
    /// and the photo edges to `newPhotos` over `duration`. The first time,
    /// the frame grows up from the bottom edge. A new photo's edge chases
    /// it from its place in `origins` (screen coordinates), when it flies
    /// in from there, or else opens out from its middle.
    func set(
        _ newRect: CGRect,
        photos newPhotos: [Photo],
        origins: [ObjectIdentifier: CGRect] = [:],
        duration: CFTimeInterval,
        timing: CAMediaTimingFunction
    ) {
        let target = newRect.insetBy(dx: -Self.padding, dy: -Self.padding)
        let photosChanged = newPhotos.map(\.id) != photos.map(\.id) || newPhotos.map(\.rect) != photos.map(\.rect)
        guard target != rect || photosChanged || isClosing else { return }
        let frameMoves = target != rect || isClosing
        isClosing = false
        closeID = UUID()
        // Only a change of shape cuts short a flash still running round
        // the frame; a photo moving inside it leaves the flash be.
        if frameMoves {
            dropStreaks()
            let from = rect.isEmpty
                ? CGRect(x: target.minX, y: target.minY, width: target.width, height: Self.cornerRadius * 2)
                : rect
            rect = target
            for layer in [shade, line] {
                // Start from where the frame is on screen, even mid-move.
                let shownPath = layer.presentation()?.path
                let shownShadow = layer.presentation()?.shadowPath
                layer.removeAnimation(forKey: "close")
                layer.opacity = Self.restOpacity
                layer.path = path(for: target)
                layer.shadowPath = shadowPath(for: target, layer: layer)
                guard duration > 0 else {
                    layer.removeAnimation(forKey: "grow")
                    continue
                }
                let grow = CABasicAnimation(keyPath: "path")
                grow.fromValue = shownPath ?? path(for: from)
                let glow = CABasicAnimation(keyPath: "shadowPath")
                glow.fromValue = shownShadow ?? shadowPath(for: from, layer: layer)
                // Each part needs the length too: a group does not stretch them.
                grow.duration = duration
                glow.duration = duration
                let group = CAAnimationGroup()
                group.animations = [grow, glow]
                group.duration = duration
                group.timingFunction = timing
                layer.add(group, forKey: "grow")
            }
        }
        setPhotos(newPhotos, origins: origins, duration: duration, timing: timing)
        if !window.isVisible, !isHidden { window.orderFrontRegardless() }
    }

    /// Moves each photo's edge to its new place. A photo that stays moves
    /// from where it was; a new one chases its photo in from its origin, or
    /// opens out from its middle; one that has gone is dropped.
    private func setPhotos(
        _ newPhotos: [Photo],
        origins: [ObjectIdentifier: CGRect],
        duration: CFTimeInterval,
        timing: CAMediaTimingFunction
    ) {
        let oldRects = Dictionary(photos.map { ($0.id, $0.rect) }, uniquingKeysWith: { $1 })
        photos = newPhotos
        let kept = Set(newPhotos.map(\.id))
        for (id, edge) in photoEdges where !kept.contains(id) {
            edge.shade.removeFromSuperlayer()
            edge.line.removeFromSuperlayer()
            photoEdges[id] = nil
            dropAfterimages(of: id)
        }
        for photo in newPhotos {
            let isNew = photoEdges[photo.id] == nil
            let edge = photoEdges[photo.id] ?? makePhotoEdge()
            photoEdges[photo.id] = edge
            let toPath = photoPath(photo.rect)
            if isNew, duration > 0, let origin = origins[photo.id] {
                chase(edge, of: photo.id, from: photoPath(origin), to: toPath, duration: duration, timing: timing)
                continue
            }
            // A photo staying put keeps whatever its edge is doing, such
            // as still chasing it in.
            if !isNew, oldRects[photo.id] == photo.rect {
                for layer in [edge.shade, edge.line] {
                    layer.removeAnimation(forKey: "close")
                    layer.opacity = Self.photoOpacity
                }
                continue
            }
            // Its place has changed: afterimages headed for the old one go.
            dropAfterimages(of: photo.id)
            for layer in [edge.shade, edge.line] {
                // Start from where the edge is on screen, even mid-move.
                let shown = isNew
                    ? photoPath(CGRect(x: photo.rect.midX - 2, y: photo.rect.midY - 2, width: 4, height: 4))
                    : layer.presentation()?.path ?? layer.path
                layer.removeAnimation(forKey: "close")
                layer.opacity = Self.photoOpacity
                layer.path = toPath
                guard duration > 0 else {
                    layer.removeAnimation(forKey: "move")
                    continue
                }
                let move = CABasicAnimation(keyPath: "path")
                move.fromValue = shown
                move.duration = duration
                move.timingFunction = timing
                layer.add(move, forKey: "move")
            }
        }
    }

    /// Sends a new edge after its photo: it sets off from the photo's
    /// origin `chaseLag` behind it, along the same course and pace, burning
    /// brighter on the way and settling to its rest glow as it closes in.
    private func chase(
        _ edge: (shade: CAShapeLayer, line: CAShapeLayer),
        of id: ObjectIdentifier,
        from fromPath: CGPath,
        to toPath: CGPath,
        duration: CFTimeInterval,
        timing: CAMediaTimingFunction
    ) {
        let begin = CACurrentMediaTime() + Self.chaseLag
        for layer in [edge.shade, edge.line] {
            layer.removeAnimation(forKey: "close")
            layer.opacity = Self.photoOpacity
            layer.path = toPath
            let move = CABasicAnimation(keyPath: "path")
            move.fromValue = fromPath
            move.duration = duration
            move.timingFunction = timing
            move.beginTime = begin
            // Wait at the origin, under the card, until it sets off.
            move.fillMode = .backwards
            layer.add(move, forKey: "move")
        }
        // On the way it burns bright and thick, then eases to rest as it
        // arrives.
        let total = Self.chaseLag + duration
        let burn = CAKeyframeAnimation(keyPath: "opacity")
        burn.values = [1, 1, Self.photoOpacity]
        let bloom = CAKeyframeAnimation(keyPath: "shadowRadius")
        bloom.values = [12, 12, 4]
        let thick = CAKeyframeAnimation(keyPath: "lineWidth")
        thick.values = [3, 3, Self.photoWidth]
        let shadeThick = CAKeyframeAnimation(keyPath: "lineWidth")
        shadeThick.values = [4.5, 4.5, Self.photoWidth + 1.5]
        for animation in [burn, bloom, thick, shadeThick] {
            animation.keyTimes = [0, 0.75, 1]
            animation.duration = total
        }
        edge.line.add(burn, forKey: "chase")
        edge.line.add(bloom, forKey: "chaseBloom")
        edge.line.add(thick, forKey: "chaseWidth")
        edge.shade.add(shadeThick, forKey: "chaseWidth")

        // Fainter afterimages run further behind and are gone as they
        // reach the photo.
        let trail: [(lag: CFTimeInterval, opacity: Float)] = [(0.2, 0.5), (0.28, 0.25)]
        dropAfterimages(of: id)
        var ghosts: [CAShapeLayer] = []
        for afterimage in trail {
            let ghost = CAShapeLayer()
            ghost.path = toPath
            ghost.fillColor = nil
            ghost.strokeColor = NSColor.white.cgColor
            ghost.lineWidth = 2
            ghost.shadowColor = NSColor.white.cgColor
            ghost.shadowOpacity = 1
            ghost.shadowRadius = 8
            ghost.shadowOffset = .zero
            ghost.contentsScale = scale
            ghost.opacity = 0
            let move = CABasicAnimation(keyPath: "path")
            move.fromValue = fromPath
            move.duration = duration
            move.timingFunction = timing
            move.beginTime = CACurrentMediaTime() + afterimage.lag
            move.fillMode = .backwards
            let fade = CAKeyframeAnimation(keyPath: "opacity")
            fade.values = [0, afterimage.opacity, afterimage.opacity, 0]
            fade.keyTimes = [0, 0.15, 0.6, 1]
            fade.duration = afterimage.lag + duration
            ghost.add(move, forKey: "move")
            ghost.add(fade, forKey: "fade")
            root.insertSublayer(ghost, below: edge.shade)
            ghosts.append(ghost)
        }
        afterimages[id] = ghosts
        DispatchQueue.main.asyncAfter(deadline: .now() + (trail.map(\.lag).max() ?? 0) + duration + 0.05) { [weak self] in
            for ghost in ghosts { ghost.removeFromSuperlayer() }
            if let self, self.afterimages[id].map({ $0.first === ghosts.first }) == true {
                self.afterimages[id] = nil
            }
        }
    }

    private func dropAfterimages(of id: ObjectIdentifier) {
        for ghost in afterimages[id] ?? [] { ghost.removeFromSuperlayer() }
        afterimages[id] = nil
    }

    private func dropAllAfterimages() {
        for id in Array(afterimages.keys) { dropAfterimages(of: id) }
    }

    /// A rounded outline `photoGap` outside a photo.
    private func photoPath(_ screenRect: CGRect) -> CGPath {
        let local = screenRect
            .insetBy(dx: -Self.photoGap, dy: -Self.photoGap)
            .offsetBy(dx: -screenOrigin.x, dy: -screenOrigin.y)
        let radius = min(Self.photoRadius, local.width / 2, local.height / 2)
        return CGPath(roundedRect: local, cornerWidth: radius, cornerHeight: radius, transform: nil)
    }

    /// A flash as a photo lands, `delay` seconds from now: two sharp
    /// streaks shoot from the top of the frame down either side and meet at
    /// the bottom, where the whole frame flares white and settles back.
    func flash(after delay: CFTimeInterval) {
        guard !rect.isEmpty else { return }
        let local = rect.offsetBy(dx: -screenOrigin.x, dy: -screenOrigin.y)
        let begin = CACurrentMediaTime() + delay
        let run: CFTimeInterval = 0.32
        let timing = CAMediaTimingFunction(controlPoints: 0.5, 0, 0.3, 1)
        // Bright and short at the head, thin and long behind.
        let strands: [(width: CGFloat, lag: CFTimeInterval)] = [(5, 0.04), (3, 0.08), (1.5, 0.14)]
        dropStreaks()
        var streaks: [CAShapeLayer] = []
        for half in [halfPath(local, right: true), halfPath(local, right: false)] {
            let shade = streakLayer(half, width: 7)
            shade.strokeColor = NSColor.black.withAlphaComponent(0.35).cgColor
            shade.shadowColor = NSColor.black.cgColor
            shade.shadowOpacity = 0.6
            shade.shadowRadius = 4
            shade.add(comet(begin: begin, run: run, lag: strands[1].lag, timing: timing), forKey: "comet")
            streaks.append(shade)
            for strand in strands {
                let light = streakLayer(half, width: strand.width)
                light.strokeColor = NSColor.white.cgColor
                light.shadowColor = NSColor.white.cgColor
                light.shadowOpacity = 1
                light.shadowRadius = 12
                light.add(comet(begin: begin, run: run, lag: strand.lag, timing: timing), forKey: "comet")
                streaks.append(light)
            }
        }
        for layer in streaks { root.addSublayer(layer) }
        self.streaks = streaks

        // As the streaks meet, the whole frame flares and settles back.
        let flareBegin = begin + run * 0.85
        let keyTimes: [NSNumber] = [0, 0.08, 1]
        let brighten = CAKeyframeAnimation(keyPath: "opacity")
        brighten.values = [Self.restOpacity, 1, Self.restOpacity]
        let bloom = CAKeyframeAnimation(keyPath: "shadowRadius")
        bloom.values = [Self.restBloom, 24, Self.restBloom]
        let thicken = CAKeyframeAnimation(keyPath: "lineWidth")
        thicken.values = [Self.restWidth, 4.5, Self.restWidth]
        for animation in [brighten, bloom, thicken] {
            animation.keyTimes = keyTimes
            animation.duration = 0.7
            animation.beginTime = flareBegin
            animation.timingFunction = CAMediaTimingFunction(name: .easeOut)
        }
        line.add(brighten, forKey: "flash")
        line.add(bloom, forKey: "bloom")
        line.add(thicken, forKey: "thicken")
        shade.add(brighten, forKey: "flash")
        // The photo edges flash with it.
        let photoBrighten = CAKeyframeAnimation(keyPath: "opacity")
        photoBrighten.values = [Self.photoOpacity, 1, Self.photoOpacity]
        let photoBloom = CAKeyframeAnimation(keyPath: "shadowRadius")
        photoBloom.values = [4, 12, 4]
        for animation in [photoBrighten, photoBloom] {
            animation.keyTimes = keyTimes
            animation.duration = 0.7
            animation.beginTime = flareBegin
            animation.timingFunction = CAMediaTimingFunction(name: .easeOut)
        }
        for edge in photoEdges.values {
            edge.line.add(photoBrighten, forKey: "flash")
            edge.line.add(photoBloom, forKey: "bloom")
            edge.shade.add(photoBrighten, forKey: "flash")
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + delay + run + 0.2) {
            for layer in streaks { layer.removeFromSuperlayer() }
        }
    }

    private func dropStreaks() {
        for layer in streaks { layer.removeFromSuperlayer() }
        streaks.removeAll()
    }

    /// Half the frame's outline, from the middle of the top edge down one
    /// side to the middle of the bottom edge.
    private func halfPath(_ r: CGRect, right: Bool) -> CGPath {
        let radius = min(Self.cornerRadius, r.width / 2, r.height / 2)
        let x = right ? r.maxX : r.minX
        let path = CGMutablePath()
        path.move(to: CGPoint(x: r.midX, y: r.maxY))
        path.addArc(tangent1End: CGPoint(x: x, y: r.maxY), tangent2End: CGPoint(x: x, y: r.minY), radius: radius)
        path.addArc(tangent1End: CGPoint(x: x, y: r.minY), tangent2End: CGPoint(x: r.midX, y: r.minY), radius: radius)
        path.addLine(to: CGPoint(x: r.midX, y: r.minY))
        return path
    }

    private func streakLayer(_ path: CGPath, width: CGFloat) -> CAShapeLayer {
        let layer = CAShapeLayer()
        layer.path = path
        layer.fillColor = nil
        layer.lineWidth = width
        layer.lineCap = .round
        layer.lineJoin = .round
        layer.strokeEnd = 0
        layer.shadowOffset = .zero
        layer.contentsScale = line.contentsScale
        return layer
    }

    /// The head draws along the path while the tail follows `lag` behind,
    /// so a short streak runs from end to end and vanishes there.
    private func comet(
        begin: CFTimeInterval,
        run: CFTimeInterval,
        lag: CFTimeInterval,
        timing: CAMediaTimingFunction
    ) -> CAAnimationGroup {
        let head = CABasicAnimation(keyPath: "strokeEnd")
        head.fromValue = 0
        head.toValue = 1
        head.duration = run
        head.timingFunction = timing
        head.fillMode = .forwards
        head.isRemovedOnCompletion = false
        let tail = CABasicAnimation(keyPath: "strokeStart")
        tail.fromValue = 0
        tail.toValue = 1
        tail.beginTime = lag
        tail.duration = run
        tail.timingFunction = timing
        tail.fillMode = .both
        let group = CAAnimationGroup()
        group.animations = [head, tail]
        group.beginTime = begin
        group.duration = run + lag
        group.fillMode = .forwards
        group.isRemovedOnCompletion = false
        return group
    }

    /// Takes the tray away for good, as when it is replaced.
    func discard() {
        dropStreaks()
        dropAllAfterimages()
        isClosing = true
        closeID = UUID()
        window.orderOut(nil)
    }

    /// Off the screen at once, as while a capture is taken.
    func hide() {
        isHidden = true
        window.orderOut(nil)
    }

    func unhide() {
        isHidden = false
        guard !rect.isEmpty, !isClosing else { return }
        window.orderFrontRegardless()
    }

    /// Fades the frame away; `completion` runs once it is gone unless a
    /// card arrives first.
    func close(completion: @escaping () -> Void) {
        guard !isClosing else { return }
        isClosing = true
        dropStreaks()
        dropAllAfterimages()
        let id = UUID()
        closeID = id
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.toValue = 0
        fade.duration = 0.25
        fade.fillMode = .forwards
        fade.isRemovedOnCompletion = false
        for layer in [shade, line] + photoLayers {
            fade.fromValue = layer.presentation()?.opacity ?? layer.opacity
            layer.add(fade, forKey: "close")
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
            guard let self, self.isClosing, self.closeID == id else { return }
            self.window.orderOut(nil)
            self.rect = .zero
            self.photos = []
            for layer in self.photoLayers { layer.removeFromSuperlayer() }
            self.photoEdges.removeAll()
            for layer in [self.shade, self.line] {
                layer.path = nil
                layer.shadowPath = nil
            }
            completion()
        }
    }

    private func path(for screenRect: CGRect) -> CGPath {
        let local = screenRect.offsetBy(dx: -screenOrigin.x, dy: -screenOrigin.y)
        return CGPath(
            roundedRect: local,
            cornerWidth: min(Self.cornerRadius, local.width / 2, local.height / 2),
            cornerHeight: min(Self.cornerRadius, local.width / 2, local.height / 2),
            transform: nil
        )
    }

    private func shadowPath(for screenRect: CGRect, layer: CAShapeLayer) -> CGPath {
        path(for: screenRect).copy(
            strokingWithWidth: layer.lineWidth,
            lineCap: .round,
            lineJoin: .round,
            miterLimit: 1
        )
    }
}
