import AppKit
import CapsoTestSupport
import CoreGraphics
import Testing
@testable import SharedKit

@Suite("ScreenshotTimestampRenderer")
struct ScreenshotTimestampRendererTests {
    @Test("Renderer keeps image size and changes pixels when enabled")
    func rendererKeepsImageSizeAndChangesPixelsWhenEnabled() throws {
        let image = try makeSolidImage(width: 320, height: 180, rgba: .white)
        let date = Date(timeIntervalSince1970: 1_705_348_800)
        let options = ScreenshotTimestampOptions(
            isEnabled: true,
            position: .bottomRight,
            format: .dateTime,
            colorHex: "#000000",
            fontSize: 20
        )

        let rendered = try #require(ScreenshotTimestampRenderer.render(image: image, date: date, options: options))

        #expect(rendered.width == image.width)
        #expect(rendered.height == image.height)
        #expect(maxChannelDifference(rendered, image) > 0)
    }

    @Test("Renderer returns original image when disabled")
    func rendererReturnsOriginalWhenDisabled() throws {
        let image = try makeSolidImage(width: 64, height: 64, red: 0.2, green: 0.4, blue: 0.8)
        let options = ScreenshotTimestampOptions(isEnabled: false)

        let rendered = ScreenshotTimestampRenderer.render(image: image, date: Date(), options: options)

        #expect(rendered === image)
    }

    @Test("Renderer matches full-canvas reference across all 8 positions and 4 formats while preserving exterior pixels")
    func rendererMatchesFullCanvasReferenceAcrossPositionsAndFormats() throws {
        let image = try makeBGRADiagonalGradientImage(width: 640, height: 360)
        let date = Date(timeIntervalSince1970: 1_705_348_800)

        for position in ScreenshotTimestampPosition.allCases {
            let options = ScreenshotTimestampOptions(
                isEnabled: true,
                position: position,
                format: .dateTime,
                colorHex: "#FFFFFF",
                fontSize: 20
            )
            let reference = try #require(renderFullCanvasReference(image: image, date: date, options: options))
            let actual = try #require(ScreenshotTimestampRenderer.render(image: image, date: date, options: options))
            #expect(actual.width == reference.width)
            #expect(actual.height == reference.height)

            #expect(maxChannelDifference(actual, image) > 0, "Position \(position) produced no visible timestamp")
            let maxDiff = maxChannelDifference(reference, actual)
            #expect(maxDiff <= 2, "Position \(position) max channel diff \(maxDiff) exceeded tolerance")

            // Center pixel (320, 180) is far outside every edge/corner timestamp badge and must remain untouched.
            #expect(samplePixel(actual, x: 320, y: 180) == samplePixel(image, x: 320, y: 180), "Position \(position) altered exterior center pixel")
        }

        for format in ScreenshotTimestampFormat.allCases {
            let options = ScreenshotTimestampOptions(
                isEnabled: true,
                position: .bottomRight,
                format: format,
                colorHex: "#FFD700",
                fontSize: 24
            )
            let reference = try #require(renderFullCanvasReference(image: image, date: date, options: options))
            let actual = try #require(ScreenshotTimestampRenderer.render(image: image, date: date, options: options))
            #expect(actual.width == reference.width)
            #expect(actual.height == reference.height)

            let maxDiff = maxChannelDifference(reference, actual)
            #expect(maxDiff <= 3, "Format \(format) max channel diff \(maxDiff) exceeded tolerance")

            // Top-left exterior pixel (16, 16) must be byte-identical to source for bottomRight timestamp.
            #expect(samplePixel(actual, x: 16, y: 16) == samplePixel(image, x: 16, y: 16), "Format \(format) altered exterior top-left pixel")
        }
    }

    @Test("Renderer recovers via bitmap fallback when fast-path construction fails")
    func rendererRecoversViaFallbackOnFastPathFailure() throws {
        let image = try makeBGRADiagonalGradientImage(width: 480, height: 270)
        let date = Date(timeIntervalSince1970: 1_705_348_800)
        let options = ScreenshotTimestampOptions(
            isEnabled: true,
            position: .topLeft,
            format: .iso8601,
            colorHex: "#FFFFFF",
            fontSize: 18
        )
        let expected = try #require(ScreenshotTimestampRenderer.render(image: image, date: date, options: options))

        for stage in [
            ScreenshotTimestampRenderer.FastRenderStage.context,
            .provider,
            .finalImage,
        ] {
            let recovered = try #require(
                ScreenshotTimestampRenderer.render(
                    image: image,
                    date: date,
                    options: options,
                    failFastStage: stage
                )
            )
            #expect(recovered.width == image.width)
            #expect(recovered.height == image.height)

            let maxDiff = maxChannelDifference(expected, recovered)
            #expect(maxDiff <= 1, "Fallback for stage \(stage) diverged by \(maxDiff)")
        }
    }
}

private let testSRGBColorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()

private func makeBGRADiagonalGradientImage(width: Int, height: Int) throws -> CGImage {
    let context = try makeBitmapContext(
        width: width,
        height: height,
        colorSpace: testSRGBColorSpace,
        bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
    )
    let grad = try #require(CGGradient(
        colorsSpace: testSRGBColorSpace,
        colors: [
            CGColor(colorSpace: testSRGBColorSpace, components: [0.12, 0.25, 0.55, 1.0])!,
            CGColor(colorSpace: testSRGBColorSpace, components: [0.88, 0.48, 0.22, 1.0])!,
        ] as CFArray,
        locations: nil
    ))
    context.drawLinearGradient(grad, start: .zero, end: CGPoint(x: width, y: height), options: [])
    return try #require(context.makeImage())
}

/// Independent full-canvas reference renderer drawing text directly onto a full bitmap CGContext.
private func renderFullCanvasReference(
    image: CGImage,
    date: Date,
    options: ScreenshotTimestampOptions
) -> CGImage? {
    guard options.isEnabled else { return image }
    let width = image.width
    let height = image.height
    guard width > 0, height > 0 else { return nil }

    let colorSpace = (image.colorSpace?.model == .rgb ? image.colorSpace : nil) ?? CGColorSpaceCreateDeviceRGB()
    guard let context = CGContext(
        data: nil,
        width: width,
        height: height,
        bitsPerComponent: 8,
        bytesPerRow: width * 4,
        space: colorSpace,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ) else { return nil }

    let canvas = CGRect(x: 0, y: 0, width: width, height: height)
    context.draw(image, in: canvas)

    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
    defer { NSGraphicsContext.restoreGraphicsState() }

    let fontSize = CGFloat(options.fontSize)
    let font = NSFont.safeMonospacedDigitSystemFont(ofSize: fontSize, weight: .medium)
    let shadow = NSShadow()
    shadow.shadowColor = NSColor.black.withAlphaComponent(0.65)
    shadow.shadowBlurRadius = max(2, fontSize * 0.16)
    shadow.shadowOffset = CGSize(width: 0, height: -1)

    let hex = options.colorHex.hasPrefix("#") ? String(options.colorHex.dropFirst()) : options.colorHex
    let rgb = UInt32(hex, radix: 16) ?? 0xFFFFFF
    let fgColor = NSColor(
        srgbRed: CGFloat((rgb >> 16) & 0xFF) / 255,
        green: CGFloat((rgb >> 8) & 0xFF) / 255,
        blue: CGFloat(rgb & 0xFF) / 255,
        alpha: 0.96
    )

    let attributed = NSAttributedString(
        string: options.format.string(from: date),
        attributes: [.font: font, .foregroundColor: fgColor, .shadow: shadow]
    )
    let textSize = attributed.size()
    let margin = max(8, fontSize)
    let x: CGFloat
    let y: CGFloat
    switch options.position {
    case .topLeft:
        x = margin; y = canvas.height - margin - textSize.height
    case .top:
        x = (canvas.width - textSize.width) / 2; y = canvas.height - margin - textSize.height
    case .topRight:
        x = canvas.width - margin - textSize.width; y = canvas.height - margin - textSize.height
    case .right:
        x = canvas.width - margin - textSize.width; y = (canvas.height - textSize.height) / 2
    case .bottomRight:
        x = canvas.width - margin - textSize.width; y = margin
    case .bottom:
        x = (canvas.width - textSize.width) / 2; y = margin
    case .bottomLeft:
        x = margin; y = margin
    case .left:
        x = margin; y = (canvas.height - textSize.height) / 2
    }
    let rect = CGRect(
        x: max(margin, min(canvas.width - margin - textSize.width, x)),
        y: max(margin, min(canvas.height - margin - textSize.height, y)),
        width: textSize.width,
        height: textSize.height
    )
    attributed.draw(in: rect)
    return context.makeImage()
}
