import AppKit
import CoreGraphics
import CoreImage
import Foundation
import Metal
import Testing
@testable import SharedKit

@Suite("ScreenshotTimestamp GPU Parity & Benchmarks", .serialized)
struct ScreenshotTimestampGPUBenchmarkTests {
    @inline(never)
    private static func blackBox<T>(_ value: T) {
        withExtendedLifetime(value) {}
    }

    private static func measureMedianMicroseconds(
        warmup: Int = 2,
        iterations: Int,
        _ body: () -> Void
    ) -> Double {
        for _ in 0..<warmup { body() }
        let clock = ContinuousClock()
        var samples: [Double] = []
        samples.reserveCapacity(iterations)
        for _ in 0..<iterations {
            let elapsed = clock.measure { body() }
            let us = Double(elapsed.components.seconds) * 1_000_000.0
                + Double(elapsed.components.attoseconds) / 1e12
            samples.append(us)
        }
        samples.sort()
        return samples[samples.count / 2]
    }

    private static func makeGradientImage(width: Int, height: Int, colorSpace: CGColorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()) throws -> CGImage {
        let ctx = try #require(CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        ))
        let grad = try #require(CGGradient(
            colorsSpace: colorSpace,
            colors: [
                CGColor(colorSpace: colorSpace, components: [0.12, 0.25, 0.55, 1.0])!,
                CGColor(colorSpace: colorSpace, components: [0.88, 0.48, 0.22, 1.0])!,
            ] as CFArray,
            locations: nil
        ))
        ctx.drawLinearGradient(grad, start: .zero, end: CGPoint(x: width, y: height), options: [])
        return try #require(ctx.makeImage())
    }

    private static func extractRGBA8(_ image: CGImage) throws -> [UInt8] {
        let w = image.width
        let h = image.height
        var pixels = [UInt8](repeating: 0, count: w * h * 4)
        let cs = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let ctx = try pixels.withUnsafeMutableBytes { buf in
            try #require(CGContext(
                data: buf.baseAddress,
                width: w,
                height: h,
                bitsPerComponent: 8,
                bytesPerRow: w * 4,
                space: cs,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ))
        }
        ctx.setBlendMode(.copy)
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        return pixels
    }

    @Test("GPU render matches legacy CPU reference across all 8 positions and 4 formats")
    func gpuMatchesCPUReferenceAcrossPositionsAndFormats() throws {
        let image = try Self.makeGradientImage(width: 640, height: 360)
        let date = Date(timeIntervalSince1970: 1_705_348_800)

        for position in ScreenshotTimestampPosition.allCases {
            let options = ScreenshotTimestampOptions(
                isEnabled: true,
                position: position,
                format: .dateTime,
                colorHex: "#FFFFFF",
                fontSize: 20
            )
            let cpu = try #require(ScreenshotTimestampRenderer.renderCPUReference(image: image, date: date, options: options))
            let gpu = try #require(ScreenshotTimestampRenderer.render(image: image, date: date, options: options))
            #expect(gpu.width == cpu.width)
            #expect(gpu.height == cpu.height)

            let cpuPixels = try Self.extractRGBA8(cpu)
            let gpuPixels = try Self.extractRGBA8(gpu)
            var maxDiff = 0
            var diffCount = 0
            for i in 0..<cpuPixels.count {
                let d = abs(Int(cpuPixels[i]) - Int(gpuPixels[i]))
                if d > maxDiff { maxDiff = d }
                if d > 2 { diffCount += 1 }
            }
            #expect(maxDiff <= 3, "Position \(position) max channel diff \(maxDiff) exceeded tolerance")
            #expect(diffCount == 0, "Position \(position) had \(diffCount) channels differing by >2")
        }

        for format in ScreenshotTimestampFormat.allCases {
            let options = ScreenshotTimestampOptions(
                isEnabled: true,
                position: .bottomRight,
                format: format,
                colorHex: "#FFD700",
                fontSize: 24
            )
            let cpu = try #require(ScreenshotTimestampRenderer.renderCPUReference(image: image, date: date, options: options))
            let gpu = try #require(ScreenshotTimestampRenderer.render(image: image, date: date, options: options))
            let cpuPixels = try Self.extractRGBA8(cpu)
            let gpuPixels = try Self.extractRGBA8(gpu)
            var maxDiff = 0
            for i in 0..<cpuPixels.count {
                let d = abs(Int(cpuPixels[i]) - Int(gpuPixels[i]))
                if d > maxDiff { maxDiff = d }
            }
            #expect(maxDiff <= 3, "Format \(format) max channel diff \(maxDiff) exceeded tolerance")
        }
    }

    @Test("renderOverlayCIImage and renderCIImage produce localized overlay and exact extent")
    func ciImageOverlayExtentIsLocalized() throws {
        let image = try Self.makeGradientImage(width: 1920, height: 1080)
        let date = Date(timeIntervalSince1970: 1_705_348_800)
        let options = ScreenshotTimestampOptions(
            isEnabled: true,
            position: .bottomRight,
            format: .dateTime,
            colorHex: "#FFFFFF",
            fontSize: 20
        )

        let overlay = try #require(ScreenshotTimestampRenderer.renderOverlayCIImage(
            canvasSize: CGSize(width: 1920, height: 1080),
            date: date,
            options: options
        ))
        // Overlay extent must stay small (< 5% of canvas area).
        let overlayArea = overlay.extent.width * overlay.extent.height
        #expect(overlayArea < 1920 * 1080 * 0.05)

        let composited = ScreenshotTimestampRenderer.renderCIImage(cgImage: image, date: date, options: options)
        #expect(composited.extent == CGRect(x: 0, y: 0, width: 1920, height: 1080))

        // Verify deferred GPU CGImage and localized in-place Metal texture stamp match CPU reference.
        let small = try Self.makeGradientImage(width: 480, height: 270)
        let cpuRef = try #require(ScreenshotTimestampRenderer.renderCPUReference(image: small, date: date, options: options))
        let gpuDeferred = try #require(ScreenshotTimestampRenderer.renderGPU(image: small, date: date, options: options, deferred: true))
        let cpuPx = try Self.extractRGBA8(cpuRef)
        let defPx = try Self.extractRGBA8(gpuDeferred)
        var maxDefDiff = 0
        for i in 0..<cpuPx.count {
            maxDefDiff = max(maxDefDiff, abs(Int(cpuPx[i]) - Int(defPx[i])))
        }
        #expect(maxDefDiff <= 3, "Deferred GPU CGImage diverged from CPU reference by \(maxDefDiff)")

        // Verify in-place resident Metal texture stamp preserves pixels outside badge and stamps inside.
        let baseTex = try #require(ScreenshotTimestampRenderer.renderToMetalTexture(
            image: small,
            date: date,
            options: ScreenshotTimestampOptions(isEnabled: false)
        ))
        let stampedTex = try #require(ScreenshotTimestampRenderer.renderToMetalTexture(
            sourceTexture: baseTex,
            date: date,
            options: options,
            destination: baseTex
        ))
        let srgb = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let readCI = try #require(CIImage(mtlTexture: stampedTex, options: [.colorSpace: srgb, .properties: [:]]))
        let readCG = try #require(CIContext(options: [.workingColorSpace: srgb]).createCGImage(readCI, from: readCI.extent))
        let texPx = try Self.extractRGBA8(readCG)
        var maxTexDiff = 0
        for i in 0..<cpuPx.count {
            maxTexDiff = max(maxTexDiff, abs(Int(cpuPx[i]) - Int(texPx[i])))
        }
        #expect(maxTexDiff <= 3, "In-place Metal texture stamp diverged from CPU reference by \(maxTexDiff)")
    }

    @Test("Benchmark 4K and 5K ScreenshotTimestampRenderer BEFORE (CPU) vs AFTER (GPU / localized)")
    func benchmark4KAnd5KTimestampRendering() throws {
        let date = Date(timeIntervalSince1970: 1_705_348_800)
        let options = ScreenshotTimestampOptions(
            isEnabled: true,
            position: .bottomRight,
            format: .dateTime,
            colorHex: "#FFFFFF",
            fontSize: 24
        )

        let img4K = try Self.makeGradientImage(width: 3840, height: 2160)
        let img5K = try Self.makeGradientImage(width: 5120, height: 2880)

        let cpu4K = Self.measureMedianMicroseconds(warmup: 2, iterations: 7) {
            Self.blackBox(ScreenshotTimestampRenderer.renderCPUReference(image: img4K, date: date, options: options))
        }
        let render4K = Self.measureMedianMicroseconds(warmup: 2, iterations: 7) {
            Self.blackBox(ScreenshotTimestampRenderer.render(image: img4K, date: date, options: options))
        }
        let gpuDeferred4K = Self.measureMedianMicroseconds(warmup: 2, iterations: 7) {
            Self.blackBox(ScreenshotTimestampRenderer.renderGPU(image: img4K, date: date, options: options, deferred: true))
        }
        let ci4K = Self.measureMedianMicroseconds(warmup: 2, iterations: 9) {
            Self.blackBox(ScreenshotTimestampRenderer.renderCIImage(cgImage: img4K, date: date, options: options))
        }
        let mtlTex4K = Self.measureMedianMicroseconds(warmup: 2, iterations: 7) {
            Self.blackBox(ScreenshotTimestampRenderer.renderToMetalTexture(image: img4K, date: date, options: options))
        }
        let residentTex4K = try #require(ScreenshotTimestampRenderer.renderToMetalTexture(
            image: img4K,
            date: date,
            options: ScreenshotTimestampOptions(isEnabled: false)
        ))
        let mtlResidentInPlace4K = Self.measureMedianMicroseconds(warmup: 2, iterations: 9) {
            Self.blackBox(ScreenshotTimestampRenderer.renderToMetalTexture(
                sourceTexture: residentTex4K,
                date: date,
                options: options,
                destination: residentTex4K
            ))
        }

        let cpu5K = Self.measureMedianMicroseconds(warmup: 2, iterations: 5) {
            Self.blackBox(ScreenshotTimestampRenderer.renderCPUReference(image: img5K, date: date, options: options))
        }
        let render5K = Self.measureMedianMicroseconds(warmup: 2, iterations: 5) {
            Self.blackBox(ScreenshotTimestampRenderer.render(image: img5K, date: date, options: options))
        }
        let gpuDeferred5K = Self.measureMedianMicroseconds(warmup: 2, iterations: 5) {
            Self.blackBox(ScreenshotTimestampRenderer.renderGPU(image: img5K, date: date, options: options, deferred: true))
        }
        let ci5K = Self.measureMedianMicroseconds(warmup: 2, iterations: 9) {
            Self.blackBox(ScreenshotTimestampRenderer.renderCIImage(cgImage: img5K, date: date, options: options))
        }
        let mtlTex5K = Self.measureMedianMicroseconds(warmup: 2, iterations: 5) {
            Self.blackBox(ScreenshotTimestampRenderer.renderToMetalTexture(image: img5K, date: date, options: options))
        }
        let residentTex5K = try #require(ScreenshotTimestampRenderer.renderToMetalTexture(
            image: img5K,
            date: date,
            options: ScreenshotTimestampOptions(isEnabled: false)
        ))
        let mtlResidentInPlace5K = Self.measureMedianMicroseconds(warmup: 2, iterations: 9) {
            Self.blackBox(ScreenshotTimestampRenderer.renderToMetalTexture(
                sourceTexture: residentTex5K,
                date: date,
                options: options,
                destination: residentTex5K
            ))
        }

        print("""
        === SCREENSHOT TIMESTAMP GPU BENCHMARKS (median µs) ===
        4K_cpu_reference_us:         \(String(format: "%.1f", cpu4K))
        4K_render_localized_us:      \(String(format: "%.1f", render4K))
        4K_gpu_deferred_us:          \(String(format: "%.1f", gpuDeferred4K))
        4K_ciimage_graph_us:         \(String(format: "%.1f", ci4K))
        4K_metal_cold_upload_us:     \(String(format: "%.1f", mtlTex4K))
        4K_metal_resident_stamp_us:  \(String(format: "%.1f", mtlResidentInPlace4K))
        5K_cpu_reference_us:         \(String(format: "%.1f", cpu5K))
        5K_render_localized_us:      \(String(format: "%.1f", render5K))
        5K_gpu_deferred_us:          \(String(format: "%.1f", gpuDeferred5K))
        5K_ciimage_graph_us:         \(String(format: "%.1f", ci5K))
        5K_metal_cold_upload_us:     \(String(format: "%.1f", mtlTex5K))
        5K_metal_resident_stamp_us:  \(String(format: "%.1f", mtlResidentInPlace5K))
        =======================================================
        """)
    }
}
