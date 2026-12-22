// Packages/EditorKit/Tests/EditorKitTests/FrameCompositorTests.swift

import Testing
import Foundation
import CoreImage
import CoreGraphics
@testable import EditorKit

@Suite("FrameCompositor", .serialized)
struct FrameCompositorTests {

    private func makeTestImage(width: Int = 1920, height: Int = 1080, color: CIColor = .red) -> CIImage {
        CIImage(color: color).cropped(to: CGRect(x: 0, y: 0, width: width, height: height))
    }

    private func renderedBytes(_ image: CIImage, width: Int, height: Int) -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        CIContext().render(
            image,
            toBitmap: &bytes,
            rowBytes: width * 4,
            bounds: CGRect(x: 0, y: 0, width: width, height: height),
            format: .RGBA8,
            colorSpace: CGColorSpaceCreateDeviceRGB()
        )
        return bytes
    }

    @Test("Identity transform returns image with same dimensions")
    func identityTransform() {
        let source = makeTestImage()
        let compositor = FrameCompositor(
            sourceSize: CGSize(width: 1920, height: 1080),
            backgroundStyle: BackgroundStyle(enabled: false),
            outputScale: 1.0
        )
        let result = compositor.compose(frame: source, zoomTransform: .identity, cursorPosition: nil, cursorImage: nil)
        #expect(result.extent.width == 1920)
        #expect(result.extent.height == 1080)
    }

    @Test("Zoom transform produces same-size output")
    func zoomTransform() {
        let source = makeTestImage()
        let compositor = FrameCompositor(
            sourceSize: CGSize(width: 1920, height: 1080),
            backgroundStyle: BackgroundStyle(enabled: false),
            outputScale: 1.0
        )
        // translateX/Y = focus point in normalized 0-1 coords; 0.5 = center
        let zoom = FrameTransform(scale: 2.0, translateX: 0.5, translateY: 0.5)
        let result = compositor.compose(frame: source, zoomTransform: zoom, cursorPosition: nil, cursorImage: nil)
        #expect(result.extent.width == 1920)
        #expect(result.extent.height == 1080)
    }

    @Test("Background enabled produces larger output with padding")
    func backgroundWithPadding() {
        let source = makeTestImage(width: 1920, height: 1080)
        let style = BackgroundStyle(enabled: true, padding: 40, cornerRadius: 12, shadowEnabled: false, shadowRadius: 0, shadowOpacity: 0)
        let compositor = FrameCompositor(sourceSize: CGSize(width: 1920, height: 1080), backgroundStyle: style, outputScale: 1.0)
        let result = compositor.compose(frame: source, zoomTransform: .identity, cursorPosition: nil, cursorImage: nil)
        #expect(result.extent.width == 2000)
        #expect(result.extent.height == 1160)
    }

    @Test("Background disabled returns source dimensions")
    func backgroundDisabled() {
        let source = makeTestImage(width: 800, height: 600)
        let style = BackgroundStyle(enabled: false, padding: 40)
        let compositor = FrameCompositor(sourceSize: CGSize(width: 800, height: 600), backgroundStyle: style, outputScale: 1.0)
        let result = compositor.compose(frame: source, zoomTransform: .identity, cursorPosition: nil, cursorImage: nil)
        #expect(result.extent.width == 800)
        #expect(result.extent.height == 600)
    }

    @Test("Output dimensions are even numbers for video encoding")
    func evenDimensions() {
        let source = makeTestImage(width: 801, height: 601)
        let style = BackgroundStyle(enabled: true, padding: 15)
        let compositor = FrameCompositor(sourceSize: CGSize(width: 801, height: 601), backgroundStyle: style, outputScale: 1.0)
        let result = compositor.compose(frame: source, zoomTransform: .identity, cursorPosition: nil, cursorImage: nil)
        #expect(Int(result.extent.width) % 2 == 0)
        #expect(Int(result.extent.height) % 2 == 0)
    }

    @Test("Output size is computed correctly")
    func outputSizeComputation() {
        let style = BackgroundStyle(enabled: true, padding: 20)
        let compositor = FrameCompositor(sourceSize: CGSize(width: 1920, height: 1080), backgroundStyle: style, outputScale: 1.0)
        let size = compositor.outputSize
        #expect(size.width == 1960)
        #expect(size.height == 1120)
    }

    @Test("Output size without background equals source size")
    func outputSizeNoBackground() {
        let style = BackgroundStyle(enabled: false)
        let compositor = FrameCompositor(sourceSize: CGSize(width: 1920, height: 1080), backgroundStyle: style, outputScale: 1.0)
        let size = compositor.outputSize
        #expect(size.width == 1920)
        #expect(size.height == 1080)
    }

    @Test("Blur stays on the content it hides while zoomed", arguments: [1, 2.5])
    func blurFollowsZoom(scale: Double) {
        let size = CGSize(width: 400, height: 200)
        let checkerboard = CIImage(color: .white).applyingFilter("CICheckerboardGenerator", parameters: [
            "inputColor0": CIColor.white, "inputColor1": CIColor.black, "inputWidth": 4, "inputSharpness": 1,
        ]).cropped(to: CGRect(origin: .zero, size: size))
        // Away from the centre, where the zoom then moves it.
        let secret = NormalizedRect(x: 0.7, y: 0.25, width: 0.2, height: 0.2)
        let zoom = scale == 1 ? .identity : FrameTransform(scale: scale, translateX: 0.8, translateY: 0.35)
        let result = FrameCompositor(
            sourceSize: size, backgroundStyle: BackgroundStyle(enabled: false), outputScale: 1
        ).compose(
            frame: checkerboard, zoomTransform: zoom, cursorPosition: nil, cursorImage: nil,
            blurEffects: [RecordingEffectSegment(
                startTime: 0, endTime: 1, payload: .blur(BlurEffectPayload(rect: secret, radius: 12))
            )]
        )
        #expect(result.extent == CGRect(origin: .zero, size: size))
        let bytes = renderedBytes(result, width: 400, height: 200)

        func contrast(_ rect: CGRect) -> Int {
            var levels: [Int] = []
            for y in Int(rect.minY)..<Int(rect.maxY) {
                for x in Int(rect.minX)..<Int(rect.maxX) { levels.append(Int(bytes[(y * 400 + x) * 4])) }
            }
            return levels.max()! - levels.min()!
        }
        // Rendered rows start at the top, like the normalized rect.
        let shown = secret.transformed(by: zoom)
        let blurred = CGRect(
            x: shown.x * 400, y: shown.y * 200, width: shown.width * 400, height: shown.height * 200
        )
        if scale > 1 {
            #expect(abs(blurred.midX - 200) < 1e-6 && abs(blurred.midY - 100) < 1e-6)
        }
        // Scaling mixes the pixels right at the border.
        let margin = scale == 1 ? 0.0 : 3
        #expect(contrast(blurred.insetBy(dx: margin, dy: margin)) < 20)
        let strip = 12 * scale
        for outside in [
            CGRect(x: blurred.minX - strip - margin, y: blurred.minY, width: strip, height: blurred.height),
            CGRect(x: blurred.maxX + margin, y: blurred.minY, width: strip, height: blurred.height),
            CGRect(x: blurred.minX, y: blurred.minY - strip - margin, width: blurred.width, height: strip),
            CGRect(x: blurred.minX, y: blurred.maxY + margin, width: blurred.width, height: strip),
        ] {
            #expect(contrast(outside) > 200)
        }
    }

    @Test("Blur edges do not leak sharp perimeter stripes under zoom or downscale", arguments: [2.5, 0.6])
    func blurEdgesDoNotLeak(displayScale: Double) {
        let size = CGSize(width: 400, height: 200)
        // High-contrast red/white 4 px checkerboard confined strictly inside `secret`,
        // over a uniform dark gray background so any sharp stripe at the border must be a leak.
        let secret = NormalizedRect(x: 0.25, y: 0.25, width: 0.3, height: 0.4)
        let secretCI = secret.cgRect(in: size).integral
        let stripes = CIImage(color: .white).applyingFilter("CICheckerboardGenerator", parameters: [
            "inputColor0": CIColor(red: 1, green: 0, blue: 0, alpha: 1),
            "inputColor1": CIColor(red: 1, green: 1, blue: 1, alpha: 1),
            "inputWidth": 4,
            "inputSharpness": 1,
        ]).cropped(to: secretCI)
        let background = CIImage(color: CIColor(red: 0.15, green: 0.15, blue: 0.15, alpha: 1))
            .cropped(to: CGRect(origin: .zero, size: size))
        let source = stripes.composited(over: background).cropped(to: CGRect(origin: .zero, size: size))

        let zoom = displayScale > 1
            ? FrameTransform(scale: displayScale, translateX: 0.4, translateY: 0.45)
            : .identity
        var result = FrameCompositor(
            sourceSize: size, backgroundStyle: BackgroundStyle(enabled: false), outputScale: 1
        ).compose(
            frame: source, zoomTransform: zoom, cursorPosition: nil, cursorImage: nil,
            blurEffects: [RecordingEffectSegment(
                startTime: 0, endTime: 1, payload: .blur(BlurEffectPayload(rect: secret, radius: 20))
            )]
        )
        let outW: Int
        let outH: Int
        let shown = secret.transformed(by: zoom)
        if displayScale < 1 {
            outW = Int((size.width * displayScale).rounded())
            outH = Int((size.height * displayScale).rounded())
            result = result.transformed(by: CGAffineTransform(scaleX: displayScale, y: displayScale))
        } else {
            outW = Int(size.width)
            outH = Int(size.height)
        }

        let bytes = renderedBytes(result, width: outW, height: outH)
        let blurred = CGRect(
            x: shown.x * CGFloat(outW), y: shown.y * CGFloat(outH),
            width: shown.width * CGFloat(outW), height: shown.height * CGFloat(outH)
        )
        let topEdge = CGRect(x: blurred.minX + 4, y: blurred.minY - 1, width: blurred.width - 8, height: 3)
        let bottomEdge = CGRect(x: blurred.minX + 4, y: blurred.maxY - 2, width: blurred.width - 8, height: 3)
        let leftEdge = CGRect(x: blurred.minX - 1, y: blurred.minY + 4, width: 3, height: blurred.height - 8)
        let rightEdge = CGRect(x: blurred.maxX - 2, y: blurred.minY + 4, width: 3, height: blurred.height - 8)
        // Check adjacent-pixel variation along each edge (sharp stripes jump >35; blurred stays <15).
        for edge in [topEdge, bottomEdge, leftEdge, rightEdge] {
            let minX = max(0, Int(edge.minX.rounded(.down)))
            let maxX = min(outW - 1, Int(edge.maxX.rounded(.up)))
            let minY = max(0, Int(edge.minY.rounded(.down)))
            let maxY = min(outH - 1, Int(edge.maxY.rounded(.up)))
            var maxStep = 0
            if edge.width > edge.height {
                for y in minY..<maxY {
                    for x in minX..<(maxX - 1) {
                        let a = Int(bytes[(y * outW + x) * 4 + 1])
                        let b = Int(bytes[(y * outW + x + 1) * 4 + 1])
                        maxStep = max(maxStep, abs(a - b))
                    }
                }
            } else {
                for x in minX..<maxX {
                    for y in minY..<(maxY - 1) {
                        let a = Int(bytes[(y * outW + x) * 4 + 1])
                        let b = Int(bytes[((y + 1) * outW + x) * 4 + 1])
                        maxStep = max(maxStep, abs(a - b))
                    }
                }
            }
            #expect(maxStep < 15, "Sharp stripe leaked along blur edge \(edge): maxStep=\(maxStep)")
        }
    }

    @Test("Blur effect changes only while active")
    func blurEffectChangesOnlyWhileActive() {
        let base = CIImage(color: .white)
            .cropped(to: CGRect(x: 0, y: 0, width: 120, height: 80))
        let centerBlock = CIImage(color: .black)
            .cropped(to: CGRect(x: 46, y: 26, width: 28, height: 28))
        let source = centerBlock.composited(over: base)
        let effect = RecordingEffectSegment(
            startTime: 1,
            endTime: 3,
            payload: .blur(
                BlurEffectPayload(
                    rect: NormalizedRect(x: 0.25, y: 0.25, width: 0.5, height: 0.5),
                    radius: 12
                )
            )
        )
        let compositor = FrameCompositor(
            sourceSize: CGSize(width: 120, height: 80),
            backgroundStyle: BackgroundStyle(enabled: false),
            outputScale: 1.0
        )

        let inactive = compositor.compose(
            frame: source,
            zoomTransform: .identity,
            cursorPosition: nil,
            cursorImage: nil,
            blurEffects: [effect],
            time: 0.5
        )
        let active = compositor.compose(
            frame: source,
            zoomTransform: .identity,
            cursorPosition: nil,
            cursorImage: nil,
            blurEffects: [effect],
            time: 2
        )

        #expect(inactive.extent == source.extent)
        #expect(active.extent == source.extent)
        #expect(
            renderedBytes(active, width: 120, height: 80) !=
                renderedBytes(inactive, width: 120, height: 80)
        )
    }

    @Test("Without zoom the cursor is drawn where it was", arguments: [
        CGPoint(x: 0.5, y: 0.5), CGPoint(x: 0.2, y: 0.3), CGPoint(x: 0.8, y: 0.75),
    ])
    func cursorPlacedWithoutZoom(position: CGPoint) {
        let (width, height) = (400, 200)
        let compositor = FrameCompositor(sourceSize: CGSize(width: width, height: height), backgroundStyle: BackgroundStyle(enabled: false), outputScale: 1)
        let cursor = CIImage(color: .white).cropped(to: CGRect(x: 0, y: 0, width: 8, height: 8))
        let result = compositor.compose(frame: makeTestImage(width: width, height: height, color: .black),
                                        zoomTransform: .identity, cursorPosition: position, cursorImage: cursor)
        let bytes = renderedBytes(result, width: width, height: height)
        var xs: [Int] = [], ys: [Int] = []
        for row in 0..<height { for x in 0..<width where bytes[(row * width + x) * 4] > 200 {
            xs.append(x); ys.append(row)  // bitmap rows run top to bottom, like the normalized position
        } }
        #expect(!xs.isEmpty, "cursor not drawn inside the frame")
        guard !xs.isEmpty else { return }
        let centre = (x: Double(xs.min()! + xs.max()!) / 2, y: Double(ys.min()! + ys.max()!) / 2)
        #expect(abs(centre.x - position.x * Double(width)) < 10, "x \(centre.x)")
        #expect(abs(centre.y - position.y * Double(height)) < 10, "y \(centre.y)")
    }

    @Test("A centred hotspot puts the middle of the cursor on the position", arguments: [
        (FrameTransform.identity, CGPoint(x: 100, y: 60)),
        (FrameTransform(scale: 2, translateX: 0.25, translateY: 0.3), CGPoint(x: 200, y: 100)),
    ])
    func centredHotspot(zoom: FrameTransform, expected: CGPoint) throws {
        let (width, height) = (400, 200)
        let compositor = FrameCompositor(sourceSize: CGSize(width: width, height: height), backgroundStyle: BackgroundStyle(enabled: false), outputScale: 1)
        let cursor = CIImage(color: .white).cropped(to: CGRect(x: 0, y: 0, width: 30, height: 20))
        let result = compositor.compose(frame: makeTestImage(width: width, height: height, color: .black),
                                        zoomTransform: zoom, cursorPosition: CGPoint(x: 0.25, y: 0.3),
                                        cursorImage: cursor, cursorHotspot: CGPoint(x: 0.5, y: 0.5))
        let bytes = renderedBytes(result, width: width, height: height)
        var xs: [Int] = [], ys: [Int] = []
        for row in 0..<height { for x in 0..<width where bytes[(row * width + x) * 4] > 200 { xs.append(x); ys.append(row) } }
        try #require(!xs.isEmpty)
        #expect(abs(Double(xs.min()! + xs.max()! + 1) / 2 - expected.x) < 0.6)
        #expect(abs(Double(ys.min()! + ys.max()! + 1) / 2 - expected.y) < 0.6)
    }

    @Test("The click ripple is drawn centred where the cursor is")
    func rippleUnderCursor() {
        let (width, height) = (400, 200)
        let compositor = FrameCompositor(sourceSize: CGSize(width: width, height: height), backgroundStyle: BackgroundStyle(enabled: false), outputScale: 1)
        let ripple = CIImage(color: .green).cropped(to: CGRect(x: -10, y: -10, width: 20, height: 20))
        let result = compositor.compose(frame: makeTestImage(width: width, height: height, color: .black),
                                        zoomTransform: .identity, cursorPosition: CGPoint(x: 0.25, y: 0.5),
                                        cursorImage: nil, clickRipple: ripple)
        let bytes = renderedBytes(result, width: width, height: height)
        var xs: [Int] = [], ys: [Int] = []
        for row in 0..<height { for x in 0..<width where bytes[(row * width + x) * 4 + 1] > 200 { xs.append(x); ys.append(row) } }
        #expect(!xs.isEmpty)
        guard !xs.isEmpty else { return }
        #expect(abs(Double(xs.min()! + xs.max()!) / 2 - 100) < 2)
        #expect(abs(Double(ys.min()! + ys.max()!) / 2 - 100) < 2)
    }

    @Test("Gradient angle maps to the same unit points the preview draws", arguments: [
        (0.0, CGPoint(x: 0, y: 0.5), CGPoint(x: 1, y: 0.5)),
        (90.0, CGPoint(x: 0.5, y: 0), CGPoint(x: 0.5, y: 1)),
        (135.0, CGPoint(x: 0.854, y: 0.146), CGPoint(x: 0.146, y: 0.854)),
    ])
    func gradientUnitPoints(angle: Double, start: CGPoint, end: CGPoint) {
        let points = BackgroundStyle(gradientAngle: angle).gradientUnitPoints
        #expect(abs(points.start.x - start.x) < 0.001 && abs(points.start.y - start.y) < 0.001, "start \(points.start)")
        #expect(abs(points.end.x - end.x) < 0.001 && abs(points.end.y - end.y) < 0.001, "end \(points.end)")
    }

    @Test("Exported 135° gradient runs from the top-right corner to the bottom-left")
    func exportedGradientDirection() {
        let style = BackgroundStyle(
            enabled: true, colorType: .gradient,
            gradientFrom: CodableColor(red: 0, green: 0, blue: 0), gradientTo: CodableColor(red: 1, green: 1, blue: 1),
            gradientAngle: 135, padding: 40, cornerRadius: 0, shadowEnabled: false
        )
        let compositor = FrameCompositor(sourceSize: CGSize(width: 200, height: 100), backgroundStyle: style, outputScale: 1)
        let result = compositor.compose(frame: makeTestImage(width: 200, height: 100),
                                        zoomTransform: .identity, cursorPosition: nil, cursorImage: nil)
        let (width, height) = (Int(result.extent.width), Int(result.extent.height))
        let bytes = renderedBytes(result, width: width, height: height)
        func luma(_ x: Int, _ row: Int) -> UInt8 { bytes[(row * width + x) * 4 + 1] }
        let topRight = luma(width - 2, 1), bottomLeft = luma(1, height - 2)
        #expect(topRight < 40, "top-right should hold the start colour, got \(topRight)")
        #expect(bottomLeft > 215, "bottom-left should hold the end colour, got \(bottomLeft)")
    }

    @Test("Drop shadow feathers smoothly outside the frame instead of clamping to a solid box")
    func dropShadowFeathersOutward() {
        let frameRect = CGRect(x: 40, y: 40, width: 120, height: 80)
        let shadow = FrameCompositor.buildShadow(
            frameRect: frameRect,
            cornerRadius: 0,
            shadowRadius: 10,
            shadowOpacity: 0.8
        )

        #expect(shadow.extent == frameRect.insetBy(dx: -30, dy: -30))

        let canvasWidth = 200
        let canvasHeight = 160
        let bytes = renderedBytes(shadow, width: canvasWidth, height: canvasHeight)
        func alpha(_ x: Int, _ yFromBottom: Int) -> UInt8 {
            let row = canvasHeight - 1 - yFromBottom
            return bytes[(row * canvasWidth + x) * 4 + 3]
        }

        let centerAlpha = alpha(100, 80)        // deep inside frameRect
        let edgeAlpha = alpha(160, 80)          // right edge of frameRect (x = 40 + 120)
        let midFeatherAlpha = alpha(170, 80)    // 1x blurRadius outside right edge
        let farFeatherAlpha = alpha(188, 80)    // ~2.8x blurRadius outside right edge

        #expect(centerAlpha > 190, "interior shadow alpha should be near opacity (0.8 -> ~204), got \(centerAlpha)")
        #expect(edgeAlpha > 70 && edgeAlpha < 140, "edge shadow alpha should be around half opacity, got \(edgeAlpha)")
        #expect(midFeatherAlpha > 10 && midFeatherAlpha < edgeAlpha, "1-sigma outside should feather smoothly, got \(midFeatherAlpha)")
        #expect(farFeatherAlpha < midFeatherAlpha, "far edge should fade further than 1-sigma, got \(farFeatherAlpha)")
        #expect(farFeatherAlpha < 15, "near 3-sigma should fade close to transparent, got \(farFeatherAlpha)")
    }

    @Test("Rounded drop shadow follows frame corner radius")
    func dropShadowRespectsCornerRadius() {
        let frameRect = CGRect(x: 40, y: 40, width: 140, height: 140)
        let squareShadow = FrameCompositor.buildShadow(
            frameRect: frameRect,
            cornerRadius: 0,
            shadowRadius: 6,
            shadowOpacity: 0.9
        )
        let roundedShadow = FrameCompositor.buildShadow(
            frameRect: frameRect,
            cornerRadius: 40,
            shadowRadius: 6,
            shadowOpacity: 0.9
        )

        let canvasSize = 220
        let squareBytes = renderedBytes(squareShadow, width: canvasSize, height: canvasSize)
        let roundedBytes = renderedBytes(roundedShadow, width: canvasSize, height: canvasSize)
        func alpha(_ bytes: [UInt8], _ x: Int, _ yFromBottom: Int) -> UInt8 {
            let row = canvasSize - 1 - yFromBottom
            return bytes[(row * canvasSize + x) * 4 + 3]
        }

        // Exact top-right bounding-box vertex of frameRect (180, 180) is cut away by cornerRadius 40.
        let squareCorner = alpha(squareBytes, 179, 179)
        let roundedCorner = alpha(roundedBytes, 179, 179)
        #expect(roundedCorner + 30 < squareCorner, "rounded corner alpha (\(roundedCorner)) should be much lower than square (\(squareCorner))")
    }

    @Test("Rasterized drop shadow is cached across compositors including padding-only changes")
    func dropShadowCacheReusedAcrossPaddingChanges() throws {
        FrameCompositor.clearShadowCache()

        let styleA = BackgroundStyle(
            enabled: true,
            colorType: .solid,
            padding: 20,
            cornerRadius: 16,
            shadowEnabled: true,
            shadowRadius: 14,
            shadowOpacity: 0.6
        )
        let styleB = BackgroundStyle(
            enabled: true,
            colorType: .solid,
            padding: 48, // different padding, identical shadow geometry
            cornerRadius: 16,
            shadowEnabled: true,
            shadowRadius: 14,
            shadowOpacity: 0.6
        )
        let styleC = BackgroundStyle(
            enabled: true,
            colorType: .solid,
            padding: 48,
            cornerRadius: 16,
            shadowEnabled: true,
            shadowRadius: 22, // different blur radius -> cache miss
            shadowOpacity: 0.6
        )

        let compositorA = FrameCompositor(sourceSize: CGSize(width: 640, height: 360), backgroundStyle: styleA, outputScale: 1)
        let statsAfterA = FrameCompositor.shadowCacheStats()
        #expect(compositorA.debugCachedShadow != nil)
        #expect(statsAfterA.misses == 1)
        #expect(statsAfterA.hits == 0)

        let compositorB = FrameCompositor(sourceSize: CGSize(width: 640, height: 360), backgroundStyle: styleB, outputScale: 1)
        let statsAfterB = FrameCompositor.shadowCacheStats()
        #expect(compositorB.debugCachedShadow != nil)
        #expect(statsAfterB.misses == 1)
        #expect(statsAfterB.hits == 1)
        // Translated to new padding origin while reusing the same rasterized bitmap.
        let origin = try #require(compositorB.debugCachedShadow?.extent.origin)
        #expect(abs(origin.x - (48 - 42)) < 0.001)
        #expect(abs(origin.y - (48 - 42)) < 0.001)

        _ = FrameCompositor(sourceSize: CGSize(width: 640, height: 360), backgroundStyle: styleC, outputScale: 1)
        let statsAfterC = FrameCompositor.shadowCacheStats()
        #expect(statsAfterC.misses == 2)
        #expect(statsAfterC.hits == 1)
    }

    @Test("Large high-radius drop shadow downsamples cleanly and preserves feathering")
    func largeDropShadowFeathersCleanly() {
        let frameRect = CGRect(x: 80, y: 80, width: 1280, height: 720)
        let shadow = FrameCompositor.buildShadow(
            frameRect: frameRect,
            cornerRadius: 20,
            shadowRadius: 16,
            shadowOpacity: 0.7
        )

        #expect(shadow.extent == frameRect.insetBy(dx: -48, dy: -48))

        // Sample a horizontal strip crossing the right edge at y = 440 (mid-height).
        let stripRect = CGRect(x: 1320, y: 440, width: 100, height: 1)
        var bytes = [UInt8](repeating: 0, count: 100 * 4)
        CIContext().render(
            shadow,
            toBitmap: &bytes,
            rowBytes: 100 * 4,
            bounds: stripRect,
            format: .RGBA8,
            colorSpace: CGColorSpaceCreateDeviceRGB()
        )
        let insideAlpha = bytes[0 * 4 + 3]    // x = 1320 (40px inside right edge 1360)
        let edgeAlpha = bytes[40 * 4 + 3]     // x = 1360 (right edge)
        let outsideAlpha = bytes[56 * 4 + 3]  // x = 1376 (1x blurRadius outside)
        let farAlpha = bytes[86 * 4 + 3]      // x = 1406 (~2.9x blurRadius outside)

        #expect(insideAlpha > 155)
        #expect(edgeAlpha > 50 && edgeAlpha < insideAlpha)
        #expect(outsideAlpha > 5 && outsideAlpha < edgeAlpha)
        #expect(farAlpha < 15)
    }

    @Test("Blur downsample scale selects 1x, 2x, and 4x based on radius and ROI size")
    func blurDownsampleScaleThresholds() {
        #expect(FrameCompositor.blurDownsampleScale(forRadius: 3, rectSize: CGSize(width: 400, height: 300)) == 1.0)
        #expect(FrameCompositor.blurDownsampleScale(forRadius: 4, rectSize: CGSize(width: 400, height: 300)) == 1.0)
        #expect(FrameCompositor.blurDownsampleScale(forRadius: 8, rectSize: CGSize(width: 400, height: 300)) == 0.5)
        #expect(FrameCompositor.blurDownsampleScale(forRadius: 15, rectSize: CGSize(width: 400, height: 300)) == 0.5)
        #expect(FrameCompositor.blurDownsampleScale(forRadius: 16, rectSize: CGSize(width: 400, height: 300)) == 0.25)
        #expect(FrameCompositor.blurDownsampleScale(forRadius: 48, rectSize: CGSize(width: 400, height: 300)) == 0.25)
        // Tiny regions avoid collapsing below usable dimensions.
        #expect(FrameCompositor.blurDownsampleScale(forRadius: 48, rectSize: CGSize(width: 6, height: 40)) == 1.0)
        #expect(FrameCompositor.blurDownsampleScale(forRadius: 48, rectSize: CGSize(width: 12, height: 40)) == 0.5)
    }

    @Test("Downsampled high-radius blur at frame edges has exact extent and zero black border bleed", arguments: [12.0, 24.0, 48.0])
    func downsampledBlurEdgeTouchingNoBlackBleed(radius: Double) {
        let width = 320
        let height = 240
        let solidWhite = makeTestImage(width: width, height: height, color: .white)
        // Touching top-left and bottom-right frame edges at high radius.
        let topLeftBlur = RecordingEffectSegment(
            startTime: 0,
            endTime: 5,
            payload: .blur(BlurEffectPayload(rect: NormalizedRect(x: 0.0, y: 0.0, width: 0.45, height: 0.45), radius: radius))
        )
        let bottomRightBlur = RecordingEffectSegment(
            startTime: 0,
            endTime: 5,
            payload: .blur(BlurEffectPayload(rect: NormalizedRect(x: 0.55, y: 0.55, width: 0.45, height: 0.45), radius: radius))
        )

        let compositor = FrameCompositor(
            sourceSize: CGSize(width: width, height: height),
            backgroundStyle: BackgroundStyle(enabled: false),
            outputScale: 1.0
        )
        let result = compositor.compose(
            frame: solidWhite,
            zoomTransform: .identity,
            cursorPosition: nil,
            cursorImage: nil,
            blurEffects: [topLeftBlur, bottomRightBlur],
            time: 1.0
        )

        #expect(result.extent == CGRect(x: 0, y: 0, width: width, height: height))

        let bytes = renderedBytes(result, width: width, height: height)
        // Every pixel — including exact corners and blur rect edges — must remain pure white (no dark/transparent bleed).
        var minChannel: UInt8 = 255
        for i in stride(from: 0, to: bytes.count, by: 4) {
            minChannel = min(minChannel, bytes[i], bytes[i + 1], bytes[i + 2], bytes[i + 3])
        }
        #expect(minChannel >= 253, "Detected dark/transparent border bleed at radius \(radius): min channel = \(minChannel)")
    }

    @Test("Downsampled high-radius blur softens interior contrast while keeping outside pixels crisp")
    func downsampledBlurSoftensInteriorOnly() {
        let width = 320
        let height = 240
        // Left half black, right half white: crisp vertical edge at x = 160.
        let black = CIImage(color: .black).cropped(to: CGRect(x: 0, y: 0, width: 160, height: height))
        let white = CIImage(color: .white).cropped(to: CGRect(x: 160, y: 0, width: 160, height: height))
        let splitFrame = white.composited(over: black).cropped(to: CGRect(x: 0, y: 0, width: width, height: height))

        // Blur only the middle band vertically (y in 0.25...0.75) crossing x = 160 with radius = 32 (4x downsample).
        let blurEffect = RecordingEffectSegment(
            startTime: 0,
            endTime: 5,
            payload: .blur(BlurEffectPayload(rect: NormalizedRect(x: 0.25, y: 0.25, width: 0.5, height: 0.5), radius: 32))
        )

        let compositor = FrameCompositor(
            sourceSize: CGSize(width: width, height: height),
            backgroundStyle: BackgroundStyle(enabled: false),
            outputScale: 1.0
        )
        let result = compositor.compose(
            frame: splitFrame,
            zoomTransform: .identity,
            cursorPosition: nil,
            cursorImage: nil,
            blurEffects: [blurEffect],
            time: 2.0
        )

        #expect(result.extent == splitFrame.extent)
        let bytes = renderedBytes(result, width: width, height: height)
        func red(_ x: Int, _ row: Int) -> UInt8 { bytes[(row * width + x) * 4] }

        // Inside the blurred middle band (row = 120), pixels near the x = 160 seam are blended gray.
        let blurredLeftOfSeam = red(156, 120)
        let blurredRightOfSeam = red(164, 120)
        #expect(blurredLeftOfSeam > 30 && blurredLeftOfSeam < 225, "expected softened gray left of seam, got \(blurredLeftOfSeam)")
        #expect(blurredRightOfSeam > 30 && blurredRightOfSeam < 225, "expected softened gray right of seam, got \(blurredRightOfSeam)")

        // Outside the blur rect (row = 20), the vertical split remains razor sharp.
        #expect(red(156, 20) == 0)
        #expect(red(164, 20) == 255)
    }

    // MARK: - Sub-1.0 outputScale preview downsampling

    @Test("Sub-1.0 outputScale downscales outputSize proportionally with and without background")
    func subOneOutputScaleOutputSize() {
        let source4K = CGSize(width: 3840, height: 2160)

        let plainHalf = FrameCompositor(
            sourceSize: source4K,
            backgroundStyle: BackgroundStyle(enabled: false),
            outputScale: 0.5
        )
        #expect(plainHalf.outputSize == CGSize(width: 1920, height: 1080))

        let plainThreeEighths = FrameCompositor(
            sourceSize: source4K,
            backgroundStyle: BackgroundStyle(enabled: false),
            outputScale: 0.375
        )
        #expect(plainThreeEighths.outputSize == CGSize(width: 1440, height: 810))

        let style = BackgroundStyle(
            enabled: true,
            colorType: .liquidGlass,
            padding: 40,
            cornerRadius: 24,
            shadowEnabled: true,
            shadowRadius: 16,
            shadowOpacity: 0.5
        )
        let fullGlass = FrameCompositor(sourceSize: source4K, backgroundStyle: style, outputScale: 1.0)
        let halfGlass = FrameCompositor(sourceSize: source4K, backgroundStyle: style, outputScale: 0.5)
        let quarterGlass = FrameCompositor(sourceSize: source4K, backgroundStyle: style, outputScale: 0.25)

        #expect(fullGlass.outputSize == CGSize(width: 3920, height: 2240))
        #expect(halfGlass.outputSize == CGSize(width: 1960, height: 1120))
        #expect(quarterGlass.outputSize == CGSize(width: 980, height: 560))
        #expect(halfGlass.debugFrameRect == CGRect(x: 20, y: 20, width: 1920, height: 1080))
        #expect(quarterGlass.debugFrameRect == CGRect(x: 10, y: 10, width: 960, height: 540))
    }

    @Test("Sub-1.0 outputScale scales rounded corners, drop shadow, and padding in lockstep")
    func subOneOutputScaleBackgroundRoundedShadowAlignment() throws {
        let sourceSize = CGSize(width: 400, height: 240)
        let style = BackgroundStyle(
            enabled: true,
            colorType: .solid,
            solidColor: .white,
            padding: 40,
            cornerRadius: 60,
            shadowEnabled: true,
            shadowRadius: 12,
            shadowOpacity: 0.8
        )

        let half = FrameCompositor(sourceSize: sourceSize, backgroundStyle: style, outputScale: 0.5)
        #expect(half.outputSize == CGSize(width: 240, height: 160))
        #expect(half.debugFrameRect == CGRect(x: 20, y: 20, width: 200, height: 120))

        // Shadow extent should expand by 3 * (shadowRadius * 0.5) = 18px around frameRect.
        let shadowExtent = try #require(half.debugCachedShadow?.extent)
        #expect(shadowExtent == half.debugFrameRect.insetBy(dx: -18, dy: -18))

        let composed = half.compose(
            frame: makeTestImage(width: 400, height: 240, color: .red),
            zoomTransform: .identity,
            cursorPosition: nil,
            cursorImage: nil
        )
        #expect(composed.extent == CGRect(x: 0, y: 0, width: 240, height: 160))

        let w = 240, h = 160
        let bytes = renderedBytes(composed, width: w, height: h)
        func pixel(_ x: Int, _ yFromBottom: Int) -> (r: UInt8, g: UInt8, b: UInt8) {
            let row = h - 1 - yFromBottom
            let i = (row * w + x) * 4
            return (bytes[i], bytes[i + 1], bytes[i + 2])
        }

        // Center of frame is pure red video content.
        let center = pixel(120, 80)
        #expect(center.r > 240 && center.g < 15 && center.b < 15)

        // Outer padding corner (far from shadow) is pure white canvas.
        let outerCorner = pixel(1, 1)
        #expect(outerCorner.r > 245 && outerCorner.g > 245 && outerCorner.b > 245)

        // Just outside the right edge of frameRect (x = 221, mid-height y = 80), shadow darkens white canvas
        // and feathers lighter further out (x = 226) toward the outer white corner.
        let nearShadow = pixel(221, 80)
        let midShadow = pixel(226, 80)
        #expect(nearShadow.r < 220 && nearShadow.g < 220 && nearShadow.b < 220, "expected darkened shadow at (221,80), got \(nearShadow)")
        #expect(midShadow.r > nearShadow.r && midShadow.r < outerCorner.r, "expected smooth outward feathering: near=\(nearShadow.r) mid=\(midShadow.r) outer=\(outerCorner.r)")

        // Rounded corner vertex of frameRect (x = 21, y = 21) is clipped away by scaled cornerRadius (30px),
        // showing background/shadow rather than pure red video.
        let clippedCorner = pixel(21, 21)
        #expect(clippedCorner.g > 40 || clippedCorner.r < 200, "expected rounded corner clip at (21,21), got \(clippedCorner)")
    }

    @Test("Sub-1.0 outputScale aligns blur rect, scaled blur radius, cursor, ripple, and zoom")
    func subOneOutputScaleEffectsAndCursorAlignment() {
        let width = 400
        let height = 200
        let halfW = 200
        let halfH = 100

        // Split frame: left half black, right half white (seam at x = 200 in source -> x = 100 at 0.5x).
        let black = CIImage(color: .black).cropped(to: CGRect(x: 0, y: 0, width: 200, height: height))
        let white = CIImage(color: .white).cropped(to: CGRect(x: 200, y: 0, width: 200, height: height))
        let splitFrame = white.composited(over: black).cropped(to: CGRect(x: 0, y: 0, width: width, height: height))

        let blurEffect = RecordingEffectSegment(
            startTime: 0,
            endTime: 5,
            payload: .blur(BlurEffectPayload(rect: NormalizedRect(x: 0.25, y: 0.25, width: 0.5, height: 0.5), radius: 24))
        )

        let compositor = FrameCompositor(
            sourceSize: CGSize(width: width, height: height),
            backgroundStyle: BackgroundStyle(enabled: false),
            outputScale: 0.5
        )
        #expect(compositor.outputSize == CGSize(width: halfW, height: halfH))

        // 1. Blur alignment at 0.5x: seam at x = 100 softened inside y in [25, 75), sharp outside.
        let blurred = compositor.compose(
            frame: splitFrame,
            zoomTransform: .identity,
            cursorPosition: nil,
            cursorImage: nil,
            blurEffects: [blurEffect],
            time: 1.0
        )
        #expect(blurred.extent == CGRect(x: 0, y: 0, width: halfW, height: halfH))
        let blurBytes = renderedBytes(blurred, width: halfW, height: halfH)
        func red(_ bytes: [UInt8], _ x: Int, _ row: Int) -> UInt8 { bytes[(row * halfW + x) * 4] }
        #expect(red(blurBytes, 97, 50) > 25 && red(blurBytes, 97, 50) < 230)
        #expect(red(blurBytes, 103, 50) > 25 && red(blurBytes, 103, 50) < 230)
        #expect(red(blurBytes, 97, 10) == 0)
        #expect(red(blurBytes, 103, 10) == 255)

        // 2. Cursor + ripple alignment & proportional sizing at 0.5x.
        let cursor = CIImage(color: .white).cropped(to: CGRect(x: 0, y: 0, width: 20, height: 20))
        let ripple = CIImage(color: .green).cropped(to: CGRect(x: -20, y: -20, width: 40, height: 40))
        let withCursor = compositor.compose(
            frame: makeTestImage(width: width, height: height, color: .black),
            zoomTransform: .identity,
            cursorPosition: CGPoint(x: 0.25, y: 0.5),
            cursorImage: cursor,
            clickRipple: ripple
        )
        let cursorBytes = renderedBytes(withCursor, width: halfW, height: halfH)
        var greenXs: [Int] = [], greenYs: [Int] = []
        var whiteXs: [Int] = [], whiteYs: [Int] = []
        for row in 0..<halfH {
            for x in 0..<halfW {
                let i = (row * halfW + x) * 4
                let r = cursorBytes[i], g = cursorBytes[i + 1], b = cursorBytes[i + 2]
                if r > 200 && g > 200 && b > 200 {
                    whiteXs.append(x); whiteYs.append(row)
                } else if g > 200 && r < 50 {
                    greenXs.append(x); greenYs.append(row)
                }
            }
        }
        #expect(!greenXs.isEmpty && !whiteXs.isEmpty)
        if !greenXs.isEmpty {
            let rippleCenterX = Double(greenXs.min()! + greenXs.max()!) / 2.0
            let rippleCenterY = Double(greenYs.min()! + greenYs.max()!) / 2.0
            let rippleSpanX = greenXs.max()! - greenXs.min()! + 1
            // Centered at (0.25 * 200, 0.5 * 100) = (50, 50), scaled from 40px -> ~20px wide.
            #expect(abs(rippleCenterX - 50.0) < 2.0)
            #expect(abs(rippleCenterY - 50.0) < 2.0)
            #expect(abs(rippleSpanX - 20) <= 2, "expected ~20px scaled ripple width, got \(rippleSpanX)")
        }
        if !whiteXs.isEmpty {
            let cursorSpanX = whiteXs.max()! - whiteXs.min()! + 1
            // 20px source cursor scaled by 0.5 -> ~10px wide.
            #expect(abs(cursorSpanX - 10) <= 2, "expected ~10px scaled cursor width, got \(cursorSpanX)")
        }

        // 3. Zoom transform at 0.5x: focusing 2x on the seam at (0.5, 0.5) keeps seam centered at x = 100,
        //    and focusing 2x on (0.25, 0.5) shifts the x=0.5 seam to the right edge (x = 200), making frame all black.
        let zoomedLeft = compositor.compose(
            frame: splitFrame,
            zoomTransform: FrameTransform(scale: 2.0, translateX: 0.25, translateY: 0.5),
            cursorPosition: CGPoint(x: 0.25, y: 0.5),
            cursorImage: cursor
        )
        #expect(zoomedLeft.extent == CGRect(x: 0, y: 0, width: halfW, height: halfH))
        let zoomedBytes = renderedBytes(zoomedLeft, width: halfW, height: halfH)
        // Far left and far right background (away from centered cursor) must both be black from the left half.
        #expect(red(zoomedBytes, 10, 10) == 0)
        #expect(red(zoomedBytes, 190, 10) == 0)
        // Cursor at focus (0.25, 0.5) lands at viewport center (100, 50) and scales by 2.0 * 0.5 = 1.0 -> ~20px wide.
        var zoomedWhiteXs: [Int] = []
        for row in 0..<halfH {
            for x in 0..<halfW {
                let i = (row * halfW + x) * 4
                if zoomedBytes[i] > 200 && zoomedBytes[i + 1] > 200 && zoomedBytes[i + 2] > 200 {
                    zoomedWhiteXs.append(x)
                }
            }
        }
        #expect(!zoomedWhiteXs.isEmpty)
        if !zoomedWhiteXs.isEmpty {
            let span = zoomedWhiteXs.max()! - zoomedWhiteXs.min()! + 1
            #expect(abs(span - 20) <= 2, "expected 2x zoomed 0.5x cursor width ~20px, got \(span)")
            let center = Double(zoomedWhiteXs.min()! + zoomedWhiteXs.max()!) / 2.0
            #expect(abs(center - 107.6) < 4.0, "expected cursor centered near viewport center, got \(center)")
        }
    }

    // MARK: - W5: Spotlight, Crop & Aspect Ratio, Motion 3D, Device Frame, Stickers, Subtitles & HTML Overlays

    @Test("Spotlight keeps cutout interior bright while dimming outside by dimOpacity")
    func spotlightBrightnessInsideVsOutside() {
        let width = 320
        let height = 200
        let whiteFrame = makeTestImage(width: width, height: height, color: .white)
        let spotlight = RecordingEffectSegment(
            startTime: 1.0,
            endTime: 4.0,
            payload: .spotlight(
                SpotlightEffectPayload(
                    rect: NormalizedRect(x: 0.25, y: 0.25, width: 0.5, height: 0.5),
                    dimOpacity: 0.7,
                    cornerRadius: 12,
                    feather: 6
                )
            )
        )
        let compositor = FrameCompositor(
            sourceSize: CGSize(width: width, height: height),
            backgroundStyle: BackgroundStyle(enabled: false),
            outputScale: 1.0
        )

        let active = compositor.compose(
            frame: whiteFrame,
            zoomTransform: .identity,
            cursorPosition: nil,
            cursorImage: nil,
            time: 2.0,
            effects: [spotlight]
        )
        let inactive = compositor.compose(
            frame: whiteFrame,
            zoomTransform: .identity,
            cursorPosition: nil,
            cursorImage: nil,
            time: 0.5,
            effects: [spotlight]
        )

        #expect(active.extent == CGRect(x: 0, y: 0, width: width, height: height))

        let activeBytes = renderedBytes(active, width: width, height: height)
        let inactiveBytes = renderedBytes(inactive, width: width, height: height)
        func luma(_ bytes: [UInt8], _ x: Int, _ row: Int) -> UInt8 { bytes[(row * width + x) * 4] }

        // Deep inside cutout center (160, 100): stays full brightness (~255).
        let inside = luma(activeBytes, 160, 100)
        // Far outside cutout corner (12, 12): dimmed by 0.7 in CoreImage linear space -> ~149 in sRGB.
        let outside = luma(activeBytes, 12, 12)
        // Inactive frame outside segment stays pure white everywhere.
        let outsideInactive = luma(inactiveBytes, 12, 12)

        #expect(inside >= 245, "expected bright spotlight interior, got \(inside)")
        #expect(outside > 40 && outside < 180, "expected dimmed exterior, got \(outside)")
        #expect(Int(inside) > Int(outside) + 80)
        #expect(outsideInactive == 255)
    }

    @Test("Spotlight and Blur coexist cleanly on the same frame")
    func spotlightCoexistsWithBlur() {
        let width = 320
        let height = 200
        let leftBlack = CIImage(color: .black).cropped(to: CGRect(x: 0, y: 0, width: 160, height: height))
        let rightWhite = CIImage(color: .white).cropped(to: CGRect(x: 160, y: 0, width: 160, height: height))
        let split = rightWhite.composited(over: leftBlack).cropped(to: CGRect(x: 0, y: 0, width: width, height: height))

        let blur = RecordingEffectSegment(
            startTime: 0,
            endTime: 5,
            payload: .blur(BlurEffectPayload(rect: NormalizedRect(x: 0.35, y: 0.25, width: 0.3, height: 0.5), radius: 16))
        )
        let spotlight = RecordingEffectSegment(
            startTime: 0,
            endTime: 5,
            payload: .spotlight(
                SpotlightEffectPayload(
                    rect: NormalizedRect(x: 0.25, y: 0.2, width: 0.5, height: 0.6),
                    dimOpacity: 0.65,
                    cornerRadius: 8,
                    feather: 4
                )
            )
        )

        let compositor = FrameCompositor(
            sourceSize: CGSize(width: width, height: height),
            backgroundStyle: BackgroundStyle(enabled: false),
            outputScale: 1.0
        )
        let result = compositor.compose(
            frame: split,
            zoomTransform: .identity,
            cursorPosition: nil,
            cursorImage: nil,
            time: 2.0,
            effects: [blur, spotlight]
        )
        let bytes = renderedBytes(result, width: width, height: height)
        func red(_ x: Int, _ row: Int) -> UInt8 { bytes[(row * width + x) * 4] }

        // Blur softens the seam inside the spotlight cutout.
        let nearSeamLeft = red(157, 100)
        let nearSeamRight = red(163, 100)
        #expect(nearSeamLeft > 25 && nearSeamLeft < 230)
        #expect(nearSeamRight > 25 && nearSeamRight < 230)

        // Bright unblurred white region inside spotlight stays bright (~255).
        #expect(red(230, 100) >= 240)
        // White region outside spotlight is dimmed noticeably below full white.
        #expect(red(305, 10) < 190 && red(305, 10) > 40)
    }

    @Test("Crop and CanvasAspectRatio compute even pixel output dimensions and crop content")
    func cropAndAspectRatioEvenDimensions() {
        let sourceSize = CGSize(width: 1920, height: 1080)
        let bg = BackgroundStyle(enabled: true, colorType: .solid, solidColor: .ink, padding: 40, cornerRadius: 16)

        // 9:16 portrait from 16:9 landscape
        let vertical = FrameCompositor(
            sourceSize: sourceSize,
            backgroundStyle: bg,
            outputScale: 1.0,
            aspectRatio: .ratio9x16
        )
        #expect(Int(vertical.outputSize.width) % 2 == 0)
        #expect(Int(vertical.outputSize.height) % 2 == 0)
        #expect(vertical.outputSize.height > vertical.outputSize.width)
        let verticalRatio = vertical.outputSize.width / vertical.outputSize.height
        #expect(abs(verticalRatio - (9.0 / 16.0)) < 0.01)

        // 1:1 square with odd cropped source size
        let oddCrop = NormalizedRect(x: 0.1, y: 0.1, width: 0.501, height: 0.601)
        let square = FrameCompositor(
            sourceSize: CGSize(width: 801, height: 601),
            backgroundStyle: BackgroundStyle(enabled: false),
            outputScale: 1.0,
            cropRect: oddCrop,
            aspectRatio: .ratio1x1
        )
        #expect(Int(square.outputSize.width) % 2 == 0)
        #expect(Int(square.outputSize.height) % 2 == 0)
        #expect(square.outputSize.width == square.outputSize.height)

        // Verify crop extracts only the selected quadrant (top-right green quadrant of 4-color test frame).
        let w = 200, h = 200
        let redHalf = CIImage(color: .red).cropped(to: CGRect(x: 0, y: 0, width: w, height: h))
        let topRightGreen = CIImage(color: .green).cropped(to: CGRect(x: 100, y: 100, width: 100, height: 100))
        let quadFrame = topRightGreen.composited(over: redHalf).cropped(to: CGRect(x: 0, y: 0, width: w, height: h))

        // Normalized top-right quadrant: x=0.5, y=0.0 (top-left origin), width=0.5, height=0.5
        let croppedComp = FrameCompositor(
            sourceSize: CGSize(width: w, height: h),
            backgroundStyle: BackgroundStyle(enabled: false),
            outputScale: 1.0,
            cropRect: NormalizedRect(x: 0.5, y: 0.0, width: 0.5, height: 0.5),
            aspectRatio: .auto
        )
        #expect(croppedComp.outputSize == CGSize(width: 100, height: 100))
        let croppedOut = croppedComp.compose(
            frame: quadFrame,
            zoomTransform: .identity,
            cursorPosition: nil,
            cursorImage: nil
        )
        #expect(croppedOut.extent == CGRect(x: 0, y: 0, width: 100, height: 100))
        let bytes = renderedBytes(croppedOut, width: 100, height: 100)
        let centerIdx = (50 * 100 + 50) * 4
        #expect(bytes[centerIdx] < 15 && bytes[centerIdx + 1] > 240 && bytes[centerIdx + 2] < 15)
    }

    @Test("Motion 3D computes smooth ease-in/out perspective quad and preserves output bounds")
    func motion3DTransformBoundsAndEasing() {
        let payload = Motion3DEffectPayload(tiltX: 6, tiltY: 18, pushScale: 1.0, easeIn: 0.5, easeOut: 0.5)
        let segment = RecordingEffectSegment(startTime: 1.0, endTime: 4.0, payload: .motion3d(payload))

        // Ease-in/out envelope checks.
        #expect(FrameCompositor.motion3DProgress(at: 0.5, in: segment, payload: payload) == 0)
        #expect(FrameCompositor.motion3DProgress(at: 1.0, in: segment, payload: payload) == 0)
        let quarterIn = FrameCompositor.motion3DProgress(at: 1.25, in: segment, payload: payload)
        #expect(quarterIn > 0.4 && quarterIn < 0.6)
        #expect(FrameCompositor.motion3DProgress(at: 2.5, in: segment, payload: payload) == 1.0)
        #expect(FrameCompositor.motion3DProgress(at: 4.0, in: segment, payload: payload) == 0)

        // Perspective quad geometry checks.
        let size = CGSize(width: 400, height: 240)
        let identityQuad = FrameCompositor.perspectiveQuad(for: size, payload: payload, progress: 0.0)
        #expect(abs(identityQuad.topLeft.x - 0) < 0.01 && abs(identityQuad.topLeft.y - 240) < 0.01)
        #expect(abs(identityQuad.bottomRight.x - 400) < 0.01 && abs(identityQuad.bottomRight.y - 0) < 0.01)

        let tiltedQuad = FrameCompositor.perspectiveQuad(for: size, payload: payload, progress: 1.0)
        let leftEdgeHeight = tiltedQuad.topLeft.y - tiltedQuad.bottomLeft.y
        let rightEdgeHeight = tiltedQuad.topRight.y - tiltedQuad.bottomRight.y
        #expect(leftEdgeHeight > rightEdgeHeight, "Positive tiltY should foreshorten right edge relative to left")
        #expect(tiltedQuad.boundingBox.width > 0 && tiltedQuad.boundingBox.height > 0)

        // Compositor output preserves exact output bounds and visually alters corner pixels.
        let compositor = FrameCompositor(
            sourceSize: size,
            backgroundStyle: BackgroundStyle(enabled: false),
            outputScale: 1.0
        )
        let white = makeTestImage(width: 400, height: 240, color: .white)
        let transformed = compositor.compose(
            frame: white,
            zoomTransform: .identity,
            cursorPosition: nil,
            cursorImage: nil,
            time: 2.5,
            effects: [segment]
        )
        #expect(transformed.extent == CGRect(origin: .zero, size: size))

        let bytes = renderedBytes(transformed, width: 400, height: 240)
        // Center stays white while the retracted far-right corner exposes dark backdrop.
        let centerIdx = (120 * 400 + 200) * 4
        let cornerIdx = (2 * 400 + 398) * 4
        #expect(bytes[centerIdx] > 240)
        #expect(bytes[cornerIdx] < 30, "Expected retracted perspective corner to show dark backdrop, got \(bytes[cornerIdx])")
    }

    @Test("Stickers composite built-in vector badges with fade-in/out and support custom image paths")
    func stickersBuiltInAndCustomImage() throws {
        let width = 320
        let height = 200
        let black = makeTestImage(width: width, height: height, color: .black)

        let badgeSegment = RecordingEffectSegment(
            startTime: 1.0,
            endTime: 3.0,
            payload: .sticker(
                StickerEffectPayload(
                    assetIdentifier: "badge.check",
                    rect: NormalizedRect(x: 0.35, y: 0.25, width: 0.3, height: 0.5),
                    opacity: 1.0,
                    fadeDuration: 0.4
                )
            )
        )
        let compositor = FrameCompositor(
            sourceSize: CGSize(width: width, height: height),
            backgroundStyle: BackgroundStyle(enabled: false),
            outputScale: 1.0
        )

        // At segment start (fade = 0) -> black frame unchanged.
        let atStart = compositor.compose(
            frame: black,
            zoomTransform: .identity,
            cursorPosition: nil,
            cursorImage: nil,
            time: 1.0,
            effects: [badgeSegment]
        )
        let startBytes = renderedBytes(atStart, width: width, height: height)
        #expect(startBytes[(100 * width + 160) * 4 + 1] == 0)

        // At midpoint (full opacity) -> visible green/white badge pixels near center.
        let atMid = compositor.compose(
            frame: black,
            zoomTransform: .identity,
            cursorPosition: nil,
            cursorImage: nil,
            time: 2.0,
            effects: [badgeSegment]
        )
        let midBytes = renderedBytes(atMid, width: width, height: height)
        var nonBlackPixels = 0
        for i in stride(from: 0, to: midBytes.count, by: 4) where midBytes[i] > 20 || midBytes[i + 1] > 20 || midBytes[i + 2] > 20 {
            nonBlackPixels += 1
        }
        #expect(nonBlackPixels > 500, "Expected rendered built-in vector sticker pixels, got \(nonBlackPixels)")

        // Custom PNG image file on disk.
        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("capso-w5-sticker-\(UUID().uuidString).png")
        defer { try? FileManager.default.removeItem(at: tempURL) }
        let blueCI = CIImage(color: .blue).cropped(to: CGRect(x: 0, y: 0, width: 32, height: 32))
        let ctx = CIContext()
        try ctx.writePNGRepresentation(of: blueCI, to: tempURL, format: .RGBA8, colorSpace: CGColorSpaceCreateDeviceRGB())

        let customSegment = RecordingEffectSegment(
            startTime: 0,
            endTime: 5,
            payload: .sticker(
                StickerEffectPayload(
                    customImagePath: tempURL.path,
                    rect: NormalizedRect(x: 0.0, y: 0.0, width: 0.25, height: 0.25),
                    opacity: 1.0,
                    fadeDuration: 0
                )
            )
        )
        let withCustom = compositor.compose(
            frame: black,
            zoomTransform: .identity,
            cursorPosition: nil,
            cursorImage: nil,
            time: 1.0,
            effects: [customSegment]
        )
        let customBytes = renderedBytes(withCustom, width: width, height: height)
        // Top-left quadrant should contain blue pixels from custom PNG.
        let topLeftIdx = (20 * width + 20) * 4
        #expect(customBytes[topLeftIdx + 2] > 200 && customBytes[topLeftIdx] < 30)
    }

    @Test("Subtitle, HTML overlay, and DeviceFrame slots composite onto the final canvas")
    func subtitleHTMLOverlayAndDeviceFrameSlots() {
        let sourceSize = CGSize(width: 480, height: 270)
        let project = RecordingProject(
            sourceVideoURL: URL(fileURLWithPath: "/tmp/test.mov"),
            videoDuration: 10,
            videoSize: sourceSize,
            recordingAreaSize: sourceSize,
            backgroundStyle: BackgroundStyle(enabled: true, colorType: .solid, solidColor: .ink, padding: 30, cornerRadius: 12),
            aspectRatio: .ratio16x9,
            deviceFrame: DeviceFrameStyle(kind: .macOSWindow, appearance: .light)
        )
        let compositor = FrameCompositor(
            sourceSize: project.videoSize,
            backgroundStyle: project.backgroundStyle,
            outputScale: 1.0,
            cropRect: project.cropRect,
            aspectRatio: project.aspectRatio,
            deviceFrame: project.deviceFrame
        )
        #expect(Int(compositor.outputSize.width) % 2 == 0)
        #expect(Int(compositor.outputSize.height) % 2 == 0)

        let darkVideo = makeTestImage(width: 480, height: 270, color: CIColor(red: 0.05, green: 0.05, blue: 0.08))
        let cue = SubtitleCue(startTime: 0, endTime: 5, primaryText: "Live Subtitle Test")
        let htmlBadge = CIImage(color: .magenta).cropped(to: CGRect(x: 0, y: 0, width: 80, height: 40))

        let composed = compositor.compose(
            frame: darkVideo,
            zoomTransform: .identity,
            cursorPosition: nil,
            cursorImage: nil,
            time: 1.0,
            subtitleCue: cue,
            subtitleStyle: .default,
            htmlOverlays: [(image: htmlBadge, rect: NormalizedRect(x: 0.75, y: 0.05, width: 0.2, height: 0.15))]
        )

        #expect(composed.extent == CGRect(origin: .zero, size: compositor.outputSize))

        let w = Int(compositor.outputSize.width)
        let h = Int(compositor.outputSize.height)
        let bytes = renderedBytes(composed, width: w, height: h)

        // Verify magenta HTML overlay pixels in top-right slot (x ~ 0.85 * w, row ~ 0.12 * h).
        let htmlX = Int(Double(w) * 0.85)
        let htmlRow = Int(Double(h) * 0.12)
        let htmlIdx = (htmlRow * w + htmlX) * 4
        #expect(bytes[htmlIdx] > 200 && bytes[htmlIdx + 1] < 40 && bytes[htmlIdx + 2] > 200)

        // Verify bright subtitle text pixels appear in the bottom third of the canvas.
        var brightSubtitlePixels = 0
        for row in (h * 2 / 3)..<h {
            for x in (w / 4)..<(w * 3 / 4) {
                let i = (row * w + x) * 4
                if bytes[i] > 200 && bytes[i + 1] > 200 && bytes[i + 2] > 200 {
                    brightSubtitlePixels += 1
                }
            }
        }
        #expect(brightSubtitlePixels > 40, "Expected visible subtitle pixels in lower third, got \(brightSubtitlePixels)")
    }

    @Test("normalizedVideoContentRect aligns inner video area under padding + 9:16 + macOS Window frame")
    func normalizedVideoContentRectWithPadding9x16AndMacOSWindow() {
        // 1. Plain identity layout maps to full frame.
        let plain = FrameCompositor(
            sourceSize: CGSize(width: 640, height: 360),
            backgroundStyle: BackgroundStyle(enabled: false),
            outputScale: 1.0,
            aspectRatio: .auto,
            deviceFrame: .none
        )
        #expect(abs(plain.normalizedVideoContentRect.x - 0.0) < 1e-6)
        #expect(abs(plain.normalizedVideoContentRect.y - 0.0) < 1e-6)
        #expect(abs(plain.normalizedVideoContentRect.width - 1.0) < 1e-6)
        #expect(abs(plain.normalizedVideoContentRect.height - 1.0) < 1e-6)

        // 2. Background padding + 9:16 portrait aspect ratio + macOS Window device frame.
        var bg = BackgroundStyle.default
        bg.enabled = true
        bg.padding = 40
        bg.colorType = .solid
        bg.solidColor = CodableColor(red: 0.05, green: 0.1, blue: 0.9, alpha: 1.0) // blue backdrop
        bg.shadowEnabled = false

        let sourceSize = CGSize(width: 640, height: 360)
        let macOSDark = DeviceFrameStyle(kind: .macOSWindow, appearance: .dark)
        let compositor = FrameCompositor(
            sourceSize: sourceSize,
            backgroundStyle: bg,
            outputScale: 1.0,
            aspectRatio: .ratio9x16,
            deviceFrame: macOSDark
        )

        let rect = compositor.normalizedVideoContentRect
        let out = compositor.outputSize
        let frameRect = compositor.debugFrameRect

        // Verify exact mathematical relationship with frameRect and DeviceFrameLayout.
        let deviceLayout = DeviceFrameRenderer.shared.layout(
            for: sourceSize,
            style: macOSDark,
            scale: 1.0,
            preferredCornerRadius: CGFloat(bg.clampedCornerRadius(for: sourceSize))
        )
        let sx = frameRect.width / deviceLayout.outerSize.width
        let sy = frameRect.height / deviceLayout.outerSize.height
        let expectedX = Double((frameRect.origin.x + deviceLayout.contentRect.origin.x * sx) / out.width)
        let expectedW = Double((deviceLayout.contentRect.width * sx) / out.width)
        let expectedH = Double((deviceLayout.contentRect.height * sy) / out.height)
        let expectedTopCI = frameRect.origin.y + deviceLayout.contentRect.maxY * sy
        let expectedY = Double((out.height - expectedTopCI) / out.height)

        #expect(abs(rect.x - expectedX) < 1e-6)
        #expect(abs(rect.y - expectedY) < 1e-6)
        #expect(abs(rect.width - expectedW) < 1e-6)
        #expect(abs(rect.height - expectedH) < 1e-6)

        // With padding + 9:16 + macOS Window titlebar, video content sits strictly inset from all 4 edges,
        // and the top inset is strictly larger than the bottom inset due to the window titlebar.
        #expect(rect.x > 0.02)
        #expect(rect.y > 0.15)
        #expect(rect.width < 0.96)
        #expect(rect.height < 0.6)
        let bottomInset = 1.0 - (rect.y + rect.height)
        #expect(rect.y > bottomInset)

        // Verify actual rendered pixels: bright red video fills the center of normalizedVideoContentRect,
        // while the titlebar strip immediately above rect.y is dark window chrome (NOT red video).
        let outputImage = compositor.compose(
            frame: makeTestImage(width: 640, height: 360, color: .red),
            zoomTransform: .identity,
            cursorPosition: nil,
            cursorImage: nil
        )
        let w = Int(out.width)
        let h = Int(out.height)
        let bytes = renderedBytes(outputImage, width: w, height: h)

        let centerX = Int((rect.x + rect.width * 0.5) * Double(w))
        let centerTopRow = Int((rect.y + rect.height * 0.5) * Double(h))
        let centerIdx = (centerTopRow * w + centerX) * 4
        #expect(bytes[centerIdx] > 220 && bytes[centerIdx + 1] < 30 && bytes[centerIdx + 2] < 30)

        // Just above the top edge of normalizedVideoContentRect lies the dark macOS titlebar.
        let titleBarRow = max(0, Int((rect.y - 0.015) * Double(h)))
        let titleIdx = (titleBarRow * w + centerX) * 4
        #expect(bytes[titleIdx] < 100, "Expected dark macOS titlebar above normalizedVideoContentRect.y")
    }

    @Test("RecordingEffectPayload.regionRect reads and writes all region-based payloads")
    func effectPayloadRegionRect() {
        let custom = NormalizedRect(x: 0.1, y: 0.2, width: 0.3, height: 0.4)

        var blur = RecordingEffectPayload.blur(BlurEffectPayload())
        blur.regionRect = custom
        #expect(blur.regionRect == custom)

        var spotlight = RecordingEffectPayload.spotlight(SpotlightEffectPayload())
        spotlight.regionRect = custom
        #expect(spotlight.regionRect == custom)

        var sticker = RecordingEffectPayload.sticker(StickerEffectPayload())
        sticker.regionRect = custom
        #expect(sticker.regionRect == custom)

        var html = RecordingEffectPayload.htmlOverlay(HTMLOverlayPayload(templateID: "lower-third"))
        html.regionRect = custom
        #expect(html.regionRect == custom)

        var zoom = RecordingEffectPayload.zoom(ZoomEffectPayload())
        #expect(zoom.regionRect == nil)
        zoom.regionRect = custom
        #expect(zoom.regionRect == nil)

        let motion = RecordingEffectPayload.motion3d(Motion3DEffectPayload())
        #expect(motion.regionRect == nil)
    }

    @Test("logicalOutputSize stays invariant across outputScale downscales for padding, crop, aspect ratio, and device frames")
    func logicalOutputSizeInvariantAcrossOutputScales() {
        let sourceSize = CGSize(width: 1920, height: 1080)
        let scales: [CGFloat] = [0.25, 0.5, 1.0]

        let paddedBackground = BackgroundStyle(
            enabled: true,
            colorType: .solid,
            solidColor: CodableColor(red: 0.1, green: 0.2, blue: 0.3, alpha: 1.0),
            padding: 60,
            cornerRadius: 24,
            shadowEnabled: false
        )
        let crop = NormalizedRect(x: 0.1, y: 0.05, width: 0.75, height: 0.8)

        let configs: [(
            label: String,
            background: BackgroundStyle,
            crop: NormalizedRect?,
            aspect: CanvasAspectRatio,
            device: DeviceFrameStyle
        )] = [
            ("plain", BackgroundStyle(enabled: false), nil, .auto, .none),
            ("padded", paddedBackground, nil, .auto, .none),
            ("padded+crop", paddedBackground, crop, .auto, .none),
            ("padded+aspect9x16", paddedBackground, nil, .ratio9x16, .none),
            ("padded+device", paddedBackground, nil, .auto, DeviceFrameStyle(kind: .macOSWindow, appearance: .dark)),
            ("padded+crop+aspect1x1+device", paddedBackground, crop, .ratio1x1, DeviceFrameStyle(kind: .minimalBrowser, appearance: .light)),
        ]

        for config in configs {
            let full = FrameCompositor(
                sourceSize: sourceSize,
                backgroundStyle: config.background,
                outputScale: 1.0,
                cropRect: config.crop,
                aspectRatio: config.aspect,
                deviceFrame: config.device
            )
            #expect(
                full.logicalOutputSize == full.outputSize,
                "1.0x logicalOutputSize must equal outputSize for \(config.label)"
            )

            for scale in scales {
                let comp = FrameCompositor(
                    sourceSize: sourceSize,
                    backgroundStyle: config.background,
                    outputScale: scale,
                    cropRect: config.crop,
                    aspectRatio: config.aspect,
                    deviceFrame: config.device
                )
                #expect(
                    comp.logicalOutputSize == full.outputSize,
                    "logicalOutputSize at scale \(scale) must match 1.0x outputSize for \(config.label) (got \(comp.logicalOutputSize), expected \(full.outputSize))"
                )
                if scale < 1.0 {
                    #expect(
                        comp.outputSize.width < comp.logicalOutputSize.width,
                        "outputSize should still be downscaled at scale \(scale) for \(config.label)"
                    )
                }
            }
        }

        // Verify an HTML overlay rasterized at 1.0x logicalOutputSize scales accurately into a 0.5x output canvas.
        let halfCompositor = FrameCompositor(
            sourceSize: CGSize(width: 640, height: 360),
            backgroundStyle: BackgroundStyle(enabled: false),
            outputScale: 0.5
        )
        #expect(halfCompositor.outputSize == CGSize(width: 320, height: 180))
        #expect(halfCompositor.logicalOutputSize == CGSize(width: 640, height: 360))

        let overlayRect = NormalizedRect(x: 0.25, y: 0.25, width: 0.5, height: 0.5)
        let logicalOverlayExtent = overlayRect.cgRect(in: halfCompositor.logicalOutputSize)
        let greenLogicalOverlay = CIImage(color: .green).cropped(
            to: CGRect(origin: .zero, size: logicalOverlayExtent.size)
        )
        let composed = halfCompositor.compose(
            frame: makeTestImage(width: 640, height: 360, color: .black),
            zoomTransform: .identity,
            cursorPosition: nil,
            cursorImage: nil,
            htmlOverlays: [(image: greenLogicalOverlay, rect: overlayRect)]
        )
        let w = Int(halfCompositor.outputSize.width)
        let h = Int(halfCompositor.outputSize.height)
        let bytes = renderedBytes(composed, width: w, height: h)

        let centerIdx = ((h / 2) * w + (w / 2)) * 4
        #expect(bytes[centerIdx + 1] > 220 && bytes[centerIdx] < 30 && bytes[centerIdx + 2] < 30)

        let cornerIdx = (4 * w + 4) * 4
        #expect(bytes[cornerIdx] < 30 && bytes[cornerIdx + 1] < 30 && bytes[cornerIdx + 2] < 30)
    }

    @Test("FrameCompositor.Layout matches FrameCompositor geometry field-by-field across configurations")
    func layoutMatchesCompositorGeometry() {
        let sourceSizes = [
            CGSize(width: 1920, height: 1080),
            CGSize(width: 1081, height: 1919),
            CGSize(width: 3840, height: 2160),
        ]
        let styles = [
            BackgroundStyle(enabled: false),
            BackgroundStyle(enabled: true, colorType: .solid, padding: 48, cornerRadius: 16, shadowEnabled: true, shadowRadius: 20, shadowOpacity: 0.45),
            BackgroundStyle(enabled: true, colorType: .gradient, padding: 64, cornerRadius: 24, shadowEnabled: false),
        ]
        let crops: [NormalizedRect?] = [
            nil,
            NormalizedRect(x: 0.1, y: 0.15, width: 0.72, height: 0.65),
        ]
        let aspectRatios: [CanvasAspectRatio] = [.auto, .ratio16x9, .ratio9x16, .ratio1x1]
        let deviceFrames: [DeviceFrameStyle] = [
            .none,
            DeviceFrameStyle(kind: .macOSWindow, appearance: .dark),
            DeviceFrameStyle(kind: .minimalBrowser, appearance: .light),
            .bezelDark,
        ]
        let scales: [CGFloat] = [1.0, 0.5, 0.25]

        for sourceSize in sourceSizes {
            for style in styles {
                for crop in crops {
                    for aspect in aspectRatios {
                        for frame in deviceFrames {
                            for scale in scales {
                                let layout = FrameCompositor.Layout(
                                    sourceSize: sourceSize,
                                    backgroundStyle: style,
                                    outputScale: scale,
                                    cropRect: crop,
                                    aspectRatio: aspect,
                                    deviceFrame: frame
                                )
                                let compositor = FrameCompositor(
                                    sourceSize: sourceSize,
                                    backgroundStyle: style,
                                    outputScale: scale,
                                    cropRect: crop,
                                    aspectRatio: aspect,
                                    deviceFrame: frame
                                )

                                #expect(layout == compositor.layout)
                                #expect(layout.outputSize == compositor.outputSize)
                                #expect(layout.logicalOutputSize == compositor.logicalOutputSize)
                                #expect(layout.frameRect == compositor.debugFrameRect)
                                #expect(layout.croppedSourceRect == compositor.debugCroppedSourceRect)
                                #expect(layout.normalizedVideoContentRect == compositor.normalizedVideoContentRect)
                            }
                        }
                    }
                }
            }
        }
    }

    @Test("FrameCompositor.Layout performs zero shadow or device-frame rasterization")
    func layoutPerformsZeroRasterization() {
        FrameCompositor.shrinkRenderCaches(toFraction: 0)
        DeviceFrameRenderer.shared.shrinkCache(toCostBytes: 0)
        let shadowBefore = FrameCompositor.shadowCacheStats()
        let deviceBefore = DeviceFrameRenderer.shared.cacheStats()

        let style = BackgroundStyle(
            enabled: true,
            colorType: .solid,
            padding: 60,
            cornerRadius: 22,
            shadowEnabled: true,
            shadowRadius: 24,
            shadowOpacity: 0.5
        )
        let layout = FrameCompositor.Layout(
            sourceSize: CGSize(width: 3840, height: 2160),
            backgroundStyle: style,
            outputScale: 1.0,
            cropRect: NormalizedRect(x: 0.05, y: 0.05, width: 0.9, height: 0.9),
            aspectRatio: .ratio16x9,
            deviceFrame: DeviceFrameStyle(kind: .macOSWindow, appearance: .dark)
        )

        #expect(layout.outputSize.width > 0)
        #expect(layout.outputSize.height > 0)
        let shadowStats = FrameCompositor.shadowCacheStats()
        let deviceStats = DeviceFrameRenderer.shared.cacheStats()
        #expect(shadowStats.count == 0)
        #expect(shadowStats.misses == shadowBefore.misses)
        #expect(deviceStats.count == 0)
        #expect(deviceStats.misses == deviceBefore.misses)
    }

    @Test("Spotlight large feathering downsamples grayscale mask and preserves cutout brightness and outer dimming")
    func spotlightDownsampledFeathering() {
        FrameCompositor.clearSpotlightMaskCache()
        let size = CGSize(width: 640, height: 360)
        let compositor = FrameCompositor(
            sourceSize: size,
            backgroundStyle: BackgroundStyle(enabled: false),
            outputScale: 1.0
        )
        let source = makeTestImage(width: 640, height: 360, color: .white)

        for feather in [0.0, 8.0, 30.0, 60.0] {
            let segment = RecordingEffectSegment(
                startTime: 0,
                endTime: 5,
                payload: .spotlight(
                    SpotlightEffectPayload(
                        rect: NormalizedRect(x: 0.25, y: 0.25, width: 0.5, height: 0.5),
                        dimOpacity: 0.7,
                        cornerRadius: 12,
                        feather: feather
                    )
                )
            )
            let output = compositor.compose(
                frame: source,
                zoomTransform: .identity,
                cursorPosition: nil,
                cursorImage: nil,
                time: 1.0,
                effects: [segment]
            )
            #expect(output.extent.size == size)

            let bytes = renderedBytes(output, width: 640, height: 360)
            // Center of cutout (320, 180) stays bright (~255).
            let centerOffset = (180 * 640 + 320) * 4
            #expect(bytes[centerOffset] > 235)
            // Corner outside cutout (10, 10) is dimmed by 70% linear (~149 in sRGB).
            let cornerOffset = (10 * 640 + 10) * 4
            #expect(bytes[cornerOffset] < 175)
            #expect(bytes[cornerOffset] > 110)
            #expect(Int(bytes[centerOffset]) - Int(bytes[cornerOffset]) > 80)
        }
    }

    @Test("GPU live shadow avoids shadowCache CPU readback while preserving extent and feathering")
    func gpuLiveShadowAvoidsShadowCacheReadback() throws {
        FrameCompositor.clearShadowCache()
        let style = BackgroundStyle(
            enabled: true,
            colorType: .solid,
            solidColor: .white,
            padding: 48,
            cornerRadius: 20,
            shadowEnabled: true,
            shadowRadius: 16,
            shadowOpacity: 0.7
        )
        let liveCompositor = FrameCompositor(
            sourceSize: CGSize(width: 640, height: 360),
            backgroundStyle: style,
            outputScale: 1.0,
            prefersGPULiveShadow: true
        )
        let stats = FrameCompositor.shadowCacheStats()
        #expect(stats.misses == 0, "GPU live shadow must not populate shadowCache via createCGImage")
        #expect(stats.count == 0)

        let shadow = try #require(liveCompositor.debugCachedShadow)
        #expect(shadow.extent == liveCompositor.debugFrameRect.insetBy(dx: -48, dy: -48))

        let composed = liveCompositor.compose(
            frame: makeTestImage(width: 640, height: 360, color: .red),
            zoomTransform: .identity,
            cursorPosition: nil,
            cursorImage: nil
        )
        let w = Int(liveCompositor.outputSize.width)
        let h = Int(liveCompositor.outputSize.height)
        let bytes = renderedBytes(composed, width: w, height: h)
        // Outer corner is clean white canvas; just outside frameRect is darkened and feathers smoothly outward.
        let cornerOff = (1 * w + 1) * 4
        let midY = h / 2
        let nearShadowOff = (midY * w + Int(liveCompositor.debugFrameRect.maxX) + 2) * 4
        let midShadowOff = (midY * w + Int(liveCompositor.debugFrameRect.maxX) + 16) * 4
        #expect(bytes[cornerOff] > 245)
        #expect(bytes[nearShadowOff] < 225)
        #expect(bytes[midShadowOff] > bytes[nearShadowOff])
        #expect(bytes[cornerOff] > bytes[midShadowOff])
    }

    @Test("Spotlight blurred mask is cached and reused across frames")
    func spotlightBlurredMaskCacheHit() {
        FrameCompositor.clearSpotlightMaskCache()
        let size = CGSize(width: 640, height: 360)
        let compositor = FrameCompositor(
            sourceSize: size,
            backgroundStyle: BackgroundStyle(enabled: false),
            outputScale: 1.0
        )
        let source = makeTestImage(width: 640, height: 360, color: .white)
        let segment = RecordingEffectSegment(
            startTime: 0,
            endTime: 5,
            payload: .spotlight(
                SpotlightEffectPayload(
                    rect: NormalizedRect(x: 0.25, y: 0.25, width: 0.5, height: 0.5),
                    dimOpacity: 0.7,
                    cornerRadius: 12,
                    feather: 24
                )
            )
        )
        let partitioned = FrameCompositor.PartitionedEffects(effects: [segment])

        _ = compositor.compose(frame: source, zoomTransform: .identity, cursorPosition: nil, cursorImage: nil, time: 1.0, partitionedEffects: partitioned)
        let stats1 = FrameCompositor.spotlightMaskCacheStats()
        #expect(stats1.misses == 1)
        #expect(stats1.hits == 0)

        _ = compositor.compose(frame: source, zoomTransform: .identity, cursorPosition: nil, cursorImage: nil, time: 2.0, partitionedEffects: partitioned)
        let stats2 = FrameCompositor.spotlightMaskCacheStats()
        #expect(stats2.misses == 1)
        #expect(stats2.hits == 1)
    }

    // MARK: - Canvas layout

    @Test("Every aspect ratio keeps the whole frame, centred on an even canvas", arguments: VideoAspectRatio.allCases, [
        CGSize(width: 2880, height: 1800), CGSize(width: 1080, height: 1920),
        CGSize(width: 1000, height: 1000), CGSize(width: 801, height: 601),
    ])
    func canvasLayoutFitsRatio(ratio: VideoAspectRatio, source: CGSize) {
        for padding in [0.0, 20, 33.3] {
            let style = BackgroundStyle(enabled: true, padding: padding, aspectRatio: ratio)
            let (canvas, frame) = FrameCompositor.canvasLayout(sourceSize: source, backgroundStyle: style, outputScale: 1)

            #expect(Int(canvas.width) % 2 == 0 && Int(canvas.height) % 2 == 0)
            #expect(canvas.width == canvas.width.rounded() && canvas.height == canvas.height.rounded())
            #expect(frame.size == source)
            #expect(CGRect(origin: .zero, size: canvas).contains(frame))
            #expect(abs(frame.midX - canvas.width / 2) <= 0.5 && abs(frame.midY - canvas.height / 2) <= 0.5)
            #expect(min(frame.minX, frame.minY) >= padding.rounded(.down))

            let padded = CGSize(width: source.width + 2 * padding, height: source.height + 2 * padding)
            if let target = ratio.ratio {
                let error = min(abs(canvas.width - canvas.height * target), abs(canvas.height - canvas.width / target))
                #expect(error <= 2, "\(canvas)")
                // Only one side grows.
                #expect(canvas.width - padded.width < 2 || canvas.height - padded.height < 2)
            } else {
                #expect(canvas.width - padded.width < 2 && canvas.height - padded.height < 2)
            }
        }
    }

    @Test("Aspect ratio and padding are ignored without a background")
    func canvasLayoutDisabled() {
        let source = CGSize(width: 801, height: 601)
        let layout = FrameCompositor.canvasLayout(
            sourceSize: source, backgroundStyle: BackgroundStyle(enabled: false, aspectRatio: .vertical9x16), outputScale: 2
        )
        #expect(layout.canvasSize == source)
        #expect(layout.frameRect == CGRect(origin: .zero, size: source))
    }

    @Test("Output scale applies to the padding", arguments: [1.0, 2.0])
    func canvasLayoutScale(scale: CGFloat) {
        let layout = FrameCompositor.canvasLayout(
            sourceSize: CGSize(width: 200, height: 100), backgroundStyle: BackgroundStyle(enabled: true, padding: 20),
            outputScale: scale
        )
        #expect(layout.canvasSize == CGSize(width: 200 + 40 * scale, height: 100 + 40 * scale))
        #expect(layout.frameRect.origin == CGPoint(x: 20 * scale, y: 20 * scale))
    }

    @Test("The frame is drawn exactly where the layout puts it", arguments: VideoAspectRatio.allCases)
    func frameDrawnAtLayout(ratio: VideoAspectRatio) {
        let source = CGSize(width: 200, height: 125)
        let style = BackgroundStyle(
            enabled: true, solidColor: .white, padding: 10, cornerRadius: 0, shadowEnabled: false, aspectRatio: ratio
        )
        let (canvas, frame) = FrameCompositor.canvasLayout(sourceSize: source, backgroundStyle: style, outputScale: 1)
        let result = FrameCompositor(sourceSize: source, backgroundStyle: style, outputScale: 1).compose(
            frame: makeTestImage(width: 200, height: 125), zoomTransform: .identity, cursorPosition: nil, cursorImage: nil
        )
        #expect(result.extent == CGRect(origin: .zero, size: canvas))
        let (width, height) = (Int(canvas.width), Int(canvas.height))
        let bytes = renderedBytes(result, width: width, height: height)
        var mismatches = 0
        for row in 0..<height { for x in 0..<width {
            let inside = frame.contains(CGPoint(x: Double(x) + 0.5, y: Double(height - row) - 0.5))
            if (bytes[(row * width + x) * 4 + 1] < 128) != inside { mismatches += 1 }
        } }
        #expect(mismatches == 0)
    }

    // MARK: - Shadow

    @Test("The shadow fades out smoothly from the frame's edge", arguments: [0.0, 12.0])
    func shadowFadesOut(cornerRadius: Double) {
        let source = CGSize(width: 300, height: 200)
        let style = BackgroundStyle(
            enabled: true, solidColor: .white, padding: 80, cornerRadius: cornerRadius,
            shadowEnabled: true, shadowRadius: 15, shadowOpacity: 0.5
        )
        let (canvas, frame) = FrameCompositor.canvasLayout(sourceSize: source, backgroundStyle: style, outputScale: 1)
        let result = FrameCompositor(sourceSize: source, backgroundStyle: style, outputScale: 1).compose(
            frame: makeTestImage(width: 300, height: 200), zoomTransform: .identity, cursorPosition: nil, cursorImage: nil
        )
        let (width, height) = (Int(canvas.width), Int(canvas.height))
        let bytes = renderedBytes(result, width: width, height: height)
        func brightness(_ x: Int, _ row: Int) -> Int { Int(bytes[(row * width + x) * 4 + 1]) }

        let (midX, midRow) = (width / 2, height / 2)
        let sides: [(name: String, values: [Int])] = [
            ("left", (0..<Int(frame.minX)).reversed().map { brightness($0, midRow) }),
            ("right", (Int(frame.maxX)..<width).map { brightness($0, midRow) }),
            ("top", (0..<Int(frame.minY)).reversed().map { brightness(midX, $0) }),
            ("bottom", (Int(frame.maxY)..<height).map { brightness(midX, $0) }),
        ]
        for (name, values) in sides {
            let steps = zip(values, values.dropFirst()).map { $1 - $0 }
            #expect(values[0] < 235, "\(name) has no shadow: \(values)")
            #expect(steps.allSatisfy { $0 >= -1 }, "\(name) is not monotonic: \(values)")
            #expect(steps.allSatisfy { $0 <= 12 }, "\(name) has a hard edge: \(values)")
            #expect(values.last! >= 254, "\(name) does not fade out: \(values)")
        }
        // Shifted down, so there is more of it below the frame than above.
        #expect(sides[3].values[10] < sides[2].values[10])
    }
}
