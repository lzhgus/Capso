import Accelerate
import CoreGraphics
import Foundation
import os
import Synchronization

public final class PixelateObject: AnnotationObject, TrackedAnnotationObject, @unchecked Sendable {
    private static let deviceRGB = CGColorSpaceCreateDeviceRGB()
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

        private struct State {
            var entries: [Entry] = []
            var inFlightPrewarms: Set<PrewarmKey> = []
            var clearEpoch: UInt64 = 0
            var maxBytes: Int = PreblurredCache.defaultMaxBytes
        }

        private let stateLock = OSAllocatedUnfairLock(initialState: State())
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
        private static func totalRetainedBytes(_ entries: [Entry]) -> Int {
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

        private static func trim(_ state: inout State) {
            if state.entries.count > Self.maxEntries {
                state.entries.removeFirst(state.entries.count - Self.maxEntries)
            }
            // Enforce byte budget while keeping at least the most recent entry so
            // dragging a single large (e.g. 5K) image still hits the interactive cache.
            while state.entries.count > 1 && totalRetainedBytes(state.entries) > state.maxBytes {
                state.entries.removeFirst()
            }
        }

        func cachedImage(for sourceImage: CGImage, blockSize: CGFloat, mode: RedactionMode) -> CGImage? {
            stateLock.withLock { state in
                guard let index = state.entries.firstIndex(where: {
                    $0.sourceImage === sourceImage
                        && $0.sourceWidth == sourceImage.width
                        && $0.sourceHeight == sourceImage.height
                        && $0.blockSize == blockSize
                        && $0.mode == mode
                }) else {
                    return nil
                }
                let entry = state.entries.remove(at: index)
                state.entries.append(entry)
                return entry.blurredImage
            }
        }

        func beginPrewarmIfNeeded(
            for sourceImage: CGImage,
            blockSize: CGFloat,
            mode: RedactionMode
        ) -> (key: PrewarmKey, epoch: UInt64)? {
            stateLock.withLock { state in
                let alreadyCached = state.entries.contains {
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
                guard state.inFlightPrewarms.insert(key).inserted else { return nil }
                return (key: key, epoch: state.clearEpoch)
            }
        }

        func finishPrewarm(_ key: PrewarmKey) {
            stateLock.withLock { state in
                _ = state.inFlightPrewarms.remove(key)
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
            stateLock.withLock { state in
                if let expectedEpoch, state.clearEpoch != expectedEpoch {
                    return
                }
                state.entries.removeAll {
                    $0.sourceImage === sourceImage
                        && $0.sourceWidth == sourceImage.width
                        && $0.sourceHeight == sourceImage.height
                        && $0.blockSize == blockSize
                        && $0.mode == mode
                }
                state.entries.append(Entry(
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
                Self.trim(&state)
            }
        }

        func clear(for sourceImage: CGImage?) {
            stateLock.withLock { state in
                state.clearEpoch &+= 1
                if let sourceImage {
                    state.entries.removeAll { $0.sourceImage === sourceImage }
                } else {
                    state.entries.removeAll()
                }
            }
        }

        func clear(sourceIdentifier: ObjectIdentifier) {
            stateLock.withLock { state in
                state.clearEpoch &+= 1
                state.entries.removeAll { $0.sourceIdentifier == sourceIdentifier }
            }
        }

        var count: Int {
            stateLock.withLock { $0.entries.count }
        }

        var totalBytes: Int {
            stateLock.withLock { Self.totalRetainedBytes($0.entries) }
        }

        var maxBytes: Int {
            get { stateLock.withLock { $0.maxBytes } }
            set {
                stateLock.withLock { state in
                    state.maxBytes = max(1, newValue)
                    Self.trim(&state)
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

    private struct CacheState {
        var cachedRedacted: CacheEntry?
        /// Transient quantized local preview used only while scrubbing the intensity
        /// slider. Kept strictly separate from `cachedRedacted` so approximate
        /// previews can never leak into `copyForRendering()` or final exports.
        var sliderPreviewCache: CacheEntry?
        var blurFilterInvocationCount = 0
        var pixelateFilterInvocationCount = 0
    }

    public let id = ObjectID()
    internal let spatialTag = AnnotationMutationTracker.allocateTag()
    private let _mutationRevision = Atomic<UInt64>(0)
    internal var lastCapturedDragSessionID: UInt64 = 0

    internal var mutationRevision: UInt64 {
        _mutationRevision.load(ordering: .relaxed)
    }

    @inline(__always)
    private func willMutate() {
        AnnotationMutationTracker.willMutate(self)
    }

    @inline(__always)
    private func didMutate() {
        _mutationRevision.wrappingAdd(1, ordering: .relaxed)
        AnnotationMutationTracker.didMutate(tag: spatialTag)
    }

    public var style: StrokeStyle {
        willSet { willMutate() }
        didSet { didMutate() }
    }
    public var rect: CGRect {
        willSet { willMutate() }
        didSet { didMutate() }
    }
    public var blockSize: CGFloat = 12 {
        willSet { willMutate() }
        didSet { didMutate() }
    }
    public var mode: RedactionMode {
        willSet { willMutate() }
        didSet { didMutate() }
    }
    /// Optional per-instance test seam for simulating `makeRedactedImage` failures
    /// without mutating global state across concurrent test suites.
    internal var redactedImageFactoryForTesting: (@Sendable (CGImage, CGFloat, RedactionMode, Int) -> CGImage?)?
    private let cacheLock = OSAllocatedUnfairLock(initialState: CacheState())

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
        cacheLock.withLock { $0.cachedRedacted?.image }
    }

    internal var cachedCropRect: CGRect? {
        cacheLock.withLock { $0.cachedRedacted?.cropRect }
    }

    internal var blurFilterInvocationCount: Int {
        cacheLock.withLock { $0.blurFilterInvocationCount }
    }

    internal var pixelateFilterInvocationCount: Int {
        cacheLock.withLock { $0.pixelateFilterInvocationCount }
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
    /// blur on every tick.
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
            if let cached = cacheLock.withLock({ $0.sliderPreviewCache }),
               cached.sourceImage === sourceImage,
               cached.cropRect == cropRect,
               cached.blockSize == previewBlockSize,
               cached.mode == .blur {
                previewImage = cached.image
            } else if let cropped = sourceImage.cropping(to: cropRect),
                      let generated = makeRedactedImageForInstance(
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
                cacheLock.withLock { state in
                    state.blurFilterInvocationCount += 1
                    state.sliderPreviewCache = entry
                }
                previewImage = generated
            } else {
                previewImage = nil
            }
            guard let previewImage else {
                drawFailClosedSolidBlock(in: cropRect, context: ctx)
                return
            }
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
            } else if let generated = makeRedactedImageForInstance(from: sourceImage, blockSize: blockSize, mode: mode) {
                cacheLock.withLock { state in
                    if mode == .blur {
                        state.blurFilterInvocationCount += 1
                    } else {
                        state.pixelateFilterInvocationCount += 1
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
        if let cached = cacheLock.withLock({ $0.cachedRedacted }),
           cached.sourceImage === sourceImage,
           cached.cropRect == cropRect,
           cached.blockSize == blockSize,
           cached.mode == mode {
            cacheLock.withLock { $0.sliderPreviewCache = nil }
            redacted = cached.image
        } else if let cropped = sourceImage.cropping(to: cropRect),
                  let generated = makeRedactedImageForInstance(from: cropped, blockSize: blockSize, mode: mode) {
            let entry = CacheEntry(
                sourceImage: sourceImage,
                cropRect: cropRect,
                blockSize: blockSize,
                mode: mode,
                image: generated
            )
            cacheLock.withLock { state in
                if mode == .blur {
                    state.blurFilterInvocationCount += 1
                } else if mode == .pixelate {
                    state.pixelateFilterInvocationCount += 1
                }
                state.cachedRedacted = entry
                state.sliderPreviewCache = nil
            }
            redacted = generated
        } else {
            redacted = nil
        }

        guard let redacted else {
            drawFailClosedSolidBlock(in: cropRect, context: ctx)
            return
        }
        draw(redacted, in: cropRect, context: ctx)
    }

    private func drawFailClosedSolidBlock(in cropRect: CGRect, context ctx: CGContext) {
        ctx.saveGState()
        ctx.setBlendMode(.normal)
        ctx.setAlpha(1.0)
        ctx.setFillColor(CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 1))
        ctx.fill(cropRect)
        ctx.restoreGState()
    }

    private func makeRedactedImageForInstance(
        from image: CGImage,
        blockSize: CGFloat,
        mode: RedactionMode,
        maxWorkDivisor: Int = 4
    ) -> CGImage? {
        if let factory = redactedImageFactoryForTesting {
            return factory(image, blockSize, mode, maxWorkDivisor)
        }
        return Self.makeRedactedImage(from: image, blockSize: blockSize, mode: mode, maxWorkDivisor: maxWorkDivisor)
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
            // Blur directly at a downsampled working size (<= 1/4 full resolution) using Accelerate
            // vImage separable Gaussian convolution (zero GPU/CIContext round-trip); `draw(_:in:context:)`
            // stretches it smoothly with `.high` quality.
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

    /// Downsamples `image` directly into `chunkyCtx` (or returns raw RGBA8 buffer)
    /// without allocating an intermediate `CGImage` or extra zero-filled buffers.
    private static func makeChunkyContext(from image: CGImage, blockSize: CGFloat) -> (ctx: CGContext, width: Int, height: Int)? {
        let block = max(4, Int(blockSize.rounded()))
        let tinyWidth = max(1, image.width / block)
        let tinyHeight = max(1, image.height / block)
        let chunkyWidth = max(1, tinyWidth / 2)
        let chunkyHeight = max(1, tinyHeight / 2)

        if chunkyWidth == tinyWidth && chunkyHeight == tinyHeight {
            guard let ctx = CGContext(
                data: nil,
                width: tinyWidth,
                height: tinyHeight,
                bitsPerComponent: 8,
                bytesPerRow: tinyWidth * 4,
                space: Self.deviceRGB,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else { return nil }
            ctx.interpolationQuality = .low
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: tinyWidth, height: tinyHeight))
            return (ctx, chunkyWidth, chunkyHeight)
        }

        let tinyBytesPerRow = tinyWidth * 4
        let tinyRaw = UnsafeMutableRawPointer.allocate(byteCount: tinyBytesPerRow * tinyHeight, alignment: 16)
        defer { tinyRaw.deallocate() }

        guard let tinyCtx = CGContext(
            data: tinyRaw,
            width: tinyWidth,
            height: tinyHeight,
            bitsPerComponent: 8,
            bytesPerRow: tinyBytesPerRow,
            space: Self.deviceRGB,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        tinyCtx.setBlendMode(.copy)
        tinyCtx.interpolationQuality = .low
        tinyCtx.draw(image, in: CGRect(x: 0, y: 0, width: tinyWidth, height: tinyHeight))

        let chunkyBytesPerRow = chunkyWidth * 4
        guard let chunkyCtx = CGContext(
            data: nil,
            width: chunkyWidth,
            height: chunkyHeight,
            bitsPerComponent: 8,
            bytesPerRow: chunkyBytesPerRow,
            space: Self.deviceRGB,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ), let dstRaw = chunkyCtx.data else { return nil }

        if tinyWidth == chunkyWidth * 2 && tinyHeight == chunkyHeight * 2 {
            let src = tinyRaw.assumingMemoryBound(to: UInt8.self)
            let dst = dstRaw.assumingMemoryBound(to: UInt8.self)
            for y in 0..<chunkyHeight {
                let row0 = src.advanced(by: (y &* 2) &* tinyBytesPerRow)
                let row1 = row0.advanced(by: tinyBytesPerRow)
                let outRow = dst.advanced(by: y &* chunkyBytesPerRow)
                for x in 0..<chunkyWidth {
                    let s0 = x &* 8
                    let s1 = s0 &+ 4
                    let d = x &* 4
                    outRow[d] = UInt8((Int(row0[s0]) &+ Int(row0[s1]) &+ Int(row1[s0]) &+ Int(row1[s1]) &+ 2) >> 2)
                    outRow[d &+ 1] = UInt8((Int(row0[s0 &+ 1]) &+ Int(row0[s1 &+ 1]) &+ Int(row1[s0 &+ 1]) &+ Int(row1[s1 &+ 1]) &+ 2) >> 2)
                    outRow[d &+ 2] = UInt8((Int(row0[s0 &+ 2]) &+ Int(row0[s1 &+ 2]) &+ Int(row1[s0 &+ 2]) &+ Int(row1[s1 &+ 2]) &+ 2) >> 2)
                    outRow[d &+ 3] = UInt8((Int(row0[s0 &+ 3]) &+ Int(row0[s1 &+ 3]) &+ Int(row1[s0 &+ 3]) &+ Int(row1[s1 &+ 3]) &+ 2) >> 2)
                }
            }
        } else {
            var srcV = vImage_Buffer(
                data: tinyRaw,
                height: vImagePixelCount(tinyHeight),
                width: vImagePixelCount(tinyWidth),
                rowBytes: tinyBytesPerRow
            )
            var dstV = vImage_Buffer(
                data: dstRaw,
                height: vImagePixelCount(chunkyHeight),
                width: vImagePixelCount(chunkyWidth),
                rowBytes: chunkyBytesPerRow
            )
            guard vImageScale_ARGB8888(&srcV, &dstV, nil, vImage_Flags(kvImageNoFlags)) == kvImageNoError else {
                return nil
            }
        }

        return (chunkyCtx, chunkyWidth, chunkyHeight)
    }

    private static func makeChunkyImage(from image: CGImage, blockSize: CGFloat) -> CGImage? {
        guard let chunky = makeChunkyContext(from: image, blockSize: blockSize) else { return nil }
        return chunky.ctx.makeImage()
    }

    private static func makeBlurredImage(
        from image: CGImage,
        blockSize: CGFloat,
        maxWorkDivisor: Int = 4
    ) -> CGImage? {
        guard let chunky = makeChunkyContext(from: image, blockSize: blockSize),
              let chunkyData = chunky.ctx.data else { return nil }
        if chunky.width <= 1 && chunky.height <= 1 {
            return chunky.ctx.makeImage()
        }

        // Work at <= 1/maxWorkDivisor of full resolution (and <= 4× chunky resolution, i.e. 4 samples per block)
        // so the blur processes 16×–600× fewer pixels while preserving smooth edges.
        let divisor = max(1, maxWorkDivisor)
        let maxDownsampledWidth = max(chunky.width, min(image.width, (image.width + divisor - 1) / divisor))
        let maxDownsampledHeight = max(chunky.height, min(image.height, (image.height + divisor - 1) / divisor))
        let workWidth = min(maxDownsampledWidth, chunky.width * 4)
        let workHeight = min(maxDownsampledHeight, chunky.height * 4)

        let fullRadius = max(4, blockSize * 0.9)
        let scaleX = CGFloat(workWidth) / CGFloat(image.width)
        let scaleY = CGFloat(workHeight) / CGFloat(image.height)
        let scaledRadius = max(0.5, fullRadius * min(scaleX, scaleY))

        let workBytesPerRow = workWidth * 4
        guard let workCtx = CGContext(
            data: nil,
            width: workWidth,
            height: workHeight,
            bitsPerComponent: 8,
            bytesPerRow: workBytesPerRow,
            space: Self.deviceRGB,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ), let workData = workCtx.data else {
            return nil
        }

        // Nearest-neighbor upscale from chunky grid into work buffer (matches CIImage.samplingNearest()).
        let dstPixels = workData.assumingMemoryBound(to: UInt32.self)
        let srcPixels = chunkyData.assumingMemoryBound(to: UInt32.self)
        var xMap = [Int](repeating: 0, count: workWidth)
        let invScaleX = Double(chunky.width) / Double(workWidth)
        for x in 0..<workWidth {
            xMap[x] = min(chunky.width - 1, Int((Double(x) + 0.5) * invScaleX))
        }
        let invScaleY = Double(chunky.height) / Double(workHeight)
        for y in 0..<workHeight {
            let sy = min(chunky.height - 1, Int((Double(y) + 0.5) * invScaleY))
            let srcRowOffset = sy &* chunky.width
            let dstRowOffset = y &* workWidth
            for x in 0..<workWidth {
                dstPixels[dstRowOffset &+ x] = srcPixels[srcRowOffset &+ xMap[x]]
            }
        }

        // O(1)-per-pixel 3-pass vImageBoxConvolve_ARGB8888 (Peter Kovesi exact variance-matched
        // Gaussian approximation): combines horizontal+vertical passes in a single NEON call per pass
        // with `kvImageEdgeExtend` (no dark fringes) and zero GPU/CIContext round-trip.
        let boxSizes = Self.gaussianBoxSizes(sigma: Double(scaledRadius))
        let tempByteCount = workBytesPerRow * workHeight
        let tempRaw = UnsafeMutableRawPointer.allocate(byteCount: tempByteCount, alignment: 16)
        defer { tempRaw.deallocate() }

        var bgColor: [UInt8] = [0, 0, 0, 0]
        let flags = vImage_Flags(kvImageEdgeExtend)
        var workV = vImage_Buffer(
            data: workData,
            height: vImagePixelCount(workHeight),
            width: vImagePixelCount(workWidth),
            rowBytes: workBytesPerRow
        )
        var tempV = vImage_Buffer(
            data: tempRaw,
            height: vImagePixelCount(workHeight),
            width: vImagePixelCount(workWidth),
            rowBytes: workBytesPerRow
        )

        let maxK = max(boxSizes.0, max(boxSizes.1, boxSizes.2))
        let scratchSize = max(0, vImageBoxConvolve_ARGB8888(
            &workV, &tempV, nil, 0, 0, maxK, maxK, &bgColor,
            flags | vImage_Flags(kvImageGetTempBufferSize)
        ))
        let scratchBuf = scratchSize > 0 ? UnsafeMutableRawPointer.allocate(byteCount: scratchSize, alignment: 16) : nil
        defer { scratchBuf?.deallocate() }

        // Pass 1: work -> temp, Pass 2: temp -> work, Pass 3: work -> temp, then copy temp -> work
        // (or if Pass 3 is 1×1 identity, stop after Pass 2 directly in work!).
        guard vImageBoxConvolve_ARGB8888(&workV, &tempV, scratchBuf, 0, 0, boxSizes.0, boxSizes.0, &bgColor, flags) == kvImageNoError,
              vImageBoxConvolve_ARGB8888(&tempV, &workV, scratchBuf, 0, 0, boxSizes.1, boxSizes.1, &bgColor, flags) == kvImageNoError else {
            return nil
        }
        if boxSizes.2 > 1 {
            guard vImageBoxConvolve_ARGB8888(&workV, &tempV, scratchBuf, 0, 0, boxSizes.2, boxSizes.2, &bgColor, flags) == kvImageNoError else {
                return nil
            }
            memcpy(workData, tempRaw, tempByteCount)
        }
        return workCtx.makeImage()
    }

    /// Computes 3 odd box kernel widths whose combined variance matches a Gaussian of `sigma`.
    private static func gaussianBoxSizes(sigma: Double) -> (UInt32, UInt32, UInt32) {
        let s = max(0.5, sigma)
        let n = 3.0
        let wIdeal = sqrt((12.0 * s * s / n) + 1.0)
        var wl = Int(floor(wIdeal))
        if wl % 2 == 0 { wl -= 1 }
        wl = max(1, wl)
        let wu = wl + 2
        let mIdeal = (12.0 * s * s - n * Double(wl * wl) - 4.0 * n * Double(wl) - 3.0 * n) / (-4.0 * Double(wl) - 4.0)
        let m = max(0, min(3, Int(mIdeal.rounded())))
        let k0 = UInt32(0 < m ? wl : wu)
        let k1 = UInt32(1 < m ? wl : wu)
        let k2 = UInt32(2 < m ? wl : wu)
        // Put the smallest kernel last so a 1×1 third pass can be skipped cleanly.
        let sorted = [k0, k1, k2].sorted(by: >)
        return (sorted[0], sorted[1], sorted[2])
    }

    public func move(by delta: CGSize) {
        rect = rect.offsetBy(dx: delta.width, dy: delta.height)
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
        if let exact = cacheLock.withLock({ $0.cachedRedacted }),
           exact.blockSize == blockSize,
           exact.mode == mode {
            let sourceBounds = CGRect(
                x: 0,
                y: 0,
                width: CGFloat(exact.sourceImage.width),
                height: CGFloat(exact.sourceImage.height)
            )
            if exact.cropRect == Self.normalizedCropRect(rect, imageBounds: sourceBounds) {
                copy.cacheLock.withLock { $0.cachedRedacted = exact }
            }
        }
        return copy
    }
}
