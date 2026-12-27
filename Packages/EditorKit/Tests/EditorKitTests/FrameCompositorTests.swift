// Packages/EditorKit/Tests/EditorKitTests/FrameCompositorTests.swift

import Testing
import Foundation
import CoreImage
import CoreGraphics
@testable import EditorKit

@Suite("FrameCompositor")
struct FrameCompositorTests {
    @Test("While the player seeks, effects already follow the first retained instant")
    func cutPreview() {
        let cuts = [TrimRegion(startTime: 0, endTime: 1), TrimRegion(startTime: 2.06, endTime: 4),
                    TrimRegion(startTime: 3, endTime: 5.1), TrimRegion(startTime: 5.1, endTime: 6)]
        let mask = RecordingEffectSegment(startTime: 3, endTime: 7, payload: .blur(.init()))
        #expect(TrimRegion.playbackTime(0, skipping: cuts) == 1)
        #expect(TrimRegion.playbackTime(2.05, skipping: cuts) == 2.05)
        for clock in [2.06, 2.067, 4.0, 5.999, 6.0] {
            let time = TrimRegion.playbackTime(clock, skipping: cuts)
            #expect(time == 6)
            #expect([mask].blurChanges(from: 2.05, to: time))
        }
        #expect(TrimRegion.playbackTime(7.1, skipping: cuts) == 7.1)
    }

    @Test("Held frames update when the active mask changes, including on a backwards seek")
    func maskTransitions() {
        let masks = [
            RecordingEffectSegment(startTime: 3, endTime: 5, payload: .blur(.init())),
            RecordingEffectSegment(startTime: 5, endTime: 8, payload: .blur(.init(radius: 25)))
        ]
        #expect(masks.blurChanges(from: 2.99, to: 3))
        #expect(!masks.blurChanges(from: 3, to: 4.99))
        #expect(masks.blurChanges(from: 4, to: 6))
        #expect(!masks.blurChanges(from: 6, to: 8))
        #expect(masks.blurChanges(from: 8, to: 8.01))
        #expect(masks.blurChanges(from: 9, to: 4))
    }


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

    @Test("Only fixed background layers persist across frames", arguments: [
        BackgroundColorType.solid, .gradient, .liquidGlass,
    ])
    func backgroundFollowsSource(_ type: BackgroundColorType) {
        var style = BackgroundStyle(enabled: true, padding: 24, cornerRadius: 10, shadowEnabled: true)
        style.colorType = type
        let size = CGSize(width: 160, height: 120)
        let renderer = FrameCompositor(sourceSize: size, backgroundStyle: style, outputScale: 1)
        func draw(_ color: CIColor) -> [UInt8] {
            let frame = makeTestImage(width: 160, height: 120, color: color)
            let result = renderer.compose(frame: frame, zoomTransform: .identity, cursorPosition: nil, cursorImage: nil)
            return renderedBytes(result, width: Int(renderer.outputSize.width), height: Int(renderer.outputSize.height))
        }
        let first = draw(.red)
        let second = draw(.blue)
        #expect(first != second)
        #expect((first.prefix(4) == second.prefix(4)) == (type != .liquidGlass))
        #expect(draw(.red) == first)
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

        // A pending seek can still show the old pixels after the effects clock jumped.
        let cut = TrimRegion(startTime: 2, endTime: 5)
        for clock in [2.0, 2.05, 2.08] {
            let seek = compositor.compose(
                frame: source, zoomTransform: .identity, cursorPosition: nil, cursorImage: nil,
                blurEffects: [effect], time: TrimRegion.playbackTime(clock, skipping: [cut]), sampleTime: clock
            )
            #expect(renderedBytes(seek, width: 120, height: 80) == renderedBytes(active, width: 120, height: 80))
        }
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
