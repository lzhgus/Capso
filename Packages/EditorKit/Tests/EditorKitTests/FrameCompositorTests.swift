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
}
