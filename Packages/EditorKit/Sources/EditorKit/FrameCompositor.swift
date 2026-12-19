// Packages/EditorKit/Sources/EditorKit/FrameCompositor.swift

import CoreImage
import CoreGraphics
import Foundation

/// Composites a single video frame with optional zoom transform, cursor overlay,
/// and decorative background canvas.
///
/// `FrameCompositor` is a pure value-oriented pipeline — it holds no mutable state
/// and can safely be called from any actor or thread (hence `Sendable`).
public final class FrameCompositor: Sendable {

    // MARK: - Stored Properties

    private static let defaultCursorHotspot = CGPoint(x: 0.12, y: 0.88)

    private let sourceSize: CGSize
    private let backgroundStyle: BackgroundStyle
    private let scale: CGFloat

    // MARK: - Computed Properties

    /// The pixel dimensions of the composited output image.
    ///
    /// When `backgroundStyle.enabled` is `true` the canvas adds `2 × padding` to
    /// both axes (scaled by `outputScale`).  Dimensions are always rounded up to the
    /// nearest even integer so the result can be fed directly into a video encoder.
    public let outputSize: CGSize

    // MARK: - Init

    /// - Parameters:
    ///   - sourceSize: The pixel dimensions of the raw video frames.
    ///   - backgroundStyle: Background canvas configuration.
    ///   - outputScale: Display scale factor (e.g. 2.0 for Retina).  All padding /
    ///     radius values are multiplied by this factor before rendering.
    public init(sourceSize: CGSize, backgroundStyle: BackgroundStyle, outputScale: CGFloat) {
        self.sourceSize = sourceSize
        self.backgroundStyle = backgroundStyle
        self.scale = outputScale
        self.outputSize = Self.computeOutputSize(
            sourceSize: sourceSize,
            backgroundStyle: backgroundStyle,
            outputScale: outputScale
        )
    }

    // MARK: - Public API

    /// Composites one video frame and returns the resulting `CIImage`.
    ///
    /// The pipeline is:
    /// 1. Apply zoom transform (scale + translate) and crop back to source viewport.
    /// 2. Composite the cursor image at the given normalized position (if provided).
    /// 3. Apply motion blur inside the viewport.
    /// 4. Optionally apply rounded corners.
    /// 5. Optionally add a drop shadow.
    /// 6. Composite the frame onto the background canvas.
    /// 7. Draw the camera on top, unaffected by zoom, motion blur and rounded corners.
    ///
    /// - Parameters:
    ///   - frame: Raw video frame.  Its `extent` should match `sourceSize`.
    ///   - zoomTransform: Scale + translation to apply before compositing.
    ///   - cursorPosition: Normalized (0–1, 0–1) position of the cursor in the source
    ///     frame.  Y=0 is the *top* of the frame (screen coordinate space); the
    ///     compositor flips to Core Image's bottom-left origin internally.
    ///   - cursorImage: The cursor image to overlay.  Its origin is placed at the
    ///     converted position.  Pass `nil` to skip cursor compositing.
    ///   - cursorHotspot: The point of `cursorImage` placed at `cursorPosition`, as a
    ///     fraction of its size from the bottom left.  `nil` means an arrow's tip.
    ///   - motionBlur: Zoom and pan blur for this frame.
    ///   - cameraFrame: The camera's picture at this moment, if there is one.
    ///   - cameraOverlay: Where and how the camera is drawn.
    /// - Returns: The fully composited `CIImage` with extent starting at `(0, 0)` and
    ///   having dimensions equal to `outputSize`.
    public func compose(
        frame: CIImage,
        zoomTransform: FrameTransform,
        cursorPosition: CGPoint?,
        cursorImage: CIImage?,
        cursorHotspot: CGPoint? = nil,
        clickRipple: CIImage? = nil,
        blurEffects: [RecordingEffectSegment] = [],
        time: TimeInterval = 0,
        motionBlur: MotionBlurParameters = .none,
        cameraFrame: CIImage? = nil,
        cameraOverlay: CameraOverlayStyle = .default
    ) -> CIImage {
        // 1. Zoom
        var result = applyZoom(to: frame, transform: zoomTransform)

        // 2. Blur effects
        result = applyBlurEffects(blurEffects, at: time, to: result)

        // 3. Cursor overlay — also passed the zoom transform so the cursor
        // lands on the zoomed content, not the original unzoomed position.
        if let position = cursorPosition, let ripple = clickRipple {
            result = applyRipple(ripple, at: position, zoomTransform: zoomTransform, over: result)
        }
        if let position = cursorPosition, let cursor = cursorImage {
            result = applyCursor(
                cursor, hotspot: cursorHotspot ?? Self.defaultCursorHotspot,
                at: position, zoomTransform: zoomTransform, over: result
            )
        }

        // 4. Motion blur — before the background, so its edges and shadow stay sharp.
        result = applyMotionBlur(motionBlur, to: result)

        // 5. Background
        if backgroundStyle.enabled {
            result = applyBackground(to: result)
        }

        // 6. Camera
        if cameraOverlay.enabled, let cameraFrame {
            result = applyCameraOverlay(
                cameraFrame, style: cameraOverlay, zoomScale: CGFloat(zoomTransform.scale), over: result
            )
        }

        return result
    }

    // MARK: - Private: Zoom

    private func applyZoom(to image: CIImage, transform: FrameTransform) -> CIImage {
        guard transform != .identity else { return image }

        let w = sourceSize.width
        let h = sourceSize.height
        let s = CGFloat(transform.scale)

        // translateX/Y carry the normalized focus point (0-1) in screen coordinates
        // (top-left origin: x=0 left, y=0 top).
        // CIImage uses bottom-left origin, so flip Y.
        let focusX = CGFloat(transform.translateX) * w
        let focusY = (1.0 - CGFloat(transform.translateY)) * h
        let centerX = w / 2.0
        let centerY = h / 2.0

        // Scale around the focus point, then translate so focus appears at viewport center.
        // For point (px, py):
        //   1. (px - focusX, py - focusY)
        //   2. ((px - focusX) * s, (py - focusY) * s)
        //   3. ((px - focusX) * s + centerX, (py - focusY) * s + centerY)
        // → focus point (focusX, focusY) maps to (centerX, centerY) ✓
        let affine = CGAffineTransform.identity
            .translatedBy(x: centerX, y: centerY)
            .scaledBy(x: s, y: s)
            .translatedBy(x: -focusX, y: -focusY)

        let zoomed = image.transformed(by: affine)

        // Crop back to the original source viewport so the output size stays fixed.
        let viewport = CGRect(x: 0, y: 0, width: w, height: h)
        return zoomed.cropped(to: viewport)
    }

    // MARK: - Private: Blur

    private func applyBlurEffects(
        _ effects: [RecordingEffectSegment],
        at time: TimeInterval,
        to image: CIImage
    ) -> CIImage {
        var result = image

        for effect in effects where effect.contains(time) {
            guard case .blur(let payload) = effect.payload else { continue }
            let rect = payload.rect.cgRect(in: sourceSize)
            guard rect.width > 0, rect.height > 0 else { continue }

            let radius = max(0, payload.radius)
            guard radius > 0 else { continue }

            let blurred = result
                .clampedToExtent()
                .applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: radius])
                .cropped(to: rect)

            result = blurred
                .composited(over: result)
                .cropped(to: image.extent)
        }

        return result
    }

    // MARK: - Private: Motion Blur

    private func applyMotionBlur(_ motionBlur: MotionBlurParameters, to image: CIImage) -> CIImage {
        guard !motionBlur.isZero else { return image }
        let viewport = CGRect(origin: .zero, size: sourceSize)
        var result = image
        if motionBlur.zoomAmount > 0 {
            result = result
                .clampedToExtent()
                .applyingFilter("CIZoomBlur", parameters: [
                    kCIInputCenterKey: CIVector(cgPoint: motionBlur.zoomCenter),
                    kCIInputAmountKey: motionBlur.zoomAmount,
                ])
                .cropped(to: viewport)
        }
        if motionBlur.panRadius > 0 {
            result = result
                .clampedToExtent()
                .applyingFilter("CIMotionBlur", parameters: [
                    kCIInputRadiusKey: motionBlur.panRadius,
                    kCIInputAngleKey: motionBlur.panAngle,
                ])
                .cropped(to: viewport)
        }
        return result
    }

    // MARK: - Private: Cursor

    /// Where a normalized cursor position lands in the (possibly zoomed) frame, and the zoom scale.
    private func placement(of position: CGPoint, zoomTransform: FrameTransform) -> (point: CGPoint, scale: CGFloat) {
        let w = sourceSize.width
        let h = sourceSize.height
        // `.identity` (no zoom) carries a (0, 0) focus; without zoom the view is centred.
        let focus = zoomTransform == .identity
            ? CGPoint(x: 0.5, y: 0.5)
            : CGPoint(x: zoomTransform.translateX, y: zoomTransform.translateY)
        let s = CGFloat(zoomTransform.scale)
        let x = (position.x * w - focus.x * w) * s + w / 2
        let y = ((1 - position.y) * h - (1 - focus.y) * h) * s + h / 2
        return (CGPoint(x: x, y: y), s)
    }

    private func applyRipple(_ ripple: CIImage, at position: CGPoint, zoomTransform: FrameTransform, over background: CIImage) -> CIImage {
        let (point, s) = placement(of: position, zoomTransform: zoomTransform)
        let placed = ripple
            .transformed(by: CGAffineTransform(scaleX: s, y: s))
            .transformed(by: CGAffineTransform(translationX: point.x, y: point.y))
        return placed.composited(over: background).cropped(to: background.extent)
    }

    private func applyCursor(
        _ cursor: CIImage,
        hotspot: CGPoint,
        at position: CGPoint,
        zoomTransform: FrameTransform,
        over background: CIImage
    ) -> CIImage {
        // Zoom transforms the scene with: p_out = (p_in - focus) * s + center.
        // The cursor follows the same transform so it stays on the content it
        // points at, and is scaled by `s` to match the zoomed scene.
        let (point, s) = placement(of: position, zoomTransform: zoomTransform)
        let x = point.x
        let y = point.y

        // Align the cursor hotspot (tip), not the image centre, to the tracked
        // position — hotspot offsets scale along with the image.
        let scaledCursor = cursor.transformed(by: CGAffineTransform(scaleX: s, y: s))
        let hotspotX = scaledCursor.extent.width * hotspot.x
        let hotspotY = scaledCursor.extent.height * hotspot.y
        let placed = scaledCursor.transformed(
            by: CGAffineTransform(translationX: x - hotspotX, y: y - hotspotY)
        )

        // Composite cursor over frame, clamped to source bounds.
        return placed.composited(over: background).cropped(to: background.extent)
    }

    // MARK: - Private: Camera

    private func applyCameraOverlay(
        _ camera: CIImage,
        style: CameraOverlayStyle,
        zoomScale: CGFloat,
        over background: CIImage
    ) -> CIImage {
        let source = camera.extent
        guard source.width > 0, source.height > 0, !source.isInfinite else { return background }
        let (rect, cornerRadius) = CameraOverlayLayout.compute(
            canvasSize: outputSize,
            cameraAspect: source.width / source.height,
            style: style,
            zoomScale: zoomScale
        )
        guard rect.width > 0, rect.height > 0 else { return background }

        // Crop around the centre to the overlay's proportions.
        let scale = max(rect.width / source.width, rect.height / source.height)
        let crop = CGSize(width: rect.width / scale, height: rect.height / scale)
        var overlay = camera
            .cropped(to: CGRect(
                x: source.midX - crop.width / 2, y: source.midY - crop.height / 2,
                width: crop.width, height: crop.height
            ))
            .transformed(by: CGAffineTransform(translationX: -source.midX, y: -source.midY))
            .transformed(
                by: CGAffineTransform(scaleX: style.mirrored ? -scale : scale, y: scale),
                highQualityDownsample: true
            )
            .transformed(by: CGAffineTransform(translationX: rect.midX, y: rect.midY))
            .cropped(to: rect)

        let localRect = CGRect(origin: .zero, size: rect.size)
        let outline = style.shape == .circle
            ? CGPath(ellipseIn: localRect, transform: nil)
            : Self.continuousRoundedRectPath(rect: localRect, cornerRadius: cornerRadius)
        let mask = cornerRadius > 0 ? makeMask(rect: rect, path: outline) : nil
        if let mask { overlay = overlay.masked(by: mask) }

        var result = background
        if style.shadowEnabled {
            let blur = min(rect.width, rect.height) * 0.06
            var silhouette = CIImage(color: CIColor(red: 0, green: 0, blue: 0, alpha: 0.35)).cropped(to: rect)
            if let mask { silhouette = silhouette.masked(by: mask) }
            let shadow = silhouette
                .applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: blur])
                .transformed(by: CGAffineTransform(translationX: 0, y: -blur * 0.4))
            result = shadow.composited(over: result)
        }
        return overlay
            .composited(over: result)
            .cropped(to: CGRect(origin: .zero, size: outputSize))
    }

    // MARK: - Private: Background

    private func applyBackground(to frame: CIImage) -> CIImage {
        let padding = CGFloat(backgroundStyle.padding) * scale
        let canvasSize = outputSize
        let canvasRect = CGRect(origin: .zero, size: canvasSize)

        // Position the frame centred inside the canvas (padding on all four sides).
        let frameOrigin = CGPoint(x: padding, y: padding)
        let frameRect = CGRect(origin: frameOrigin, size: sourceSize)

        // 1. Optionally apply rounded corners to the frame image.
        let roundedFrame = applyRoundedCorners(to: frame, frameRect: frameRect)

        // 2. Optionally create a drop shadow underneath the frame.
        var composite: CIImage

        // 3. Build the background canvas.
        let canvas = buildCanvas(in: canvasRect, sourceFrame: frame)

        if backgroundStyle.shadowEnabled && backgroundStyle.shadowOpacity > 0 {
            let shadow = buildShadow(frameRect: frameRect)
            // shadow beneath canvas content, frame on top
            composite = roundedFrame
                .composited(over: shadow)
                .composited(over: canvas)
        } else {
            composite = roundedFrame.composited(over: canvas)
        }

        return composite.cropped(to: canvasRect)
    }

    /// Applies rounded corners to the frame by using `CIRoundedRectangleGenerator`
    /// as a mask via `CIBlendWithMask`.
    private func applyRoundedCorners(to frame: CIImage, frameRect: CGRect) -> CIImage {
        let clampedRadius = backgroundStyle.clampedCornerRadius(for: frameRect.size)
        let radius = CGFloat(clampedRadius) * scale
        guard radius > 0 else {
            // No rounding — just translate the frame to its canvas position.
            return frame.transformed(by: CGAffineTransform(translationX: frameRect.origin.x, y: frameRect.origin.y))
        }

        // Translate the frame to its position on the canvas.
        let positioned = frame.transformed(by: CGAffineTransform(translationX: frameRect.origin.x, y: frameRect.origin.y))

        // Build the rounded-rect mask.
        let mask = makeRoundedRectMask(rect: frameRect, radius: radius)

        // CIBlendWithMask: composites `inputImage` over `inputBackgroundImage` using `inputMaskImage`.
        // We want: `positioned` where mask is white, transparent elsewhere.
        let transparent = CIImage.empty()
        guard let blendFilter = CIFilter(name: "CIBlendWithMask") else {
            return positioned
        }
        blendFilter.setValue(positioned, forKey: kCIInputImageKey)
        blendFilter.setValue(transparent, forKey: kCIInputBackgroundImageKey)
        blendFilter.setValue(mask, forKey: kCIInputMaskImageKey)
        return blendFilter.outputImage ?? positioned
    }

    /// Creates a white "squircle" (continuous-corner) `CIImage` alpha mask.
    ///
    /// The editor preview uses SwiftUI's `RoundedRectangle(style: .continuous)`
    /// which renders iOS-style squircle corners. `CIRoundedRectangleGenerator`
    /// and the stock `CGPath(roundedRect:cornerWidth:cornerHeight:)` path both
    /// produce classic 90° circular arcs, so preview and export used to
    /// disagree at the same radius value. Draw the mask with a custom
    /// Bezier path instead so both paths converge.
    private func makeRoundedRectMask(rect: CGRect, radius: CGFloat) -> CIImage {
        let localRect = CGRect(origin: .zero, size: rect.size)
        return makeMask(rect: rect, path: Self.continuousRoundedRectPath(rect: localRect, cornerRadius: radius))
    }

    /// Fills `path`, given relative to `rect`'s origin, in white on black.
    private func makeMask(rect: CGRect, path: CGPath) -> CIImage {
        let w = Int(rect.width.rounded())
        let h = Int(rect.height.rounded())
        guard w > 0, h > 0 else { return CIImage.empty() }

        let colorSpace = CGColorSpaceCreateDeviceGray()
        guard let ctx = CGContext(
            data: nil,
            width: w,
            height: h,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.none.rawValue
        ) else { return CIImage.empty() }

        ctx.setFillColor(gray: 1.0, alpha: 1.0)
        ctx.addPath(path)
        ctx.fillPath()

        guard let cgImage = ctx.makeImage() else { return CIImage.empty() }
        let ci = CIImage(cgImage: cgImage)
        return ci.transformed(by: CGAffineTransform(translationX: rect.origin.x, y: rect.origin.y))
    }

    /// Approximates iOS's `.continuous` corner style (a squircle) using
    /// cubic Beziers. Each corner eases out ~1.528r before the vertex and
    /// eases back in ~1.528r after — a widely-cited reconstruction of
    /// Apple's continuous-corner curve. Falls back to a classic rounded
    /// rect when the radius is zero or the rect is too small to hold the
    /// full transition.
    static func continuousRoundedRectPath(rect: CGRect, cornerRadius: CGFloat) -> CGPath {
        let path = CGMutablePath()
        let maxR = min(rect.width, rect.height) / 2.0
        let r = min(max(0, cornerRadius), maxR)

        guard r > 0 else {
            path.addRect(rect)
            return path
        }

        // Transition length along each edge. Clamped so corners from two
        // adjacent edges can't overlap on very small rects.
        let t = min(r * 1.528, min(rect.width, rect.height) / 2.0)
        // Bezier handle length — places control points near the vertex so
        // the curve tucks in more tightly than a quarter-circle would.
        let k = r * 0.67

        let minX = rect.minX, maxX = rect.maxX
        let minY = rect.minY, maxY = rect.maxY

        // Top edge, moving right. Start after the top-left transition.
        path.move(to: CGPoint(x: minX + t, y: minY))
        path.addLine(to: CGPoint(x: maxX - t, y: minY))
        // Top-right corner.
        path.addCurve(
            to: CGPoint(x: maxX, y: minY + t),
            control1: CGPoint(x: maxX - k, y: minY),
            control2: CGPoint(x: maxX, y: minY + k)
        )
        // Right edge.
        path.addLine(to: CGPoint(x: maxX, y: maxY - t))
        // Bottom-right corner.
        path.addCurve(
            to: CGPoint(x: maxX - t, y: maxY),
            control1: CGPoint(x: maxX, y: maxY - k),
            control2: CGPoint(x: maxX - k, y: maxY)
        )
        // Bottom edge.
        path.addLine(to: CGPoint(x: minX + t, y: maxY))
        // Bottom-left corner.
        path.addCurve(
            to: CGPoint(x: minX, y: maxY - t),
            control1: CGPoint(x: minX + k, y: maxY),
            control2: CGPoint(x: minX, y: maxY - k)
        )
        // Left edge.
        path.addLine(to: CGPoint(x: minX, y: minY + t))
        // Top-left corner.
        path.addCurve(
            to: CGPoint(x: minX + t, y: minY),
            control1: CGPoint(x: minX, y: minY + k),
            control2: CGPoint(x: minX + k, y: minY)
        )
        path.closeSubpath()
        return path
    }

    // MARK: - Private: Shadow

    private func buildShadow(frameRect: CGRect) -> CIImage {
        let blurRadius = CGFloat(backgroundStyle.shadowRadius) * scale
        let opacity = CGFloat(backgroundStyle.shadowOpacity)

        // Create a solid-black rectangle matching the frame footprint.
        let shadowColor = CIColor(red: 0, green: 0, blue: 0, alpha: opacity)
        let blackRect = CIImage(color: shadowColor).cropped(to: frameRect)

        // Blur it to simulate a drop shadow.
        guard blurRadius > 0,
              let blurFilter = CIFilter(name: "CIGaussianBlur") else {
            return blackRect
        }
        // Clamp before blur to prevent edge artifacts
        let clamped = blackRect.clampedToExtent()
        blurFilter.setValue(clamped, forKey: kCIInputImageKey)
        blurFilter.setValue(blurRadius, forKey: kCIInputRadiusKey)
        let blurred = blurFilter.outputImage ?? blackRect

        // The blur expands the image; crop it back to a reasonable bounding region.
        let expansion = blurRadius * 3
        let shadowRect = frameRect.insetBy(dx: -expansion, dy: -expansion)
        return blurred.cropped(to: shadowRect)
    }

    // MARK: - Private: Canvas

    private func buildCanvas(in rect: CGRect, sourceFrame: CIImage) -> CIImage {
        switch backgroundStyle.colorType {
        case .solid:
            let c = backgroundStyle.solidColor
            let color = CIColor(red: c.red, green: c.green, blue: c.blue, alpha: c.alpha)
            return CIImage(color: color).cropped(to: rect)

        case .gradient:
            return buildGradientCanvas(in: rect)

        case .liquidGlass:
            return buildLiquidGlassCanvas(in: rect, sourceFrame: sourceFrame)
        }
    }

    /// Blurred, saturation-boosted copy of the source frame scaled to fill the canvas.
    private func buildLiquidGlassCanvas(in rect: CGRect, sourceFrame: CIImage) -> CIImage {
        let srcExtent = sourceFrame.extent
        guard srcExtent.width > 0, srcExtent.height > 0 else {
            return CIImage(color: CIColor(red: 0.1, green: 0.1, blue: 0.1)).cropped(to: rect)
        }

        // Aspect-fill scale with overshoot so blur edges stay inside canvas
        let coverScale = max(rect.width / srcExtent.width, rect.height / srcExtent.height) * 1.15
        var ci = sourceFrame.transformed(by: CGAffineTransform(scaleX: coverScale, y: coverScale))

        // Centre on canvas
        let tx = rect.midX - ci.extent.midX
        let ty = rect.midY - ci.extent.midY
        ci = ci.transformed(by: CGAffineTransform(translationX: tx, y: ty))

        // Boost saturation for richer glass-like colour bloom
        if let f = CIFilter(name: "CIColorControls", parameters: [
            kCIInputImageKey: ci,
            kCIInputSaturationKey: 1.9,
            kCIInputBrightnessKey: 0.0,
            kCIInputContrastKey: 0.95,
        ]), let out = f.outputImage {
            ci = out
        }

        // Clamp before blur to prevent edge fade
        let clamped = ci.clampedToExtent()
        if let f = CIFilter(name: "CIGaussianBlur", parameters: [
            kCIInputImageKey: clamped,
            kCIInputRadiusKey: 120.0,
        ]), let out = f.outputImage {
            ci = out
        }

        return ci.cropped(to: rect)
    }

    private func buildGradientCanvas(in rect: CGRect) -> CIImage {
        // Unit points are y-down like the SwiftUI preview; Core Image is y-up.
        let (start, end) = backgroundStyle.gradientUnitPoints
        let point0 = CIVector(x: rect.minX + start.x * rect.width, y: rect.maxY - start.y * rect.height)
        let point1 = CIVector(x: rect.minX + end.x * rect.width, y: rect.maxY - end.y * rect.height)

        let from = backgroundStyle.gradientFrom
        let to   = backgroundStyle.gradientTo
        let color0 = CIColor(red: from.red, green: from.green, blue: from.blue, alpha: from.alpha)
        let color1 = CIColor(red: to.red,   green: to.green,   blue: to.blue,   alpha: to.alpha)

        guard let gradFilter = CIFilter(name: "CILinearGradient") else {
            // Fallback: solid color using gradientFrom.
            return CIImage(color: color0).cropped(to: rect)
        }
        gradFilter.setValue(point0, forKey: "inputPoint0")
        gradFilter.setValue(point1, forKey: "inputPoint1")
        gradFilter.setValue(color0, forKey: "inputColor0")
        gradFilter.setValue(color1, forKey: "inputColor1")

        let gradient = gradFilter.outputImage ?? CIImage(color: color0)
        return gradient.cropped(to: rect)
    }

    // MARK: - Private: Output size computation

    private static func computeOutputSize(
        sourceSize: CGSize,
        backgroundStyle: BackgroundStyle,
        outputScale: CGFloat
    ) -> CGSize {
        guard backgroundStyle.enabled else { return sourceSize }

        let padding = CGFloat(backgroundStyle.padding) * outputScale
        let rawWidth  = sourceSize.width  + 2 * padding
        let rawHeight = sourceSize.height + 2 * padding

        // Round up to even numbers (required by most video codecs).
        let w = CGFloat(Self.roundUpToEven(rawWidth))
        let h = CGFloat(Self.roundUpToEven(rawHeight))
        return CGSize(width: w, height: h)
    }

    /// Rounds a floating-point value up to the nearest even integer.
    private static func roundUpToEven(_ value: CGFloat) -> Int {
        let i = Int(ceil(value))
        return i % 2 == 0 ? i : i + 1
    }
}

private extension CIImage {
    /// Keeps the image where `mask` is white and makes it transparent elsewhere.
    func masked(by mask: CIImage) -> CIImage {
        applyingFilter("CIBlendWithMask", parameters: [
            kCIInputBackgroundImageKey: CIImage.empty(),
            kCIInputMaskImageKey: mask,
        ])
    }
}
