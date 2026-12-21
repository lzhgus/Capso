import Foundation
import CoreGraphics
import CoreImage

public final class PixelateObject: AnnotationObject, @unchecked Sendable {
    private static let sharedCIContext = CIContext(options: [.cacheIntermediates: false])
    private static let preblurredCache = PreblurredCache()
    private static let prewarmQueue = DispatchQueue(
        label: "com.capso.annotationkit.redaction.prewarm",
        qos: .userInitiated
    )

    private final class PreblurredCache: @unchecked Sendable {
        static let maxEntries = 6
        static let defaultMaxBytes = 128 * 1024 * 1024

        struct PrewarmKey: Hashable {
            let sourceIdentifier: ObjectIdentifier
            let blockSize: CGFloat
            let mode: RedactionMode
        }

        struct Entry {
            let sourceIdentifier: ObjectIdentifier
            // Retain the matched source CGImage while in the bounded LRU so its address
            // cannot be reused by a different CGImage (eliminates ABA cache collisions).
            let sourceImage: CGImage
            let sourceWidth: Int
            let sourceHeight: Int
            let blockSize: CGFloat
            let mode: RedactionMode
            let blurredImage: CGImage
            let blurredBytes: Int
            let sourceBytes: Int
        }

        private let lock = NSLock()
        private var entries: [Entry] = []
        private var inFlightPrewarms: Set<PrewarmKey> = []
        private var clearEpoch: UInt64 = 0
        private var _maxBytes: Int = PreblurredCache.defaultMaxBytes
        private let memoryPressureSource: DispatchSourceMemoryPressure

        init() {
            let source = DispatchSource.makeMemoryPressureSource(
                eventMask: [.warning, .critical],
                queue: DispatchQueue.global(qos: .utility)
            )
            self.memoryPressureSource = source
            source.setEventHandler { [weak self] in
                self?.clear(for: nil)
            }
            source.resume()
        }

        deinit {
            memoryPressureSource.cancel()
        }

        private static func estimatedImageBytes(_ image: CGImage) -> Int {
            let (bytes, overflow) = image.bytesPerRow.multipliedReportingOverflow(by: image.height)
            if overflow || bytes <= 0 {
                let (fallbackPixels, pixelOverflow) = image.width.multipliedReportingOverflow(by: image.height)
                guard !pixelOverflow else { return Int.max / 4 }
                let (fallbackBytes, byteOverflow) = fallbackPixels.multipliedReportingOverflow(by: 4)
                return byteOverflow ? Int.max / 4 : fallbackBytes
            }
            return bytes
        }

        /// Counts each cached blurred bitmap plus each distinct retained source image once.
        private func totalRetainedBytesLocked() -> Int {
            var total = 0
            var seenSources: Set<ObjectIdentifier> = []
            for entry in entries {
                total = total.addingReportingOverflow(entry.blurredBytes).overflow
                    ? Int.max
                    : total + entry.blurredBytes
                if seenSources.insert(entry.sourceIdentifier).inserted {
                    total = total.addingReportingOverflow(entry.sourceBytes).overflow
                        ? Int.max
                        : total + entry.sourceBytes
                }
            }
            return total
        }

        private func trimLocked() {
            if entries.count > Self.maxEntries {
                entries.removeFirst(entries.count - Self.maxEntries)
            }
            // Enforce byte budget while keeping at least the most recent entry so
            // dragging a single large (e.g. 5K) image still hits the interactive cache.
            while entries.count > 1 && totalRetainedBytesLocked() > _maxBytes {
                entries.removeFirst()
            }
        }

        func cachedImage(for sourceImage: CGImage, blockSize: CGFloat, mode: RedactionMode) -> CGImage? {
            lock.withLock {
                guard let index = entries.firstIndex(where: {
                    $0.sourceImage === sourceImage
                        && $0.sourceWidth == sourceImage.width
                        && $0.sourceHeight == sourceImage.height
                        && $0.blockSize == blockSize
                        && $0.mode == mode
                }) else {
                    return nil
                }
                let entry = entries.remove(at: index)
                entries.append(entry)
                return entry.blurredImage
            }
        }

        func beginPrewarmIfNeeded(
            for sourceImage: CGImage,
            blockSize: CGFloat,
            mode: RedactionMode
        ) -> (key: PrewarmKey, epoch: UInt64)? {
            lock.withLock {
                let alreadyCached = entries.contains {
                    $0.sourceImage === sourceImage
                        && $0.sourceWidth == sourceImage.width
                        && $0.sourceHeight == sourceImage.height
                        && $0.blockSize == blockSize
                        && $0.mode == mode
                }
                guard !alreadyCached else { return nil }
                let key = PrewarmKey(
                    sourceIdentifier: ObjectIdentifier(sourceImage),
                    blockSize: blockSize,
                    mode: mode
                )
                guard inFlightPrewarms.insert(key).inserted else { return nil }
                return (key: key, epoch: clearEpoch)
            }
        }

        func finishPrewarm(_ key: PrewarmKey) {
            lock.withLock {
                _ = inFlightPrewarms.remove(key)
            }
        }

        func store(
            _ blurredImage: CGImage,
            for sourceImage: CGImage,
            blockSize: CGFloat,
            mode: RedactionMode,
            expectedEpoch: UInt64? = nil
        ) {
            let blurredBytes = Self.estimatedImageBytes(blurredImage)
            let sourceBytes = Self.estimatedImageBytes(sourceImage)
            lock.withLock {
                if let expectedEpoch, clearEpoch != expectedEpoch {
                    return
                }
                entries.removeAll {
                    $0.sourceImage === sourceImage
                        && $0.sourceWidth == sourceImage.width
                        && $0.sourceHeight == sourceImage.height
                        && $0.blockSize == blockSize
                        && $0.mode == mode
                }
                entries.append(Entry(
                    sourceIdentifier: ObjectIdentifier(sourceImage),
                    sourceImage: sourceImage,
                    sourceWidth: sourceImage.width,
                    sourceHeight: sourceImage.height,
                    blockSize: blockSize,
                    mode: mode,
                    blurredImage: blurredImage,
                    blurredBytes: blurredBytes,
                    sourceBytes: sourceBytes
                ))
                trimLocked()
            }
        }

        func clear(for sourceImage: CGImage?) {
            lock.withLock {
                clearEpoch &+= 1
                if let sourceImage {
                    entries.removeAll { $0.sourceImage === sourceImage }
                } else {
                    entries.removeAll()
                }
            }
        }

        func clear(sourceIdentifier: ObjectIdentifier) {
            lock.withLock {
                clearEpoch &+= 1
                entries.removeAll { $0.sourceIdentifier == sourceIdentifier }
            }
        }

        var count: Int {
            lock.withLock { entries.count }
        }

        var totalBytes: Int {
            lock.withLock { totalRetainedBytesLocked() }
        }

        var maxBytes: Int {
            get { lock.withLock { _maxBytes } }
            set {
                lock.withLock {
                    _maxBytes = max(1, newValue)
                    trimLocked()
                }
            }
        }
    }

    private struct CacheEntry {
        // Retain the matched source CGImage so its address cannot be reused by a
        // different CGImage (eliminates ABA cache collisions). `copy()` creates a
        // fresh PixelateObject with `cachedRedacted = nil`, so undo snapshots
        // never retain source or redacted images.
        let sourceImage: CGImage
        let cropRect: CGRect
        let blockSize: CGFloat
        let mode: RedactionMode
        let image: CGImage
    }

    public let id = ObjectID()
    public var style: StrokeStyle
    public var rect: CGRect
    public var blockSize: CGFloat = 12
    public var mode: RedactionMode
    private let cacheLock = NSLock()
    private var cachedRedacted: CacheEntry?
    /// Transient quantized local preview used only while scrubbing the intensity
    /// slider. Kept strictly separate from `cachedRedacted` so approximate
    /// previews can never leak into `copyForRendering()` or final exports.
    private var sliderPreviewCache: CacheEntry?
    private var _blurFilterInvocationCount = 0
    private var _pixelateFilterInvocationCount = 0

    public init(rect: CGRect, blockSize: CGFloat = 12, mode: RedactionMode = .pixelate) {
        self.rect = rect
        self.style = StrokeStyle()
        self.blockSize = blockSize
        self.mode = mode
    }

    public var bounds: CGRect { rect }

    public func hitTest(point: CGPoint, threshold: CGFloat) -> Bool {
        rect.insetBy(dx: -threshold, dy: -threshold).contains(point)
    }

    public func render(in ctx: CGContext) {
        ctx.saveGState()
        switch mode {
        case .solid:
            ctx.setAlpha(style.opacity)
            ctx.setFillColor(style.color.cgColor)
            ctx.fill(rect)
        case .pixelate, .blur:
            ctx.setFillColor(CGColor(gray: 0.5, alpha: 0.3))
            ctx.fill(rect)
            ctx.setStrokeColor(CGColor(gray: 0.5, alpha: 0.2))
            ctx.setLineWidth(0.5)
            var x = rect.minX
            while x <= rect.maxX {
                ctx.move(to: CGPoint(x: x, y: rect.minY))
                ctx.addLine(to: CGPoint(x: x, y: rect.maxY))
                x += blockSize
            }
            var y = rect.minY
            while y <= rect.maxY {
                ctx.move(to: CGPoint(x: rect.minX, y: y))
                ctx.addLine(to: CGPoint(x: rect.maxX, y: y))
                y += blockSize
            }
            ctx.strokePath()
        }
        ctx.restoreGState()
    }

    internal var cachedRedactedImage: CGImage? {
        cacheLock.withLock { cachedRedacted?.image }
    }

    internal var cachedCropRect: CGRect? {
        cacheLock.withLock { cachedRedacted?.cropRect }
    }

    internal var blurFilterInvocationCount: Int {
        cacheLock.withLock { _blurFilterInvocationCount }
    }

    internal var pixelateFilterInvocationCount: Int {
        cacheLock.withLock { _pixelateFilterInvocationCount }
    }

    internal func resetBlurFilterInvocationCount() {
        cacheLock.withLock {
            _blurFilterInvocationCount = 0
            _pixelateFilterInvocationCount = 0
        }
    }

    public static func clearInteractiveBlurCache(for sourceImage: CGImage? = nil) {
        preblurredCache.clear(for: sourceImage)
    }

    public static func clearInteractiveBlurCache(sourceIdentifier: ObjectIdentifier) {
        preblurredCache.clear(sourceIdentifier: sourceIdentifier)
    }

    /// Asynchronously pre-warms the full-source interactive redaction backdrop
    /// off the main thread for `.blur` or `.pixelate` so the first frame of a
    /// drag or resize never stalls the UI thread.
    public static func prewarmInteractiveCache(
        for sourceImage: CGImage,
        blockSize: CGFloat,
        mode: RedactionMode
    ) {
        guard mode == .blur || mode == .pixelate else { return }
        guard let ticket = preblurredCache.beginPrewarmIfNeeded(
            for: sourceImage,
            blockSize: blockSize,
            mode: mode
        ) else {
            return
        }
        prewarmQueue.async {
            defer { preblurredCache.finishPrewarm(ticket.key) }
            guard let generated = makeRedactedImage(from: sourceImage, blockSize: blockSize, mode: mode) else {
                return
            }
            preblurredCache.store(
                generated,
                for: sourceImage,
                blockSize: blockSize,
                mode: mode,
                expectedEpoch: ticket.epoch
            )
        }
    }

    internal static var interactiveBlurCacheCount: Int {
        preblurredCache.count
    }

    internal static var maxInteractiveBlurCacheEntries: Int {
        PreblurredCache.maxEntries
    }

    internal static var interactiveBlurCacheBytes: Int {
        preblurredCache.totalBytes
    }

    internal static var maxInteractiveBlurCacheBytes: Int {
        get { preblurredCache.maxBytes }
        set { preblurredCache.maxBytes = newValue }
    }

    /// Quantizes continuous intensity-slider scrubbing to coarse steps so small
    /// intermediate slider ticks reuse the local preview without running
    /// Core Image blur on every tick.
    internal static func quantizedInteractiveSliderBlockSize(_ blockSize: CGFloat) -> CGFloat {
        max(4, (blockSize / 4).rounded() * 4)
    }

    internal static func normalizedCropRect(_ rect: CGRect, imageBounds: CGRect) -> CGRect {
        let clipped = rect.standardized.intersection(imageBounds)
        guard !clipped.isEmpty, imageBounds.width >= 1, imageBounds.height >= 1 else {
            return .null
        }
        let minX = min(max(imageBounds.minX, clipped.minX.rounded()), imageBounds.maxX - 1)
        let minY = min(max(imageBounds.minY, clipped.minY.rounded()), imageBounds.maxY - 1)
        let maxX = min(imageBounds.maxX, max(minX + 1, clipped.maxX.rounded()))
        let maxY = min(imageBounds.maxY, max(minY + 1, clipped.maxY.rounded()))
        return CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
    }

    /// Apply the selected redaction filter on the source image region.
    /// `rect` is in image coordinates (top-left origin, matching source image pixel dimensions).
    /// The CGContext is assumed to be in a flipped coordinate system (isFlipped NSView).
    /// - Parameters:
    ///   - isInteractive: When `true` and `mode == .blur`, reuses a cached low-resolution
    ///     pre-blurred full-source backdrop via O(1) clipped drawing so dragging/resizing incurs
    ///     zero per-frame `CIGaussianBlur` calls.
    ///   - isAdjustingIntensity: When `true` and `mode == .blur`, renders a quantized local-crop
    ///     preview without populating the full-image `preblurredCache` or overwriting the exact
    ///     `cachedRedacted` used by `copyForRendering()` and exports. `.pixelate` stays exact
    ///     because downsampling is cheap and 4px quantization would cause visible slider jumps.
    public func renderWithSource(
        in ctx: CGContext,
        sourceImage: CGImage,
        isInteractive: Bool = false,
        isAdjustingIntensity: Bool = false
    ) {
        guard rect.width > 0, rect.height > 0 else { return }

        if mode == .solid {
            render(in: ctx)
            return
        }

        // Redaction bounds already use source-image pixel coordinates with a top-left origin.
        // Normalize to integer pixels so sub-pixel jitter during interactive drags/zooms
        // does not repeatedly invalidate the cache.
        let imageBounds = CGRect(
            x: 0,
            y: 0,
            width: CGFloat(sourceImage.width),
            height: CGFloat(sourceImage.height)
        )
        let cropRect = Self.normalizedCropRect(rect, imageBounds: imageBounds)
        guard !cropRect.isEmpty else { return }

        if isAdjustingIntensity && mode == .blur {
            let previewBlockSize = Self.quantizedInteractiveSliderBlockSize(blockSize)
            let previewImage: CGImage?
            if let cached = cacheLock.withLock({ sliderPreviewCache }),
               cached.sourceImage === sourceImage,
               cached.cropRect == cropRect,
               cached.blockSize == previewBlockSize,
               cached.mode == .blur {
                previewImage = cached.image
            } else if let cropped = sourceImage.cropping(to: cropRect),
                      let generated = Self.makeRedactedImage(
                          from: cropped,
                          blockSize: previewBlockSize,
                          mode: .blur,
                          maxWorkDivisor: 8
                      ) {
                let entry = CacheEntry(
                    sourceImage: sourceImage,
                    cropRect: cropRect,
                    blockSize: previewBlockSize,
                    mode: .blur,
                    image: generated
                )
                cacheLock.withLock {
                    _blurFilterInvocationCount += 1
                    sliderPreviewCache = entry
                }
                previewImage = generated
            } else {
                previewImage = nil
            }
            guard let previewImage else { return }
            draw(previewImage, in: cropRect, context: ctx)
            return
        }

        if isInteractive && (mode == .blur || mode == .pixelate) {
            let preRedacted: CGImage?
            if let cachedFull = Self.preblurredCache.cachedImage(
                for: sourceImage,
                blockSize: blockSize,
                mode: mode
            ) {
                preRedacted = cachedFull
            } else if let generated = Self.makeRedactedImage(from: sourceImage, blockSize: blockSize, mode: mode) {
                cacheLock.withLock {
                    if mode == .blur {
                        _blurFilterInvocationCount += 1
                    } else {
                        _pixelateFilterInvocationCount += 1
                    }
                }
                Self.preblurredCache.store(generated, for: sourceImage, blockSize: blockSize, mode: mode)
                preRedacted = generated
            } else {
                preRedacted = nil
            }
            if let preRedacted {
                drawClippedFullImage(
                    preRedacted,
                    imageBounds: imageBounds,
                    clippedTo: cropRect,
                    interpolation: mode == .pixelate ? .none : .high,
                    context: ctx
                )
                return
            }
        }

        let redacted: CGImage?
        if let cached = cacheLock.withLock({ cachedRedacted }),
           cached.sourceImage === sourceImage,
           cached.cropRect == cropRect,
           cached.blockSize == blockSize,
           cached.mode == mode {
            cacheLock.withLock { sliderPreviewCache = nil }
            redacted = cached.image
        } else if let cropped = sourceImage.cropping(to: cropRect),
                  let generated = Self.makeRedactedImage(from: cropped, blockSize: blockSize, mode: mode) {
            let entry = CacheEntry(
                sourceImage: sourceImage,
                cropRect: cropRect,
                blockSize: blockSize,
                mode: mode,
                image: generated
            )
            cacheLock.withLock {
                if mode == .blur {
                    _blurFilterInvocationCount += 1
                } else if mode == .pixelate {
                    _pixelateFilterInvocationCount += 1
                }
                cachedRedacted = entry
                sliderPreviewCache = nil
            }
            redacted = generated
        } else {
            redacted = nil
        }

        guard let redacted else { return }
        draw(redacted, in: cropRect, context: ctx)
    }

    private static func makeRedactedImage(
        from image: CGImage,
        blockSize: CGFloat,
        mode: RedactionMode,
        maxWorkDivisor: Int = 4
    ) -> CGImage? {
        switch mode {
        case .pixelate:
            makeChunkyImage(from: image, blockSize: blockSize)
        case .blur:
            // Pixelating first leaves only block averages, so the blur can't be undone to reveal text.
            // Blur directly at a downsampled working size (<= 1/4 full resolution) and scale the
            // Gaussian radius proportionally; `draw(_:in:context:)` stretches it with `.high` quality.
            makeBlurredImage(from: image, blockSize: blockSize, maxWorkDivisor: maxWorkDivisor)
        case .solid:
            nil
        }
    }

    private func draw(_ image: CGImage, in rect: CGRect, context ctx: CGContext) {
        ctx.saveGState()
        ctx.interpolationQuality = mode == .pixelate ? .none : .high
        ctx.translateBy(x: rect.minX, y: rect.maxY)
        ctx.scaleBy(x: 1, y: -1)
        ctx.draw(image, in: CGRect(origin: .zero, size: rect.size))
        ctx.restoreGState()
    }

    private func drawClippedFullImage(
        _ fullImage: CGImage,
        imageBounds: CGRect,
        clippedTo cropRect: CGRect,
        interpolation: CGInterpolationQuality,
        context ctx: CGContext
    ) {
        ctx.saveGState()
        ctx.clip(to: cropRect)
        ctx.interpolationQuality = interpolation
        ctx.translateBy(x: imageBounds.minX, y: imageBounds.maxY)
        ctx.scaleBy(x: 1, y: -1)
        ctx.draw(fullImage, in: CGRect(origin: .zero, size: imageBounds.size))
        ctx.restoreGState()
    }

    private static func makeChunkyImage(from image: CGImage, blockSize: CGFloat) -> CGImage? {
        let block = max(4, Int(blockSize.rounded()))
        let tinyWidth = max(1, image.width / block)
        let tinyHeight = max(1, image.height / block)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue

        guard let downsampledContext = CGContext(
            data: nil,
            width: tinyWidth,
            height: tinyHeight,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ) else { return nil }
        downsampledContext.interpolationQuality = .low
        downsampledContext.draw(image, in: CGRect(x: 0, y: 0, width: tinyWidth, height: tinyHeight))
        guard let downsampled = downsampledContext.makeImage() else { return nil }

        let chunkyWidth = max(1, tinyWidth / 2)
        let chunkyHeight = max(1, tinyHeight / 2)
        guard let chunkyContext = CGContext(
            data: nil,
            width: chunkyWidth,
            height: chunkyHeight,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ) else { return nil }
        chunkyContext.interpolationQuality = .low
        chunkyContext.draw(downsampled, in: CGRect(x: 0, y: 0, width: chunkyWidth, height: chunkyHeight))
        return chunkyContext.makeImage()
    }

    private static func makeBlurredImage(
        from image: CGImage,
        blockSize: CGFloat,
        maxWorkDivisor: Int = 4
    ) -> CGImage? {
        guard let chunky = makeChunkyImage(from: image, blockSize: blockSize) else { return nil }
        if chunky.width <= 1 && chunky.height <= 1 {
            return chunky
        }

        // Work at <= 1/maxWorkDivisor of full resolution (and <= 4× chunky resolution, i.e. 4 samples per block)
        // so CIGaussianBlur processes 16×–600× fewer pixels while preserving smooth edges.
        let divisor = max(1, maxWorkDivisor)
        let maxDownsampledWidth = max(chunky.width, min(image.width, (image.width + divisor - 1) / divisor))
        let maxDownsampledHeight = max(chunky.height, min(image.height, (image.height + divisor - 1) / divisor))
        let workWidth = min(maxDownsampledWidth, chunky.width * 4)
        let workHeight = min(maxDownsampledHeight, chunky.height * 4)

        let fullRadius = max(4, blockSize * 0.9)
        let scaleX = CGFloat(workWidth) / CGFloat(image.width)
        let scaleY = CGFloat(workHeight) / CGFloat(image.height)
        let scaledRadius = max(0.5, fullRadius * min(scaleX, scaleY))

        let chunkyScaleX = CGFloat(workWidth) / CGFloat(chunky.width)
        let chunkyScaleY = CGFloat(workHeight) / CGFloat(chunky.height)
        let targetExtent = CGRect(x: 0, y: 0, width: workWidth, height: workHeight)
        let ciImage = CIImage(cgImage: chunky)
            .samplingNearest()
            .transformed(by: CGAffineTransform(scaleX: chunkyScaleX, y: chunkyScaleY))
            .cropped(to: targetExtent)

        let filter = CIFilter(name: "CIGaussianBlur")
        filter?.setValue(ciImage.clampedToExtent(), forKey: kCIInputImageKey)
        filter?.setValue(scaledRadius, forKey: kCIInputRadiusKey)
        guard let outputImage = filter?.outputImage?.cropped(to: targetExtent) else { return nil }
        return sharedCIContext.createCGImage(outputImage, from: targetExtent)
    }

    public func move(by delta: CGSize) {
        rect.origin.x += delta.width
        rect.origin.y += delta.height
    }

    public func copy() -> any AnnotationObject {
        let copy = PixelateObject(rect: rect, blockSize: blockSize, mode: mode)
        copy.style = style
        return copy
    }

    /// Creates a snapshot for background export/drag rendering that reuses
    /// `cachedRedacted` only when the exact cached parameters still match this
    /// object's current geometry, `blockSize`, and `mode`. Interactive slider
    /// previews are never copied.
    public func copyForRendering() -> any AnnotationObject {
        let copy = PixelateObject(rect: rect, blockSize: blockSize, mode: mode)
        copy.style = style
        if let exact = cacheLock.withLock({ cachedRedacted }),
           exact.blockSize == blockSize,
           exact.mode == mode {
            let sourceBounds = CGRect(
                x: 0,
                y: 0,
                width: CGFloat(exact.sourceImage.width),
                height: CGFloat(exact.sourceImage.height)
            )
            if exact.cropRect == Self.normalizedCropRect(rect, imageBounds: sourceBounds) {
                copy.cachedRedacted = exact
            }
        }
        return copy
    }
}
