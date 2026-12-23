// Packages/AnnotationKit/Sources/AnnotationKit/AnnotationGPUContext.swift
import CoreGraphics
import CoreImage
import Foundation
import IOSurface
import Metal
import os
import SharedKit

/// Shared Metal-backed Core Image rendering context and bounded GPU texture cache
/// for AnnotationKit and Beautify compositing pipelines.
public enum AnnotationGPUContext {
    public static let sRGBColorSpace: CGColorSpace =
        CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()

    public static let metalDevice: MTLDevice? = MTLCreateSystemDefaultDevice()
    public static let commandQueue: MTLCommandQueue? = metalDevice?.makeCommandQueue()

    /// Shared Metal-backed `CIContext` using gamma-encoded sRGB working color space
    /// so gradients, shadows, and alpha compositing match CoreGraphics sRGB output.
    public static let ciContext: CIContext = {
        let options: [CIContextOption: Any] = [
            .workingColorSpace: sRGBColorSpace,
            .cacheIntermediates: true,
            .useSoftwareRenderer: false,
            .priorityRequestLow: false,
        ]
        if let queue = commandQueue {
            return CIContext(mtlCommandQueue: queue, options: options)
        }
        if let device = metalDevice {
            return CIContext(mtlDevice: device, options: options)
        }
        return CIContext(options: [.workingColorSpace: sRGBColorSpace])
    }()

    // MARK: - Bounded LRU GPU Texture Cache (Zero Per-Tick CPU->GPU Upload)

    private final class SourceTextureCache: @unchecked Sendable {
        static let maxEntries = 3

        struct Entry: @unchecked Sendable {
            let sourceIdentifier: ObjectIdentifier
            /// Retain the `CGImage` while cached so heap address reuse cannot cause ABA collisions.
            let sourceImage: CGImage
            let width: Int
            let height: Int
            let texture: MTLTexture
            let ciImage: CIImage
        }

        private let lock = NSLock()
        private var entries: [Entry] = []
        private let memoryPressureSource: DispatchSourceMemoryPressure

        init() {
            let source = DispatchSource.makeMemoryPressureSource(
                eventMask: [.warning, .critical],
                queue: DispatchQueue.global(qos: .utility)
            )
            self.memoryPressureSource = source
            source.setEventHandler { [weak self] in
                self?.clearAll()
            }
            source.resume()
        }

        deinit {
            memoryPressureSource.cancel()
        }

        func ciImage(for sourceImage: CGImage) -> CIImage {
            lock.lock()
            if let idx = entries.firstIndex(where: {
                $0.sourceImage === sourceImage
                    && $0.width == sourceImage.width
                    && $0.height == sourceImage.height
            }) {
                let entry = entries.remove(at: idx)
                entries.append(entry)
                lock.unlock()
                return entry.ciImage
            }
            lock.unlock()

            let rawCI = CIImage(cgImage: sourceImage)
            guard let device = AnnotationGPUContext.metalDevice,
                  let queue = AnnotationGPUContext.commandQueue,
                  sourceImage.width > 0, sourceImage.height > 0,
                  sourceImage.width <= 16384, sourceImage.height <= 16384 else {
                return rawCI
            }

            let desc = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: .bgra8Unorm,
                width: sourceImage.width,
                height: sourceImage.height,
                mipmapped: false
            )
            desc.usage = [.shaderRead, .shaderWrite, .renderTarget]
            desc.storageMode = .private
            guard let texture = device.makeTexture(descriptor: desc),
                  let cmdBuf = queue.makeCommandBuffer() else {
                return rawCI
            }

            let colorSpace = resolvedRGBColorSpace(for: sourceImage)
            let bounds = CGRect(x: 0, y: 0, width: sourceImage.width, height: sourceImage.height)
            AnnotationGPUContext.ciContext.render(
                rawCI,
                to: texture,
                commandBuffer: cmdBuf,
                bounds: bounds,
                colorSpace: colorSpace
            )
            cmdBuf.commit()
            cmdBuf.waitUntilCompleted()

            guard let cachedCI = CIImage(
                mtlTexture: texture,
                options: [
                    .colorSpace: colorSpace,
                    .properties: [:],
                ]
            ) else {
                return rawCI
            }
            let entry = Entry(
                sourceIdentifier: ObjectIdentifier(sourceImage),
                sourceImage: sourceImage,
                width: sourceImage.width,
                height: sourceImage.height,
                texture: texture,
                ciImage: cachedCI
            )
            lock.lock()
            entries.removeAll { $0.sourceImage === sourceImage }
            entries.append(entry)
            if entries.count > Self.maxEntries {
                entries.removeFirst(entries.count - Self.maxEntries)
            }
            lock.unlock()
            return cachedCI
        }

        func clear(for sourceImage: CGImage) {
            lock.lock()
            entries.removeAll { $0.sourceImage === sourceImage }
            lock.unlock()
        }

        func clear(sourceIdentifier: ObjectIdentifier) {
            lock.lock()
            entries.removeAll { $0.sourceIdentifier == sourceIdentifier }
            lock.unlock()
        }

        func clearAll() {
            lock.lock()
            entries.removeAll()
            lock.unlock()
        }
    }

    private static let sourceCache = SourceTextureCache()

    /// Returns a GPU-resident `CIImage` backed by a persistent `.private` `MTLTexture`
    /// cached for `sourceImage`. Subsequent calls for the same `CGImage` instance
    /// perform zero CPU->GPU uploads.
    public static func cachedSourceCIImage(for sourceImage: CGImage) -> CIImage {
        sourceCache.ciImage(for: sourceImage)
    }

    public static func clearCache(for sourceImage: CGImage) {
        sourceCache.clear(for: sourceImage)
    }

    public static func clearCache(sourceIdentifier: ObjectIdentifier) {
        sourceCache.clear(sourceIdentifier: sourceIdentifier)
    }

    public static func clearAllCaches() {
        sourceCache.clearAll()
    }

    public static func resolvedRGBColorSpace(for image: CGImage) -> CGColorSpace {
        if let cs = image.colorSpace, cs.model == .rgb {
            return cs
        }
        return sRGBColorSpace
    }

    /// Creates or reuses an `MTLTexture` matching `(width, height)` and renders `ciImage` into it.
    public static func render(
        _ ciImage: CIImage,
        bounds: CGRect,
        colorSpace: CGColorSpace = sRGBColorSpace,
        destination: MTLTexture? = nil,
        waitUntilCompleted: Bool = true
    ) -> MTLTexture? {
        let width = Int(bounds.width.rounded())
        let height = Int(bounds.height.rounded())
        guard width > 0, height > 0,
              let device = metalDevice,
              let queue = commandQueue else {
            return nil
        }

        let target: MTLTexture
        if let destination, destination.width == width, destination.height == height {
            target = destination
        } else {
            let desc = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: .bgra8Unorm,
                width: width,
                height: height,
                mipmapped: false
            )
            desc.usage = [.shaderRead, .shaderWrite, .renderTarget]
            desc.storageMode = .private
            guard let created = device.makeTexture(descriptor: desc) else { return nil }
            target = created
        }

        guard let cmdBuf = queue.makeCommandBuffer() else { return nil }
        let shifted = bounds.origin == .zero
            ? ciImage
            : ciImage.transformed(by: CGAffineTransform(translationX: -bounds.minX, y: -bounds.minY))
        ciContext.render(
            shifted,
            to: target,
            commandBuffer: cmdBuf,
            bounds: CGRect(x: 0, y: 0, width: width, height: height),
            colorSpace: colorSpace
        )
        cmdBuf.commit()
        if waitUntilCompleted {
            cmdBuf.waitUntilCompleted()
        }
        return target
    }

    /// Allocates an `IOSurfaceRef` for zero-copy Metal <-> Core Animation (`CALayer.contents`) sharing.
    public static func makeIOSurface(width: Int, height: Int) -> IOSurfaceRef? {
        guard width > 0, height > 0 else { return nil }
        let bytesPerElement = 4
        let bytesPerRow = ((width * bytesPerElement) + 63) & ~63
        let props: [IOSurfacePropertyKey: Any] = [
            .width: width,
            .height: height,
            .bytesPerElement: bytesPerElement,
            .bytesPerRow: bytesPerRow,
            .pixelFormat: kCVPixelFormatType_32BGRA,
        ]
        return IOSurfaceCreate(props as CFDictionary)
    }

    /// Renders `ciImage` directly into an `IOSurfaceRef` on the GPU.
    @discardableResult
    public static func render(
        _ ciImage: CIImage,
        to surface: IOSurfaceRef,
        bounds: CGRect,
        colorSpace: CGColorSpace = sRGBColorSpace
    ) -> Bool {
        let width = IOSurfaceGetWidth(surface)
        let height = IOSurfaceGetHeight(surface)
        guard width > 0, height > 0 else { return false }
        let shifted = bounds.origin == .zero
            ? ciImage
            : ciImage.transformed(by: CGAffineTransform(translationX: -bounds.minX, y: -bounds.minY))
        ciContext.render(
            shifted,
            to: surface,
            bounds: CGRect(x: 0, y: 0, width: width, height: height),
            colorSpace: colorSpace
        )
        return true
    }

    /// Renders `ciImage` to a `CGImage` via the shared Metal `CIContext`.
    public static func makeCGImage(
        from ciImage: CIImage,
        extent: CGRect,
        colorSpace: CGColorSpace = sRGBColorSpace,
        deferred: Bool = false
    ) -> CGImage? {
        guard !extent.isEmpty, !extent.isInfinite else { return nil }
        return ciContext.createCGImage(
            ciImage,
            from: extent,
            format: .RGBA8,
            colorSpace: colorSpace,
            deferred: deferred
        )
    }
}
