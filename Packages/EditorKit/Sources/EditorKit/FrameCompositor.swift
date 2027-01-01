// Packages/EditorKit/Sources/EditorKit/FrameCompositor.swift

import CoreImage
import CoreGraphics
import Foundation

/// Composites a single video frame with optional zoom transform, cursor overlay,
/// and decorative background canvas.
///
/// Layout is immutable and the current annotation layers are synchronized,
/// so the compositor can safely be called from any actor or thread.
public final class FrameCompositor: Sendable {

    // MARK: - Stored Properties

    private static let defaultCursorHotspot = CGPoint(x: 0.12, y: 0.88)

    private let sourceSize: CGSize
    private let annotationRenderer: VideoAnnotationRenderer

    // These immutable Core Image graphs depend only on the layout. A glass
    // background, camera and all timeline effects still use the current frame.
    private struct Decoration: @unchecked Sendable {
        let mask: CIImage?
        let shadow: CIImage?
        let canvas: CIImage?
    }

    private let decoration: Decoration?

    // MARK: - Computed Properties

    /// The pixel dimensions of the composited output image.
    ///
    /// See `canvasLayout(sourceSize:backgroundStyle:outputScale:)`.
    public let outputSize: CGSize

    /// Where the video frame sits on the canvas, with a bottom-left origin.
    private let frameRect: CGRect

    // MARK: - Init

    /// - Parameters:
    ///   - sourceSize: The pixel dimensions of the raw video frames.
    ///   - backgroundStyle: Background canvas configuration.
    ///   - outputScale: Display scale factor (e.g. 2.0 for Retina).  All padding /
    ///     radius values are multiplied by this factor before rendering.
    ///   - annotationPixelsPerPoint: Source pixels per point of the captured screen.
    public init(sourceSize: CGSize, backgroundStyle: BackgroundStyle, outputScale: CGFloat,
                annotationPixelsPerPoint: CGFloat = 1) {
        self.sourceSize = sourceSize
        annotationRenderer = VideoAnnotationRenderer(size: sourceSize, pixelsPerPoint: annotationPixelsPerPoint)
        (outputSize, frameRect) = Self.canvasLayout(
            sourceSize: sourceSize,
            backgroundStyle: backgroundStyle,
            outputScale: outputScale
        )
        guard backgroundStyle.enabled else {
            decoration = nil
            return
        }
        let rect = CGRect(origin: .zero, size: outputSize)
        let radius = CGFloat(backgroundStyle.clampedCornerRadius(for: frameRect.size)) * outputScale
        let mask = radius > 0 ? Self.makeRoundedRectMask(rect: frameRect, radius: radius) : nil
        let shadow = backgroundStyle.shadowEnabled && backgroundStyle.shadowOpacity > 0
            ? Self.buildShadow(mask: mask, frameRect: frameRect, style: backgroundStyle, scale: outputScale)
                .cropped(to: rect)
            : nil
        decoration = Decoration(mask: mask, shadow: shadow, canvas: Self.fixedCanvas(in: rect, style: backgroundStyle))
    }

    // MARK: - Public API

    /// Composites one video frame and returns the resulting `CIImage`.
    ///
    /// The pipeline is:
    /// 1. Blur the regions hidden by `blurEffects`, then draw annotations in source coordinates.
    /// 2. Apply zoom transform (scale + translate) and crop back to source viewport.
    /// 3. Composite the cursor image at the given normalized position (if provided).
    /// 4. Apply motion blur inside the viewport.
    /// 5. Optionally apply rounded corners.
    /// 6. Optionally add a drop shadow.
    /// 7. Composite the frame onto the background canvas.
    /// 8. Draw the camera on top, unaffected by zoom, motion blur and rounded corners.
    /// 9. Draw the caption and the keystrokes above everything, equally unaffected.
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
    ///   - keystrokeDisplay: The keystrokes visible at this moment, if any.
    ///   - keystrokeStyle: Where and how the keystrokes are drawn.
    ///   - keystrokeRenderer: Draws and caches the keystrokes' badges.
    ///   - displayTime: Source PTS of the cached preview pixels, which can lag both clocks.
    ///   - captionText: The caption visible at this moment, if any.
    ///   - captionStyle: Where and how the caption is drawn.
    ///   - captionRenderer: Draws and caches the captions.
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
        annotations: [VideoAnnotation] = [],
        speedLabel: SpeedLabel? = nil,
        time: TimeInterval = 0,
        sampleTime: TimeInterval? = nil,
        displayTime: TimeInterval? = nil,
        motionBlur: MotionBlurParameters = .none,
        cameraFrame: CIImage? = nil,
        cameraOverlay: CameraOverlayStyle = .default,
        keystrokeDisplay: ActiveKeystrokeDisplay? = nil,
        keystrokeStyle: KeystrokeOverlayStyle = .default,
        keystrokeRenderer: KeystrokeOverlayRenderer = .shared,
        captionText: String? = nil,
        captionStyle: CaptionStyle = .default,
        captionRenderer: CaptionOverlayRenderer = .shared
    ) -> CIImage {
        // 1. Blur effects — before the zoom, so they stay on the content they hide.
        var result = applyBlurEffects(blurEffects, at: time, sampleTime: sampleTime ?? time,
                                      displayTime: displayTime, to: frame)

        if let overlay = annotationRenderer.overlay(annotations, at: time) {
            result = overlay.composited(over: result)
        }

        // 2. Zoom
        result = applyZoom(to: result, transform: zoomTransform)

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
        if let decoration {
            result = applyBackground(decoration, to: result)
        }

        // 6. Camera
        if cameraOverlay.enabled, let cameraFrame {
            result = applyCameraOverlay(
                cameraFrame, style: cameraOverlay, zoomScale: CGFloat(zoomTransform.scale), over: result
            )
        }

        if let speedLabel {
            result = speedLabel.draw(over: result, canvas: outputSize, appearance: keystrokeStyle.appearance,
                                     renderer: keystrokeRenderer)
        }

        // 7. Caption
        var captionPlacement: CaptionPlacement?
        if captionStyle.enabled, let captionText,
           let caption = captionRenderer.draw(captionText, style: captionStyle, over: result, canvasSize: outputSize) {
            result = caption.image
            captionPlacement = caption.placement
        }

        // 8. Keystrokes, moved out of the caption's way
        if keystrokeStyle.enabled, let keystrokeDisplay {
            result = keystrokeRenderer.draw(
                keystrokeDisplay, style: keystrokeStyle, over: result, canvasSize: outputSize,
                avoiding: captionPlacement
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
        sampleTime: TimeInterval,
        displayTime: TimeInterval?,
        to image: CIImage
    ) -> CIImage {
        let viewport = CGRect(origin: .zero, size: sourceSize)
        var result = image
        var appliedAny = false

        // A seek or a retimed edit frame may show pixels from either instant.
        for effect in effects {
            guard case .blur(let payload) = effect.payload,
                  effect.contains(time) || effect.contains(sampleTime)
                  || (payload.follow != nil && displayTime.map(effect.contains) == true) else { continue }
            let region = payload.follow?.rect(at: time, sampleTime: sampleTime, displayTime: displayTime)
                ?? payload.rect
            // Whole pixels, as a partly covered edge would let the content show through.
            let rect = region.cgRect(in: sourceSize).integral
            guard rect.width > 0, rect.height > 0 else { continue }

            let radius = max(0, payload.radius)
            guard radius > 0 else { continue }

            let blurred = result
                .clampedToExtent()
                .applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: radius])
                .cropped(to: rect)

            result = blurred
                .composited(over: result)
                .cropped(to: viewport)
            appliedAny = true
        }

        // Materialize at 1:1 source pixels before downstream zoom or preview scaling;
        // otherwise resampling across the crop edge produces fractional alpha and lets
        // sharp pixels underneath bleed through along a ~2 px fringe.
        return appliedAny ? result.insertingIntermediate(cache: false) : result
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
        let mask = cornerRadius > 0 ? Self.makeMask(rect: rect, path: outline) : nil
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

    private func applyBackground(_ decoration: Decoration, to frame: CIImage) -> CIImage {
        let canvasRect = CGRect(origin: .zero, size: outputSize)
        let positioned = frame.transformed(
            by: CGAffineTransform(translationX: frameRect.origin.x, y: frameRect.origin.y)
        )
        var result = decoration.mask.map { positioned.masked(by: $0) } ?? positioned
        if let shadow = decoration.shadow {
            result = result.composited(over: shadow)
        }
        let canvas = decoration.canvas ?? buildLiquidGlassCanvas(in: canvasRect, sourceFrame: frame)
        return result.composited(over: canvas).cropped(to: canvasRect)
    }

    /// Creates a white "squircle" (continuous-corner) `CIImage` alpha mask.
    ///
    /// The editor preview uses SwiftUI's `RoundedRectangle(style: .continuous)`
    /// which renders iOS-style squircle corners. `CIRoundedRectangleGenerator`
    /// and the stock `CGPath(roundedRect:cornerWidth:cornerHeight:)` path both
    /// produce classic 90° circular arcs, so preview and export used to
    /// disagree at the same radius value. Draw the mask with a custom
    /// Bezier path instead so both paths converge.
    private static func makeRoundedRectMask(rect: CGRect, radius: CGFloat) -> CIImage {
        let localRect = CGRect(origin: .zero, size: rect.size)
        return makeMask(rect: rect, path: Self.continuousRoundedRectPath(rect: localRect, cornerRadius: radius))
    }

    /// Fills `path`, given relative to `rect`'s origin, in white on black.
    private static func makeMask(rect: CGRect, path: CGPath) -> CIImage {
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

    /// A blurred silhouette of the frame. It must not be clamped before blurring:
    /// that would leave nothing to fade out into.
    private static func buildShadow(mask: CIImage?, frameRect: CGRect, style: BackgroundStyle, scale: CGFloat) -> CIImage {
        let blurRadius = CGFloat(style.shadowRadius) * scale
        let color = CIColor(red: 0, green: 0, blue: 0, alpha: CGFloat(style.shadowOpacity))
        var silhouette = CIImage(color: color).cropped(to: frameRect)
        if let mask { silhouette = silhouette.masked(by: mask) }
        guard blurRadius > 0 else { return silhouette }

        return silhouette
            .applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: blurRadius])
            // Same offset as the editor preview.
            .transformed(by: CGAffineTransform(translationX: 0, y: -blurRadius * 0.3))
    }

    // MARK: - Private: Canvas

    private static func fixedCanvas(in rect: CGRect, style: BackgroundStyle) -> CIImage? {
        switch style.colorType {
        case .solid:
            let c = style.solidColor
            let color = CIColor(red: c.red, green: c.green, blue: c.blue, alpha: c.alpha)
            return CIImage(color: color).cropped(to: rect)

        case .gradient:
            return buildGradientCanvas(in: rect, style: style)

        case .liquidGlass:
            return nil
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

    private static func buildGradientCanvas(in rect: CGRect, style: BackgroundStyle) -> CIImage {
        // Unit points are y-down like the SwiftUI preview; Core Image is y-up.
        let (start, end) = style.gradientUnitPoints
        let point0 = CIVector(x: rect.minX + start.x * rect.width, y: rect.maxY - start.y * rect.height)
        let point1 = CIVector(x: rect.minX + end.x * rect.width, y: rect.maxY - end.y * rect.height)

        let from = style.gradientFrom
        let to   = style.gradientTo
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

    // MARK: - Canvas layout

    /// The canvas size and where the video frame sits on it, with a bottom-left origin.
    ///
    /// An enabled background adds `padding` on every side, then extends the shorter
    /// axis to reach `aspectRatio`, so the frame is never cropped. Canvas dimensions
    /// are even, as video encoders require.
    public static func canvasLayout(
        sourceSize: CGSize,
        backgroundStyle: BackgroundStyle,
        outputScale: CGFloat
    ) -> (canvasSize: CGSize, frameRect: CGRect) {
        guard backgroundStyle.enabled else { return (sourceSize, CGRect(origin: .zero, size: sourceSize)) }

        let padding = CGFloat(backgroundStyle.padding) * outputScale
        var canvas = CGSize(
            width: roundUpToEven(sourceSize.width + 2 * padding),
            height: roundUpToEven(sourceSize.height + 2 * padding)
        )
        if let ratio = backgroundStyle.aspectRatio.ratio, canvas.height > 0 {
            if canvas.width / canvas.height < ratio {
                canvas.width = roundUpToEven(canvas.height * ratio)
            } else {
                canvas.height = roundUpToEven(canvas.width / ratio)
            }
        }
        let origin = CGPoint(
            x: ((canvas.width - sourceSize.width) / 2).rounded(),
            y: ((canvas.height - sourceSize.height) / 2).rounded()
        )
        return (canvas, CGRect(origin: origin, size: sourceSize))
    }

    private static func roundUpToEven(_ value: CGFloat) -> CGFloat {
        ceilIgnoringRoundoff(value / 2) * 2
    }

    /// Keeps e.g. 1600.0000000000002 from becoming 1601.
    private static func ceilIgnoringRoundoff(_ value: CGFloat) -> CGFloat {
        ceil(value - 1e-6)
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
