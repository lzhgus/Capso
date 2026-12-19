import CoreGraphics
import CoreImage
import EffectsKit

/// A cursor image and the point in it that marks the pointer's position.
public struct CursorSprite: @unchecked Sendable {
    public let image: CIImage
    /// As a fraction of the image's size, from the bottom left.
    public let hotspot: CGPoint

    public init(image: CIImage, hotspot: CGPoint) {
        self.image = image
        self.hotspot = hotspot
    }
}

/// Every cursor shape drawn at one size.
public struct CursorSpriteBank: Sendable {
    /// Height of each sprite's image, in source pixels.
    public let targetHeight: CGFloat
    private let sprites: [CursorShape: CursorSprite]
    private let arrow: CursorSprite

    fileprivate init(targetHeight: CGFloat, makeSprite: (CursorShape) -> CursorSprite) {
        self.targetHeight = targetHeight
        self.arrow = makeSprite(.arrow)
        self.sprites = Dictionary(
            uniqueKeysWithValues: CursorShape.allCases.filter { $0 != .arrow }.map { ($0, makeSprite($0)) }
        )
    }

    public func sprite(for shape: CursorShape) -> CursorSprite {
        sprites[shape] ?? arrow
    }
}

/// Draws the cursor shapes as vectors: black with a white edge and a soft shadow.
public enum VectorCursorRenderer {
    private static let heightRange: ClosedRange<CGFloat> = 12...200
    /// Drawn larger than shown, so cursors stay sharp while the view is zoomed in.
    private static let oversampling: CGFloat = 2
    private static let edgeWidth: CGFloat = 1.1

    public static func makeBank(targetHeight: CGFloat) -> CursorSpriteBank {
        let height = min(max(heightRange.lowerBound, targetHeight), heightRange.upperBound)
        return CursorSpriteBank(targetHeight: height) { makeSprite(glyph(for: $0), height: height) }
    }

    // MARK: - Drawing

    /// A cursor on a canvas `canvasHeight` units tall, with y pointing down.
    private struct Glyph {
        let width: CGFloat
        let body: CGPath
        /// Thin white lines on top of the body, such as the gaps between fingers.
        var details: CGPath?
        let hotspot: CGPoint
    }

    private static let canvasHeight: CGFloat = 24

    private static func makeSprite(_ glyph: Glyph, height: CGFloat) -> CursorSprite {
        let hotspot = CGPoint(x: glyph.hotspot.x / glyph.width, y: 1 - glyph.hotspot.y / canvasHeight)
        let pixelHeight = (height * oversampling).rounded()
        let pixelWidth = (pixelHeight * glyph.width / canvasHeight).rounded()
        guard let context = CGContext(
            data: nil, width: Int(pixelWidth), height: Int(pixelHeight), bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return CursorSprite(image: .empty(), hotspot: hotspot) }

        let unit = pixelHeight / canvasHeight
        let black = CGColor(red: 0, green: 0, blue: 0, alpha: 1)
        let white = CGColor(red: 1, green: 1, blue: 1, alpha: 1)
        context.translateBy(x: 0, y: pixelHeight)
        context.scaleBy(x: pixelWidth / glyph.width, y: -unit)
        context.setLineJoin(.round)
        context.setLineCap(.round)

        // Shadow offsets and blurs ignore the context's transform.
        context.setShadow(
            offset: CGSize(width: 0, height: -0.4 * unit), blur: 1.2 * unit,
            color: CGColor(red: 0, green: 0, blue: 0, alpha: 0.35)
        )
        context.beginTransparencyLayer(auxiliaryInfo: nil)
        context.setStrokeColor(white)
        context.setLineWidth(edgeWidth * 2)
        context.addPath(glyph.body)
        context.strokePath()
        context.setFillColor(black)
        context.addPath(glyph.body)
        context.fillPath()
        if let details = glyph.details {
            context.setLineWidth(0.6)
            context.addPath(details)
            context.strokePath()
        }
        context.endTransparencyLayer()

        guard let cgImage = context.makeImage() else {
            return CursorSprite(image: .empty(), hotspot: hotspot)
        }
        let image = CIImage(cgImage: cgImage).transformed(
            by: CGAffineTransform(scaleX: height / pixelHeight, y: height / pixelHeight)
        )
        return CursorSprite(image: image, hotspot: hotspot)
    }

    // MARK: - Shapes

    private static func glyph(for shape: CursorShape) -> Glyph {
        switch shape {
        case .arrow: arrow
        case .iBeam: centered(iBeam, width: 16)
        case .pointingHand: pointingHand
        case .openHand: openHand
        case .closedHand: closedHand
        case .crosshair: centered(crosshair)
        case .resizeLeftRight: centered(doubleArrow)
        case .resizeUpDown: centered(doubleArrow, rotation: .pi / 2)
        case .operationNotAllowed: centered(prohibition)
        }
    }

    /// Places a glyph so that its middle is both the canvas's middle and the hotspot.
    private static func centered(
        _ body: CGPath, details: CGPath? = nil, width: CGFloat = canvasHeight, rotation: CGFloat = 0
    ) -> Glyph {
        let bounds = body.boundingBoxOfPath
        let middle = CGPoint(x: width / 2, y: canvasHeight / 2)
        var transform = CGAffineTransform(translationX: middle.x, y: middle.y)
            .rotated(by: rotation)
            .translatedBy(x: -bounds.midX, y: -bounds.midY)
        return Glyph(
            width: width,
            body: body.copy(using: &transform) ?? body,
            details: details.flatMap { $0.copy(using: &transform) },
            hotspot: middle
        )
    }

    private static var arrow: Glyph {
        let tip = CGPoint(x: 2.52, y: 2.88)
        let body = polygon([
            (0, 0), (0, 16.2), (3.7, 12.7), (6, 18), (8.7, 16.8), (6.4, 11.6), (11.4, 11.4),
        ].map { CGPoint(x: tip.x + $0.0, y: tip.y + $0.1) })
        return Glyph(width: 18, body: body, hotspot: tip)
    }

    private static var iBeam: CGPath {
        let path = CGMutablePath()
        for (end, bend) in [(CGFloat(0), CGFloat(2)), (19, 17)] {
            path.move(to: CGPoint(x: -3.6, y: end))
            path.addQuadCurve(to: CGPoint(x: 0, y: bend), control: CGPoint(x: -0.6, y: end))
            path.addQuadCurve(to: CGPoint(x: 3.6, y: end), control: CGPoint(x: 0.6, y: end))
        }
        path.addLines(between: [CGPoint(x: 0, y: 2), CGPoint(x: 0, y: 17)])
        return stroked(path, width: 1.5)
    }

    private static var crosshair: CGPath {
        let path = CGMutablePath()
        path.addLines(between: [CGPoint(x: -9.5, y: 0), CGPoint(x: 9.5, y: 0)])
        path.addLines(between: [CGPoint(x: 0, y: -9.5), CGPoint(x: 0, y: 9.5)])
        return stroked(path, width: 1.5, cap: .butt)
    }

    private static var doubleArrow: CGPath {
        polygon([
            (-9.5, 0), (-4.5, -4.8), (-4.5, -1.1), (4.5, -1.1), (4.5, -4.8),
            (9.5, 0), (4.5, 4.8), (4.5, 1.1), (-4.5, 1.1), (-4.5, 4.8),
        ].map { CGPoint(x: $0.0, y: $0.1) })
    }

    private static var prohibition: CGPath {
        let path = CGMutablePath()
        let radius: CGFloat = 7.8
        let reach = radius * 0.5.squareRoot()
        path.addEllipse(in: CGRect(x: -radius, y: -radius, width: radius * 2, height: radius * 2))
        path.addLines(between: [CGPoint(x: -reach, y: -reach), CGPoint(x: reach, y: reach)])
        return stroked(path, width: 2.5)
    }

    private static var pointingHand: Glyph {
        let body = union([
            capsule(from: CGPoint(x: 9.4, y: 3.7), to: CGPoint(x: 9.4, y: 15), width: 3),
            capsule(from: CGPoint(x: 12.4, y: 10), to: CGPoint(x: 12.4, y: 16), width: 3),
            capsule(from: CGPoint(x: 15.3, y: 10.6), to: CGPoint(x: 15.3, y: 16), width: 3),
            capsule(from: CGPoint(x: 17.9, y: 11.6), to: CGPoint(x: 17.9, y: 16), width: 2.6),
            capsule(from: CGPoint(x: 5.5, y: 12.6), to: CGPoint(x: 9.6, y: 17.4), width: 3),
            palm(CGRect(x: 7.9, y: 12, width: 11.3, height: 9.4)),
        ])
        let gaps = fingerGaps(at: [10.9, 13.9, 16.7], from: 12, to: 15.6)
        return Glyph(width: canvasHeight, body: body, details: gaps, hotspot: CGPoint(x: 9.4, y: 2.2))
    }

    private static var openHand: Glyph {
        let body = union([
            capsule(from: CGPoint(x: 7.4, y: 5), to: CGPoint(x: 8.2, y: 14), width: 2.8),
            capsule(from: CGPoint(x: 11, y: 3.4), to: CGPoint(x: 11, y: 14), width: 2.8),
            capsule(from: CGPoint(x: 14.4, y: 4), to: CGPoint(x: 13.8, y: 14), width: 2.8),
            capsule(from: CGPoint(x: 17.6, y: 6.6), to: CGPoint(x: 16.2, y: 14), width: 2.6),
            capsule(from: CGPoint(x: 3.4, y: 11.6), to: CGPoint(x: 8.4, y: 17), width: 2.8),
            palm(CGRect(x: 6.8, y: 11, width: 10.8, height: 10.4)),
        ])
        return centered(body, details: fingerGaps(at: [9.6, 12.4, 15.1], from: 11, to: 14.4))
    }

    private static var closedHand: Glyph {
        let knuckles = [(8.2, 8.8), (11, 8.2), (13.8, 8.5), (16.4, 9.4)].map { x, top in
            capsule(from: CGPoint(x: x, y: top), to: CGPoint(x: x, y: 14), width: 2.8)
        }
        let body = union(knuckles + [
            capsule(from: CGPoint(x: 6.2, y: 13), to: CGPoint(x: 8.4, y: 16.4), width: 2.8),
            palm(CGRect(x: 6.8, y: 9.4, width: 11, height: 10.6)),
        ])
        return centered(body, details: fingerGaps(at: [9.6, 12.4, 15.1], from: 9.4, to: 12.4))
    }

    // MARK: - Path helpers

    private static func polygon(_ points: [CGPoint]) -> CGPath {
        let path = CGMutablePath()
        path.addLines(between: points)
        path.closeSubpath()
        return path
    }

    private static func stroked(_ path: CGPath, width: CGFloat, cap: CGLineCap = .round) -> CGPath {
        path.copy(strokingWithWidth: width, lineCap: cap, lineJoin: .round, miterLimit: 10)
    }

    private static func capsule(from start: CGPoint, to end: CGPoint, width: CGFloat) -> CGPath {
        let path = CGMutablePath()
        path.addLines(between: [start, end])
        return stroked(path, width: width)
    }

    private static func palm(_ rect: CGRect) -> CGPath {
        CGPath(roundedRect: rect, cornerWidth: 4, cornerHeight: 4, transform: nil)
    }

    private static func union(_ parts: [CGPath]) -> CGPath {
        parts.dropFirst().reduce(parts[0]) { $0.union($1) }
    }

    private static func fingerGaps(at xs: [CGFloat], from top: CGFloat, to bottom: CGFloat) -> CGPath {
        let path = CGMutablePath()
        for x in xs {
            path.addLines(between: [CGPoint(x: x, y: top), CGPoint(x: x, y: bottom)])
        }
        return path
    }
}
