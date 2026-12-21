// Packages/SharedKit/Sources/SharedKit/Utilities/FrostedBackdropRenderer.swift
import CoreGraphics
import CoreImage

/// Shared Core Image renderer for frosted / liquid-glass blurred backdrops.
/// Reuses a single `CIContext` and downsamples 4× before large-radius Gaussian
/// blur (`radius / 4`) to reduce pixel throughput by ~16× with visually identical output.
public enum FrostedBackdropRenderer {
    private static let sharedCIContext = CIContext(options: [.cacheIntermediates: false])

    public static func render(
        from image: CGImage,
        targetSize: CGSize,
        overshoot: CGFloat,
        saturation: CGFloat,
        contrast: CGFloat,
        blurRadius: CGFloat
    ) -> CGImage? {
        guard let working = makeBlurredWorkingImage(
            from: image,
            targetSize: targetSize,
            overshoot: overshoot,
            saturation: saturation,
            contrast: contrast,
            blurRadius: blurRadius
        ) else {
            return nil
        }

        let finalImage: CIImage
        if working.downsample > 1.0 {
            let scaleX = targetSize.width / working.workSize.width
            let scaleY = targetSize.height / working.workSize.height
            finalImage = working.image.transformed(by: CGAffineTransform(scaleX: scaleX, y: scaleY))
        } else {
            finalImage = working.image
        }

        return sharedCIContext.createCGImage(finalImage, from: CGRect(origin: .zero, size: targetSize))
    }

    /// Renders the frosted backdrop at the downsampled working resolution
    /// (up to 4× smaller per axis when `max(targetSize.width, targetSize.height) >= 320`).
    /// Callers drawing directly into a target `CGContext` can let Core Graphics
    /// upscale in a single draw pass instead of materializing a full-resolution
    /// intermediate `CGImage`.
    public static func renderWorkingImage(
        from image: CGImage,
        targetSize: CGSize,
        overshoot: CGFloat,
        saturation: CGFloat,
        contrast: CGFloat,
        blurRadius: CGFloat
    ) -> CGImage? {
        guard let working = makeBlurredWorkingImage(
            from: image,
            targetSize: targetSize,
            overshoot: overshoot,
            saturation: saturation,
            contrast: contrast,
            blurRadius: blurRadius
        ) else {
            return nil
        }

        return sharedCIContext.createCGImage(
            working.image,
            from: CGRect(origin: .zero, size: working.workSize)
        )
    }

    private static func makeBlurredWorkingImage(
        from image: CGImage,
        targetSize: CGSize,
        overshoot: CGFloat,
        saturation: CGFloat,
        contrast: CGFloat,
        blurRadius: CGFloat
    ) -> (image: CIImage, workSize: CGSize, downsample: CGFloat)? {
        let srcW = CGFloat(image.width)
        let srcH = CGFloat(image.height)
        guard srcW > 0, srcH > 0, targetSize.width > 0, targetSize.height > 0 else { return nil }

        // Downsample 4× when either axis is large (>= 320) so wide/tall strips
        // also run large-radius Gaussian blur ~16× faster instead of at 1×.
        let downsample: CGFloat = max(targetSize.width, targetSize.height) >= 320 ? 4.0 : 1.0
        let workSize = CGSize(
            width: max(1, (targetSize.width / downsample).rounded(.up)),
            height: max(1, (targetSize.height / downsample).rounded(.up))
        )

        let coverScale = max(workSize.width / srcW, workSize.height / srcH) * overshoot
        var ci = CIImage(cgImage: image)
            .transformed(by: CGAffineTransform(scaleX: coverScale, y: coverScale))

        let tx = (workSize.width - ci.extent.width) / 2 - ci.extent.minX
        let ty = (workSize.height - ci.extent.height) / 2 - ci.extent.minY
        ci = ci.transformed(by: CGAffineTransform(translationX: tx, y: ty))

        if let filter = CIFilter(name: "CIColorControls", parameters: [
            kCIInputImageKey: ci,
            kCIInputSaturationKey: saturation,
            kCIInputBrightnessKey: 0.0,
            kCIInputContrastKey: contrast,
        ]), let output = filter.outputImage {
            ci = output
        }

        let clamped = ci.clampedToExtent()
        if let filter = CIFilter(name: "CIGaussianBlur", parameters: [
            kCIInputImageKey: clamped,
            kCIInputRadiusKey: blurRadius / downsample,
        ]), let output = filter.outputImage {
            ci = output
        }

        let croppedWork = ci.cropped(to: CGRect(origin: .zero, size: workSize))
        return (croppedWork, workSize, downsample)
    }
}
