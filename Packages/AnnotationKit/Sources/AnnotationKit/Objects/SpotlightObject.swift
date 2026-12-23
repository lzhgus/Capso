// Packages/AnnotationKit/Sources/AnnotationKit/Objects/SpotlightObject.swift
import Accelerate
import CoreGraphics
import CoreImage
import Foundation
import Synchronization

/// Keeps an area bright while everything outside every spotlight is dimmed.
/// The dimming is drawn once for all spotlights by `renderDim`, so several
/// spotlights share one shade instead of stacking.
public final class SpotlightObject: AnnotationObject, TrackedAnnotationObject, @unchecked Sendable {
    public static let dimOpacity: CGFloat = 0.55
    public static let cornerRadius: CGFloat = 8
    private static let dimColor = CGColor(gray: 0, alpha: dimOpacity)

    // Precomputed 256-entry LUTs for source-over black(alpha = dimOpacity) on premultiplied 8-bit pixels:
    //   rgb' = round(rgb * (1 - dimOpacity))
    //   a'   = round(a * (1 - dimOpacity) + 255 * dimOpacity)
    private static let dimRGBLUT: [Pixel_8] = (0..<256).map { v in
        Pixel_8((Double(v) * (1.0 - Double(dimOpacity))).rounded())
    }
    private static let dimAlphaLUT: [Pixel_8] = (0..<256).map { v in
        Pixel_8((Double(v) * (1.0 - Double(dimOpacity)) + 255.0 * Double(dimOpacity)).rounded())
    }
    private static let dimCIColor = CIColor(red: 0, green: 0, blue: 0, alpha: dimOpacity)
    private static let whiteCIColor = CIColor(red: 1, green: 1, blue: 1, alpha: 1)

    public let id = ObjectID()
    internal let spatialTag = AnnotationMutationTracker.allocateTag()
    private let _mutationRevision = Atomic<UInt64>(0)
    internal var lastCapturedDragSessionID: UInt64 = 0

    internal var mutationRevision: UInt64 {
        _mutationRevision.load(ordering: .relaxed)
    }

    @inline(__always)
    private func willMutate() {
        AnnotationMutationTracker.willMutate(self)
    }

    @inline(__always)
    private func didMutate() {
        _mutationRevision.wrappingAdd(1, ordering: .relaxed)
        AnnotationMutationTracker.didMutate(tag: spatialTag)
    }

    public var style: StrokeStyle {
        willSet { willMutate() }
        didSet { didMutate() }
    }
    public var rect: CGRect {
        willSet { willMutate() }
        didSet { didMutate() }
    }

    public init(rect: CGRect, style: StrokeStyle = StrokeStyle()) {
        self.rect = rect
        self.style = style
    }

    public var bounds: CGRect { rect }

    public func hitTest(point: CGPoint, threshold: CGFloat) -> Bool {
        rect.insetBy(dx: -threshold, dy: -threshold).contains(point)
    }

    /// Drawn by `renderDim` instead.
    public func render(in ctx: CGContext) {}

    public func move(by delta: CGSize) {
        rect = rect.offsetBy(dx: delta.width, dy: delta.height)
    }

    public func copy() -> any AnnotationObject {
        SpotlightObject(rect: rect, style: style)
    }

    // MARK: - GPU Core Image Compositing

    /// Builds a GPU `CIImage` dim overlay in Core Image bottom-left coordinates matching
    /// `canvas` (given in top-left image coordinates). Overlapping holes are naturally
    /// unioned in a single fused Metal pass with zero offscreen transparency layers.
    public static func dimOverlayCIImage(
        for objects: [any AnnotationObject],
        extra: CGRect? = nil,
        canvas: CGRect
    ) -> CIImage? {
        var hasSpotlights = extra != nil
        var holes: [CGRect] = []
        for object in objects {
            if let spot = object as? SpotlightObject {
                hasSpotlights = true
                let std = spot.rect.standardized
                if std.width > 0, std.height > 0 {
                    holes.append(std)
                }
            }
        }
        if let extra {
            let std = extra.standardized
            if std.width > 0, std.height > 0 {
                holes.append(std)
            }
        }
        guard hasSpotlights else { return nil }

        let ciExtent = CGRect(x: 0, y: 0, width: canvas.width, height: canvas.height)
        guard !ciExtent.isEmpty else { return nil }

        let dimLayer = CIImage(color: dimCIColor).cropped(to: ciExtent)

        var unionMask: CIImage?
        for hole in holes {
            guard hole.intersects(canvas), hole.width > 0, hole.height > 0 else { continue }
            let r = min(cornerRadius, hole.width / 2, hole.height / 2)
            // Convert top-left image coordinates to bottom-left canvas-local CI coordinates.
            let ciHole = CGRect(
                x: hole.minX - canvas.minX,
                y: canvas.maxY - hole.maxY,
                width: hole.width,
                height: hole.height
            )
            guard let gen = CIFilter(
                name: "CIRoundedRectangleGenerator",
                parameters: [
                    "inputExtent": CIVector(cgRect: ciHole),
                    "inputRadius": r,
                    "inputColor": whiteCIColor,
                ]
            )?.outputImage else {
                continue
            }
            if let existing = unionMask {
                unionMask = gen.composited(over: existing)
            } else {
                unionMask = gen
            }
        }

        guard let holesMask = unionMask else {
            return dimLayer
        }

        // Source-out removes the union of all spotlight holes from the dim overlay.
        return CIFilter(
            name: "CISourceOutCompositing",
            parameters: [
                kCIInputImageKey: dimLayer,
                kCIInputBackgroundImageKey: holesMask,
            ]
        )?.outputImage?.cropped(to: ciExtent) ?? dimLayer
    }

    /// GPU-composites spotlight dimming over `source` (whose extent is `(0, 0, canvas.width, canvas.height)`).
    public static func compositeDimCIImage(
        over source: CIImage,
        objects: [any AnnotationObject],
        extra: CGRect? = nil,
        canvas: CGRect
    ) -> CIImage {
        guard let overlay = dimOverlayCIImage(for: objects, extra: extra, canvas: canvas) else {
            return source
        }
        return overlay.composited(over: source).cropped(to: source.extent)
    }

    // MARK: - CGContext Rendering (NEON Outer-Band Acceleration + Scoped Holes)

    /// Dims `canvas` except inside every spotlight among `objects` (plus `extra`, e.g. one being drawn).
    /// Restricts drawing and hole overlap detection to `canvas ∩ clip` while honoring arbitrary
    /// non-rectangular clips, multi-rect dirty clips, global alpha, and blend modes.
    public static func renderDim(for objects: [any AnnotationObject], extra: CGRect? = nil, canvas: CGRect, in ctx: CGContext) {
        renderDimImpl(for: objects, extra: extra, canvas: canvas, in: ctx, allowFastVImage: false)
    }

    /// Internal fast path used ONLY by `AnnotationRenderer.render` on its fresh, unclipped,
    /// normal-blend, full-alpha bitmap `CGContext`.
    internal static func renderDimUnclippedBitmap(
        for objects: [any AnnotationObject],
        extra: CGRect? = nil,
        canvas: CGRect,
        in ctx: CGContext
    ) {
        renderDimImpl(for: objects, extra: extra, canvas: canvas, in: ctx, allowFastVImage: true)
    }

    private static func renderDimImpl(
        for objects: [any AnnotationObject],
        extra: CGRect? = nil,
        canvas: CGRect,
        in ctx: CGContext,
        allowFastVImage: Bool
    ) {
        var hasSpotlights = extra != nil
        if !hasSpotlights {
            for object in objects where object is SpotlightObject {
                hasSpotlights = true
                break
            }
        }
        guard hasSpotlights else { return }

        let clipBounds = ctx.boundingBoxOfClipPath
        let drawRect: CGRect
        if !clipBounds.isNull, !clipBounds.isInfinite,
           clipBounds.origin.x.isFinite, clipBounds.origin.y.isFinite,
           clipBounds.size.width.isFinite, clipBounds.size.height.isFinite {
            drawRect = canvas.intersection(clipBounds)
        } else {
            drawRect = canvas
        }
        guard !drawRect.isNull, !drawRect.isEmpty else { return }

        var visibleHoles: [CGRect] = []
        for object in objects {
            if let spot = object as? SpotlightObject {
                let std = spot.rect.standardized
                if std.width > 0, std.height > 0, std.intersects(drawRect) {
                    visibleHoles.append(std)
                }
            }
        }
        if let extra {
            let std = extra.standardized
            if std.width > 0, std.height > 0, std.intersects(drawRect) {
                visibleHoles.append(std)
            }
        }

        ctx.saveGState()
        ctx.setFillColor(Self.dimColor)
        if visibleHoles.isEmpty {
            if !(allowFastVImage && dimRectFastVImage(drawRect, in: ctx)) {
                ctx.fill(drawRect)
            }
        } else {
            ctx.clip(to: drawRect)
            var rawUnion = visibleHoles[0]
            for i in 1..<visibleHoles.count {
                rawUnion = rawUnion.union(visibleHoles[i])
            }
            let layerRect = rawUnion.integral.intersection(drawRect)
            let drawArea = drawRect.width * drawRect.height
            let layerArea = layerRect.width * layerRect.height
            let useBandSplit = !layerRect.isEmpty && layerArea < drawArea * 0.75

            if useBandSplit {
                // Fill the 4 outer non-hole bands via NEON vImage LUT (when opted in on an
                // unclipped bitmap context) or CGContext.fill without allocating full-canvas
                // transparency layers.
                if layerRect.minY > drawRect.minY {
                    fillDimBand(CGRect(
                        x: drawRect.minX,
                        y: drawRect.minY,
                        width: drawRect.width,
                        height: layerRect.minY - drawRect.minY
                    ), in: ctx, allowFastVImage: allowFastVImage)
                }
                if layerRect.maxY < drawRect.maxY {
                    fillDimBand(CGRect(
                        x: drawRect.minX,
                        y: layerRect.maxY,
                        width: drawRect.width,
                        height: drawRect.maxY - layerRect.maxY
                    ), in: ctx, allowFastVImage: allowFastVImage)
                }
                if layerRect.minX > drawRect.minX {
                    fillDimBand(CGRect(
                        x: drawRect.minX,
                        y: layerRect.minY,
                        width: layerRect.minX - drawRect.minX,
                        height: layerRect.height
                    ), in: ctx, allowFastVImage: allowFastVImage)
                }
                if layerRect.maxX < drawRect.maxX {
                    fillDimBand(CGRect(
                        x: layerRect.maxX,
                        y: layerRect.minY,
                        width: drawRect.maxX - layerRect.maxX,
                        height: layerRect.height
                    ), in: ctx, allowFastVImage: allowFastVImage)
                }
            }

            let innerRect = useBandSplit ? layerRect : drawRect
            if hasOverlappingHoles(visibleHoles) {
                ctx.saveGState()
                ctx.clip(to: innerRect)
                ctx.beginTransparencyLayer(in: innerRect, auxiliaryInfo: nil)
                ctx.fill(innerRect)
                ctx.setBlendMode(.clear)
                for rawHole in visibleHoles {
                    let hole = rawHole.standardized
                    guard hole.width > 0, hole.height > 0 else { continue }
                    let r = max(0, min(cornerRadius, hole.width / 2, hole.height / 2))
                    ctx.addPath(CGPath(roundedRect: hole, cornerWidth: r, cornerHeight: r, transform: nil))
                    ctx.fillPath()
                }
                ctx.endTransparencyLayer()
                ctx.restoreGState()
            } else {
                ctx.saveGState()
                ctx.clip(to: innerRect)
                let path = CGMutablePath()
                path.addRect(innerRect)
                for rawHole in visibleHoles {
                    let hole = rawHole.standardized
                    guard hole.width > 0, hole.height > 0 else { continue }
                    let r = max(0, min(cornerRadius, hole.width / 2, hole.height / 2))
                    path.addRoundedRect(in: hole, cornerWidth: r, cornerHeight: r)
                }
                ctx.addPath(path)
                ctx.fillPath(using: .evenOdd)
                ctx.restoreGState()
            }
        }
        ctx.restoreGState()
    }

    @inline(__always)
    private static func fillDimBand(_ rect: CGRect, in ctx: CGContext, allowFastVImage: Bool) {
        if !(allowFastVImage && dimRectFastVImage(rect, in: ctx)) {
            ctx.fill(rect)
        }
    }

    /// SIMD-accelerated in-place dimming of an axis-aligned rectangular band inside an
    /// 8-bit premultiplied RGBA/BGRA `CGBitmapContext` via `vImageTableLookUp_ARGB8888`.
    /// Eliminates CoreGraphics's ~11 ms 4K CPU alpha-blend fill while matching pixel values
    /// to ±1 LSB. Returns `false` when the context layout/transform requires CG fallback.
    private static func dimRectFastVImage(_ rect: CGRect, in ctx: CGContext) -> Bool {
        guard let rawData = ctx.data,
              ctx.bitsPerComponent == 8,
              ctx.bitsPerPixel == 32 else {
            return false
        }
        let width = ctx.width
        let height = ctx.height
        let bytesPerRow = ctx.bytesPerRow
        guard width > 0, height > 0, bytesPerRow >= width * 4 else { return false }

        // Require axis-aligned transform with integer pixel bounds.
        let ctm = ctx.ctm
        guard abs(ctm.b) < 1e-6, abs(ctm.c) < 1e-6,
              abs(ctm.a) > 1e-6, abs(ctm.d) > 1e-6 else {
            return false
        }

        // Determine which byte lane (0..3) stores alpha in premultiplied 32-bit storage.
        let alphaInfo = ctx.alphaInfo
        let byteOrder = ctx.bitmapInfo.intersection(.byteOrderMask)
        let alphaByteIndex: Int
        if (byteOrder == [] || byteOrder == .byteOrder32Big) && alphaInfo == .premultipliedLast {
            // Memory order: R, G, B, A
            alphaByteIndex = 3
        } else if byteOrder == .byteOrder32Little && alphaInfo == .premultipliedFirst {
            // Memory order: B, G, R, A
            alphaByteIndex = 3
        } else if (byteOrder == [] || byteOrder == .byteOrder32Big) && alphaInfo == .premultipliedFirst {
            // Memory order: A, R, G, B
            alphaByteIndex = 0
        } else if byteOrder == .byteOrder32Little && alphaInfo == .premultipliedLast {
            // Memory order: A, B, G, R
            alphaByteIndex = 0
        } else {
            return false
        }

        // Convert user-space rect to Quartz bottom-left device pixels via CTM.
        let devRect = rect.applying(ctm).standardized
        let x0 = devRect.minX
        let x1 = devRect.maxX
        let y0 = devRect.minY
        let y1 = devRect.maxY
        // Require pixel-aligned boundaries so anti-aliased subpixel edges fall back to CG.
        guard abs(x0 - x0.rounded()) < 1e-4,
              abs(x1 - x1.rounded()) < 1e-4,
              abs(y0 - y0.rounded()) < 1e-4,
              abs(y1 - y1.rounded()) < 1e-4 else {
            return false
        }

        let pxMinX = max(0, min(width, Int(x0.rounded())))
        let pxMaxX = max(0, min(width, Int(x1.rounded())))
        // Memory row 0 is the TOP of the bitmap (Quartz device y = height - 1).
        let memMinY = max(0, min(height, height - Int(y1.rounded())))
        let memMaxY = max(0, min(height, height - Int(y0.rounded())))

        let bandW = pxMaxX - pxMinX
        let bandH = memMaxY - memMinY
        guard bandW > 0, bandH > 0 else { return true }

        let startPtr = rawData.advanced(by: memMinY * bytesPerRow + pxMinX * 4)
        var buf = vImage_Buffer(
            data: startPtr,
            height: vImagePixelCount(bandH),
            width: vImagePixelCount(bandW),
            rowBytes: bytesPerRow
        )

        let err: vImage_Error = dimRGBLUT.withUnsafeBufferPointer { rgb in
            dimAlphaLUT.withUnsafeBufferPointer { alpha in
                guard let rgbPtr = rgb.baseAddress, let alphaPtr = alpha.baseAddress else {
                    return kvImageNullPointerArgument
                }
                if alphaByteIndex == 3 {
                    return vImageTableLookUp_ARGB8888(
                        &buf, &buf,
                        rgbPtr, rgbPtr, rgbPtr, alphaPtr,
                        vImage_Flags(kvImageNoFlags)
                    )
                } else {
                    return vImageTableLookUp_ARGB8888(
                        &buf, &buf,
                        alphaPtr, rgbPtr, rgbPtr, rgbPtr,
                        vImage_Flags(kvImageNoFlags)
                    )
                }
            }
        }
        return err == kvImageNoError
    }

    private static func hasOverlappingHoles(_ holes: [CGRect]) -> Bool {
        guard holes.count > 1 else { return false }
        for i in 0..<holes.count {
            for j in (i + 1)..<holes.count where holes[i].intersects(holes[j]) {
                return true
            }
        }
        return false
    }
}
