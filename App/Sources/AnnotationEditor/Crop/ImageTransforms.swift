// App/Sources/AnnotationEditor/Crop/ImageTransforms.swift
import Accelerate
import CoreGraphics
import Foundation

/// Core Graphics / Accelerate vImage helpers for the one-click rotate / flip
/// operations in the crop editor. Each returns a newly-allocated CGImage; the
/// input is not modified. Returns nil on allocation failure (extremely rare).
enum ImageTransforms {
    private static let deviceRGBColorSpace = CGColorSpaceCreateDeviceRGB()

    /// Returns the raw pixel buffer ONLY when the image is guaranteed to be a tightly packed
    /// 8-bit 32bpp bitmap whose visible origin is byte 0 (no custom decode array, no row padding,
    /// and exact byte length == height * width * 4). This mathematically excludes parent-backed
    /// `CGImage.cropping(to:)` sub-images, whose data provider exposes the parent bitmap origin.
    private static func packedRawPixelData(for image: CGImage) -> (cfData: CFData, ptr: UnsafePointer<UInt8>, rowBytes: Int)? {
        let w = image.width
        let h = image.height
        guard w > 0, h > 0,
              image.bitsPerComponent == 8,
              image.bitsPerPixel == 32,
              !image.bitmapInfo.contains(.floatComponents),
              image.decode == nil else {
            return nil
        }
        let (packedRowBytes, rowOverflow) = w.multipliedReportingOverflow(by: 4)
        guard !rowOverflow, image.bytesPerRow == packedRowBytes else { return nil }
        let (exactByteCount, totalOverflow) = h.multipliedReportingOverflow(by: packedRowBytes)
        guard !totalOverflow,
              let dataProvider = image.dataProvider,
              let cfData = dataProvider.data,
              CFDataGetLength(cfData) == exactByteCount,
              let srcPtr = CFDataGetBytePtr(cfData) else {
            return nil
        }
        return (cfData, srcPtr, packedRowBytes)
    }

    /// Rotate the image 90° counter-clockwise. Output dimensions are swapped.
    static func rotate90CCW(_ image: CGImage) -> CGImage? {
        let w = image.width
        let h = image.height
        guard w > 0, h > 0 else { return nil }

        // Fast SIMD path via vImage for standard 8-bit 32bpp tightly-packed images.
        // In top-left bitmap row order, the CGContext fallback (`translate(0, w)` +
        // `rotate(-pi/2)`) maps memory pixel `(x, y)` -> `(h - 1 - y, x)`, which matches
        // `vImageRotate90_ARGB8888` with `kRotate90DegreesClockwise` pixel-for-pixel.
        if let packed = packedRawPixelData(for: image) {
            let dstWidth = h
            let dstHeight = w
            let dstRowBytes = dstWidth * 4
            var dstData = Data(count: dstRowBytes * dstHeight)
            let err: vImage_Error = withExtendedLifetime(packed.cfData) {
                dstData.withUnsafeMutableBytes { dstRaw in
                    guard let dstPtr = dstRaw.baseAddress else { return kvImageMemoryAllocationError }
                    var srcBuf = vImage_Buffer(
                        data: UnsafeMutableRawPointer(mutating: packed.ptr),
                        height: vImagePixelCount(h),
                        width: vImagePixelCount(w),
                        rowBytes: packed.rowBytes
                    )
                    var dstBuf = vImage_Buffer(
                        data: dstPtr,
                        height: vImagePixelCount(dstHeight),
                        width: vImagePixelCount(dstWidth),
                        rowBytes: dstRowBytes
                    )
                    var bg: [UInt8] = [0, 0, 0, 0]
                    return vImageRotate90_ARGB8888(
                        &srcBuf,
                        &dstBuf,
                        UInt8(kRotate90DegreesClockwise),
                        &bg,
                        vImage_Flags(kvImageNoFlags)
                    )
                }
            }
            if err == kvImageNoError,
               let provider = CGDataProvider(data: dstData as CFData),
               let out = CGImage(
                   width: dstWidth,
                   height: dstHeight,
                   bitsPerComponent: 8,
                   bitsPerPixel: 32,
                   bytesPerRow: dstRowBytes,
                   space: image.colorSpace ?? deviceRGBColorSpace,
                   bitmapInfo: image.bitmapInfo,
                   provider: provider,
                   decode: nil,
                   shouldInterpolate: true,
                   intent: image.renderingIntent
               ) {
                return out
            }
        }

        guard let ctx = CGContext(
            data: nil,
            width: h, height: w,  // dimensions swap
            bitsPerComponent: 8,
            bytesPerRow: h * 4,
            space: deviceRGBColorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        ) else { return nil }

        // CCW rotation: translate to new-origin, rotate +90° (CGContext is
        // counter-clockwise positive), draw at original size.
        ctx.translateBy(x: 0, y: CGFloat(w))
        ctx.rotate(by: -.pi / 2)
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        return ctx.makeImage()
    }

    /// Mirror the image horizontally. Output dimensions are unchanged.
    static func flipHorizontal(_ image: CGImage) -> CGImage? {
        let w = image.width
        let h = image.height
        guard w > 0, h > 0 else { return nil }

        if let packed = packedRawPixelData(for: image) {
            let dstRowBytes = w * 4
            var dstData = Data(count: dstRowBytes * h)
            let err: vImage_Error = withExtendedLifetime(packed.cfData) {
                dstData.withUnsafeMutableBytes { dstRaw in
                    guard let dstPtr = dstRaw.baseAddress else { return kvImageMemoryAllocationError }
                    var srcBuf = vImage_Buffer(
                        data: UnsafeMutableRawPointer(mutating: packed.ptr),
                        height: vImagePixelCount(h),
                        width: vImagePixelCount(w),
                        rowBytes: packed.rowBytes
                    )
                    var dstBuf = vImage_Buffer(
                        data: dstPtr,
                        height: vImagePixelCount(h),
                        width: vImagePixelCount(w),
                        rowBytes: dstRowBytes
                    )
                    return vImageHorizontalReflect_ARGB8888(
                        &srcBuf,
                        &dstBuf,
                        vImage_Flags(kvImageNoFlags)
                    )
                }
            }
            if err == kvImageNoError,
               let provider = CGDataProvider(data: dstData as CFData),
               let out = CGImage(
                   width: w,
                   height: h,
                   bitsPerComponent: 8,
                   bitsPerPixel: 32,
                   bytesPerRow: dstRowBytes,
                   space: image.colorSpace ?? deviceRGBColorSpace,
                   bitmapInfo: image.bitmapInfo,
                   provider: provider,
                   decode: nil,
                   shouldInterpolate: true,
                   intent: image.renderingIntent
               ) {
                return out
            }
        }

        guard let ctx = CGContext(
            data: nil,
            width: w, height: h,
            bitsPerComponent: 8,
            bytesPerRow: w * 4,
            space: deviceRGBColorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        ) else { return nil }

        ctx.translateBy(x: CGFloat(w), y: 0)
        ctx.scaleBy(x: -1, y: 1)
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        return ctx.makeImage()
    }
}

/// Rect-math helpers for remapping the in-editor crop rect whenever the
/// backing image is rotated or flipped. Coordinate conventions match
/// AnnotationCanvasNSView: top-left origin, y grows down.
enum RectTransforms {
    /// Remap a rect living in `oldSize` through a 90° CCW image rotation.
    /// The output's coordinate space is the rotated image's (swapped dims).
    static func rotate90CCW(_ rect: CGRect, in oldSize: CGSize) -> CGRect {
        return CGRect(
            x: rect.minY,
            y: oldSize.width - rect.maxX,
            width: rect.height,
            height: rect.width
        )
    }

    /// Mirror a rect horizontally within an image of the given size.
    static func flipHorizontal(_ rect: CGRect, in size: CGSize) -> CGRect {
        CGRect(
            x: size.width - rect.maxX,
            y: rect.minY,
            width: rect.width,
            height: rect.height
        )
    }
}
