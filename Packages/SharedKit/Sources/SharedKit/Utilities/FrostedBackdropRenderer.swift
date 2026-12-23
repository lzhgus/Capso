// Packages/SharedKit/Sources/SharedKit/Utilities/FrostedBackdropRenderer.swift
import Accelerate
import CoreGraphics
import Foundation

/// High-throughput CPU SIMD (`CoreGraphics` + `vImage`) renderer for frosted / liquid-glass
/// blurred backdrops. Downsamples directly via CoreGraphics's vectorized `.high` resampler
/// (avoiding full-resolution Metal texture upload and `CGDataProviderCopyData` copies),
/// applies fused NEON saturation/contrast + 3-pass separable box blur (Gaussian approximation)
/// on a frequency-safe working grid, and upscales via NEON `vImageScale_ARGB8888`.
public enum FrostedBackdropRenderer {
    private static let sRGBColorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()

    private struct WorkingBuffer {
        let data: UnsafeMutableRawPointer
        let width: Int
        let height: Int
        let bytesPerRow: Int
        let downsample: CGFloat
    }

    public static func render(
        from image: CGImage,
        targetSize: CGSize,
        overshoot: CGFloat,
        saturation: CGFloat,
        contrast: CGFloat,
        blurRadius: CGFloat
    ) -> CGImage? {
        guard let working = makeBlurredWorkingBuffer(
            from: image,
            targetSize: targetSize,
            overshoot: overshoot,
            saturation: saturation,
            contrast: contrast,
            blurRadius: blurRadius,
            matchWorkSize: false
        ) else {
            return nil
        }

        let targetW = max(1, Int(targetSize.width.rounded()))
        let targetH = max(1, Int(targetSize.height.rounded()))
        let colorSpace = resolvedColorSpace(for: image)

        if working.width == targetW && working.height == targetH {
            return makeCGImageTakingOwnership(
                data: working.data,
                width: working.width,
                height: working.height,
                bytesPerRow: working.bytesPerRow,
                colorSpace: colorSpace
            )
        }

        defer { working.data.deallocate() }
        return scaleBufferToCGImage(
            working.data,
            srcWidth: working.width,
            srcHeight: working.height,
            srcBytesPerRow: working.bytesPerRow,
            dstWidth: targetW,
            dstHeight: targetH,
            colorSpace: colorSpace
        )
    }

    /// Renders the frosted backdrop at the downsampled working resolution
    /// (up to 4× smaller per axis when `max(targetSize.width, targetSize.height) >= 320`).
    /// Callers drawing directly into a target `CGContext` can let Core Graphics
    /// upscale in a single draw pass instead of materializing a full-resolution
    /// intermediate `CGImage`.
    public static func renderWorkingImage(
        from image: CGImage,
        targetSize: CGSize,
        overshoot: CGFloat,
        saturation: CGFloat,
        contrast: CGFloat,
        blurRadius: CGFloat
    ) -> CGImage? {
        guard let working = makeBlurredWorkingBuffer(
            from: image,
            targetSize: targetSize,
            overshoot: overshoot,
            saturation: saturation,
            contrast: contrast,
            blurRadius: blurRadius,
            matchWorkSize: true
        ) else {
            return nil
        }

        return makeCGImageTakingOwnership(
            data: working.data,
            width: working.width,
            height: working.height,
            bytesPerRow: working.bytesPerRow,
            colorSpace: resolvedColorSpace(for: image)
        )
    }

    private static func scaleBufferToCGImage(
        _ srcPtr: UnsafeMutableRawPointer,
        srcWidth: Int,
        srcHeight: Int,
        srcBytesPerRow: Int,
        dstWidth: Int,
        dstHeight: Int,
        colorSpace: CGColorSpace
    ) -> CGImage? {
        let outBytesPerRow = alignedBytesPerRow(width: dstWidth)
        let outByteCount = outBytesPerRow * dstHeight
        let outPtr = UnsafeMutableRawPointer.allocate(byteCount: outByteCount, alignment: 64)

        var srcBuf = vImage_Buffer(
            data: srcPtr,
            height: vImagePixelCount(srcHeight),
            width: vImagePixelCount(srcWidth),
            rowBytes: srcBytesPerRow
        )
        var dstBuf = vImage_Buffer(
            data: outPtr,
            height: vImagePixelCount(dstHeight),
            width: vImagePixelCount(dstWidth),
            rowBytes: outBytesPerRow
        )

        let err = vImageScale_ARGB8888(&srcBuf, &dstBuf, nil, vImage_Flags(kvImageNoFlags))
        guard err == kvImageNoError else {
            outPtr.deallocate()
            return nil
        }

        return makeCGImageTakingOwnership(
            data: outPtr,
            width: dstWidth,
            height: dstHeight,
            bytesPerRow: outBytesPerRow,
            colorSpace: colorSpace
        )
    }

    private static func resolvedColorSpace(for image: CGImage) -> CGColorSpace {
        if let cs = image.colorSpace, cs.model == .rgb {
            return cs
        }
        return sRGBColorSpace
    }

    @inline(__always)
    private static func alignedBytesPerRow(width: Int) -> Int {
        ((width * 4) + 63) & ~63
    }

    private static func makeBlurredWorkingBuffer(
        from image: CGImage,
        targetSize: CGSize,
        overshoot: CGFloat,
        saturation: CGFloat,
        contrast: CGFloat,
        blurRadius: CGFloat,
        matchWorkSize: Bool
    ) -> WorkingBuffer? {
        let srcW = CGFloat(image.width)
        let srcH = CGFloat(image.height)
        guard srcW > 0, srcH > 0, targetSize.width > 0, targetSize.height > 0 else { return nil }

        // Public working resolution (4× downsampled when max axis >= 320).
        let downsample: CGFloat = max(targetSize.width, targetSize.height) >= 320 ? 4.0 : 1.0
        let workW = Int(max(1, (targetSize.width / downsample).rounded(.up)))
        let workH = Int(max(1, (targetSize.height / downsample).rounded(.up)))
        let workSigma = blurRadius / downsample

        // For large blur radii (e.g., workSigma = 20..30), Gaussian frequencies above Nyquist/4
        // are attenuated below 1e-100, so blurring at an extra internal downscale (sigma ~ 4..8)
        // is visually identical while running 16× faster in L1/L2 cache.
        let extraDownsample: CGFloat
        if workSigma >= 8.0 && workW >= 64 && workH >= 64 {
            extraDownsample = min(4.0, (workSigma / 4.0).rounded(.down))
        } else if workSigma >= 6.0 && workW >= 32 && workH >= 32 {
            extraDownsample = 2.0
        } else {
            extraDownsample = 1.0
        }

        let procW = max(1, Int((CGFloat(workW) / extraDownsample).rounded(.up)))
        let procH = max(1, Int((CGFloat(workH) / extraDownsample).rounded(.up)))
        let procWf = CGFloat(procW)
        let procHf = CGFloat(procH)

        let bytesPerRow = alignedBytesPerRow(width: procW)
        let byteCount = bytesPerRow * procH
        let primaryPtr = UnsafeMutableRawPointer.allocate(byteCount: byteCount, alignment: 64)

        let colorSpace = resolvedColorSpace(for: image)
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        guard let ctx = CGContext(
            data: primaryPtr,
            width: procW,
            height: procH,
            bitsPerComponent: 8,
            bytesPerRow: bytesPerRow,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ) else {
            primaryPtr.deallocate()
            return nil
        }

        let coverScale = max(procWf / srcW, procHf / srcH) * overshoot
        let drawnW = srcW * coverScale
        let drawnH = srcH * coverScale
        let tx = (procWf - drawnW) * 0.5
        let ty = (procHf - drawnH) * 0.5

        // Zero-initialize only when overshoot < 1 leaves margins around the drawn image.
        if tx > 0 || ty > 0 {
            memset(primaryPtr, 0, byteCount)
        }

        // CoreGraphics `.high` uses Apple Silicon's vectorized resampler directly on the backing
        // CGImage without copying full-res pixels via CGDataProviderCopyData or GPU upload.
        ctx.setBlendMode(.copy)
        ctx.interpolationQuality = .high
        ctx.draw(image, in: CGRect(x: tx, y: ty, width: drawnW, height: drawnH))

        let needsContrast = abs(contrast - 1.0) > 1e-4
        let needsColorAdjust = abs(saturation - 1.0) > 1e-4 || needsContrast
        let sourceAlpha = image.alphaInfo
        let sourceIsOpaque = sourceAlpha == .none
            || sourceAlpha == .noneSkipFirst
            || sourceAlpha == .noneSkipLast
        let bufferIsGuaranteedOpaque = overshoot >= 1.0 && tx <= 0 && ty <= 0 && sourceIsOpaque
        let procSigma = workSigma / extraDownsample
        let boxKernel = gaussianBoxKernelWidth(sigma: procSigma)
        let needsBlur = boxKernel >= 3

        var finalPtr = primaryPtr
        if needsColorAdjust || needsBlur {
            let secondaryPtr = UnsafeMutableRawPointer.allocate(byteCount: byteCount, alignment: 64)
            var bufA = vImage_Buffer(data: primaryPtr, height: vImagePixelCount(procH), width: vImagePixelCount(procW), rowBytes: bytesPerRow)
            var bufB = vImage_Buffer(data: secondaryPtr, height: vImagePixelCount(procH), width: vImagePixelCount(procW), rowBytes: bytesPerRow)
            var currentIsA = true

            if needsColorAdjust {
                let s = Double(saturation)
                let c = Double(contrast)
                let invS = 1.0 - s
                let lr = 0.2126 * invS
                let lg = 0.7152 * invS
                let lb = 0.0722 * invS

                let divisor: Int32 = 4096
                let scale = Double(divisor)
                let r0 = Int16(clamping: Int((c * (lr + s) * scale).rounded()))
                let r1 = Int16(clamping: Int((c * lg * scale).rounded()))
                let r2 = Int16(clamping: Int((c * lb * scale).rounded()))

                let g0 = Int16(clamping: Int((c * lr * scale).rounded()))
                let g1 = Int16(clamping: Int((c * (lg + s) * scale).rounded()))
                let g2 = Int16(clamping: Int((c * lb * scale).rounded()))

                let b0 = Int16(clamping: Int((c * lr * scale).rounded()))
                let b1 = Int16(clamping: Int((c * lg * scale).rounded()))
                let b2 = Int16(clamping: Int((c * (lb + s) * scale).rounded()))

                let matrix: [Int16] = [
                    r0, g0, b0, 0,
                    r1, g1, b1, 0,
                    r2, g2, b2, 0,
                    0,  0,  0,  Int16(divisor),
                ]
                let bias = Int32((0.5 * (1.0 - c) * 255.0 * scale).rounded())
                let postBias: [Int32] = [bias, bias, bias, 0]

                if !needsContrast || bufferIsGuaranteedOpaque {
                    if vImageMatrixMultiply_ARGB8888(
                        &bufA, &bufB, matrix, divisor, nil, postBias, vImage_Flags(kvImageNoFlags)
                    ) == kvImageNoError {
                        currentIsA = false
                    }
                } else {
                    // Contrast adds a non-zero RGB bias; applying it directly to premultiplied
                    // RGBA corrupts transparent/translucent pixels (producing RGB > A). Unpremultiply
                    // to straight RGBA, apply the matrix + bias, then re-premultiply.
                    if vImageUnpremultiplyData_RGBA8888(&bufA, &bufB, vImage_Flags(kvImageNoFlags)) == kvImageNoError,
                       vImageMatrixMultiply_ARGB8888(
                           &bufB, &bufA, matrix, divisor, nil, postBias, vImage_Flags(kvImageNoFlags)
                       ) == kvImageNoError,
                       vImagePremultiplyData_RGBA8888(&bufA, &bufB, vImage_Flags(kvImageNoFlags)) == kvImageNoError {
                        currentIsA = false
                    }
                }
            }

            if needsBlur {
                let flags = vImage_Flags(kvImageEdgeExtend)
                let tempSize = vImageBoxConvolve_ARGB8888(
                    &bufA, &bufB, nil, 0, 0, boxKernel, boxKernel, nil,
                    flags | vImage_Flags(kvImageGetTempBufferSize)
                )
                let tempBuf: UnsafeMutableRawPointer? = tempSize > 0
                    ? UnsafeMutableRawPointer.allocate(byteCount: tempSize, alignment: 64)
                    : nil
                defer { tempBuf?.deallocate() }

                for _ in 0..<3 {
                    if currentIsA {
                        _ = vImageBoxConvolve_ARGB8888(&bufA, &bufB, tempBuf, 0, 0, boxKernel, boxKernel, nil, flags)
                    } else {
                        _ = vImageBoxConvolve_ARGB8888(&bufB, &bufA, tempBuf, 0, 0, boxKernel, boxKernel, nil, flags)
                    }
                    currentIsA.toggle()
                }
            }

            if currentIsA {
                secondaryPtr.deallocate()
                finalPtr = primaryPtr
            } else {
                primaryPtr.deallocate()
                finalPtr = secondaryPtr
            }
        }

        if matchWorkSize && (procW != workW || procH != workH) {
            defer { finalPtr.deallocate() }
            let outRowBytes = alignedBytesPerRow(width: workW)
            let outPtr = UnsafeMutableRawPointer.allocate(byteCount: outRowBytes * workH, alignment: 64)
            var srcBuf = vImage_Buffer(data: finalPtr, height: vImagePixelCount(procH), width: vImagePixelCount(procW), rowBytes: bytesPerRow)
            var dstBuf = vImage_Buffer(data: outPtr, height: vImagePixelCount(workH), width: vImagePixelCount(workW), rowBytes: outRowBytes)
            guard vImageScale_ARGB8888(&srcBuf, &dstBuf, nil, vImage_Flags(kvImageNoFlags)) == kvImageNoError else {
                outPtr.deallocate()
                return nil
            }
            return WorkingBuffer(data: outPtr, width: workW, height: workH, bytesPerRow: outRowBytes, downsample: downsample)
        }

        return WorkingBuffer(data: finalPtr, width: procW, height: procH, bytesPerRow: bytesPerRow, downsample: downsample)
    }

    @inline(__always)
    private static func gaussianBoxKernelWidth(sigma: CGFloat) -> UInt32 {
        guard sigma > 0.25 else { return 1 }
        var k = UInt32(max(1, floor(Double(sigma) * 3.0 * sqrt(2.0 * .pi) / 4.0 + 0.5)))
        if (k & 1) == 0 {
            k += 1
        }
        return k
    }

    private static func makeCGImageTakingOwnership(
        data: UnsafeMutableRawPointer,
        width: Int,
        height: Int,
        bytesPerRow: Int,
        colorSpace: CGColorSpace
    ) -> CGImage? {
        let byteCount = bytesPerRow * height
        guard let provider = CGDataProvider(
            dataInfo: nil,
            data: data,
            size: byteCount,
            releaseData: { _, ptr, _ in
                ptr.deallocate()
            }
        ) else {
            data.deallocate()
            return nil
        }

        let bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue)
        return CGImage(
            width: width,
            height: height,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: bytesPerRow,
            space: colorSpace,
            bitmapInfo: bitmapInfo,
            provider: provider,
            decode: nil,
            shouldInterpolate: true,
            intent: .defaultIntent
        )
    }
}
