import CoreGraphics
import CoreVideo
import Testing
@testable import CaptureKit

@Suite("CaptureMagnifier")
struct CaptureMagnifierTests {
    @Test("Formats and toggles")
    func formats() {
        let sample = MagnifierPixelSample(r: 30, g: 41, b: 59)
        #expect(sample.formatted(as: .hex) == "#1E293B")
        #expect(sample.formatted(as: .rgb) == "rgb(30, 41, 59)")
        #expect(MagnifierPixelSample(r: 0, g: 5, b: 255).formatted(as: .hex) == "#0005FF")
        #expect(MagnifierColorFormat.hex.toggled == .rgb)
        #expect(MagnifierColorFormat.rgb.toggled == .hex)
    }

    @Test("Luminance picks the contrasting outline")
    func luminance() {
        let black = MagnifierPixelSample(r: 0, g: 0, b: 0)
        let white = MagnifierPixelSample(r: 255, g: 255, b: 255)
        #expect(black.relativeLuminance == 0)
        #expect(abs(white.relativeLuminance - 1) < 0.0001)
        #expect(black.isDark)
        #expect(!white.isDark)
        #expect(MagnifierPixelSample(r: 0, g: 0, b: 255).isDark)
        #expect(!MagnifierPixelSample(r: 0, g: 255, b: 0).isDark)
    }

    @Test("Maps view points to top-left pixels", arguments: [1, 2, 3])
    func pixelMapping(scale: Int) throws {
        let bounds = CGRect(x: 0, y: 0, width: 800, height: 600)
        let size = CGSize(width: 800 * scale, height: 600 * scale)
        func pixel(_ x: CGFloat, _ y: CGFloat) throws -> [Int] {
            let result = try #require(CaptureMagnifier.pixelCoordinate(
                viewPoint: CGPoint(x: x, y: y), viewBounds: bounds, imageSize: size
            ))
            return [result.x, result.y]
        }
        #expect(try pixel(0, 600) == [0, 0])
        #expect(try pixel(100, 590) == [100 * scale, 10 * scale])
        #expect(try pixel(800, 0) == [800 * scale - 1, 600 * scale - 1])
        #expect(try pixel(-50, 900) == [0, 0])
        #expect(try pixel(5000, -5000) == [800 * scale - 1, 600 * scale - 1])
    }

    @Test("Honors a bounds origin and rejects unusable input")
    func pixelMappingEdgeCases() throws {
        let shifted = try #require(CaptureMagnifier.pixelCoordinate(
            viewPoint: CGPoint(x: 110, y: 290),
            viewBounds: CGRect(x: 100, y: 200, width: 100, height: 100),
            imageSize: CGSize(width: 200, height: 200)
        ))
        #expect(shifted.x == 20)
        #expect(shifted.y == 20)

        let bounds = CGRect(x: 0, y: 0, width: 10, height: 10)
        #expect(CaptureMagnifier.pixelCoordinate(viewPoint: .zero, viewBounds: .zero, imageSize: bounds.size) == nil)
        #expect(CaptureMagnifier.pixelCoordinate(viewPoint: .zero, viewBounds: bounds, imageSize: .zero) == nil)
        #expect(CaptureMagnifier.pixelCoordinate(
            viewPoint: CGPoint(x: CGFloat.infinity, y: 0), viewBounds: bounds, imageSize: bounds.size
        ) == nil)
    }

    @Test("Samples the addressed pixel, counting rows from the top")
    func sampling() throws {
        // Top row: red, green. Bottom row: blue, #1E293B.
        let image = try makeImage(width: 2, height: 2, pixels: [
            255, 0, 0, 255, 0, 255, 0, 255,
            0, 0, 255, 255, 30, 41, 59, 255,
        ])
        func hex(_ x: Int, _ y: Int) -> String? {
            CaptureMagnifier.samplePixel(in: image, x: x, y: y)?.formatted(as: .hex)
        }
        #expect(hex(0, 0) == "#FF0000")
        #expect(hex(1, 0) == "#00FF00")
        #expect(hex(0, 1) == "#0000FF")
        #expect(hex(1, 1) == "#1E293B")
        #expect(hex(2, 0) == nil)
        #expect(hex(0, -1) == nil)
    }

    @Test("Undoes premultiplied alpha")
    func premultipliedAlpha() throws {
        let image = try makeImage(width: 2, height: 1, pixels: [100, 50, 0, 128, 0, 0, 0, 0])
        let half = try #require(CaptureMagnifier.samplePixel(in: image, x: 0, y: 0))
        #expect(abs(half.r - 199) <= 1)
        #expect(abs(half.g - 100) <= 1)
        #expect(half.b == 0)
        #expect(CaptureMagnifier.samplePixel(in: image, x: 1, y: 0) == MagnifierPixelSample(r: 0, g: 0, b: 0))
    }

    @Test("Converts wide-gamut pixels to sRGB")
    func colorConversion() throws {
        // An sRGB color expressed in Display P3.
        let sRGB = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let source = try #require(CGColor(
            colorSpace: sRGB,
            components: [200 / 255, 60 / 255, 40 / 255, 1]
        ))
        let p3 = try #require(CGColorSpace(name: CGColorSpace.displayP3))
        let components = try #require(source.converted(to: p3, intent: .defaultIntent, options: nil)?.components)
        let bytes = components.map { UInt8(($0 * 255).rounded()) }
        #expect(bytes[0] != 200)

        let image = try makeImage(width: 1, height: 1, pixels: bytes, colorSpace: p3)
        let sample = try #require(CaptureMagnifier.samplePixel(in: image, x: 0, y: 0))
        #expect(abs(sample.r - 200) <= 2)
        #expect(abs(sample.g - 60) <= 2)
        #expect(abs(sample.b - 40) <= 2)
    }

    @Test("Keeps the center pixel in the center cell at every edge")
    func cropKeepsCenter() {
        let size = CGSize(width: 100, height: 80)
        for (x, y) in [(50, 40), (0, 0), (99, 0), (0, 79), (99, 79), (3, 40)] {
            let region = CaptureMagnifier.cropRegion(centerX: x, centerY: y, gridSize: 13, imageSize: size)
            let offset = CaptureMagnifier.cropOffset(of: region, centerX: x, centerY: y, gridSize: 13)
            #expect(CGRect(origin: .zero, size: size).contains(region))
            #expect(CGFloat(x) - region.minX + offset.x == 6)
            #expect(CGFloat(y) - region.minY + offset.y == 6)
        }
        #expect(CaptureMagnifier.cropRegion(centerX: 50, centerY: 40, gridSize: 13, imageSize: size)
            == CGRect(x: 44, y: 34, width: 13, height: 13))
        #expect(CaptureMagnifier.cropRegion(centerX: 0, centerY: 79, gridSize: 13, imageSize: size)
            == CGRect(x: 0, y: 73, width: 7, height: 7))
    }

    @Test("Loupe flips at the right and bottom edges")
    func loupePlacement() {
        let bounds = CGRect(x: 0, y: 0, width: 800, height: 600)
        func frame(_ x: CGFloat, _ y: CGFloat) -> CGRect {
            CaptureMagnifier.loupeFrame(
                around: CGPoint(x: x, y: y), in: bounds,
                size: CGSize(width: 144, height: 200), offset: CGPoint(x: 20, y: 20), margin: 8
            )
        }
        #expect(frame(300, 400).origin == CGPoint(x: 320, y: 180))
        #expect(frame(780, 400).origin == CGPoint(x: 616, y: 180))
        #expect(frame(300, 50).origin == CGPoint(x: 320, y: 70))
        #expect(frame(780, 50).origin == CGPoint(x: 616, y: 70))

        let safeBounds = bounds.insetBy(dx: 8, dy: 8)
        for x in stride(from: CGFloat(-20), through: 820, by: 20) {
            for y in stride(from: CGFloat(-20), through: 620, by: 20) {
                #expect(safeBounds.contains(frame(x, y)))
            }
        }
    }

    @Test("Preferred sides keep the loupe outside a drag in every quadrant")
    func loupeStaysOutsideDrag() {
        let bounds = CGRect(x: 0, y: 0, width: 1200, height: 900)
        let start = CGPoint(x: 600, y: 450)
        for dx in [CGFloat(150), -150] {
            for dy in [CGFloat(100), -100] {
                let end = CGPoint(x: start.x + dx, y: start.y + dy)
                let frame = CaptureMagnifier.loupeFrame(
                    around: end, in: bounds, size: CGSize(width: 144, height: 180),
                    offset: CGPoint(x: 20, y: 20), margin: 8, preferLeft: dx < 0, preferAbove: dy > 0
                )
                let selection = CGRect(
                    x: min(start.x, end.x), y: min(start.y, end.y), width: 150, height: 100
                )
                #expect(!frame.intersects(selection))
                #expect(dx < 0 ? frame.maxX == end.x - 20 : frame.minX == end.x + 20)
                #expect(dy > 0 ? frame.minY == end.y + 20 : frame.maxY == end.y - 20)
            }
        }
    }

    @Test("Preferred sides flip back at the left and top edges")
    func preferredSidesFlipBack() {
        let frame = CaptureMagnifier.loupeFrame(
            around: CGPoint(x: 30, y: 880), in: CGRect(x: 0, y: 0, width: 1200, height: 900),
            size: CGSize(width: 144, height: 180), offset: CGPoint(x: 20, y: 20), margin: 8,
            preferLeft: true, preferAbove: true
        )
        #expect(frame.origin == CGPoint(x: 50, y: 680))
    }

    private func makeImage(
        width: Int,
        height: Int,
        pixels: [UInt8],
        colorSpace: CGColorSpace? = CGColorSpace(name: CGColorSpace.sRGB)
    ) throws -> CGImage {
        let data = try #require(CFDataCreate(nil, pixels, pixels.count))
        let provider = try #require(CGDataProvider(data: data))
        let space = try #require(colorSpace)
        return try #require(CGImage(
            width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
            space: space,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
            provider: provider, decode: nil,
            shouldInterpolate: false, intent: .defaultIntent
        ))
    }

    @Test("CaptureMagnifierSampler matches CaptureMagnifier.samplePixel across sRGB, premultiplied alpha, and Display P3")
    func sessionSamplerParity() throws {
        // 1. sRGB + premultiplied alpha
        let srgbImage = try makeImage(width: 2, height: 2, pixels: [
            255, 0, 0, 255, 100, 50, 0, 128,
            0, 0, 0, 0, 30, 41, 59, 255,
        ])
        let srgbSampler = CaptureMagnifierSampler(image: srgbImage)
        for y in 0..<2 {
            for x in 0..<2 {
                #expect(srgbSampler.samplePixel(x: x, y: y) == CaptureMagnifier.samplePixel(in: srgbImage, x: x, y: y))
            }
        }
        #expect(srgbSampler.samplePixel(x: -1, y: 0) == nil)
        #expect(srgbSampler.samplePixel(x: 2, y: 0) == nil)

        // 2. Display P3 wide-gamut sweep (64 colors) matches CoreGraphics conversion within ±1 LSB
        let p3 = try #require(CGColorSpace(name: CGColorSpace.displayP3))
        var p3Pixels: [UInt8] = []
        p3Pixels.reserveCapacity(64 * 4)
        let steps: [UInt8] = [0, 85, 170, 255]
        for r in steps {
            for g in steps {
                for b in steps {
                    p3Pixels.append(contentsOf: [r, g, b, 255])
                }
            }
        }
        let p3Image = try makeImage(width: 8, height: 8, pixels: p3Pixels, colorSpace: p3)
        let p3Sampler = CaptureMagnifierSampler(image: p3Image)
        for y in 0..<8 {
            for x in 0..<8 {
                let expected = try #require(CaptureMagnifier.samplePixel(in: p3Image, x: x, y: y))
                let actual = try #require(p3Sampler.samplePixel(x: x, y: y))
                #expect(abs(actual.r - expected.r) <= 1)
                #expect(abs(actual.g - expected.g) <= 1)
                #expect(abs(actual.b - expected.b) <= 1)
            }
        }

        // 3. Direct CVPixelBuffer (32BGRA) sampling
        var pb: CVPixelBuffer?
        let status = CVPixelBufferCreate(kCFAllocatorDefault, 2, 1, kCVPixelFormatType_32BGRA, nil, &pb)
        #expect(status == kCVReturnSuccess)
        let buffer = try #require(pb)
        CVPixelBufferLockBaseAddress(buffer, [])
        let base = try #require(CVPixelBufferGetBaseAddress(buffer)).assumingMemoryBound(to: UInt8.self)
        // Pixel 0: #1E293B -> B=59, G=41, R=30, A=255
        base[0] = 59; base[1] = 41; base[2] = 30; base[3] = 255
        // Pixel 1: premultiplied half-alpha (R=100, G=50, B=0, A=128)
        base[4] = 0; base[5] = 50; base[6] = 100; base[7] = 128
        CVPixelBufferUnlockBaseAddress(buffer, [])

        let pbSampler = try #require(CaptureMagnifierSampler(pixelBuffer: buffer))
        #expect(pbSampler.samplePixel(x: 0, y: 0)?.formatted(as: .hex) == "#1E293B")
        let half = try #require(pbSampler.sample(x: 1, y: 0))
        #expect(abs(half.r - 199) <= 1)
        #expect(abs(half.g - 100) <= 1)
        #expect(half.b == 0)

        // 4. Out-of-range premultiplied alpha pixel (c > alpha) in Display P3 clamps safely without crashing
        let overRangeP3 = try makeImage(width: 1, height: 1, pixels: [255, 200, 180, 64], colorSpace: p3)
        let overRangeSampler = CaptureMagnifierSampler(image: overRangeP3)
        let clamped = try #require(overRangeSampler.samplePixel(x: 0, y: 0))
        #expect((0...255).contains(clamped.r))
        #expect((0...255).contains(clamped.g))
        #expect((0...255).contains(clamped.b))
    }

    @Test("CaptureMagnifierSampler converts CVPixelBuffer with AdobeRGB or unnamed calibrated profile via fallback sRGB CGContext")
    func pixelBufferNonSRGBColorSpaceFallback() throws {
        // Test 1: AdobeRGB 1998 (named, non-sRGB, non-P3)
        // Test 2: Unnamed calibrated RGB with wide primaries / gamma != sRGB (name == nil)
        let adobeRGB = try #require(CGColorSpace(name: CGColorSpace.adobeRGB1998))
        let whitePoint: [CGFloat] = [0.9505, 1.0, 1.0890]
        let gamma: [CGFloat] = [1.8, 1.8, 1.8]
        let matrix: [CGFloat] = [
            0.60974, 0.31111, 0.01947,
            0.20528, 0.62567, 0.06087,
            0.14919, 0.06322, 0.74457,
        ]
        let unnamedCalibrated = try #require(CGColorSpace(
            calibratedRGBWhitePoint: whitePoint,
            blackPoint: nil,
            gamma: gamma,
            matrix: matrix
        ))
        #expect(unnamedCalibrated.name == nil)

        for space in [adobeRGB, unnamedCalibrated] {
            var pb: CVPixelBuffer?
            #expect(CVPixelBufferCreate(kCFAllocatorDefault, 1, 1, kCVPixelFormatType_32BGRA, nil, &pb) == kCVReturnSuccess)
            let buffer = try #require(pb)
            CVPixelBufferLockBaseAddress(buffer, [])
            let base = try #require(CVPixelBufferGetBaseAddress(buffer)).assumingMemoryBound(to: UInt8.self)
            // BGRA raw bytes: B=40, G=160, R=180, A=255
            base[0] = 40; base[1] = 160; base[2] = 180; base[3] = 255
            CVPixelBufferUnlockBaseAddress(buffer, [])

            // Reference 1x1 BGRA CGImage in the same color space sampled via CoreGraphics
            let refBytes: [UInt8] = [40, 160, 180, 255]
            let refData = try #require(CFDataCreate(nil, refBytes, 4))
            let refProvider = try #require(CGDataProvider(data: refData))
            let refImage = try #require(CGImage(
                width: 1, height: 1, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: 4,
                space: space,
                bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue),
                provider: refProvider, decode: nil, shouldInterpolate: false, intent: .defaultIntent
            ))
            let expected = try #require(CaptureMagnifier.samplePixel(in: refImage, x: 0, y: 0))
            // Sanity check that the color space actually transforms the raw bytes
            #expect(expected != MagnifierPixelSample(r: 180, g: 160, b: 40))

            let sampler = try #require(CaptureMagnifierSampler(pixelBuffer: buffer, colorSpace: space))
            let actual = try #require(sampler.samplePixel(x: 0, y: 0))
            #expect(actual == expected)
        }
    }

    @Test("CaptureMagnifierSampler returns (0,0,0) for transparent pixels in all 4 straight-alpha layouts")
    func straightAlphaZeroAlphaReturnsBlack() throws {
        let sRGB = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let layouts: [(name: String, bitmapInfo: UInt32, transparentBytes: [UInt8], opaqueBytes: [UInt8])] = [
            // RGBA straight (.last, big-endian): [R, G, B, A]
            ("RGBA", CGImageAlphaInfo.last.rawValue | CGBitmapInfo.byteOrder32Big.rawValue,
             [200, 150, 100, 0], [200, 150, 100, 255]),
            // BGRA straight (.first, little-endian): [B, G, R, A]
            ("BGRA", CGImageAlphaInfo.first.rawValue | CGBitmapInfo.byteOrder32Little.rawValue,
             [100, 150, 200, 0], [100, 150, 200, 255]),
            // ARGB straight (.first, big-endian): [A, R, G, B]
            ("ARGB", CGImageAlphaInfo.first.rawValue | CGBitmapInfo.byteOrder32Big.rawValue,
             [0, 200, 150, 100], [255, 200, 150, 100]),
            // ABGR straight (.last, little-endian): [A, B, G, R]
            ("ABGR", CGImageAlphaInfo.last.rawValue | CGBitmapInfo.byteOrder32Little.rawValue,
             [0, 100, 150, 200], [255, 100, 150, 200]),
        ]

        for layout in layouts {
            let pixels = layout.transparentBytes + layout.opaqueBytes
            let data = try #require(CFDataCreate(nil, pixels, pixels.count))
            let provider = try #require(CGDataProvider(data: data))
            let image = try #require(CGImage(
                width: 2, height: 1, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: 8,
                space: sRGB,
                bitmapInfo: CGBitmapInfo(rawValue: layout.bitmapInfo),
                provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent
            ))

            let sampler = CaptureMagnifierSampler(image: image)
            let transparentSample = try #require(sampler.samplePixel(x: 0, y: 0))
            let fallbackTransparent = try #require(CaptureMagnifier.samplePixel(in: image, x: 0, y: 0))
            #expect(transparentSample == MagnifierPixelSample(r: 0, g: 0, b: 0), "\(layout.name) alpha==0 must return black")
            #expect(transparentSample == fallbackTransparent, "\(layout.name) must match CGContext fallback")

            let opaqueSample = try #require(sampler.samplePixel(x: 1, y: 0))
            #expect(opaqueSample == MagnifierPixelSample(r: 200, g: 150, b: 100), "\(layout.name) opaque pixel")
        }
    }
}
