// Packages/SharedKit/Sources/SharedKit/Utilities/ImagePixelScale.swift
import AppKit
import CoreGraphics
import ImageIO

/// Pixels per point of an image, written to files as DPI (72 × scale) so a
/// Retina capture opens at its on-screen size instead of twice as large.
public enum ImagePixelScale {
    public static let standardDPI: CGFloat = 72

    /// The display's pixels per point, or 1 when the display is unknown.
    public static func ofDisplay(_ displayID: CGDirectDisplayID) -> CGFloat {
        guard let mode = CGDisplayCopyDisplayMode(displayID), mode.width > 0 else { return 1 }
        return normalized(CGFloat(mode.pixelWidth) / CGFloat(mode.width))
    }

    /// The scale an image file declares through its DPI, or 1 when it declares none.
    public static func ofImageFile(at url: URL) -> CGFloat {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let dpi = (properties[kCGImagePropertyDPIWidth] as? NSNumber)?.doubleValue else {
            return 1
        }
        return normalized(CGFloat(dpi) / standardDPI)
    }

    /// Rounds away float noise and falls back to 1 for anything unusable.
    public static func normalized(_ scale: CGFloat) -> CGFloat {
        guard scale.isFinite, scale > 0 else { return 1 }
        let rounded = (scale * 100).rounded() / 100
        return abs(rounded - 1) < 0.01 ? 1 : rounded
    }

    /// ImageIO properties that record the scale as DPI. Empty at scale 1, so
    /// standard-density output stays exactly as it was.
    static func dpiProperties(for scale: CGFloat) -> [CFString: Any] {
        let scale = normalized(scale)
        guard scale != 1 else { return [:] }
        let dpi = standardDPI * scale
        return [kCGImagePropertyDPIWidth: dpi, kCGImagePropertyDPIHeight: dpi]
    }

    /// A bitmap rep whose point size makes AppKit's PNG, JPEG and TIFF output
    /// carry the scale as DPI.
    static func bitmapRep(for image: CGImage, scale: CGFloat) -> NSBitmapImageRep {
        let rep = NSBitmapImageRep(cgImage: image)
        let scale = normalized(scale)
        if scale != 1 {
            rep.size = NSSize(width: CGFloat(image.width) / scale, height: CGFloat(image.height) / scale)
        }
        return rep
    }
}
