import Accelerate
import CoreGraphics
import CoreVideo
import Foundation

/// An 8-bit RGBA color value used by image and video test fixtures.
public struct TestRGBA: Equatable, Hashable, Sendable {
    public var r: UInt8
    public var g: UInt8
    public var b: UInt8
    public var a: UInt8

    public init(r: UInt8, g: UInt8, b: UInt8, a: UInt8 = 255) {
        self.r = r
        self.g = g
        self.b = b
        self.a = a
    }

    public init(red: CGFloat, green: CGFloat, blue: CGFloat, alpha: CGFloat = 1.0) {
        self.r = Self.clampByte(red)
        self.g = Self.clampByte(green)
        self.b = Self.clampByte(blue)
        self.a = Self.clampByte(alpha)
    }

    public var tuple: (r: UInt8, g: UInt8, b: UInt8, a: UInt8) {
        (r: r, g: g, b: b, a: a)
    }

    public var cgColor: CGColor {
        let space = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        return CGColor(
            colorSpace: space,
            components: [
                CGFloat(r) / 255.0,
                CGFloat(g) / 255.0,
                CGFloat(b) / 255.0,
                CGFloat(a) / 255.0,
            ]
        ) ?? CGColor(red: CGFloat(r) / 255.0, green: CGFloat(g) / 255.0, blue: CGFloat(b) / 255.0, alpha: CGFloat(a) / 255.0)
    }

    public static let black = TestRGBA(r: 0, g: 0, b: 0, a: 255)
    public static let white = TestRGBA(r: 255, g: 255, b: 255, a: 255)
    public static let red = TestRGBA(r: 255, g: 0, b: 0, a: 255)
    public static let green = TestRGBA(r: 0, g: 255, b: 0, a: 255)
    public static let blue = TestRGBA(r: 0, g: 0, b: 255, a: 255)
    public static let clear = TestRGBA(r: 0, g: 0, b: 0, a: 0)
    public static let gray = TestRGBA(r: 128, g: 128, b: 128, a: 255)

    private static func clampByte(_ value: CGFloat) -> UInt8 {
        let clamped = min(max(value, 0), 1)
        return UInt8((clamped * 255.0).rounded())
    }
}

/// Premultiplies RGB channels by alpha using rounded 8-bit integer arithmetic.
private func premultipliedRGBA(_ rgba: TestRGBA) -> (r: UInt8, g: UInt8, b: UInt8, a: UInt8) {
    if rgba.a == 255 {
        return (rgba.r, rgba.g, rgba.b, 255)
    }
    if rgba.a == 0 {
        return (0, 0, 0, 0)
    }
    let alphaInt = Int(rgba.a)
    return (
        UInt8((Int(rgba.r) * alphaInt + 127) / 255),
        UInt8((Int(rgba.g) * alphaInt + 127) / 255),
        UInt8((Int(rgba.b) * alphaInt + 127) / 255),
        rgba.a
    )
}

/// Default canonical sRGB color space for deterministic image fixtures.
private func defaultTestColorSpace() -> CGColorSpace {
    CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
}

/// Default 8-bit RGBA premultiplied big-endian bitmap info (`[R, G, B, A]` byte order).
public let defaultTestRGBABitmapInfo: UInt32 =
    CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue

// MARK: - Bitmap Context & Image Builders

/// Creates an 8-bit 4-channel bitmap `CGContext`.
public func makeBitmapContext(
    width: Int,
    height: Int,
    colorSpace: CGColorSpace? = nil,
    bitmapInfo: UInt32 = defaultTestRGBABitmapInfo
) throws -> CGContext {
    guard width > 0, height > 0 else {
        throw CapsoTestSupportError.invalidDimensions(width: width, height: height)
    }
    let resolvedSpace = colorSpace ?? defaultTestColorSpace()
    guard let context = CGContext(
        data: nil,
        width: width,
        height: height,
        bitsPerComponent: 8,
        bytesPerRow: width * 4,
        space: resolvedSpace,
        bitmapInfo: bitmapInfo
    ) else {
        throw CapsoTestSupportError.bitmapContextCreationFailed(width: width, height: height)
    }
    return context
}

/// Creates a solid-color `CGImage` from 8-bit RGBA channel values (`0...255`).
public func makeSolidImage(
    width: Int,
    height: Int,
    r: UInt8,
    g: UInt8,
    b: UInt8,
    a: UInt8 = 255,
    colorSpace: CGColorSpace? = nil
) throws -> CGImage {
    let resolvedSpace = colorSpace ?? defaultTestColorSpace()
    let context = try makeBitmapContext(width: width, height: height, colorSpace: resolvedSpace)
    guard let data = context.data else {
        throw CapsoTestSupportError.bitmapContextCreationFailed(width: width, height: height)
    }

    let premultiplied = premultipliedRGBA(TestRGBA(r: r, g: g, b: b, a: a))
    let pattern: [UInt8] = [premultiplied.r, premultiplied.g, premultiplied.b, premultiplied.a]
    let bytesPerRow = context.bytesPerRow
    for row in 0..<height {
        memset_pattern4(data + row * bytesPerRow, pattern, width * 4)
    }
    guard let image = context.makeImage() else {
        throw CapsoTestSupportError.imageCreationFailed
    }
    return image
}

/// Creates a solid-color `CGImage` from normalized `CGFloat` RGBA channel values (`0.0...1.0`).
public func makeSolidImage(
    width: Int,
    height: Int,
    red: CGFloat,
    green: CGFloat,
    blue: CGFloat,
    alpha: CGFloat = 1.0,
    colorSpace: CGColorSpace? = nil
) throws -> CGImage {
    let rgba = TestRGBA(red: red, green: green, blue: blue, alpha: alpha)
    return try makeSolidImage(
        width: width,
        height: height,
        r: rgba.r,
        g: rgba.g,
        b: rgba.b,
        a: rgba.a,
        colorSpace: colorSpace
    )
}

/// Creates a solid-color `CGImage` from a `TestRGBA` value.
public func makeSolidImage(
    width: Int,
    height: Int,
    rgba: TestRGBA,
    colorSpace: CGColorSpace? = nil
) throws -> CGImage {
    try makeSolidImage(
        width: width,
        height: height,
        r: rgba.r,
        g: rgba.g,
        b: rgba.b,
        a: rgba.a,
        colorSpace: colorSpace
    )
}

/// Creates a solid-color `CGImage` from an 8-bit `(r, g, b, a)` tuple.
public func makeSolidImage(
    width: Int,
    height: Int,
    rgba: (r: UInt8, g: UInt8, b: UInt8, a: UInt8),
    colorSpace: CGColorSpace? = nil
) throws -> CGImage {
    try makeSolidImage(
        width: width,
        height: height,
        r: rgba.r,
        g: rgba.g,
        b: rgba.b,
        a: rgba.a,
        colorSpace: colorSpace
    )
}

/// Creates a solid-color `CGImage` from a `CGColor`.
public func makeSolidImage(
    width: Int,
    height: Int,
    color: CGColor,
    colorSpace: CGColorSpace? = nil
) throws -> CGImage {
    let context = try makeBitmapContext(width: width, height: height, colorSpace: colorSpace)
    context.setBlendMode(.copy)
    context.setFillColor(color)
    context.fill(CGRect(x: 0, y: 0, width: width, height: height))
    guard let image = context.makeImage() else {
        throw CapsoTestSupportError.imageCreationFailed
    }
    return image
}

/// Creates a linear gradient `CGImage`.
///
/// When `horizontal` is `true` (default), the gradient runs left-to-right from `startColor` to `endColor`.
/// When `horizontal` is `false`, it runs top-to-bottom from `startColor` to `endColor`.
public func makeGradientImage(
    width: Int,
    height: Int,
    startColor: TestRGBA = TestRGBA(r: 25, g: 51, b: 128, a: 255),
    endColor: TestRGBA = TestRGBA(r: 230, g: 128, b: 51, a: 255),
    horizontal: Bool = true,
    colorSpace: CGColorSpace? = nil
) throws -> CGImage {
    let resolvedSpace = colorSpace ?? defaultTestColorSpace()
    let context = try makeBitmapContext(width: width, height: height, colorSpace: resolvedSpace)
    let c0 = CGColor(
        colorSpace: resolvedSpace,
        components: [
            CGFloat(startColor.r) / 255.0,
            CGFloat(startColor.g) / 255.0,
            CGFloat(startColor.b) / 255.0,
            CGFloat(startColor.a) / 255.0,
        ]
    ) ?? startColor.cgColor
    let c1 = CGColor(
        colorSpace: resolvedSpace,
        components: [
            CGFloat(endColor.r) / 255.0,
            CGFloat(endColor.g) / 255.0,
            CGFloat(endColor.b) / 255.0,
            CGFloat(endColor.a) / 255.0,
        ]
    ) ?? endColor.cgColor

    guard let gradient = CGGradient(
        colorsSpace: resolvedSpace,
        colors: [c0, c1] as CFArray,
        locations: [0.0, 1.0]
    ) else {
        throw CapsoTestSupportError.imageCreationFailed
    }

    // CGContext user space has origin at bottom-left, so top-to-bottom runs from y = height to y = 0.
    let startPoint = horizontal ? CGPoint(x: 0, y: 0) : CGPoint(x: 0, y: CGFloat(height))
    let endPoint = horizontal ? CGPoint(x: CGFloat(width), y: 0) : CGPoint(x: 0, y: 0)
    context.drawLinearGradient(gradient, start: startPoint, end: endPoint, options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])

    guard let image = context.makeImage() else {
        throw CapsoTestSupportError.imageCreationFailed
    }
    return image
}

/// Creates a checkerboard `CGImage` using top-left origin tile coordinates.
///
/// Tile `(0, 0)` at the top-left corner uses `light`; adjacent tiles alternate between `light` and `dark`.
public func makeCheckerboardImage(
    width: Int,
    height: Int,
    squareSize: Int = 16,
    light: TestRGBA = .white,
    dark: TestRGBA = .black,
    colorSpace: CGColorSpace? = nil
) throws -> CGImage {
    guard squareSize > 0 else {
        throw CapsoTestSupportError.invalidParameter("squareSize must be > 0, got \(squareSize)")
    }
    let context = try makeBitmapContext(width: width, height: height, colorSpace: colorSpace)
    guard let data = context.data else {
        throw CapsoTestSupportError.bitmapContextCreationFailed(width: width, height: height)
    }

    let bytes = data.assumingMemoryBound(to: UInt8.self)
    let bytesPerRow = context.bytesPerRow
    let lightBytes = premultipliedRGBA(light)
    let darkBytes = premultipliedRGBA(dark)

    for y in 0..<height {
        let tileY = y / squareSize
        let rowOffset = y * bytesPerRow
        for x in 0..<width {
            let tileX = x / squareSize
            let px = ((tileX + tileY) & 1) == 0 ? lightBytes : darkBytes
            let offset = rowOffset + x * 4
            bytes[offset] = px.r
            bytes[offset + 1] = px.g
            bytes[offset + 2] = px.b
            bytes[offset + 3] = px.a
        }
    }

    guard let image = context.makeImage() else {
        throw CapsoTestSupportError.imageCreationFailed
    }
    return image
}

// MARK: - CVPixelBuffer Builders

/// Creates a `kCVPixelFormatType_32BGRA` `CVPixelBuffer` filled with `fill`.
///
/// Includes CGImage, CGBitmapContext, and IOSurface compatibility attributes so the buffer works
/// with `AVAssetWriter`, CoreImage, and Metal test pipelines.
public func makeBGRAPixelBuffer(
    width: Int,
    height: Int,
    fill: TestRGBA = .black
) throws -> CVPixelBuffer {
    guard width > 0, height > 0 else {
        throw CapsoTestSupportError.invalidDimensions(width: width, height: height)
    }

    let attributes: [CFString: Any] = [
        kCVPixelBufferCGImageCompatibilityKey: true,
        kCVPixelBufferCGBitmapContextCompatibilityKey: true,
        kCVPixelBufferMetalCompatibilityKey: true,
        kCVPixelBufferIOSurfacePropertiesKey: [:] as [CFString: Any],
    ]
    var pixelBuffer: CVPixelBuffer?
    let status = CVPixelBufferCreate(
        kCFAllocatorDefault,
        width,
        height,
        kCVPixelFormatType_32BGRA,
        attributes as CFDictionary,
        &pixelBuffer
    )
    guard status == kCVReturnSuccess, let pixelBuffer else {
        throw CapsoTestSupportError.pixelBufferCreationFailed(status: status)
    }

    let lockStatus = CVPixelBufferLockBaseAddress(pixelBuffer, [])
    guard lockStatus == kCVReturnSuccess else {
        throw CapsoTestSupportError.pixelBufferCreationFailed(status: lockStatus)
    }
    defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, []) }

    guard let baseAddress = CVPixelBufferGetBaseAddress(pixelBuffer) else {
        throw CapsoTestSupportError.pixelBufferCreationFailed(status: kCVReturnError)
    }
    let bytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer)
    let premultiplied = premultipliedRGBA(fill)
    let pattern: [UInt8] = [premultiplied.b, premultiplied.g, premultiplied.r, premultiplied.a]
    for row in 0..<height {
        memset_pattern4(baseAddress + row * bytesPerRow, pattern, width * 4)
    }
    return pixelBuffer
}

/// Creates a `kCVPixelFormatType_32BGRA` `CVPixelBuffer` filled with 8-bit RGBA values.
public func makeBGRAPixelBuffer(
    width: Int,
    height: Int,
    r: UInt8,
    g: UInt8,
    b: UInt8,
    a: UInt8 = 255
) throws -> CVPixelBuffer {
    try makeBGRAPixelBuffer(width: width, height: height, fill: TestRGBA(r: r, g: g, b: b, a: a))
}

/// Creates a `kCVPixelFormatType_32BGRA` `CVPixelBuffer` and invokes `draw` with a CoreGraphics context backed by it.
public func makeBGRAPixelBuffer(
    width: Int,
    height: Int,
    colorSpace: CGColorSpace? = nil,
    draw: (CGContext) throws -> Void
) throws -> CVPixelBuffer {
    let pixelBuffer = try makeBGRAPixelBuffer(width: width, height: height, fill: .clear)
    let lockStatus = CVPixelBufferLockBaseAddress(pixelBuffer, [])
    guard lockStatus == kCVReturnSuccess else {
        throw CapsoTestSupportError.pixelBufferCreationFailed(status: lockStatus)
    }
    defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, []) }

    guard let baseAddress = CVPixelBufferGetBaseAddress(pixelBuffer) else {
        throw CapsoTestSupportError.pixelBufferCreationFailed(status: kCVReturnError)
    }
    let bytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer)
    let bitmapInfo = CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
    guard let context = CGContext(
        data: baseAddress,
        width: width,
        height: height,
        bitsPerComponent: 8,
        bytesPerRow: bytesPerRow,
        space: colorSpace ?? defaultTestColorSpace(),
        bitmapInfo: bitmapInfo
    ) else {
        throw CapsoTestSupportError.bitmapContextCreationFailed(width: width, height: height)
    }
    try draw(context)
    return pixelBuffer
}

// MARK: - Pixel Sampling & Comparison

/// Samples a single pixel from `image` using **top-left origin** pixel coordinates:
/// `x` in `0..<image.width` (left to right) and `y` in `0..<image.height` (top to bottom).
///
/// For translucent pixels (`0 < a < 255`), RGB channels are un-premultiplied back to straight 8-bit values.
public func samplePixel(
    _ image: CGImage,
    x: Int,
    y: Int
) -> (r: UInt8, g: UInt8, b: UInt8, a: UInt8) {
    precondition(
        x >= 0 && x < image.width && y >= 0 && y < image.height,
        "Pixel coordinate (\(x), \(y)) out of bounds for \(image.width)x\(image.height) image"
    )

    let targetSpace: CGColorSpace
    if let cs = image.colorSpace, cs.model == .rgb {
        targetSpace = cs
    } else {
        targetSpace = defaultTestColorSpace()
    }

    guard let cropped = image.cropping(to: CGRect(x: x, y: y, width: 1, height: 1)) else {
        preconditionFailure("Failed to crop 1x1 pixel at (\(x), \(y)) from \(image.width)x\(image.height) CGImage")
    }

    var pixel = [UInt8](repeating: 0, count: 4)
    pixel.withUnsafeMutableBytes { buffer in
        guard let baseAddress = buffer.baseAddress,
              let context = CGContext(
                  data: baseAddress,
                  width: 1,
                  height: 1,
                  bitsPerComponent: 8,
                  bytesPerRow: 4,
                  space: targetSpace,
                  bitmapInfo: defaultTestRGBABitmapInfo
              )
        else {
            preconditionFailure("Failed to allocate 1x1 CGContext for samplePixel")
        }
        context.setBlendMode(.copy)
        context.draw(cropped, in: CGRect(x: 0, y: 0, width: 1, height: 1))
    }

    let alpha = pixel[3]
    if alpha == 255 || alpha == 0 {
        return (r: pixel[0], g: pixel[1], b: pixel[2], a: alpha)
    }
    let aInt = Int(alpha)
    let r = UInt8(min(255, (Int(pixel[0]) * 255 + aInt / 2) / aInt))
    let g = UInt8(min(255, (Int(pixel[1]) * 255 + aInt / 2) / aInt))
    let b = UInt8(min(255, (Int(pixel[2]) * 255 + aInt / 2) / aInt))
    return (r: r, g: g, b: b, a: alpha)
}

/// Samples the center pixel (`image.width / 2`, `image.height / 2`) of `image` using top-left coordinates.
public func sampleCenterRGBA(_ image: CGImage) -> (r: UInt8, g: UInt8, b: UInt8, a: UInt8) {
    samplePixel(image, x: image.width / 2, y: image.height / 2)
}

/// Computes the mean perceptual luma brightness (`0.299 * R + 0.587 * G + 0.114 * B`, in `0...255`)
/// within `rect` (specified in **top-left pixel coordinates**), or over the full image when `rect` is `nil`.
public func meanBrightness(_ image: CGImage, in rect: CGRect? = nil) -> Double {
    let imageBounds = CGRect(x: 0, y: 0, width: image.width, height: image.height)
    let region = (rect ?? imageBounds).intersection(imageBounds).integral
    let regionWidth = Int(region.width)
    let regionHeight = Int(region.height)
    guard regionWidth > 0, regionHeight > 0 else { return 0 }

    guard let cropped = image.cropping(to: region) else { return 0 }
    let pixels = renderCanonicalRGBA(cropped)
    let pixelCount = regionWidth * regionHeight
    guard pixels.count == pixelCount * 4, pixelCount > 0 else { return 0 }

    var lumaSum = 0.0
    var index = 0
    while index < pixels.count {
        let r = Double(pixels[index])
        let g = Double(pixels[index + 1])
        let b = Double(pixels[index + 2])
        lumaSum += 0.299 * r + 0.587 * g + 0.114 * b
        index += 4
    }
    return lumaSum / Double(pixelCount)
}

/// Computes the maximum absolute per-channel difference (`0...255`) across all RGBA channels of two images.
///
/// Returns `255` immediately if the two images do not share identical non-empty pixel dimensions.
public func maxChannelDifference(_ lhs: CGImage, _ rhs: CGImage) -> UInt8 {
    guard lhs.width == rhs.width, lhs.height == rhs.height else { return 255 }
    guard lhs.width > 0, lhs.height > 0 else { return 255 }

    let expectedBytes = lhs.width * lhs.height * 4
    let lhsBytes = renderCanonicalRGBA(lhs)
    let rhsBytes = renderCanonicalRGBA(rhs)
    guard lhsBytes.count == expectedBytes, rhsBytes.count == expectedBytes else { return 255 }

    var maxDiff = 0
    for i in 0..<lhsBytes.count {
        let diff = abs(Int(lhsBytes[i]) - Int(rhsBytes[i]))
        if diff > maxDiff {
            maxDiff = diff
            if maxDiff == 255 { return 255 }
        }
    }
    return UInt8(maxDiff)
}

/// Renders `image` into a contiguous 8-bit sRGB RGBA buffer (`width * height * 4` bytes, top-down).
private func renderCanonicalRGBA(_ image: CGImage) -> [UInt8] {
    let width = image.width
    let height = image.height
    guard width > 0, height > 0 else { return [] }

    var bytes = [UInt8](repeating: 0, count: width * height * 4)
    let space = defaultTestColorSpace()
    bytes.withUnsafeMutableBytes { buffer in
        guard let baseAddress = buffer.baseAddress,
              let context = CGContext(
                  data: baseAddress,
                  width: width,
                  height: height,
                  bitsPerComponent: 8,
                  bytesPerRow: width * 4,
                  space: space,
                  bitmapInfo: defaultTestRGBABitmapInfo
              )
        else {
            preconditionFailure("Failed to allocate \(width)x\(height) CGContext for renderCanonicalRGBA")
        }
        context.setBlendMode(.copy)
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
    }
    return bytes
}
