import AppKit
import CoreGraphics

/// Works out which standard shape the system cursor currently has.
///
/// Other apps' cursors arrive as plain images, so they are compared with AppKit's own.
@MainActor
public enum CursorShapeDetector {
    /// A cursor further than this from every standard one is unknown. The same cursor at another
    /// resolution stays below 0.03. Open and closed hands are only about 0.05 apart, so the
    /// closest match decides between known cursors, not this limit.
    private static let matchThreshold = 0.06

    private static let references: [(shape: CursorShape, fingerprint: CursorFingerprint)] = {
        // Without a connection to the window server, cursors have no images.
        _ = NSApplication.shared
        let cursors: [(CursorShape, NSCursor)] = [
            (.arrow, .arrow),
            // Arrows with a badge, which would otherwise be mistaken for `operationNotAllowed`.
            (.arrow, .contextualMenu), (.arrow, .dragCopy), (.arrow, .disappearingItem),
            (.iBeam, .iBeam),
            (.pointingHand, .pointingHand),
            (.openHand, .openHand),
            (.closedHand, .closedHand),
            (.crosshair, .crosshair),
            (.resizeLeftRight, .resizeLeftRight),
            (.resizeLeftRight, .columnResize),
            (.resizeLeftRight, .columnResize(directions: .left)),
            (.resizeLeftRight, .columnResize(directions: .right)),
            (.resizeLeftRight, .frameResize(position: .left, directions: .all)),
            (.resizeLeftRight, .frameResize(position: .right, directions: .all)),
            (.resizeUpDown, .resizeUpDown),
            (.resizeUpDown, .rowResize),
            (.resizeUpDown, .rowResize(directions: .up)),
            (.resizeUpDown, .rowResize(directions: .down)),
            (.resizeUpDown, .frameResize(position: .top, directions: .all)),
            (.resizeUpDown, .frameResize(position: .bottom, directions: .all)),
            (.operationNotAllowed, .operationNotAllowed),
        ]
        return cursors.compactMap { shape, cursor in
            fingerprint(of: cursor).map { (shape, $0) }
        }
    }()

    /// The shape of the cursor on screen, or `nil` when the system doesn't report one.
    public static func currentShape() -> CursorShape? {
        NSCursor.currentSystem.map(classify)
    }

    static func classify(_ cursor: NSCursor) -> CursorShape {
        fingerprint(of: cursor).map(closestShape) ?? .arrow
    }

    /// - Parameters:
    ///   - hotSpot: The hot spot in the units of `size`, from the top left.
    ///   - size: The cursor's size in points.
    /// - Returns: The closest standard shape, or `.arrow` when none is close.
    public static func classify(cgImage: CGImage, hotSpot: CGPoint, size: CGSize) -> CursorShape {
        CursorFingerprint(cgImage: cgImage, hotSpot: hotSpot, size: size).map(closestShape) ?? .arrow
    }

    private static func closestShape(to fingerprint: CursorFingerprint) -> CursorShape {
        let closest = references
            .map { (shape: $0.shape, distance: $0.fingerprint.distance(to: fingerprint)) }
            .min { $0.distance < $1.distance }
        guard let closest, closest.distance <= matchThreshold else { return .arrow }
        return closest.shape
    }

    private static func fingerprint(of cursor: NSCursor) -> CursorFingerprint? {
        let image = cursor.image
        guard let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
        return CursorFingerprint(cgImage: cgImage, hotSpot: cursor.hotSpot, size: image.size)
    }
}

/// A cursor reduced to a small grid, so it compares equal at any resolution or pointer size.
struct CursorFingerprint: Sendable {
    private static let side = 16

    /// Premultiplied RGBA.
    private let pixels: [UInt8]
    private let hotSpot: CGPoint
    private let aspectRatio: CGFloat

    init?(cgImage: CGImage, hotSpot: CGPoint, size: CGSize) {
        guard size.width > 0, size.height > 0 else { return nil }
        let side = Self.side
        var pixels = [UInt8](repeating: 0, count: side * side * 4)
        let isDrawn = pixels.withUnsafeMutableBytes { buffer in
            guard let context = CGContext(
                data: buffer.baseAddress, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side * 4,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else { return false }
            context.interpolationQuality = .high
            context.draw(cgImage, in: CGRect(x: 0, y: 0, width: side, height: side))
            return true
        }
        guard isDrawn else { return nil }
        self.pixels = pixels
        self.hotSpot = CGPoint(x: hotSpot.x / size.width, y: hotSpot.y / size.height)
        self.aspectRatio = size.width / size.height
    }

    /// 0 for identical cursors; unrelated ones are typically above 0.1.
    func distance(to other: CursorFingerprint) -> Double {
        var difference = 0
        for index in pixels.indices {
            difference += abs(Int(pixels[index]) - Int(other.pixels[index]))
        }
        return Double(difference) / Double(pixels.count * 255)
            + 0.5 * hypot(hotSpot.x - other.hotSpot.x, hotSpot.y - other.hotSpot.y)
            + 0.1 * abs(aspectRatio - other.aspectRatio)
    }
}
