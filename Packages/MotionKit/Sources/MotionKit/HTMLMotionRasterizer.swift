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
            onSlotWaiterEnqueued: nil
        )
    }

    internal init(
        maxCacheEntries: Int = 128,
        maxCacheBytes: Int = HTMLMotionRasterizer.defaultMaxCacheBytes,
        quantizationFPS: Double = 60.0,
        maxPoolSize: Int = 2,
        offlineRuleListCompiler: @escaping OfflineRuleListCompiler,
        onSlotWaiterEnqueued: (@MainActor @Sendable () -> Void)? = nil
    ) {
        self.engine = MainActorRasterEngine(
            maxCacheEntries: max(1, maxCacheEntries),
            maxCacheBytes: max(0, maxCacheBytes),
            quantizationFPS: max(1.0, quantizationFPS),
            maxPoolSize: max(1, maxPoolSize),
            offlineRuleListCompiler: offlineRuleListCompiler,
            onSlotWaiterEnqueued: onSlotWaiterEnqueued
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
        try await engine.renderCIImage(
            payload: payload,
            localTime: localTime,
            duration: duration,
            canvasSize: canvasSize,
            outputScale: outputScale
        )
    }

    /// Returns current cache hit/miss, byte usage, and snapshot statistics.
    public func stats() async -> HTMLMotionRasterizerStats {
        await engine.stats()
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

@MainActor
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
    func set(_ image: CGImage, for key: Key, costBytesOverride: Int? = nil) -> Bool {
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
            ciImages[existingIdx] = nil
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
            ciImages[idx] = nil
            costs[idx] = cost
            prev[idx] = tail
            next[idx] = -1
        } else {
            idx = keys.count
            keys.append(key)
            images.append(image)
            ciImages.append(nil)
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

// MARK: - @MainActor Offscreen WebView Engine

@MainActor
private final class MainActorRasterEngine {

    private struct FrameCacheKey: Hashable, Sendable {
        let templateSeq: UInt64
        let paramsSeq: UInt64
        let quantizedTimeBucket: Int
        let quantizedDurationBucket: Int
        let layoutWidth: Int
        let layoutHeight: Int
        let targetWidth: Int
        let targetHeight: Int
    }

    private struct PreparedTemplateEntry: Sendable {
        let template: PreparedHTMLTemplate
        let seqID: UInt64
    }

    private struct PreparedParamsCacheKey: Hashable {
        let templateSeq: UInt64
        let parameters: [String: HTMLParamValue]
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
    }

    @MainActor
    private final class WebViewSlot {
        let window: NSWindow
        let webView: WKWebView
        let delegate: OffscreenNavigationDelegate
        var loadedTemplateHash: String?
        var appliedParamsHash: String?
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
            delegate.cancelPending(with: error)
            webView.navigationDelegate = nil
            webView.stopLoading()
            window.contentView = nil
            window.orderOut(nil)
        }
    }

    private let maxCacheEntries: Int
    private let maxCacheBytes: Int
    private let quantizationFPS: Double
    private let maxPoolSize: Int
    private let offlineRuleListCompiler: HTMLMotionRasterizer.OfflineRuleListCompiler
    private let onSlotWaiterEnqueued: (@MainActor @Sendable () -> Void)?

    private var cache: LRUFrameCache<FrameCacheKey>?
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
    private var snapshotCount: Int = 0
    private var compiledRuleList: WKContentRuleList?
    private var ruleCompilationTask: Task<WKContentRuleList, Error>?
    private var isShutDown: Bool = false
    private var cacheEpoch: UInt64 = 0

    var activeSlotCount: Int { slots.count }
    var pendingSlotWaiterCount: Int { slotWaiters.count }

    nonisolated init(
        maxCacheEntries: Int,
        maxCacheBytes: Int,
        quantizationFPS: Double,
        maxPoolSize: Int,
        offlineRuleListCompiler: @escaping HTMLMotionRasterizer.OfflineRuleListCompiler,
        onSlotWaiterEnqueued: (@MainActor @Sendable () -> Void)?
    ) {
        self.maxCacheEntries = maxCacheEntries
        self.maxCacheBytes = maxCacheBytes
        self.quantizationFPS = quantizationFPS
        self.maxPoolSize = maxPoolSize
        self.offlineRuleListCompiler = offlineRuleListCompiler
        self.onSlotWaiterEnqueued = onSlotWaiterEnqueued
    }

    private func ensureCache() -> LRUFrameCache<FrameCacheKey> {
        if let cache {
            return cache
        }
        let created = LRUFrameCache<FrameCacheKey>(
            capacity: maxCacheEntries,
            maxBytes: maxCacheBytes
        )
        self.cache = created
        if !isShutDown && memoryPressureToken == nil {
            memoryPressureToken = MemoryPressureToken { [weak self] in
                self?.handleMemoryPressure()
            }
        }
        return created
    }

    func handleMemoryPressure() {
        cacheEpoch &+= 1
        cache?.clear(resetStats: false)
    }

    func stats() -> HTMLMotionRasterizerStats {
        let frameCache = ensureCache()
        return HTMLMotionRasterizerStats(
            cacheHits: frameCache.hits,
            cacheMisses: frameCache.misses,
            snapshotCount: snapshotCount,
            cachedFrameCount: frameCache.count,
            cachedBytes: frameCache.currentBytes
        )
    }

    func shutdown() {
        guard !isShutDown else { return }
        isShutDown = true
        cacheEpoch &+= 1

        ruleCompilationTask?.cancel()
        ruleCompilationTask = nil
        compiledRuleList = nil

        tearDownSlotsAndWaiters(with: HTMLMotionRasterizerError.rasterizerShutDown)

        memoryPressureToken?.cancel()
        memoryPressureToken = nil

        cache?.clear(resetStats: false)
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
            if customTemplateOrder.count > maxCustomTemplateCacheEntries {
                let evicted = customTemplateOrder.removeFirst()
                customTemplateCache.removeValue(forKey: evicted)
            }
            lastCustomHTML = customHTML
            lastCustomPrepared = entry
            return entry
        }

        guard let builtIn = BuiltInMotionTemplates.template(id: payload.templateID) else {
            throw BuiltInMotionTemplateError.templateNotFound(payload.templateID)
        }
        if let cached = builtInTemplateCache[builtIn.id] {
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
        if preparedParamsOrder.count > maxPreparedParamsCacheEntries {
            let evicted = preparedParamsOrder.removeFirst()
            preparedParamsCache.removeValue(forKey: evicted)
        }
        lastPreparedParamsKey = key
        lastPreparedParams = prepared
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
        guard canvasSize.width.isFinite,
              canvasSize.height.isFinite,
              canvasSize.width >= 1,
              canvasSize.height >= 1
        else {
            throw HTMLMotionRasterizerError.invalidCanvasSize(canvasSize)
        }

        let clampedScale: CGFloat = (outputScale.isFinite && outputScale > 0)
            ? min(1.0, outputScale)
            : 1.0
        let clampedRect = payload.rect.clamped(minSize: 0.01)
        let layoutWidth = max(1, Int((canvasSize.width * clampedRect.width).rounded()))
        let layoutHeight = max(1, Int((canvasSize.height * clampedRect.height).rounded()))
        let layoutSize = CGSize(width: CGFloat(layoutWidth), height: CGFloat(layoutHeight))
        let targetWidth = max(1, Int((CGFloat(layoutWidth) * clampedScale).rounded()))
        let targetHeight = max(1, Int((CGFloat(layoutHeight) * clampedScale).rounded()))

        // Prepare & cache validated template and serialized parameters before touching WebKit.
        let templateEntry = try prepareTemplate(for: payload)
        let preparedTemplate = templateEntry.template
        let preparedParams = try prepareParameters(payload.parameters, templateEntry: templateEntry)

        let sanitizedTime = localTime.isFinite ? max(0, localTime) : 0
        let sanitizedDuration = duration.isFinite ? max(0, duration) : 0
        let quantizedTimeBucket = Int((sanitizedTime * quantizationFPS).rounded())
        let quantizedDurationBucket = Int((sanitizedDuration * quantizationFPS).rounded())
        let quantizedTime = Double(quantizedTimeBucket) / quantizationFPS

        let templateHash = preparedTemplate.templateHash
        let paramsHash = preparedParams.paramsHash

        let cacheKey = FrameCacheKey(
            templateSeq: templateEntry.seqID,
            paramsSeq: preparedParams.seqID,
            quantizedTimeBucket: quantizedTimeBucket,
            quantizedDurationBucket: quantizedDurationBucket,
            layoutWidth: layoutWidth,
            layoutHeight: layoutHeight,
            targetWidth: targetWidth,
            targetHeight: targetHeight
        )

        let frameCache = ensureCache()
        if let cached = frameCache.getCIImage(cacheKey) {
            return cached
        }

        let startCacheEpoch = cacheEpoch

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
                targetSize: layoutSize,
                contentRuleList: ruleList
            )
            defer { releaseSlot(slot) }

            guard !isShutDown, !slot.isTornDown else {
                throw HTMLMotionRasterizerError.rasterizerShutDown
            }
            try Task.checkCancellation()

            // Check cache once more after waiting on a pooled slot in case an identical frame just landed.
            if let cached = frameCache.getCIImage(cacheKey) {
                return cached
            }
            frameCache.recordMiss()

            slot.resizeIfNeeded(to: layoutSize)

            if slot.loadedTemplateHash != templateHash {
                try await performOnLiveSlot(slot) {
                    try await slot.delegate.waitForLoad {
                        slot.webView.loadHTMLString(preparedTemplate.html, baseURL: nil)
                    }
                }
                slot.loadedTemplateHash = templateHash
                slot.appliedParamsHash = nil
            }

            // Coalesce parameter application and seek into a single WebKit IPC round-trip
            // when parameters changed, avoiding an extra cross-process eval + layout flush.
            let needsParams = slot.appliedParamsHash != paramsHash
            try await performOnLiveSlot(slot) {
                try await applyParametersIfNeededAndSeek(
                    paramsJSON: needsParams ? preparedParams.paramsJSON : nil,
                    localTime: quantizedTime,
                    duration: sanitizedDuration,
                    in: slot.webView
                )
            }
            if needsParams {
                slot.appliedParamsHash = paramsHash
            }

            rawSnapshotImage = try await performOnLiveSlot(slot) {
                try await captureRawSnapshot(
                    from: slot.webView,
                    backingScaleFactor: slot.window.backingScaleFactor,
                    layoutSize: layoutSize,
                    targetWidth: targetWidth,
                    targetHeight: targetHeight
                )
            }
        }

        // Normalize off the main thread when the snapshot doesn't already satisfy the RGBA contract.
        let snapshotImage = try await HTMLMotionImageNormalizer.normalize(
            rawSnapshotImage,
            width: targetWidth,
            height: targetHeight
        )

        guard !isShutDown else {
            throw HTMLMotionRasterizerError.rasterizerShutDown
        }

        snapshotCount += 1
        if cacheEpoch == startCacheEpoch {
            frameCache.set(snapshotImage, for: cacheKey)
        }
        return CIImage(cgImage: snapshotImage)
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
        localTime: TimeInterval,
        duration: TimeInterval,
        in webView: WKWebView
    ) async throws {
        do {
            if let paramsJSON {
                _ = try await webView.callAsyncJavaScript(
                    """
                    if (!window.capso || typeof window.capso.applyParams !== 'function' || typeof window.capso.seek !== 'function') {
                      throw new Error('Capso runtime is not available.');
                    }
                    window.capso.applyParams(JSON.parse(paramsJSON));
                    window.capso.seek(localTime, duration);
                    if (typeof window.capso.settle === 'function' && !window.capso.settle.__capsoDefault) {
                      return await window.capso.settle();
                    }
                    return true;
                    """,
                    arguments: [
                        "paramsJSON": paramsJSON,
                        "localTime": localTime,
                        "duration": duration,
                    ],
                    in: nil,
                    contentWorld: .page
                )
            } else {
                _ = try await webView.callAsyncJavaScript(
                    """
                    if (!window.capso || typeof window.capso.seek !== 'function') {
                      throw new Error('Capso runtime is not available.');
                    }
                    window.capso.seek(localTime, duration);
                    if (typeof window.capso.settle === 'function' && !window.capso.settle.__capsoDefault) {
                      return await window.capso.settle();
                    }
                    return true;
                    """,
                    arguments: [
                        "localTime": localTime,
                        "duration": duration,
                    ],
                    in: nil,
                    contentWorld: .page
                )
            }
        } catch {
            throw HTMLMotionRasterizerError.scriptEvaluationFailed(error.localizedDescription)
        }
    }

    private func captureRawSnapshot(
        from webView: WKWebView,
        backingScaleFactor: CGFloat,
        layoutSize: CGSize,
        targetWidth: Int,
        targetHeight: Int
    ) async throws -> CGImage {
        let safeScale = (backingScaleFactor.isFinite && backingScaleFactor > 0) ? backingScaleFactor : 1.0
        let config = WKSnapshotConfiguration()
        config.rect = CGRect(origin: .zero, size: layoutSize)
        config.snapshotWidth = NSNumber(value: Double(targetWidth) / Double(safeScale))
        config.afterScreenUpdates = true

        let nsImage: NSImage
        do {
            nsImage = try await webView.takeSnapshot(configuration: config)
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
