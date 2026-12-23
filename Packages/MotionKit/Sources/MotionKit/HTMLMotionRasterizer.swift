// Packages/MotionKit/Sources/MotionKit/HTMLMotionRasterizer.swift

import AppKit
import CoreGraphics
import CoreImage
import CryptoKit
import EditorKit
import Foundation
import os
import WebKit

/// Errors thrown during offscreen HTML motion rasterization.
public enum HTMLMotionRasterizerError: Error, LocalizedError, Sendable, Equatable {
    case invalidCanvasSize(CGSize)
    case webViewLoadFailed(String)
    case webViewLoadTimedOut
    case rasterizerShutDown
    case scriptEvaluationFailed(String)
    case snapshotFailed(String)
    case cgImageConversionFailed

    public var errorDescription: String? {
        switch self {
        case .invalidCanvasSize(let size):
            return "Invalid canvas size for HTML motion rasterization: \(Int(size.width))x\(Int(size.height))."
        case .webViewLoadFailed(let reason):
            return "Offscreen WKWebView failed to load HTML motion template: \(reason)"
        case .webViewLoadTimedOut:
            return "Timed out waiting for offscreen WKWebView to finish loading HTML template."
        case .rasterizerShutDown:
            return "HTML motion rasterizer has been permanently shut down."
        case .scriptEvaluationFailed(let reason):
            return "Failed to evaluate HTML motion runtime script: \(reason)"
        case .snapshotFailed(let reason):
            return "WKWebView snapshot failed: \(reason)"
        case .cgImageConversionFailed:
            return "Failed to extract RGBA CGImage from WKWebView snapshot."
        }
    }
}

/// Immutable, validated HTML motion template prepared for repeated frame rendering.
public struct PreparedHTMLTemplate: Sendable, Equatable {
    public static let currentValidationRuleVersion = 1

    public let html: String
    public let schema: [HTMLParamSchema]
    public let templateHash: String
    public let validationRuleVersion: Int

    public init(
        html: String,
        schema: [HTMLParamSchema],
        templateHash: String,
        validationRuleVersion: Int = PreparedHTMLTemplate.currentValidationRuleVersion
    ) {
        self.html = html
        self.schema = schema
        self.templateHash = templateHash
        self.validationRuleVersion = validationRuleVersion
    }
}

/// Diagnostic counters exposed by `HTMLMotionRasterizer` for profiling and testing cache behavior.
public struct HTMLMotionRasterizerStats: Sendable, Equatable {
    public let cacheHits: Int
    public let cacheMisses: Int
    public let snapshotCount: Int
    public let cachedFrameCount: Int
    public let cachedBytes: Int

    public init(
        cacheHits: Int,
        cacheMisses: Int,
        snapshotCount: Int,
        cachedFrameCount: Int,
        cachedBytes: Int = 0
    ) {
        self.cacheHits = cacheHits
        self.cacheMisses = cacheMisses
        self.snapshotCount = snapshotCount
        self.cachedFrameCount = cachedFrameCount
        self.cachedBytes = cachedBytes
    }
}

/// Offscreen `WKWebView` rasterizer implementing `EditorKit.HTMLFrameRasterizing`.
///
/// Manages a pool of transparent, non-persistent offscreen `WKWebView` instances on `@MainActor`,
/// enforces 100% offline execution via static validation + compiled `WKContentRuleList`,
/// quantizes `localTime` to 1/60s buckets, and maintains a byte-bounded LRU cache of rendered frames.
public final class HTMLMotionRasterizer: HTMLFrameRasterizing, Sendable {

    /// Default per-instance byte budget for cached RGBA frames (128 MiB).
    public static let defaultMaxCacheBytes: Int = 128 * 1024 * 1024

    typealias OfflineRuleListCompiler = @MainActor @Sendable () async throws -> WKContentRuleList

    private let quantizationFPS: Double
    private let cacheStore: LockedCacheStore
    private let engine: MainActorRasterEngine

    /// Creates an HTML motion rasterizer.
    ///
    /// - Parameters:
    ///   - maxCacheEntries: Maximum number of quantized frames retained in the LRU cache.
    ///   - maxCacheBytes: Hard byte budget for cached RGBA frame pixel storage (default 128 MiB).
    ///   - quantizationFPS: Frame-rate grid used to quantize `localTime` (default `60.0` = 1/60s buckets).
    ///   - maxPoolSize: Maximum number of offscreen `WKWebView` instances kept in the pool.
    public convenience init(
        maxCacheEntries: Int = 128,
        maxCacheBytes: Int = HTMLMotionRasterizer.defaultMaxCacheBytes,
        quantizationFPS: Double = 60.0,
        maxPoolSize: Int = 2
    ) {
        self.init(
            maxCacheEntries: maxCacheEntries,
            maxCacheBytes: maxCacheBytes,
            quantizationFPS: quantizationFPS,
            maxPoolSize: maxPoolSize,
            offlineRuleListCompiler: {
                try await HTMLMotionValidator.compileOfflineContentRuleList()
            },
            onSlotWaiterEnqueued: nil,
            onStripFrameCaptured: nil
        )
    }

    internal init(
        maxCacheEntries: Int = 128,
        maxCacheBytes: Int = HTMLMotionRasterizer.defaultMaxCacheBytes,
        quantizationFPS: Double = 60.0,
        maxPoolSize: Int = 2,
        offlineRuleListCompiler: @escaping OfflineRuleListCompiler = {
            try await HTMLMotionValidator.compileOfflineContentRuleList()
        },
        onSlotWaiterEnqueued: (@MainActor @Sendable () -> Void)? = nil,
        onStripFrameCaptured: (@MainActor @Sendable (_ completedCount: Int) -> Void)? = nil
    ) {
        let safeEntries = max(1, maxCacheEntries)
        let safeBytes = max(0, maxCacheBytes)
        let safeFPS = max(1.0, quantizationFPS)
        let store = LockedCacheStore(maxCacheEntries: safeEntries, maxCacheBytes: safeBytes)
        self.quantizationFPS = safeFPS
        self.cacheStore = store
        self.engine = MainActorRasterEngine(
            cacheStore: store,
            quantizationFPS: safeFPS,
            maxPoolSize: max(1, maxPoolSize),
            offlineRuleListCompiler: offlineRuleListCompiler,
            onSlotWaiterEnqueued: onSlotWaiterEnqueued,
            onStripFrameCaptured: onStripFrameCaptured
        )
    }

    /// Synchronous, lock-guarded cache lookup returning a cached `CIImage` at 1.0x output scale
    /// with zero `async` suspension and zero `@MainActor` hop.
    public func cachedFrame(
        payload: HTMLOverlayPayload,
        localTime: TimeInterval,
        duration: TimeInterval,
        canvasSize: CGSize
    ) -> CIImage? {
        cachedFrame(
            payload: payload,
            localTime: localTime,
            duration: duration,
            canvasSize: canvasSize,
            outputScale: 1.0
        )
    }

    /// Synchronous, lock-guarded cache lookup returning a cached `CIImage` with zero `async`
    /// suspension and zero `@MainActor` hop. Returns `nil` on cache miss or after shutdown.
    public func cachedFrame(
        payload: HTMLOverlayPayload,
        localTime: TimeInterval,
        duration: TimeInterval,
        canvasSize: CGSize,
        outputScale: CGFloat
    ) -> CIImage? {
        guard let geometry = RasterGeometry.resolve(
            rect: payload.rect,
            canvasSize: canvasSize,
            outputScale: outputScale
        ) else {
            return nil
        }
        let quantized = RasterGeometry.quantize(
            localTime: localTime,
            duration: duration,
            fps: quantizationFPS
        )
        return cacheStore.lookupCIImage(
            payload: payload,
            quantizedTimeBucket: quantized.timeBucket,
            quantizedDurationBucket: quantized.durationBucket,
            geometry: geometry
        )
    }

    /// Renders a single frame of an HTML motion overlay.
    ///
    /// - Parameter canvasSize: Full composition canvas dimensions in pixels. The rasterizer
    ///   multiplies `canvasSize` by `payload.rect` exactly once to derive the overlay's layout size.
    public func renderFrame(
        payload: HTMLOverlayPayload,
        localTime: TimeInterval,
        duration: TimeInterval,
        canvasSize: CGSize
    ) async throws -> CIImage {
        try await renderFrame(
            payload: payload,
            localTime: localTime,
            duration: duration,
            canvasSize: canvasSize,
            outputScale: 1.0
        )
    }

    /// Renders a single frame of an HTML motion overlay laid out at `canvasSize` and
    /// rasterized into an output bitmap scaled by `outputScale` (clamped to `(0, 1]`).
    public func renderFrame(
        payload: HTMLOverlayPayload,
        localTime: TimeInterval,
        duration: TimeInterval,
        canvasSize: CGSize,
        outputScale: CGFloat
    ) async throws -> CIImage {
        if let cached = cachedFrame(
            payload: payload,
            localTime: localTime,
            duration: duration,
            canvasSize: canvasSize,
            outputScale: outputScale
        ) {
            return cached
        }
        return try await engine.renderCIImage(
            payload: payload,
            localTime: localTime,
            duration: duration,
            canvasSize: canvasSize,
            outputScale: outputScale
        )
    }

    /// Batch-rasterizes a strip of timestamps for the same payload and canvas size at 1.0x scale.
    public func renderFrames(
        payload: HTMLOverlayPayload,
        localTimes: [TimeInterval],
        duration: TimeInterval,
        canvasSize: CGSize
    ) async throws -> [CIImage] {
        try await renderFrames(
            payload: payload,
            localTimes: localTimes,
            duration: duration,
            canvasSize: canvasSize,
            outputScale: 1.0
        )
    }

    /// Batch-rasterizes a strip of timestamps for the same payload, canvas size, and output scale.
    /// Loads HTML and applies parameters once per strip, skips already-cached frames under a single
    /// lock, steps `seek(t)` across uncached timestamps on one reused `WKWebView`, and inserts
    /// rendered frames under a single lock.
    public func renderFrames(
        payload: HTMLOverlayPayload,
        localTimes: [TimeInterval],
        duration: TimeInterval,
        canvasSize: CGSize,
        outputScale: CGFloat
    ) async throws -> [CIImage] {
        guard !cacheStore.isShutDown() else {
            throw HTMLMotionRasterizerError.rasterizerShutDown
        }
        guard let geometry = RasterGeometry.resolve(
            rect: payload.rect,
            canvasSize: canvasSize,
            outputScale: outputScale
        ) else {
            throw HTMLMotionRasterizerError.invalidCanvasSize(canvasSize)
        }
        if localTimes.isEmpty {
            return []
        }

        let sanitizedDuration = duration.isFinite ? max(0, duration) : 0
        let durationBucket = Int((sanitizedDuration * quantizationFPS).rounded())

        let preloaded: [CIImage?]?
        switch cacheStore.lookupBatchCIImages(
            payload: payload,
            localTimes: localTimes,
            fps: quantizationFPS,
            durationBucket: durationBucket,
            geometry: geometry
        ) {
        case .allHit(let images):
            return images
        case .partial(let partialImages):
            preloaded = partialImages
        case .uninitialized:
            preloaded = nil
        }

        var timeBuckets: [Int] = []
        timeBuckets.reserveCapacity(localTimes.count)
        for localTime in localTimes {
            let sanitized = localTime.isFinite ? max(0, localTime) : 0
            timeBuckets.append(Int((sanitized * quantizationFPS).rounded()))
        }

        return try await engine.renderBatchCIImages(
            payload: payload,
            timeBuckets: timeBuckets,
            durationBucket: durationBucket,
            sanitizedDuration: sanitizedDuration,
            geometry: geometry,
            preloaded: preloaded
        )
    }

    /// Pre-renders and caches a strip of timestamps at 1.0x output scale.
    public func prewarmFrames(
        payload: HTMLOverlayPayload,
        localTimes: [TimeInterval],
        duration: TimeInterval,
        canvasSize: CGSize
    ) async throws {
        try await prewarmFrames(
            payload: payload,
            localTimes: localTimes,
            duration: duration,
            canvasSize: canvasSize,
            outputScale: 1.0
        )
    }

    /// Pre-renders and caches a strip of timestamps for the same payload, canvas size, and output scale.
    public func prewarmFrames(
        payload: HTMLOverlayPayload,
        localTimes: [TimeInterval],
        duration: TimeInterval,
        canvasSize: CGSize,
        outputScale: CGFloat
    ) async throws {
        guard !cacheStore.isShutDown() else {
            throw HTMLMotionRasterizerError.rasterizerShutDown
        }
        guard let geometry = RasterGeometry.resolve(
            rect: payload.rect,
            canvasSize: canvasSize,
            outputScale: outputScale
        ) else {
            throw HTMLMotionRasterizerError.invalidCanvasSize(canvasSize)
        }
        if localTimes.isEmpty {
            return
        }

        let sanitizedDuration = duration.isFinite ? max(0, duration) : 0
        let durationBucket = Int((sanitizedDuration * quantizationFPS).rounded())

        if cacheStore.checkBatchAllCached(
            payload: payload,
            localTimes: localTimes,
            fps: quantizationFPS,
            durationBucket: durationBucket,
            geometry: geometry
        ) {
            return
        }

        var timeBuckets: [Int] = []
        timeBuckets.reserveCapacity(localTimes.count)
        for localTime in localTimes {
            let sanitized = localTime.isFinite ? max(0, localTime) : 0
            timeBuckets.append(Int((sanitized * quantizationFPS).rounded()))
        }

        try await engine.prewarmBatch(
            payload: payload,
            timeBuckets: timeBuckets,
            durationBucket: durationBucket,
            sanitizedDuration: sanitizedDuration,
            geometry: geometry
        )
    }

    /// Returns current cache hit/miss, byte usage, and snapshot statistics.
    public func stats() async -> HTMLMotionRasterizerStats {
        cacheStore.stats()
    }

    /// Permanently shuts down the rasterizer, cancelling queued work, tearing down host windows
    /// and WebViews, clearing all caches, and rejecting any subsequent or stale writes.
    public func shutdown() async {
        await engine.shutdown()
    }

    /// Diagnostic counter for template preparation cache misses (tests only).
    internal func templatePreparationCount() async -> Int {
        await engine.templatePreparationCount
    }

    /// Triggers the memory pressure handler directly (tests only).
    internal func simulateMemoryPressureForTesting() async {
        await engine.handleMemoryPressure()
    }

    /// Active pooled WebView slot count (tests only).
    internal func activeSlotCountForTesting() async -> Int {
        await engine.activeSlotCount
    }

    /// Pending waiter count queued on busy slots (tests only).
    internal func pendingSlotWaiterCountForTesting() async -> Int {
        await engine.pendingSlotWaiterCount
    }

    /// Simulates WebKit terminating the WebContent process on all active pooled slots (tests only).
    internal func simulateWebContentProcessTerminationForTesting() async {
        await engine.simulateWebContentProcessTermination()
    }

    /// Synchronous lock-guarded cache stats snapshot for inspecting streaming eviction mid-strip (tests only).
    internal func statsSnapshotForTesting() -> HTMLMotionRasterizerStats {
        cacheStore.stats()
    }
}

// MARK: - Bounded Background RGBA Normalizer

internal enum HTMLMotionImageNormalizer {
    private static let normalizationQueue: OperationQueue = {
        let queue = OperationQueue()
        queue.name = "com.capso.motionkit.rgba-normalizer"
        queue.qualityOfService = .userInitiated
        queue.maxConcurrentOperationCount = 2
        return queue
    }()

    /// Computes exact pixel buffer byte cost with overflow protection.
    static func imageByteCost(_ image: CGImage) -> Int? {
        let rowBytes = image.bytesPerRow
        let height = image.height
        guard rowBytes > 0, height > 0 else { return nil }
        let (product, overflow) = rowBytes.multipliedReportingOverflow(by: height)
        return overflow ? nil : product
    }

    /// Returns `true` when `image` already satisfies exact pixel dimensions and a
    /// Core Image zero-copy compatible 8-bit 32-bpp RGB layout (either RGBA8
    /// `premultipliedLast` or native macOS BGRA8 `premultipliedFirst` + `byteOrder32Little`).
    static func matchesExactRGBAContract(_ image: CGImage, width: Int, height: Int) -> Bool {
        guard image.width == width,
              image.height == height,
              image.bitsPerComponent == 8,
              image.bitsPerPixel == 32,
              !image.bitmapInfo.contains(.floatComponents)
        else {
            return false
        }

        let byteOrder = image.bitmapInfo.intersection(.byteOrderMask)
        let isRGBA8 = image.alphaInfo == .premultipliedLast &&
            (byteOrder == CGBitmapInfo() || byteOrder == .byteOrder32Big)
        let isNativeBGRA8 = image.alphaInfo == .premultipliedFirst &&
            byteOrder == .byteOrder32Little
        guard isRGBA8 || isNativeBGRA8 else {
            return false
        }

        guard let colorSpace = image.colorSpace, colorSpace.model == .rgb else {
            return false
        }
        return true
    }

    /// Normalizes a `CGImage` to exact target dimensions with RGBA8 premultipliedLast layout.
    /// Zero-copy returns immediately when the image already satisfies the contract.
    static func normalizeSync(_ image: CGImage, width: Int, height: Int) throws -> CGImage {
        if matchesExactRGBAContract(image, width: width, height: height) {
            return image
        }

        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue)

        guard let context = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: bitmapInfo.rawValue
        ) else {
            throw HTMLMotionRasterizerError.cgImageConversionFailed
        }

        let drawRect = CGRect(x: 0, y: 0, width: CGFloat(width), height: CGFloat(height))
        context.clear(drawRect)
        context.interpolationQuality = .high
        context.draw(image, in: drawRect)

        guard let normalized = context.makeImage() else {
            throw HTMLMotionRasterizerError.cgImageConversionFailed
        }
        return normalized
    }

    /// Normalizes `image` zero-copy on fast path, or offloads CPU drawing to a bounded
    /// background queue so `@MainActor` stays responsive.
    static func normalize(_ image: CGImage, width: Int, height: Int) async throws -> CGImage {
        if matchesExactRGBAContract(image, width: width, height: height) {
            return image
        }

        return try await withCheckedThrowingContinuation { continuation in
            normalizationQueue.addOperation {
                do {
                    let normalized = try normalizeSync(image, width: width, height: height)
                    continuation.resume(returning: normalized)
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }
}

// MARK: - Byte-Bounded O(1) LRU Frame Cache

internal final class LRUFrameCache<Key: Hashable> {
    private let capacity: Int
    private let maxBytes: Int
    private var keyToIndex: [Key: Int] = [:]
    private var keys: [Key?] = []
    private var images: [CGImage?] = []
    private var ciImages: [CIImage?] = []
    private var costs: [Int] = []
    private var prev: [Int] = []
    private var next: [Int] = []
    private var freeIndices: [Int] = []
    private var head: Int = -1 // Least recently used (oldest)
    private var tail: Int = -1 // Most recently used (newest)
    private(set) var currentBytes: Int = 0
    private(set) var hits: Int = 0
    private(set) var misses: Int = 0

    init(capacity: Int, maxBytes: Int) {
        self.capacity = max(1, capacity)
        self.maxBytes = max(0, maxBytes)
        let reserve = min(self.capacity, 256)
        self.keyToIndex.reserveCapacity(reserve)
        self.keys.reserveCapacity(reserve)
        self.images.reserveCapacity(reserve)
        self.ciImages.reserveCapacity(reserve)
        self.costs.reserveCapacity(reserve)
        self.prev.reserveCapacity(reserve)
        self.next.reserveCapacity(reserve)
    }

    var count: Int { keyToIndex.count }

    func contains(_ key: Key) -> Bool {
        guard let idx = keyToIndex[key] else { return false }
        return images[idx] != nil
    }

    func get(_ key: Key) -> CGImage? {
        guard let idx = keyToIndex[key], let img = images[idx] else {
            return nil
        }
        hits += 1
        moveToTail(idx)
        return img
    }

    func getCIImage(_ key: Key) -> CIImage? {
        guard let idx = keyToIndex[key], let img = images[idx] else {
            return nil
        }
        hits += 1
        moveToTail(idx)
        if let existingCI = ciImages[idx] {
            return existingCI
        }
        let created = CIImage(cgImage: img)
        ciImages[idx] = created
        return created
    }

    func recordMiss() {
        misses += 1
    }

    @discardableResult
    func set(
        _ image: CGImage,
        for key: Key,
        ciImage: CIImage? = nil,
        costBytesOverride: Int? = nil
    ) -> Bool {
        let resolvedCost = costBytesOverride ?? HTMLMotionImageNormalizer.imageByteCost(image)

        // Update in place if key already exists so cost accounting stays exact without redundant dictionary deletes.
        if let existingIdx = keyToIndex[key] {
            currentBytes = max(0, currentBytes - costs[existingIdx])
            guard let cost = resolvedCost, cost >= 0, cost <= maxBytes else {
                keyToIndex.removeValue(forKey: key)
                unlink(existingIdx)
                keys[existingIdx] = nil
                images[existingIdx] = nil
                ciImages[existingIdx] = nil
                costs[existingIdx] = 0
                freeIndices.append(existingIdx)
                return false
            }
            moveToTail(existingIdx)
            while head != -1 && head != existingIdx && currentBytes > maxBytes - cost {
                evictOldest()
            }
            images[existingIdx] = image
            ciImages[existingIdx] = ciImage
            costs[existingIdx] = cost
            currentBytes += cost
            return true
        }

        guard let cost = resolvedCost, cost >= 0, cost <= maxBytes else {
            // Single frame exceeds hard byte budget or overflowed — skip caching.
            return false
        }

        while head != -1 && (keyToIndex.count >= capacity || currentBytes > maxBytes - cost) {
            evictOldest()
        }

        let idx: Int
        if let reused = freeIndices.popLast() {
            idx = reused
            keys[idx] = key
            images[idx] = image
            ciImages[idx] = ciImage
            costs[idx] = cost
            prev[idx] = tail
            next[idx] = -1
        } else {
            idx = keys.count
            keys.append(key)
            images.append(image)
            ciImages.append(ciImage)
            costs.append(cost)
            prev.append(tail)
            next.append(-1)
        }

        if tail != -1 {
            next[tail] = idx
        } else {
            head = idx
        }
        tail = idx
        keyToIndex[key] = idx
        currentBytes += cost
        return true
    }

    func clear(resetStats: Bool = true) {
        keyToIndex.removeAll()
        keys.removeAll()
        images.removeAll()
        ciImages.removeAll()
        costs.removeAll()
        prev.removeAll()
        next.removeAll()
        freeIndices.removeAll()
        head = -1
        tail = -1
        currentBytes = 0
        if resetStats {
            hits = 0
            misses = 0
        }
    }

    private func moveToTail(_ idx: Int) {
        guard idx != tail else { return }
        unlink(idx)
        prev[idx] = tail
        next[idx] = -1
        if tail != -1 {
            next[tail] = idx
        } else {
            head = idx
        }
        tail = idx
    }

    private func unlink(_ idx: Int) {
        let prevIdx = prev[idx]
        let nextIdx = next[idx]
        if prevIdx != -1 {
            next[prevIdx] = nextIdx
        } else {
            head = nextIdx
        }
        if nextIdx != -1 {
            prev[nextIdx] = prevIdx
        } else {
            tail = prevIdx
        }
    }

    private func evictOldest() {
        let oldestIdx = head
        guard oldestIdx != -1 else { return }
        let nextIdx = next[oldestIdx]
        head = nextIdx
        if nextIdx != -1 {
            prev[nextIdx] = -1
        } else {
            tail = -1
        }
        if let evictedKey = keys[oldestIdx] {
            keyToIndex.removeValue(forKey: evictedKey)
        }
        currentBytes = max(0, currentBytes - costs[oldestIdx])
        keys[oldestIdx] = nil
        images[oldestIdx] = nil
        ciImages[oldestIdx] = nil
        costs[oldestIdx] = 0
        freeIndices.append(oldestIdx)
    }
}

// MARK: - Lock-Guarded Synchronous Frame Cache Store

private struct RasterGeometry: Sendable {
    let layoutWidth: Int
    let layoutHeight: Int
    let layoutSize: CGSize
    let targetWidth: Int
    let targetHeight: Int

    static func resolve(
        rect: NormalizedRect,
        canvasSize: CGSize,
        outputScale: CGFloat
    ) -> RasterGeometry? {
        guard canvasSize.width.isFinite,
              canvasSize.height.isFinite,
              canvasSize.width >= 1,
              canvasSize.height >= 1
        else {
            return nil
        }

        let clampedScale: CGFloat = (outputScale.isFinite && outputScale > 0)
            ? min(1.0, outputScale)
            : 1.0
        let clampedRect = rect.clamped(minSize: 0.01)
        let layoutWidth = max(1, Int((canvasSize.width * clampedRect.width).rounded()))
        let layoutHeight = max(1, Int((canvasSize.height * clampedRect.height).rounded()))
        let layoutSize = CGSize(width: CGFloat(layoutWidth), height: CGFloat(layoutHeight))
        let targetWidth = max(1, Int((CGFloat(layoutWidth) * clampedScale).rounded()))
        let targetHeight = max(1, Int((CGFloat(layoutHeight) * clampedScale).rounded()))
        return RasterGeometry(
            layoutWidth: layoutWidth,
            layoutHeight: layoutHeight,
            layoutSize: layoutSize,
            targetWidth: targetWidth,
            targetHeight: targetHeight
        )
    }

    static func quantize(
        localTime: TimeInterval,
        duration: TimeInterval,
        fps: Double
    ) -> (timeBucket: Int, durationBucket: Int, quantizedTime: TimeInterval, sanitizedDuration: TimeInterval) {
        let sanitizedTime = localTime.isFinite ? max(0, localTime) : 0
        let sanitizedDuration = duration.isFinite ? max(0, duration) : 0
        let timeBucket = Int((sanitizedTime * fps).rounded())
        let durationBucket = Int((sanitizedDuration * fps).rounded())
        let quantizedTime = Double(timeBucket) / fps
        return (timeBucket, durationBucket, quantizedTime, sanitizedDuration)
    }
}

private struct FrameCacheKey: Hashable, Sendable {
    let templateSeq: UInt64
    let paramsSeq: UInt64
    var quantizedTimeBucket: Int
    let quantizedDurationBucket: Int
    let layoutWidth: Int
    let layoutHeight: Int
    let targetWidth: Int
    let targetHeight: Int
}

private struct PreparedParamsCacheKey: Hashable, Sendable {
    let templateSeq: UInt64
    let parameters: [String: HTMLParamValue]
}

private final class LockedCacheStore: @unchecked Sendable {
    private final class State {
        var isShutDown: Bool = false
        var cacheEpoch: UInt64 = 0
        var snapshotCount: Int = 0
        let frameCache: LRUFrameCache<FrameCacheKey>

        // Fast O(1) synchronous lookup mirrors kept in sync with MainActorRasterEngine.
        var lastBuiltInRawID: String?
        var lastBuiltInSeq: UInt64 = 0
        var builtInSeqByRawID: [String: UInt64] = [:]

        var lastCustomHTML: String?
        var lastCustomSeq: UInt64 = 0
        var customEntries: [(html: String, seq: UInt64)] = []

        var hasLastParams: Bool = false
        var lastParamsTemplateSeq: UInt64 = 0
        var lastParamsDict: [String: HTMLParamValue] = [:]
        var lastParamsSeq: UInt64 = 0
        var paramsSeqByKey: [PreparedParamsCacheKey: UInt64] = [:]

        init(maxCacheEntries: Int, maxCacheBytes: Int) {
            self.frameCache = LRUFrameCache<FrameCacheKey>(
                capacity: maxCacheEntries,
                maxBytes: maxCacheBytes
            )
        }
    }

    private let lock: OSAllocatedUnfairLock<State>

    init(maxCacheEntries: Int, maxCacheBytes: Int) {
        self.lock = OSAllocatedUnfairLock(
            uncheckedState: State(maxCacheEntries: maxCacheEntries, maxCacheBytes: maxCacheBytes)
        )
    }

    func isShutDown() -> Bool {
        lock.withLockUnchecked { $0.isShutDown }
    }

    func currentEpoch() -> UInt64 {
        lock.withLockUnchecked { $0.cacheEpoch }
    }

    func stats() -> HTMLMotionRasterizerStats {
        lock.withLockUnchecked { state in
            HTMLMotionRasterizerStats(
                cacheHits: state.frameCache.hits,
                cacheMisses: state.frameCache.misses,
                snapshotCount: state.snapshotCount,
                cachedFrameCount: state.frameCache.count,
                cachedBytes: state.frameCache.currentBytes
            )
        }
    }

    /// Synchronous lock-guarded cache lookup using O(1) String storage-identity fast path.
    func lookupCIImage(
        payload: HTMLOverlayPayload,
        quantizedTimeBucket: Int,
        quantizedDurationBucket: Int,
        geometry: RasterGeometry
    ) -> CIImage? {
        lock.withLockUnchecked { state in
            guard !state.isShutDown else { return nil }
            guard let templateSeq = Self.resolveTemplateSeqLocked(state, payload: payload),
                  let paramsSeq = Self.resolveParamsSeqLocked(
                      state,
                      templateSeq: templateSeq,
                      parameters: payload.parameters
                  )
            else {
                return nil
            }
            let key = FrameCacheKey(
                templateSeq: templateSeq,
                paramsSeq: paramsSeq,
                quantizedTimeBucket: quantizedTimeBucket,
                quantizedDurationBucket: quantizedDurationBucket,
                layoutWidth: geometry.layoutWidth,
                layoutHeight: geometry.layoutHeight,
                targetWidth: geometry.targetWidth,
                targetHeight: geometry.targetHeight
            )
            return state.frameCache.getCIImage(key)
        }
    }

    enum BatchLookupResult {
        case allHit([CIImage])
        case partial([CIImage?])
        case uninitialized
    }

    /// Probes all requested timestamps under a single lock acquisition with zero extra
    /// intermediate allocations when all frames hit.
    func lookupBatchCIImages(
        payload: HTMLOverlayPayload,
        localTimes: [TimeInterval],
        fps: Double,
        durationBucket: Int,
        geometry: RasterGeometry
    ) -> BatchLookupResult {
        lock.withLockUnchecked { state in
            guard !state.isShutDown else { return .uninitialized }
            guard let templateSeq = Self.resolveTemplateSeqLocked(state, payload: payload),
                  let paramsSeq = Self.resolveParamsSeqLocked(
                      state,
                      templateSeq: templateSeq,
                      parameters: payload.parameters
                  )
            else {
                return .uninitialized
            }
            let count = localTimes.count
            var key = FrameCacheKey(
                templateSeq: templateSeq,
                paramsSeq: paramsSeq,
                quantizedTimeBucket: 0,
                quantizedDurationBucket: durationBucket,
                layoutWidth: geometry.layoutWidth,
                layoutHeight: geometry.layoutHeight,
                targetWidth: geometry.targetWidth,
                targetHeight: geometry.targetHeight
            )
            var denseHits: [CIImage] = []
            denseHits.reserveCapacity(count)

            for i in 0..<count {
                let t = localTimes[i]
                let sanitized = t.isFinite ? max(0, t) : 0
                key.quantizedTimeBucket = Int((sanitized * fps).rounded())
                if let img = state.frameCache.getCIImage(key) {
                    denseHits.append(img)
                } else {
                    var partial = [CIImage?](repeating: nil, count: count)
                    for j in 0..<i {
                        partial[j] = denseHits[j]
                    }
                    for j in (i + 1)..<count {
                        let tj = localTimes[j]
                        let sj = tj.isFinite ? max(0, tj) : 0
                        key.quantizedTimeBucket = Int((sj * fps).rounded())
                        partial[j] = state.frameCache.getCIImage(key)
                    }
                    return .partial(partial)
                }
            }
            return .allHit(denseHits)
        }
    }

    /// Returns `true` if every requested timestamp is already cached (zero heap allocations,
    /// touching LRU under a single lock).
    func checkBatchAllCached(
        payload: HTMLOverlayPayload,
        localTimes: [TimeInterval],
        fps: Double,
        durationBucket: Int,
        geometry: RasterGeometry
    ) -> Bool {
        lock.withLockUnchecked { state in
            guard !state.isShutDown else { return false }
            guard let templateSeq = Self.resolveTemplateSeqLocked(state, payload: payload),
                  let paramsSeq = Self.resolveParamsSeqLocked(
                      state,
                      templateSeq: templateSeq,
                      parameters: payload.parameters
                  )
            else {
                return false
            }
            var key = FrameCacheKey(
                templateSeq: templateSeq,
                paramsSeq: paramsSeq,
                quantizedTimeBucket: 0,
                quantizedDurationBucket: durationBucket,
                layoutWidth: geometry.layoutWidth,
                layoutHeight: geometry.layoutHeight,
                targetWidth: geometry.targetWidth,
                targetHeight: geometry.targetHeight
            )
            for t in localTimes {
                let sanitized = t.isFinite ? max(0, t) : 0
                key.quantizedTimeBucket = Int((sanitized * fps).rounded())
                if !state.frameCache.contains(key) {
                    return false
                }
            }
            for t in localTimes {
                let sanitized = t.isFinite ? max(0, t) : 0
                key.quantizedTimeBucket = Int((sanitized * fps).rounded())
                _ = state.frameCache.get(key)
            }
            return true
        }
    }

    func getCIImage(for key: FrameCacheKey) -> CIImage? {
        lock.withLockUnchecked { state in
            guard !state.isShutDown else { return nil }
            return state.frameCache.getCIImage(key)
        }
    }

    func getCIImageOrRecordMiss(for key: FrameCacheKey) -> CIImage? {
        lock.withLockUnchecked { state in
            guard !state.isShutDown else { return nil }
            if let cached = state.frameCache.getCIImage(key) {
                return cached
            }
            state.frameCache.recordMiss()
            return nil
        }
    }

    func lookupUniqueKeys(_ keys: [FrameCacheKey]) -> (hits: [FrameCacheKey: CIImage], missing: [FrameCacheKey]) {
        lock.withLockUnchecked { state in
            guard !state.isShutDown else { return ([:], []) }
            var hits: [FrameCacheKey: CIImage] = [:]
            var missing: [FrameCacheKey] = []
            missing.reserveCapacity(keys.count)
            for key in keys {
                if let cached = state.frameCache.getCIImage(key) {
                    hits[key] = cached
                } else {
                    missing.append(key)
                }
            }
            return (hits, missing)
        }
    }

    func lookupUniquePresence(_ keys: [FrameCacheKey]) -> [FrameCacheKey] {
        lock.withLockUnchecked { state in
            guard !state.isShutDown else { return [] }
            var missing: [FrameCacheKey] = []
            missing.reserveCapacity(keys.count)
            for key in keys {
                if state.frameCache.get(key) == nil {
                    missing.append(key)
                }
            }
            return missing
        }
    }

    func recordMiss() {
        lock.withLockUnchecked { state in
            guard !state.isShutDown else { return }
            state.frameCache.recordMiss()
        }
    }

    func storeSingle(
        image: CGImage,
        ciImage: CIImage,
        for key: FrameCacheKey,
        expectedEpoch: UInt64
    ) {
        lock.withLockUnchecked { state in
            guard !state.isShutDown else { return }
            state.snapshotCount += 1
            if state.cacheEpoch == expectedEpoch {
                state.frameCache.set(image, for: key, ciImage: ciImage)
            }
        }
    }

    func storeBatch(
        _ entries: [(key: FrameCacheKey, image: CGImage, ciImage: CIImage)],
        expectedEpoch: UInt64
    ) {
        guard !entries.isEmpty else { return }
        lock.withLockUnchecked { state in
            guard !state.isShutDown else { return }
            state.snapshotCount += entries.count
            guard state.cacheEpoch == expectedEpoch else { return }
            for entry in entries {
                state.frameCache.set(entry.image, for: entry.key, ciImage: entry.ciImage)
            }
        }
    }

    func registerBuiltInTemplate(rawID: String, canonicalID: String, seq: UInt64) {
        lock.withLockUnchecked { state in
            guard !state.isShutDown else { return }
            state.builtInSeqByRawID[canonicalID] = seq
            state.builtInSeqByRawID[rawID] = seq
            state.lastBuiltInRawID = rawID
            state.lastBuiltInSeq = seq
        }
    }

    func registerCustomTemplate(html: String, seq: UInt64, evictedHTML: String?) {
        lock.withLockUnchecked { state in
            guard !state.isShutDown else { return }
            if let evictedHTML {
                state.customEntries.removeAll { $0.html == evictedHTML }
                if state.lastCustomHTML == evictedHTML {
                    state.lastCustomHTML = nil
                    state.lastCustomSeq = 0
                }
            }
            state.customEntries.removeAll { $0.seq == seq }
            state.customEntries.append((html: html, seq: seq))
            state.lastCustomHTML = html
            state.lastCustomSeq = seq
        }
    }

    func registerPreparedParams(
        key: PreparedParamsCacheKey,
        seq: UInt64,
        evictedKey: PreparedParamsCacheKey?
    ) {
        lock.withLockUnchecked { state in
            guard !state.isShutDown else { return }
            if let evictedKey {
                state.paramsSeqByKey.removeValue(forKey: evictedKey)
                if state.hasLastParams,
                   state.lastParamsTemplateSeq == evictedKey.templateSeq,
                   state.lastParamsDict == evictedKey.parameters {
                    state.hasLastParams = false
                    state.lastParamsDict = [:]
                    state.lastParamsSeq = 0
                }
            }
            state.paramsSeqByKey[key] = seq
            state.lastParamsTemplateSeq = key.templateSeq
            state.lastParamsDict = key.parameters
            state.lastParamsSeq = seq
            state.hasLastParams = true
        }
    }

    func handleMemoryPressure() {
        lock.withLockUnchecked { state in
            state.cacheEpoch &+= 1
            state.frameCache.clear(resetStats: false)
        }
    }

    func markShutDownAndClear() {
        lock.withLockUnchecked { state in
            state.isShutDown = true
            state.cacheEpoch &+= 1
            state.frameCache.clear(resetStats: false)
            state.lastBuiltInRawID = nil
            state.lastBuiltInSeq = 0
            state.builtInSeqByRawID.removeAll()
            state.lastCustomHTML = nil
            state.lastCustomSeq = 0
            state.customEntries.removeAll()
            state.hasLastParams = false
            state.lastParamsTemplateSeq = 0
            state.lastParamsDict.removeAll()
            state.lastParamsSeq = 0
            state.paramsSeqByKey.removeAll()
        }
    }

    @inline(__always)
    private static func resolveTemplateSeqLocked(
        _ state: State,
        payload: HTMLOverlayPayload
    ) -> UInt64? {
        if let rawCustom = payload.customHTMLContent {
            // O(1) fast path: Swift String == checks identical storage pointer first.
            if let lastHTML = state.lastCustomHTML, lastHTML == rawCustom {
                return state.lastCustomSeq
            }
            for i in stride(from: state.customEntries.count - 1, through: 0, by: -1) {
                let entry = state.customEntries[i]
                if entry.html == rawCustom {
                    state.lastCustomHTML = entry.html
                    state.lastCustomSeq = entry.seq
                    return entry.seq
                }
            }
            if hasNonWhitespaceContent(rawCustom) {
                return nil
            }
        }

        if let lastID = state.lastBuiltInRawID, lastID == payload.templateID {
            return state.lastBuiltInSeq
        }
        if let seq = state.builtInSeqByRawID[payload.templateID] {
            state.lastBuiltInRawID = payload.templateID
            state.lastBuiltInSeq = seq
            return seq
        }
        return nil
    }

    @inline(__always)
    private static func resolveParamsSeqLocked(
        _ state: State,
        templateSeq: UInt64,
        parameters: [String: HTMLParamValue]
    ) -> UInt64? {
        if state.hasLastParams,
           state.lastParamsTemplateSeq == templateSeq,
           state.lastParamsDict == parameters {
            return state.lastParamsSeq
        }
        let key = PreparedParamsCacheKey(templateSeq: templateSeq, parameters: parameters)
        if let seq = state.paramsSeqByKey[key] {
            state.lastParamsTemplateSeq = templateSeq
            state.lastParamsDict = parameters
            state.lastParamsSeq = seq
            state.hasLastParams = true
            return seq
        }
        return nil
    }

    private static func hasNonWhitespaceContent(_ string: String) -> Bool {
        var copy = string
        let asciiResult: Bool? = copy.withUTF8 { buf in
            for b in buf {
                if b >= 0x80 { return nil }
                if b != 0x20 && b != 0x09 && b != 0x0A && b != 0x0D && b != 0x0B && b != 0x0C {
                    return true
                }
            }
            return false
        }
        if let asciiResult { return asciiResult }
        return string.rangeOfCharacter(from: .whitespacesAndNewlines.inverted) != nil
    }
}

// MARK: - @MainActor Offscreen WebView Engine

@MainActor
private final class MainActorRasterEngine {

    private struct PreparedTemplateEntry: Sendable {
        let template: PreparedHTMLTemplate
        let seqID: UInt64
    }

    private struct PreparedParams: Sendable {
        let paramsJSON: String
        let paramsHash: String
        let seqID: UInt64
    }

    private final class MemoryPressureToken: @unchecked Sendable {
        private var source: DispatchSourceMemoryPressure?

        init(handler: @escaping @MainActor () -> Void) {
            let src = DispatchSource.makeMemoryPressureSource(
                eventMask: [.warning, .critical],
                queue: .main
            )
            src.setEventHandler {
                MainActor.assumeIsolated {
                    handler()
                }
            }
            src.resume()
            self.source = src
        }

        func cancel() {
            source?.cancel()
            source = nil
        }

        deinit {
            source?.cancel()
        }
    }

    @MainActor
    private final class OffscreenNavigationDelegate: NSObject, WKNavigationDelegate {
        private var loadContinuation: CheckedContinuation<Void, Error>?
        private var timeoutTask: Task<Void, Never>?
        var onWebContentProcessTerminated: (() -> Void)?

        func waitForLoad(action: () -> Void, timeoutSeconds: TimeInterval = 10.0) async throws {
            cancelPending(with: HTMLMotionRasterizerError.webViewLoadFailed("Superseded by a new load request."))

            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                self.loadContinuation = continuation
                action()

                self.timeoutTask = Task { @MainActor [weak self] in
                    try? await Task.sleep(nanoseconds: UInt64(timeoutSeconds * 1_000_000_000))
                    guard !Task.isCancelled, let self, self.loadContinuation != nil else { return }
                    self.complete(with: .failure(HTMLMotionRasterizerError.webViewLoadTimedOut))
                }
            }
        }

        func cancelPending(with error: Error) {
            complete(with: .failure(error))
        }

        private func complete(with result: Result<Void, Error>) {
            timeoutTask?.cancel()
            timeoutTask = nil
            guard let continuation = loadContinuation else { return }
            loadContinuation = nil
            continuation.resume(with: result)
        }

        func webView(
            _ webView: WKWebView,
            decidePolicyFor navigationAction: WKNavigationAction,
            decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void
        ) {
            if HTMLMotionValidator.isAllowedOfflineNavigationURL(navigationAction.request.url) {
                decisionHandler(.allow)
            } else {
                decisionHandler(.cancel)
            }
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            complete(with: .success(()))
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            complete(with: .failure(HTMLMotionRasterizerError.webViewLoadFailed(error.localizedDescription)))
        }

        func webView(
            _ webView: WKWebView,
            didFailProvisionalNavigation navigation: WKNavigation!,
            withError error: Error
        ) {
            complete(with: .failure(HTMLMotionRasterizerError.webViewLoadFailed(error.localizedDescription)))
        }

        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
            onWebContentProcessTerminated?()
            complete(with: .failure(HTMLMotionRasterizerError.webViewLoadFailed("WebContent process terminated.")))
        }
    }

    @MainActor
    private final class WebViewSlot {
        let window: NSWindow
        let webView: WKWebView
        let delegate: OffscreenNavigationDelegate
        var loadedTemplateHash: String?
        var appliedParamsHash: String?
        var hasCustomSettle: Bool = true
        var currentSize: CGSize
        var isBusy: Bool = false
        var isTornDown: Bool = false
        var lastUsedSequence: UInt64 = 0

        init(size: CGSize, contentRuleList: WKContentRuleList) {
            // Ensure AppKit window server connection exists in headless/CLI test hosts.
            _ = NSApplication.shared

            let contentController = WKUserContentController()
            contentController.addUserScript(HTMLMotionContract.runtimeUserScript())
            contentController.add(contentRuleList)

            let config = WKWebViewConfiguration()
            config.websiteDataStore = .nonPersistent()
            config.userContentController = contentController
            config.suppressesIncrementalRendering = false

            let frame = CGRect(origin: .zero, size: size)
            let webView = WKWebView(frame: frame, configuration: config)
            webView.setValue(false, forKey: "drawsBackground")
            webView.underPageBackgroundColor = .clear
            webView.autoresizingMask = [.width, .height]

            let delegate = OffscreenNavigationDelegate()
            webView.navigationDelegate = delegate

            let window = NSWindow(
                contentRect: frame,
                styleMask: [.borderless],
                backing: .buffered,
                defer: false
            )
            window.isOpaque = false
            window.backgroundColor = .clear
            window.hasShadow = false
            window.ignoresMouseEvents = true
            window.isReleasedWhenClosed = false
            window.sharingType = .none
            window.setFrameOrigin(NSPoint(x: -100_000, y: -100_000))
            window.contentView = webView

            self.window = window
            self.webView = webView
            self.delegate = delegate
            self.currentSize = size

            delegate.onWebContentProcessTerminated = { [weak self] in
                self?.resetLoadedStateAfterProcessTermination()
            }
        }

        func resetLoadedStateAfterProcessTermination() {
            loadedTemplateHash = nil
            appliedParamsHash = nil
            hasCustomSettle = true
        }

        func resizeIfNeeded(to targetSize: CGSize) {
            guard !isTornDown, currentSize != targetSize else { return }
            currentSize = targetSize
            let rect = CGRect(origin: .zero, size: targetSize)
            window.setContentSize(targetSize)
            window.setFrameOrigin(NSPoint(x: -100_000, y: -100_000))
            webView.frame = rect
        }

        func tearDown(error: Error = HTMLMotionRasterizerError.rasterizerShutDown) {
            guard !isTornDown else { return }
            isTornDown = true
            isBusy = false
            delegate.onWebContentProcessTerminated = nil
            delegate.cancelPending(with: error)
            webView.navigationDelegate = nil
            webView.stopLoading()
            window.contentView = nil
            window.orderOut(nil)
        }
    }

    private let cacheStore: LockedCacheStore
    private let quantizationFPS: Double
    private let maxPoolSize: Int
    private let offlineRuleListCompiler: HTMLMotionRasterizer.OfflineRuleListCompiler
    private let onSlotWaiterEnqueued: (@MainActor @Sendable () -> Void)?
    private let onStripFrameCaptured: (@MainActor @Sendable (_ completedCount: Int) -> Void)?

    private var memoryPressureToken: MemoryPressureToken?
    private var builtInTemplateCache: [String: PreparedTemplateEntry] = [:]
    private var customTemplateCache: [String: PreparedTemplateEntry] = [:]
    private var customTemplateOrder: [String] = []
    private let maxCustomTemplateCacheEntries = 16
    private var lastCustomHTML: String?
    private var lastCustomPrepared: PreparedTemplateEntry?
    private var preparedParamsCache: [PreparedParamsCacheKey: PreparedParams] = [:]
    private var preparedParamsOrder: [PreparedParamsCacheKey] = []
    private let maxPreparedParamsCacheEntries = 64
    private var lastPreparedParamsKey: PreparedParamsCacheKey?
    private var lastPreparedParams: PreparedParams?
    private var nextTemplateSeq: UInt64 = 1
    private var nextParamsSeq: UInt64 = 1
    private(set) var templatePreparationCount: Int = 0

    private struct SlotWaiter {
        let id: UUID
        let continuation: CheckedContinuation<WebViewSlot, Error>
        let cancelledFlag: OSAllocatedUnfairLock<Bool>
    }

    private var slots: [WebViewSlot] = []
    private var slotWaiters: [SlotWaiter] = []
    private var usageSequence: UInt64 = 0
    private var compiledRuleList: WKContentRuleList?
    private var ruleCompilationTask: Task<WKContentRuleList, Error>?
    private var isShutDown: Bool = false

    var activeSlotCount: Int { slots.count }
    var pendingSlotWaiterCount: Int { slotWaiters.count }

    nonisolated init(
        cacheStore: LockedCacheStore,
        quantizationFPS: Double,
        maxPoolSize: Int,
        offlineRuleListCompiler: @escaping HTMLMotionRasterizer.OfflineRuleListCompiler,
        onSlotWaiterEnqueued: (@MainActor @Sendable () -> Void)?,
        onStripFrameCaptured: (@MainActor @Sendable (_ completedCount: Int) -> Void)?
    ) {
        self.cacheStore = cacheStore
        self.quantizationFPS = quantizationFPS
        self.maxPoolSize = maxPoolSize
        self.offlineRuleListCompiler = offlineRuleListCompiler
        self.onSlotWaiterEnqueued = onSlotWaiterEnqueued
        self.onStripFrameCaptured = onStripFrameCaptured
    }

    func simulateWebContentProcessTermination() {
        for slot in slots where !slot.isTornDown {
            slot.delegate.webViewWebContentProcessDidTerminate(slot.webView)
        }
    }

    private func ensureMemoryPressureMonitoring() {
        if !isShutDown && memoryPressureToken == nil {
            memoryPressureToken = MemoryPressureToken { [weak self] in
                self?.handleMemoryPressure()
            }
        }
    }

    func handleMemoryPressure() {
        cacheStore.handleMemoryPressure()
    }

    func shutdown() {
        guard !isShutDown else { return }
        isShutDown = true

        // Atomically mark shut down and clear lock-guarded cache first so synchronous
        // `cachedFrame(...)` immediately stops returning frames.
        cacheStore.markShutDownAndClear()

        ruleCompilationTask?.cancel()
        ruleCompilationTask = nil
        compiledRuleList = nil

        tearDownSlotsAndWaiters(with: HTMLMotionRasterizerError.rasterizerShutDown)

        memoryPressureToken?.cancel()
        memoryPressureToken = nil

        builtInTemplateCache.removeAll()
        customTemplateCache.removeAll()
        customTemplateOrder.removeAll()
        lastCustomHTML = nil
        lastCustomPrepared = nil
        preparedParamsCache.removeAll()
        preparedParamsOrder.removeAll()
        lastPreparedParamsKey = nil
        lastPreparedParams = nil
    }

    private func tearDownSlotsAndWaiters(with error: Error) {
        let activeSlots = slots
        slots.removeAll()
        for slot in activeSlots {
            slot.tearDown(error: error)
        }

        let pendingWaiters = slotWaiters
        slotWaiters.removeAll()
        for waiter in pendingWaiters {
            if waiter.cancelledFlag.withLock({ $0 }) {
                waiter.continuation.resume(throwing: CancellationError())
            } else {
                waiter.continuation.resume(throwing: error)
            }
        }
    }

    private func cancelSlotWaiter(id: UUID) {
        guard let index = slotWaiters.firstIndex(where: { $0.id == id }) else { return }
        let waiter = slotWaiters.remove(at: index)
        waiter.continuation.resume(throwing: CancellationError())
    }

    private func prepareTemplate(for payload: HTMLOverlayPayload) throws -> PreparedTemplateEntry {
        if let customHTML = payload.nonBlankCustomHTML {
            // O(1) fast path: Swift String equality checks identical storage pointer first,
            // skipping SHA-256 hashing across consecutive frames of the same custom HTML overlay.
            if let lastHTML = lastCustomHTML,
               let lastPrepared = lastCustomPrepared,
               lastHTML == customHTML,
               lastPrepared.template.validationRuleVersion == PreparedHTMLTemplate.currentValidationRuleVersion {
                return lastPrepared
            }

            let contentHash = sha256Hex(customHTML)
            if let cached = customTemplateCache[contentHash],
               cached.template.html == customHTML,
               cached.template.validationRuleVersion == PreparedHTMLTemplate.currentValidationRuleVersion {
                if customTemplateOrder.last != contentHash,
                   let index = customTemplateOrder.firstIndex(of: contentHash) {
                    customTemplateOrder.remove(at: index)
                    customTemplateOrder.append(contentHash)
                }
                lastCustomHTML = customHTML
                lastCustomPrepared = cached
                cacheStore.registerCustomTemplate(html: customHTML, seq: cached.seqID, evictedHTML: nil)
                return cached
            }

            templatePreparationCount += 1
            try HTMLMotionValidator.validate(html: customHTML)
            let schema = try HTMLMotionContract.parseSchema(from: customHTML)
            let prepared = PreparedHTMLTemplate(
                html: customHTML,
                schema: schema,
                templateHash: contentHash,
                validationRuleVersion: PreparedHTMLTemplate.currentValidationRuleVersion
            )
            let entry = PreparedTemplateEntry(template: prepared, seqID: nextTemplateSeq)
            nextTemplateSeq &+= 1
            customTemplateCache[contentHash] = entry
            customTemplateOrder.append(contentHash)
            var evictedHTML: String?
            if customTemplateOrder.count > maxCustomTemplateCacheEntries {
                let evictedHash = customTemplateOrder.removeFirst()
                evictedHTML = customTemplateCache.removeValue(forKey: evictedHash)?.template.html
            }
            lastCustomHTML = customHTML
            lastCustomPrepared = entry
            cacheStore.registerCustomTemplate(html: customHTML, seq: entry.seqID, evictedHTML: evictedHTML)
            return entry
        }

        guard let builtIn = BuiltInMotionTemplates.template(id: payload.templateID) else {
            throw BuiltInMotionTemplateError.templateNotFound(payload.templateID)
        }
        if let cached = builtInTemplateCache[builtIn.id] {
            if payload.templateID != builtIn.id {
                cacheStore.registerBuiltInTemplate(
                    rawID: payload.templateID,
                    canonicalID: builtIn.id,
                    seq: cached.seqID
                )
            }
            return cached
        }

        templatePreparationCount += 1
        let prepared = PreparedHTMLTemplate(
            html: builtIn.html,
            schema: builtIn.schema,
            templateHash: sha256Hex(builtIn.html),
            validationRuleVersion: PreparedHTMLTemplate.currentValidationRuleVersion
        )
        let entry = PreparedTemplateEntry(template: prepared, seqID: nextTemplateSeq)
        nextTemplateSeq &+= 1
        builtInTemplateCache[builtIn.id] = entry
        cacheStore.registerBuiltInTemplate(
            rawID: payload.templateID,
            canonicalID: builtIn.id,
            seq: entry.seqID
        )
        return entry
    }

    private func prepareParameters(
        _ parameters: [String: HTMLParamValue],
        templateEntry: PreparedTemplateEntry
    ) throws -> PreparedParams {
        let key = PreparedParamsCacheKey(templateSeq: templateEntry.seqID, parameters: parameters)
        if let lastKey = lastPreparedParamsKey, let lastValue = lastPreparedParams, lastKey == key {
            return lastValue
        }
        if let cached = preparedParamsCache[key] {
            if preparedParamsOrder.last != key,
               let index = preparedParamsOrder.firstIndex(of: key) {
                preparedParamsOrder.remove(at: index)
                preparedParamsOrder.append(key)
            }
            lastPreparedParamsKey = key
            lastPreparedParams = cached
            return cached
        }

        let mergedParams = HTMLMotionContract.mergedParameters(parameters, with: templateEntry.template.schema)
        let paramsJSON = try HTMLMotionContract.serializeParametersJSON(mergedParams)
        let prepared = PreparedParams(
            paramsJSON: paramsJSON,
            paramsHash: sha256Hex(paramsJSON),
            seqID: nextParamsSeq
        )
        nextParamsSeq &+= 1
        preparedParamsCache[key] = prepared
        preparedParamsOrder.append(key)
        var evictedKey: PreparedParamsCacheKey?
        if preparedParamsOrder.count > maxPreparedParamsCacheEntries {
            let evicted = preparedParamsOrder.removeFirst()
            preparedParamsCache.removeValue(forKey: evicted)
            evictedKey = evicted
        }
        lastPreparedParamsKey = key
        lastPreparedParams = prepared
        cacheStore.registerPreparedParams(key: key, seq: prepared.seqID, evictedKey: evictedKey)
        return prepared
    }

    func renderCIImage(
        payload: HTMLOverlayPayload,
        localTime: TimeInterval,
        duration: TimeInterval,
        canvasSize: CGSize,
        outputScale: CGFloat = 1.0
    ) async throws -> CIImage {
        guard !isShutDown else {
            throw HTMLMotionRasterizerError.rasterizerShutDown
        }
        guard let geometry = RasterGeometry.resolve(
            rect: payload.rect,
            canvasSize: canvasSize,
            outputScale: outputScale
        ) else {
            throw HTMLMotionRasterizerError.invalidCanvasSize(canvasSize)
        }
        ensureMemoryPressureMonitoring()

        // Prepare & cache validated template and serialized parameters before touching WebKit.
        let templateEntry = try prepareTemplate(for: payload)
        let preparedTemplate = templateEntry.template
        let preparedParams = try prepareParameters(payload.parameters, templateEntry: templateEntry)

        let quantized = RasterGeometry.quantize(
            localTime: localTime,
            duration: duration,
            fps: quantizationFPS
        )

        let templateHash = preparedTemplate.templateHash
        let paramsHash = preparedParams.paramsHash

        let cacheKey = FrameCacheKey(
            templateSeq: templateEntry.seqID,
            paramsSeq: preparedParams.seqID,
            quantizedTimeBucket: quantized.timeBucket,
            quantizedDurationBucket: quantized.durationBucket,
            layoutWidth: geometry.layoutWidth,
            layoutHeight: geometry.layoutHeight,
            targetWidth: geometry.targetWidth,
            targetHeight: geometry.targetHeight
        )

        if let cached = cacheStore.getCIImage(for: cacheKey) {
            return cached
        }

        let startCacheEpoch = cacheStore.currentEpoch()

        try Task.checkCancellation()
        let ruleList = try await resolveOfflineRuleList()
        guard !isShutDown else {
            throw HTMLMotionRasterizerError.rasterizerShutDown
        }
        try Task.checkCancellation()

        let rawSnapshotImage: CGImage
        do {
            let slot = try await acquireSlot(
                preferredTemplateHash: templateHash,
                targetSize: geometry.layoutSize,
                contentRuleList: ruleList
            )
            defer { releaseSlot(slot) }

            guard !isShutDown, !slot.isTornDown else {
                throw HTMLMotionRasterizerError.rasterizerShutDown
            }
            try Task.checkCancellation()

            // Check cache once more after waiting on a pooled slot in case an identical frame just landed.
            if let cached = cacheStore.getCIImageOrRecordMiss(for: cacheKey) {
                return cached
            }

            slot.resizeIfNeeded(to: geometry.layoutSize)

            if slot.loadedTemplateHash != templateHash {
                try await performOnLiveSlot(slot) {
                    try await slot.delegate.waitForLoad {
                        slot.webView.loadHTMLString(preparedTemplate.html, baseURL: nil)
                    }
                }
                slot.loadedTemplateHash = templateHash
                slot.appliedParamsHash = nil
                slot.hasCustomSettle = true
            }

            // Coalesce parameter application and seek into a single WebKit IPC round-trip
            // when parameters changed, avoiding an extra cross-process eval + layout flush.
            // Invalidate appliedParamsHash BEFORE mutating DOM so a failing or cancelled
            // seek()/settle() never leaves the slot claiming the stale previous params hash.
            let needsParams = slot.appliedParamsHash != paramsHash
            if needsParams {
                slot.appliedParamsHash = nil
                slot.hasCustomSettle = true
            }
            let hasCustomSettle = try await performOnLiveSlot(slot) {
                try await applyParametersIfNeededAndSeek(
                    paramsJSON: needsParams ? preparedParams.paramsJSON : nil,
                    hasCustomSettleHint: needsParams ? true : slot.hasCustomSettle,
                    localTime: quantized.quantizedTime,
                    duration: quantized.sanitizedDuration,
                    in: slot.webView
                )
            }
            slot.hasCustomSettle = hasCustomSettle
            if needsParams {
                slot.appliedParamsHash = paramsHash
            }

            let snapshotConfig = makeSnapshotConfiguration(
                backingScaleFactor: slot.window.backingScaleFactor,
                layoutSize: geometry.layoutSize,
                targetWidth: geometry.targetWidth
            )
            rawSnapshotImage = try await performOnLiveSlot(slot) {
                try await captureRawSnapshot(
                    from: slot.webView,
                    configuration: snapshotConfig,
                    targetWidth: geometry.targetWidth,
                    targetHeight: geometry.targetHeight
                )
            }
        }

        // Normalize off the main thread when the snapshot doesn't already satisfy the RGBA contract.
        let snapshotImage = try await HTMLMotionImageNormalizer.normalize(
            rawSnapshotImage,
            width: geometry.targetWidth,
            height: geometry.targetHeight
        )

        guard !isShutDown else {
            throw HTMLMotionRasterizerError.rasterizerShutDown
        }

        let ciImage = CIImage(cgImage: snapshotImage)
        cacheStore.storeSingle(
            image: snapshotImage,
            ciImage: ciImage,
            for: cacheKey,
            expectedEpoch: startCacheEpoch
        )
        return ciImage
    }

    func renderBatchCIImages(
        payload: HTMLOverlayPayload,
        timeBuckets: [Int],
        durationBucket: Int,
        sanitizedDuration: TimeInterval,
        geometry: RasterGeometry,
        preloaded: [CIImage?]?
    ) async throws -> [CIImage] {
        guard !isShutDown else {
            throw HTMLMotionRasterizerError.rasterizerShutDown
        }
        ensureMemoryPressureMonitoring()

        let templateEntry = try prepareTemplate(for: payload)
        let preparedParams = try prepareParameters(payload.parameters, templateEntry: templateEntry)

        var keysByIndex: [FrameCacheKey] = []
        keysByIndex.reserveCapacity(timeBuckets.count)
        var resolvedByKey: [FrameCacheKey: CIImage] = [:]
        var uniqueMissingKeys: [FrameCacheKey] = []
        var seenMissing = Set<FrameCacheKey>()

        for i in 0..<timeBuckets.count {
            let key = FrameCacheKey(
                templateSeq: templateEntry.seqID,
                paramsSeq: preparedParams.seqID,
                quantizedTimeBucket: timeBuckets[i],
                quantizedDurationBucket: durationBucket,
                layoutWidth: geometry.layoutWidth,
                layoutHeight: geometry.layoutHeight,
                targetWidth: geometry.targetWidth,
                targetHeight: geometry.targetHeight
            )
            keysByIndex.append(key)
            if let preloadedImage = preloaded?[i] {
                resolvedByKey[key] = preloadedImage
            } else if resolvedByKey[key] == nil, seenMissing.insert(key).inserted {
                uniqueMissingKeys.append(key)
            }
        }

        // If preloaded was nil (first time this template/params was prepared), probe cache once.
        if preloaded == nil && !uniqueMissingKeys.isEmpty {
            let probe = cacheStore.lookupUniqueKeys(uniqueMissingKeys)
            for (k, img) in probe.hits {
                resolvedByKey[k] = img
            }
            uniqueMissingKeys = probe.missing
        }

        if !uniqueMissingKeys.isEmpty {
            let newlyRendered = try await renderUniqueStrip(
                preparedTemplate: templateEntry.template,
                preparedParams: preparedParams,
                uniqueKeys: uniqueMissingKeys,
                sanitizedDuration: sanitizedDuration,
                geometry: geometry
            )
            for (k, img) in newlyRendered {
                resolvedByKey[k] = img
            }
        }

        var output: [CIImage] = []
        output.reserveCapacity(keysByIndex.count)
        for key in keysByIndex {
            if let img = resolvedByKey[key] {
                output.append(img)
            } else {
                throw HTMLMotionRasterizerError.snapshotFailed("Missing rendered batch frame.")
            }
        }
        return output
    }

    func prewarmBatch(
        payload: HTMLOverlayPayload,
        timeBuckets: [Int],
        durationBucket: Int,
        sanitizedDuration: TimeInterval,
        geometry: RasterGeometry
    ) async throws {
        guard !isShutDown else {
            throw HTMLMotionRasterizerError.rasterizerShutDown
        }
        ensureMemoryPressureMonitoring()

        let templateEntry = try prepareTemplate(for: payload)
        let preparedParams = try prepareParameters(payload.parameters, templateEntry: templateEntry)

        var uniqueKeys: [FrameCacheKey] = []
        var seen = Set<FrameCacheKey>()
        uniqueKeys.reserveCapacity(timeBuckets.count)
        for bucket in timeBuckets {
            let key = FrameCacheKey(
                templateSeq: templateEntry.seqID,
                paramsSeq: preparedParams.seqID,
                quantizedTimeBucket: bucket,
                quantizedDurationBucket: durationBucket,
                layoutWidth: geometry.layoutWidth,
                layoutHeight: geometry.layoutHeight,
                targetWidth: geometry.targetWidth,
                targetHeight: geometry.targetHeight
            )
            if seen.insert(key).inserted {
                uniqueKeys.append(key)
            }
        }

        let missingKeys = cacheStore.lookupUniquePresence(uniqueKeys)
        guard !missingKeys.isEmpty else { return }

        _ = try await renderUniqueStrip(
            preparedTemplate: templateEntry.template,
            preparedParams: preparedParams,
            uniqueKeys: missingKeys,
            sanitizedDuration: sanitizedDuration,
            geometry: geometry,
            discardResults: true
        )
    }

    /// Renders a strip of unique uncached timestamps on a single reused `WKWebView` slot:
    /// loads HTML once, applies parameters once, steps `seek(t)` across all timestamps,
    /// and supports clean mid-strip cancellation.
    ///
    /// When `discardResults` is `true` (used by `prewarmBatch`), each rendered frame is
    /// inserted directly into `cacheStore` on completion so the byte-bounded LRU budget is
    /// enforced at every step without retaining all frames in memory simultaneously.
    private func renderUniqueStrip(
        preparedTemplate: PreparedHTMLTemplate,
        preparedParams: PreparedParams,
        uniqueKeys: [FrameCacheKey],
        sanitizedDuration: TimeInterval,
        geometry: RasterGeometry,
        discardResults: Bool = false
    ) async throws -> [FrameCacheKey: CIImage] {
        let startCacheEpoch = cacheStore.currentEpoch()

        try Task.checkCancellation()
        let ruleList = try await resolveOfflineRuleList()
        guard !isShutDown else {
            throw HTMLMotionRasterizerError.rasterizerShutDown
        }
        try Task.checkCancellation()

        let templateHash = preparedTemplate.templateHash
        let paramsHash = preparedParams.paramsHash

        let slot = try await acquireSlot(
            preferredTemplateHash: templateHash,
            targetSize: geometry.layoutSize,
            contentRuleList: ruleList
        )
        defer { releaseSlot(slot) }

        guard !isShutDown, !slot.isTornDown else {
            throw HTMLMotionRasterizerError.rasterizerShutDown
        }
        try Task.checkCancellation()

        // Re-check cache after acquiring slot in case another render landed while waiting.
        var results: [FrameCacheKey: CIImage]
        let remainingKeys: [FrameCacheKey]
        if discardResults {
            results = [:]
            remainingKeys = cacheStore.lookupUniquePresence(uniqueKeys)
        } else {
            let postWaitProbe = cacheStore.lookupUniqueKeys(uniqueKeys)
            results = postWaitProbe.hits
            remainingKeys = postWaitProbe.missing
        }
        guard !remainingKeys.isEmpty else {
            return results
        }

        slot.resizeIfNeeded(to: geometry.layoutSize)

        if slot.loadedTemplateHash != templateHash {
            try await performOnLiveSlot(slot) {
                try await slot.delegate.waitForLoad {
                    slot.webView.loadHTMLString(preparedTemplate.html, baseURL: nil)
                }
            }
            slot.loadedTemplateHash = templateHash
            slot.appliedParamsHash = nil
            slot.hasCustomSettle = true
        }

        let snapshotConfig = makeSnapshotConfiguration(
            backingScaleFactor: slot.window.backingScaleFactor,
            layoutSize: geometry.layoutSize,
            targetWidth: geometry.targetWidth
        )

        var renderedBatch: [(key: FrameCacheKey, image: CGImage, ciImage: CIImage)] = []
        if !discardResults {
            renderedBatch.reserveCapacity(remainingKeys.count)
        }

        defer {
            if !discardResults && !renderedBatch.isEmpty && !isShutDown {
                cacheStore.storeBatch(renderedBatch, expectedEpoch: startCacheEpoch)
            }
        }

        var capturedCount = 0
        for key in remainingKeys {
            guard !isShutDown, !slot.isTornDown else {
                throw HTMLMotionRasterizerError.rasterizerShutDown
            }
            try Task.checkCancellation()

            cacheStore.recordMiss()
            let quantizedTime = Double(key.quantizedTimeBucket) / quantizationFPS
            let needsParams = slot.appliedParamsHash != paramsHash
            if needsParams {
                slot.appliedParamsHash = nil
                slot.hasCustomSettle = true
            }
            let hasCustomSettle = try await performOnLiveSlot(slot) {
                try await applyParametersIfNeededAndSeek(
                    paramsJSON: needsParams ? preparedParams.paramsJSON : nil,
                    hasCustomSettleHint: needsParams ? true : slot.hasCustomSettle,
                    localTime: quantizedTime,
                    duration: sanitizedDuration,
                    in: slot.webView
                )
            }
            slot.hasCustomSettle = hasCustomSettle
            if needsParams {
                slot.appliedParamsHash = paramsHash
            }

            try Task.checkCancellation()

            let rawSnapshotImage = try await performOnLiveSlot(slot) {
                try await captureRawSnapshot(
                    from: slot.webView,
                    configuration: snapshotConfig,
                    targetWidth: geometry.targetWidth,
                    targetHeight: geometry.targetHeight
                )
            }

            let normalizedImage: CGImage
            if HTMLMotionImageNormalizer.matchesExactRGBAContract(
                rawSnapshotImage,
                width: geometry.targetWidth,
                height: geometry.targetHeight
            ) {
                normalizedImage = rawSnapshotImage
            } else {
                normalizedImage = try await HTMLMotionImageNormalizer.normalize(
                    rawSnapshotImage,
                    width: geometry.targetWidth,
                    height: geometry.targetHeight
                )
            }

            guard !isShutDown else {
                throw HTMLMotionRasterizerError.rasterizerShutDown
            }

            let ciImage = CIImage(cgImage: normalizedImage)
            if discardResults {
                cacheStore.storeSingle(
                    image: normalizedImage,
                    ciImage: ciImage,
                    for: key,
                    expectedEpoch: startCacheEpoch
                )
            } else {
                renderedBatch.append((key: key, image: normalizedImage, ciImage: ciImage))
                results[key] = ciImage
            }
            capturedCount += 1
            onStripFrameCaptured?(capturedCount)
        }

        return results
    }

    private func performOnLiveSlot<T>(
        _ slot: WebViewSlot,
        operation: () async throws -> T
    ) async throws -> T {
        guard !isShutDown, !slot.isTornDown else {
            throw HTMLMotionRasterizerError.rasterizerShutDown
        }
        let result: T
        do {
            result = try await operation()
        } catch {
            if isShutDown || slot.isTornDown {
                throw HTMLMotionRasterizerError.rasterizerShutDown
            }
            throw error
        }
        guard !isShutDown, !slot.isTornDown else {
            throw HTMLMotionRasterizerError.rasterizerShutDown
        }
        return result
    }

    // MARK: - Pool Management

    private func resolveOfflineRuleList() async throws -> WKContentRuleList {
        guard !isShutDown else {
            throw HTMLMotionRasterizerError.rasterizerShutDown
        }
        if let compiledRuleList {
            return compiledRuleList
        }
        if let existingTask = ruleCompilationTask {
            return try await existingTask.value
        }

        let compiler = offlineRuleListCompiler
        let task = Task<WKContentRuleList, Error> { @MainActor in
            try await compiler()
        }
        ruleCompilationTask = task

        do {
            let ruleList = try await task.value
            guard !isShutDown else {
                ruleCompilationTask = nil
                throw HTMLMotionRasterizerError.rasterizerShutDown
            }
            compiledRuleList = ruleList
            ruleCompilationTask = nil
            return ruleList
        } catch {
            ruleCompilationTask = nil
            if isShutDown {
                throw HTMLMotionRasterizerError.rasterizerShutDown
            }
            if let validationError = error as? HTMLMotionValidationError {
                throw validationError
            }
            throw HTMLMotionValidationError.contentRuleListCompilationFailed(error.localizedDescription)
        }
    }

    private func acquireSlot(
        preferredTemplateHash: String,
        targetSize: CGSize,
        contentRuleList: WKContentRuleList
    ) async throws -> WebViewSlot {
        guard !isShutDown else {
            throw HTMLMotionRasterizerError.rasterizerShutDown
        }
        try Task.checkCancellation()
        usageSequence &+= 1

        // 1. Prefer an idle live slot already loaded with the same template.
        if let warmSlot = slots.first(where: { !$0.isBusy && !$0.isTornDown && $0.loadedTemplateHash == preferredTemplateHash }) {
            warmSlot.isBusy = true
            warmSlot.lastUsedSequence = usageSequence
            return warmSlot
        }

        // 2. Grow pool if below capacity.
        if slots.count < maxPoolSize {
            let slot = WebViewSlot(size: targetSize, contentRuleList: contentRuleList)
            slot.isBusy = true
            slot.lastUsedSequence = usageSequence
            slots.append(slot)
            return slot
        }

        // 3. Reuse least-recently-used idle live slot.
        if let lruSlot = slots.filter({ !$0.isBusy && !$0.isTornDown }).min(by: { $0.lastUsedSequence < $1.lastUsedSequence }) {
            lruSlot.isBusy = true
            lruSlot.lastUsedSequence = usageSequence
            return lruSlot
        }

        // 4. All slots busy: suspend until one is released, task cancels, or pool teardown fails waiters.
        let waiterID = UUID()
        let cancelledFlag = OSAllocatedUnfairLock(initialState: false)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                if isShutDown {
                    continuation.resume(throwing: HTMLMotionRasterizerError.rasterizerShutDown)
                    return
                }
                if Task.isCancelled || cancelledFlag.withLock({ $0 }) {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                slotWaiters.append(SlotWaiter(
                    id: waiterID,
                    continuation: continuation,
                    cancelledFlag: cancelledFlag
                ))
                onSlotWaiterEnqueued?()
            }
        } onCancel: {
            cancelledFlag.withLock { $0 = true }
            Task { @MainActor [weak self] in
                self?.cancelSlotWaiter(id: waiterID)
            }
        }
    }

    private func releaseSlot(_ slot: WebViewSlot) {
        if slot.isTornDown || isShutDown {
            slot.isBusy = false
            slots.removeAll { $0 === slot }
            return
        }

        usageSequence &+= 1
        slot.lastUsedSequence = usageSequence

        while !slotWaiters.isEmpty {
            let waiter = slotWaiters.removeFirst()
            if waiter.cancelledFlag.withLock({ $0 }) {
                waiter.continuation.resume(throwing: CancellationError())
                continue
            }
            slot.isBusy = true
            waiter.continuation.resume(returning: slot)
            return
        }
        slot.isBusy = false
    }

    // MARK: - JavaScript Bridge & Snapshot

    private func applyParametersIfNeededAndSeek(
        paramsJSON: String?,
        hasCustomSettleHint: Bool,
        localTime: TimeInterval,
        duration: TimeInterval,
        in webView: WKWebView
    ) async throws -> Bool {
        do {
            if let paramsJSON {
                let result = try await webView.callAsyncJavaScript(
                    """
                    if (!window.capso || typeof window.capso.applyParams !== 'function' || typeof window.capso.seek !== 'function') {
                      throw new Error('Capso runtime is not available.');
                    }
                    window.capso.applyParams(JSON.parse(paramsJSON));
                    window.capso.seek(localTime, duration);
                    const hasCustomSettle = typeof window.capso.settle === 'function' && !window.capso.settle.__capsoDefault;
                    if (hasCustomSettle) {
                      await window.capso.settle();
                    }
                    return hasCustomSettle;
                    """,
                    arguments: [
                        "paramsJSON": paramsJSON,
                        "localTime": localTime,
                        "duration": duration,
                    ],
                    in: nil,
                    contentWorld: .page
                )
                return (result as? Bool) ?? true
            } else if !hasCustomSettleHint {
                // Fast synchronous seek avoiding callAsyncJavaScript Promise + dictionary marshaling.
                let result = try await webView.evaluateJavaScript(
                    "window.capso.seek(\(localTime),\(duration)); (typeof window.capso.settle === 'function' && !window.capso.settle.__capsoDefault);"
                )
                if (result as? Bool) == true {
                    _ = try await webView.callAsyncJavaScript(
                        "return await window.capso.settle();",
                        arguments: [:],
                        in: nil,
                        contentWorld: .page
                    )
                    return true
                }
                return false
            } else {
                let result = try await webView.callAsyncJavaScript(
                    """
                    if (!window.capso || typeof window.capso.seek !== 'function') {
                      throw new Error('Capso runtime is not available.');
                    }
                    window.capso.seek(localTime, duration);
                    const hasCustomSettle = typeof window.capso.settle === 'function' && !window.capso.settle.__capsoDefault;
                    if (hasCustomSettle) {
                      await window.capso.settle();
                    }
                    return hasCustomSettle;
                    """,
                    arguments: [
                        "localTime": localTime,
                        "duration": duration,
                    ],
                    in: nil,
                    contentWorld: .page
                )
                return (result as? Bool) ?? true
            }
        } catch {
            throw HTMLMotionRasterizerError.scriptEvaluationFailed(error.localizedDescription)
        }
    }

    private func makeSnapshotConfiguration(
        backingScaleFactor: CGFloat,
        layoutSize: CGSize,
        targetWidth: Int
    ) -> WKSnapshotConfiguration {
        let safeScale = (backingScaleFactor.isFinite && backingScaleFactor > 0) ? backingScaleFactor : 1.0
        let config = WKSnapshotConfiguration()
        config.rect = CGRect(origin: .zero, size: layoutSize)
        config.snapshotWidth = NSNumber(value: Double(targetWidth) / Double(safeScale))
        config.afterScreenUpdates = true
        return config
    }

    private func captureRawSnapshot(
        from webView: WKWebView,
        configuration: WKSnapshotConfiguration,
        targetWidth: Int,
        targetHeight: Int
    ) async throws -> CGImage {
        let nsImage: NSImage
        do {
            nsImage = try await webView.takeSnapshot(configuration: configuration)
        } catch {
            throw HTMLMotionRasterizerError.snapshotFailed(error.localizedDescription)
        }

        var proposedRect = CGRect(x: 0, y: 0, width: CGFloat(targetWidth), height: CGFloat(targetHeight))
        guard let rawCGImage = nsImage.cgImage(forProposedRect: &proposedRect, context: nil, hints: nil) else {
            throw HTMLMotionRasterizerError.cgImageConversionFailed
        }

        return rawCGImage
    }

    private static let hexDigits: [UInt8] = Array("0123456789abcdef".utf8)

    private func sha256Hex(_ string: String) -> String {
        var copy = string
        let digest: SHA256Digest = copy.withUTF8 { utf8Buf in
            SHA256.hash(data: UnsafeRawBufferPointer(utf8Buf))
        }
        return String(unsafeUninitializedCapacity: 64) { out in
            var idx = 0
            for byte in digest {
                out[idx] = Self.hexDigits[Int(byte >> 4)]
                out[idx + 1] = Self.hexDigits[Int(byte & 0x0F)]
                idx += 2
            }
            return 64
        }
    }
}

// MARK: - WebKit Integration Extensions

public extension HTMLMotionContract {
    /// Builds a `WKUserScript` that injects `capso-runtime.js` at document start.
    @MainActor
    static func runtimeUserScript() -> WKUserScript {
        WKUserScript(
            source: runtimeScript,
            injectionTime: .atDocumentStart,
            forMainFrameOnly: true
        )
    }
}

@MainActor
private enum CompiledOfflineRuleListCache {
    static var defaultRuleList: WKContentRuleList?
}

public extension HTMLMotionValidator {
    /// Compiles (or loads from store) the runtime `WKContentRuleList` blocking all remote network traffic.
    @MainActor
    static func compileOfflineContentRuleList(
        store: WKContentRuleListStore? = nil
    ) async throws -> WKContentRuleList {
        if store == nil, let cached = CompiledOfflineRuleListCache.defaultRuleList {
            return cached
        }
        let resolvedStore = store ?? makeDefaultRuleListStore()
        let compiled: WKContentRuleList = try await withCheckedThrowingContinuation { continuation in
            resolvedStore.compileContentRuleList(
                forIdentifier: offlineContentRuleListIdentifier,
                encodedContentRuleList: offlineContentRuleListJSON
            ) { ruleList, error in
                if let error {
                    continuation.resume(
                        throwing: HTMLMotionValidationError.contentRuleListCompilationFailed(
                            error.localizedDescription
                        )
                    )
                } else if let ruleList {
                    continuation.resume(returning: ruleList)
                } else {
                    continuation.resume(
                        throwing: HTMLMotionValidationError.contentRuleListCompilationFailed(
                            "WebKit returned neither a WKContentRuleList nor an error."
                        )
                    )
                }
            }
        }
        if store == nil {
            CompiledOfflineRuleListCache.defaultRuleList = compiled
        }
        return compiled
    }

    @MainActor
    private static func makeDefaultRuleListStore() -> WKContentRuleListStore {
        let cacheDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("CapsoMotionKitRuleLists", isDirectory: true)
        try? FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)
        if let customStore = WKContentRuleListStore(url: cacheDir) {
            return customStore
        }
        return WKContentRuleListStore.default()
    }
}
