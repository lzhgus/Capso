import AppKit
import CoreGraphics
import SharedKit
import SwiftUI

enum BeautifyRenderer {
    static func render(image: CGImage, settings: BeautifySettings) -> CGImage? {
        guard settings.isEnabled else { return image }

        let padding = max(0, settings.padding)
        let cornerRadius = max(0, settings.cornerRadius)
        let shadowRadius = settings.shadowEnabled ? max(0, settings.shadowRadius) : 0
        let shadowInset = settings.shadowEnabled ? shadowRadius + 6 : 0
        let outputWidth = Int(CGFloat(image.width) + (padding + shadowInset) * 2)
        let outputHeight = Int(CGFloat(image.height) + (padding + shadowInset) * 2)

        guard let ctx = CGContext(
            data: nil,
            width: outputWidth,
            height: outputHeight,
            bitsPerComponent: 8,
            bytesPerRow: outputWidth * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        ) else { return nil }

        let canvasRect = CGRect(x: 0, y: 0, width: outputWidth, height: outputHeight)

        switch settings.backgroundStyle {
        case .solid:
            let bgColor = NSColor(settings.backgroundColor).cgColor
            ctx.setFillColor(bgColor)
            ctx.fill(canvasRect)

        case .liquidGlass:
            // Fall back to a dark fill if CI fails for any reason.
            ctx.setFillColor(NSColor(calibratedWhite: 0.1, alpha: 1).cgColor)
            ctx.fill(canvasRect)

            if let backdrop = liquidGlassBackdrop(from: image, targetSize: canvasRect.size) {
                // CGContext.draw(_:in:) renders CGImages right-side-up in a
                // bottom-left CGBitmapContext — no y-flip required. Drawing the
                // downsampled working image directly into `canvasRect` lets Core Graphics
                // upscale in a single pass without allocating a full-size intermediate CGImage.
                ctx.saveGState()
                ctx.interpolationQuality = .high
                ctx.draw(backdrop, in: canvasRect)
                ctx.restoreGState()
            }

            // Subtle white sheen so the glass feels slightly brightened.
            ctx.setFillColor(NSColor.white.withAlphaComponent(0.03).cgColor)
            ctx.fill(canvasRect)

        case .none:
            break
        }

        let imageRect = CGRect(
            x: padding + shadowInset,
            y: padding + shadowInset,
            width: CGFloat(image.width),
            height: CGFloat(image.height)
        )

        // The shadow is cast by the clipped image itself, so it follows the
        // screenshot's own transparent corners instead of a filled shape
        // that can show through them. When shadow is disabled, draw directly
        // through the clip path without allocating a full-canvas transparency layer.
        ctx.saveGState()
        if settings.shadowEnabled {
            ctx.setShadow(offset: CGSize(width: 0, height: -6), blur: shadowRadius, color: NSColor.black.withAlphaComponent(0.25).cgColor)
            ctx.beginTransparencyLayer(auxiliaryInfo: nil)
            ctx.addPath(Path(roundedRect: imageRect, cornerRadius: cornerRadius, style: .continuous).cgPath)
            ctx.clip()
            // No y-flip: CGContext.draw(_:in:) already renders CGImages right-side-up
            // in a bottom-left CGBitmapContext. (AnnotationRenderer does the same.)
            ctx.draw(image, in: imageRect)
            ctx.endTransparencyLayer()
        } else {
            ctx.addPath(Path(roundedRect: imageRect, cornerRadius: cornerRadius, style: .continuous).cgPath)
            ctx.clip()
            ctx.draw(image, in: imageRect)
        }
        ctx.restoreGState()

        return ctx.makeImage()
    }

    /// Build a "liquid glass" backdrop at working resolution: an aspect-fill copy
    /// of the source image, saturation-boosted and heavily Gaussian-blurred.
    /// `CGContext.draw(_:in:)` upscales it directly into `canvasRect` in one pass.
    private static func liquidGlassBackdrop(from image: CGImage, targetSize: CGSize) -> CGImage? {
        FrostedBackdropRenderer.renderWorkingImage(
            from: image,
            targetSize: targetSize,
            overshoot: 1.15,
            saturation: 1.9,
            contrast: 0.95,
            blurRadius: 120.0
        )
    }
}
