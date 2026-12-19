import CoreGraphics
import Foundation

public enum MagnifierColorFormat: String, Codable, CaseIterable, Sendable {
    case hex
    case rgb

    public var toggled: MagnifierColorFormat {
        self == .hex ? .rgb : .hex
    }
}

/// One sRGB pixel, with 0...255 components.
public struct MagnifierPixelSample: Equatable, Sendable {
    public let r: Int
    public let g: Int
    public let b: Int

    public init(r: Int, g: Int, b: Int) {
        self.r = min(max(r, 0), 255)
        self.g = min(max(g, 0), 255)
        self.b = min(max(b, 0), 255)
    }

    public func formatted(as format: MagnifierColorFormat) -> String {
        switch format {
        case .hex: String(format: "#%02X%02X%02X", r, g, b)
        case .rgb: "rgb(\(r), \(g), \(b))"
        }
    }

    /// WCAG relative luminance, 0 (black) to 1 (white).
    public var relativeLuminance: Double {
        func linear(_ component: Int) -> Double {
            let value = Double(component) / 255
            return value <= 0.04045 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * linear(r) + 0.7152 * linear(g) + 0.0722 * linear(b)
    }

    /// Whether white contrasts with this color better than black does.
    public var isDark: Bool {
        relativeLuminance < 0.179
    }
}

public enum CaptureMagnifier {
    /// Odd, so one cell is exactly in the middle.
    public static let defaultGridSize = 13

    /// The top-left-origin image pixel under a bottom-left-origin view point.
    /// Points outside the view resolve to the nearest edge pixel.
    public static func pixelCoordinate(
        viewPoint: CGPoint,
        viewBounds: CGRect,
        imageSize: CGSize
    ) -> (x: Int, y: Int)? {
        guard viewBounds.width > 0, viewBounds.height > 0,
              imageSize.width >= 1, imageSize.height >= 1,
              viewPoint.x.isFinite, viewPoint.y.isFinite else { return nil }

        let x = (viewPoint.x - viewBounds.minX) * imageSize.width / viewBounds.width
        let y = (viewBounds.maxY - viewPoint.y) * imageSize.height / viewBounds.height
        return (
            x: Int(min(max(x, 0), imageSize.width - 1)),
            y: Int(min(max(y, 0), imageSize.height - 1))
        )
    }

    /// Reads one pixel as sRGB without copying the rest of the image.
    public static func samplePixel(in image: CGImage, x: Int, y: Int) -> MagnifierPixelSample? {
        guard x >= 0, y >= 0, x < image.width, y < image.height,
              let pixel = image.cropping(to: CGRect(x: x, y: y, width: 1, height: 1)),
              let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(
                  data: nil,
                  width: 1,
                  height: 1,
                  bitsPerComponent: 8,
                  bytesPerRow: 4,
                  space: colorSpace,
                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ) else { return nil }

        context.setBlendMode(.copy)
        context.interpolationQuality = .none
        context.draw(pixel, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        guard let data = context.data else { return nil }

        let bytes = data.assumingMemoryBound(to: UInt8.self)
        let alpha = Int(bytes[3])
        func component(_ index: Int) -> Int {
            alpha == 0 ? 0 : (Int(bytes[index]) * 255 + alpha / 2) / alpha
        }
        return MagnifierPixelSample(r: component(0), g: component(1), b: component(2))
    }

    /// The image pixels covered by a grid centered on a pixel. Smaller than the
    /// grid near an image edge; `cropOffset` then says which cell it starts at.
    public static func cropRegion(
        centerX: Int,
        centerY: Int,
        gridSize: Int = defaultGridSize,
        imageSize: CGSize
    ) -> CGRect {
        let grid = CGRect(
            x: centerX - gridSize / 2,
            y: centerY - gridSize / 2,
            width: gridSize,
            height: gridSize
        )
        let region = grid.intersection(CGRect(origin: .zero, size: imageSize))
        return region.isNull ? .zero : region
    }

    /// Grid cells, from the grid's top-left, to skip before drawing `region`
    /// so that the center pixel stays in the center cell.
    public static func cropOffset(
        of region: CGRect,
        centerX: Int,
        centerY: Int,
        gridSize: Int = defaultGridSize
    ) -> CGPoint {
        CGPoint(
            x: region.minX - CGFloat(centerX - gridSize / 2),
            y: region.minY - CGFloat(centerY - gridSize / 2)
        )
    }

    /// Places the loupe on the preferred sides of the cursor (bottom-left
    /// origin; below and to the right by default), flipping each axis that
    /// would leave `bounds`.
    public static func loupeFrame(
        around cursorPoint: CGPoint,
        in bounds: CGRect,
        size: CGSize,
        offset: CGPoint,
        margin: CGFloat,
        preferLeft: Bool = false,
        preferAbove: Bool = false
    ) -> CGRect {
        let safeBounds = CGRect(
            x: bounds.minX + margin,
            y: bounds.minY + margin,
            width: max(0, bounds.width - margin * 2),
            height: max(0, bounds.height - margin * 2)
        )
        let left = cursorPoint.x - offset.x - size.width
        let right = cursorPoint.x + offset.x
        let x = preferLeft
            ? (left >= safeBounds.minX ? left : right)
            : (right + size.width <= safeBounds.maxX ? right : left)

        let below = cursorPoint.y - offset.y - size.height
        let above = cursorPoint.y + offset.y
        let y = preferAbove
            ? (above + size.height <= safeBounds.maxY ? above : below)
            : (below >= safeBounds.minY ? below : above)
        return CGRect(
            x: max(min(x, safeBounds.maxX - size.width), safeBounds.minX),
            y: max(min(y, safeBounds.maxY - size.height), safeBounds.minY),
            width: size.width,
            height: size.height
        )
    }
}
