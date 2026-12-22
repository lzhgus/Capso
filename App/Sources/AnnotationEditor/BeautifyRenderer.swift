import AnnotationKit
import AppKit
import CoreGraphics
import SharedKit
import SwiftUI

enum BeautifyRenderer {
    /// `precomputedBalanceRect` is the Auto Balance crop in `image` pixels (top-left origin);
    /// without one, the image is scanned here.
    static func render(
        image: CGImage,
        settings: BeautifySettings,
        precomputedBalanceRect: CGRect? = nil
    ) -> CGImage? {
        guard settings.isEnabled else { return image }

        var contentImage = image
        if settings.autoBalance,
           let rect = precomputedBalanceRect ?? ImageAutoBalancer.balancedCropRect(in: image),
           let cropped = image.cropping(to: rect) {
            contentImage = cropped
        }

        let layout = BeautifyLayout.compute(
            contentSize: CGSize(width: contentImage.width, height: contentImage.height),
            settings: settings
        )
        let outputWidth = Int(layout.canvasSize.width)
        let outputHeight = Int(layout.canvasSize.height)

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

        case .gradient:
            if let gradient = CGGradient(
                colorsSpace: CGColorSpace(name: CGColorSpace.sRGB),
                colors: settings.gradientPreset.cgColors as CFArray,
                locations: nil
            ) {
                ctx.drawLinearGradient(
                    gradient,
                    start: CGPoint(x: 0, y: canvasRect.maxY),
                    end: CGPoint(x: canvasRect.maxX, y: 0),
                    options: []
                )
            }

        case .liquidGlass:
            // Fall back to a dark fill if CI fails for any reason.
            ctx.setFillColor(NSColor(calibratedWhite: 0.1, alpha: 1).cgColor)
            ctx.fill(canvasRect)

            if let backdrop = liquidGlassBackdrop(from: contentImage, targetSize: canvasRect.size) {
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

        // The layout has a top-left origin, the context a bottom-left one.
        let imageRect = CGRect(
            x: layout.imageRect.minX,
            y: layout.canvasSize.height - layout.imageRect.maxY,
            width: layout.imageRect.width,
            height: layout.imageRect.height
        )

        // The shadows are cast by the clipped image itself, so they follow the
        // screenshot's own transparent corners instead of a filled shape
        // that can show through them. When shadow is disabled, draw directly
        // through the clip path without allocating a full-canvas transparency layer.
        func drawImage(useTransparencyLayer: Bool) {
            if useTransparencyLayer {
                ctx.beginTransparencyLayer(auxiliaryInfo: nil)
            }
            ctx.addPath(Path(
                roundedRect: imageRect, cornerRadius: settings.clampedCornerRadius, style: .continuous
            ).cgPath)
            ctx.clip()
            // No y-flip: CGContext.draw(_:in:) already renders CGImages right-side-up
            // in a bottom-left CGBitmapContext. (AnnotationRenderer does the same.)
            ctx.draw(contentImage, in: imageRect)
            if useTransparencyLayer {
                ctx.endTransparencyLayer()
            }
        }

        func setShadow(_ layer: BeautifyShadowLayer, shift: CGFloat = 0) {
            ctx.setShadow(
                offset: CGSize(width: 0, height: -(shift + layer.offsetY)),
                blur: layer.blur,
                color: CGColor(srgbRed: 0, green: 0, blue: 0, alpha: layer.opacity)
            )
        }

        let shadowRadius = settings.clampedShadowRadius
        if shadowRadius > 0 {
            // Drawn with the image above the canvas so only its shadow lands here;
            // drawing the image twice would darken translucent pixels.
            let shift = canvasRect.height * 2
            ctx.saveGState()
            ctx.translateBy(x: 0, y: shift)
            setShadow(.ambient(radius: shadowRadius), shift: shift)
            drawImage(useTransparencyLayer: true)
            ctx.restoreGState()
        }

        ctx.saveGState()
        if shadowRadius > 0 {
            setShadow(.contact(radius: shadowRadius))
        }
        drawImage(useTransparencyLayer: shadowRadius > 0)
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
