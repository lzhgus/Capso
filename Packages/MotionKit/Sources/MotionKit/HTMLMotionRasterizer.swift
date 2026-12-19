// Packages/MotionKit/Sources/MotionKit/HTMLMotionRasterizer.swift

import AppKit
import CoreGraphics
import CoreImage
import CryptoKit
import EditorKit
import Foundation
import WebKit

/// Errors thrown during offscreen HTML motion rasterization.
public enum HTMLMotionRasterizerError: Error, LocalizedError, Sendable, Equatable {
    case invalidCanvasSize(CGSize)
    case webViewLoadFailed(String)
    case webViewLoadTimedOut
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
        case .scriptEvaluationFailed(let reason):
            return "Failed to evaluate HTML motion runtime script: \(reason)"
        case .snapshotFailed(let reason):
            return "WKWebView snapshot failed: \(reason)"
        case .cgImageConversionFailed:
            return "Failed to extract RGBA CGImage from WKWebView snapshot."
        }
    }
}

/// Diagnostic counters exposed by `HTMLMotionRasterizer` for profiling and testing cache behavior.
public struct HTMLMotionRasterizerStats: Sendable, Equatable {
    public let cacheHits: Int
    public let cacheMisses: Int
    public let snapshotCount: Int
    public let cachedFrameCount: Int

    public init(cacheHits: Int, cacheMisses: Int, snapshotCount: Int, cachedFrameCount: Int) {
        self.cacheHits = cacheHits
        self.cacheMisses = cacheMisses
        self.snapshotCount = snapshotCount
        self.cachedFrameCount = cachedFrameCount
    }
}

/// Offscreen `WKWebView` rasterizer implementing `EditorKit.HTMLFrameRasterizing`.
///
/// Manages a pool of transparent, non-persistent offscreen `WKWebView` instances on `@MainActor`,
/// enforces 100% offline execution via static validation + compiled `WKContentRuleList`,
/// quantizes `localTime` to 1/60s buckets, and maintains an LRU cache of rendered frames.
public final class HTMLMotionRasterizer: HTMLFrameRasterizing, Sendable {

    private let engine: MainActorRasterEngine

    /// Creates an HTML motion rasterizer.
    ///
    /// - Parameters:
    ///   - maxCacheEntries: Maximum number of quantized frames retained in the LRU cache.
    ///   - quantizationFPS: Frame-rate grid used to quantize `localTime` (default `60.0` = 1/60s buckets).
    ///   - maxPoolSize: Maximum number of offscreen `WKWebView` instances kept in the pool.
    public init(
        maxCacheEntries: Int = 128,
        quantizationFPS: Double = 60.0,
        maxPoolSize: Int = 2
    ) {
        self.engine = MainActorRasterEngine(
            maxCacheEntries: max(1, maxCacheEntries),
            quantizationFPS: max(1.0, quantizationFPS),
            maxPoolSize: max(1, maxPoolSize)
        )
    }

    public func renderFrame(
        payload: HTMLOverlayPayload,
        localTime: TimeInterval,
        duration: TimeInterval,
        canvasSize: CGSize
    ) async throws -> CIImage {
        let cgImage = try await engine.renderCGImage(
            payload: payload,
            localTime: localTime,
            duration: duration,
            canvasSize: canvasSize
        )
        return CIImage(cgImage: cgImage)
    }

    /// Returns current cache hit/miss and snapshot statistics.
    public func stats() async -> HTMLMotionRasterizerStats {
        await engine.stats()
    }

    /// Clears the in-memory quantized frame cache and resets statistics.
    public func clearCache() async {
        await engine.clearCache()
    }

    /// Tears down all pooled offscreen `WKWebView` instances and hidden host windows.
    public func releaseWebViews() async {
        await engine.releaseWebViews()
    }
}

// MARK: - @MainActor Offscreen WebView Engine

@MainActor
private final class MainActorRasterEngine {

    private struct FrameCacheKey: Hashable, Sendable {
        let templateHash: String
        let paramsHash: String
        let quantizedTimeBucket: Int
        let quantizedDurationBucket: Int
        let targetWidth: Int
        let targetHeight: Int
    }

    @MainActor
    private final class LRUFrameCache {
        private let capacity: Int
        private var storage: [FrameCacheKey: CGImage] = [:]
        private var order: [FrameCacheKey] = []
        private(set) var hits: Int = 0
        private(set) var misses: Int = 0

        init(capacity: Int) {
            self.capacity = capacity
        }

        var count: Int { storage.count }

        func get(_ key: FrameCacheKey) -> CGImage? {
            guard let image = storage[key] else {
                return nil
            }
            hits += 1
            promote(key)
            return image
        }

        func recordMiss() {
            misses += 1
        }

        func set(_ image: CGImage, for key: FrameCacheKey) {
            if storage[key] != nil {
                storage[key] = image
                promote(key)
                return
            }
            storage[key] = image
            order.append(key)
            if order.count > capacity {
                let evicted = order.removeFirst()
                storage.removeValue(forKey: evicted)
            }
        }

        func clear() {
            storage.removeAll()
            order.removeAll()
            hits = 0
            misses = 0
        }

        private func promote(_ key: FrameCacheKey) {
            if let index = order.firstIndex(of: key) {
                order.remove(at: index)
            }
            order.append(key)
        }
    }

    @MainActor
    private final class OffscreenNavigationDelegate: NSObject, WKNavigationDelegate {
        private var loadContinuation: CheckedContinuation<Void, Error>?

        func waitForLoad(action: () -> Void, timeoutSeconds: TimeInterval = 10.0) async throws {
            cancelPending(with: HTMLMotionRasterizerError.webViewLoadFailed("Superseded by a new load request."))

            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                self.loadContinuation = continuation
                action()

                Task { @MainActor [weak self] in
                    try? await Task.sleep(nanoseconds: UInt64(timeoutSeconds * 1_000_000_000))
                    guard let self, self.loadContinuation != nil else { return }
                    self.complete(with: .failure(HTMLMotionRasterizerError.webViewLoadTimedOut))
                }
            }
        }

        func cancelPending(with error: Error) {
            complete(with: .failure(error))
        }

        private func complete(with result: Result<Void, Error>) {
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
        var lastUsedSequence: UInt64 = 0

        init(size: CGSize, contentRuleList: WKContentRuleList?) {
            // Ensure AppKit window server connection exists in headless/CLI test hosts.
            _ = NSApplication.shared

            let contentController = WKUserContentController()
            contentController.addUserScript(HTMLMotionContract.runtimeUserScript())
            if let contentRuleList {
                contentController.add(contentRuleList)
            }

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
            guard currentSize != targetSize else { return }
            currentSize = targetSize
            let rect = CGRect(origin: .zero, size: targetSize)
            window.setContentSize(targetSize)
            window.setFrameOrigin(NSPoint(x: -100_000, y: -100_000))
            webView.frame = rect
        }

        func tearDown() {
            delegate.cancelPending(with: HTMLMotionRasterizerError.webViewLoadFailed("WebView slot released."))
            webView.navigationDelegate = nil
            webView.stopLoading()
            window.contentView = nil
            window.orderOut(nil)
        }
    }

    private let maxCacheEntries: Int
    private let quantizationFPS: Double
    private let maxPoolSize: Int

    private var cache: LRUFrameCache?
    private var slots: [WebViewSlot] = []
    private var slotWaiters: [CheckedContinuation<WebViewSlot, Never>] = []
    private var usageSequence: UInt64 = 0
    private var snapshotCount: Int = 0
    private var compiledRuleList: WKContentRuleList?
    private var hasAttemptedRuleCompilation = false

    nonisolated init(maxCacheEntries: Int, quantizationFPS: Double, maxPoolSize: Int) {
        self.maxCacheEntries = maxCacheEntries
        self.quantizationFPS = quantizationFPS
        self.maxPoolSize = maxPoolSize
    }

    private func ensureCache() -> LRUFrameCache {
        if let cache {
            return cache
        }
        let created = LRUFrameCache(capacity: maxCacheEntries)
        self.cache = created
        return created
    }

    func stats() -> HTMLMotionRasterizerStats {
        let frameCache = ensureCache()
        return HTMLMotionRasterizerStats(
            cacheHits: frameCache.hits,
            cacheMisses: frameCache.misses,
            snapshotCount: snapshotCount,
            cachedFrameCount: frameCache.count
        )
    }

    func clearCache() {
        ensureCache().clear()
        snapshotCount = 0
    }

    func releaseWebViews() {
        for slot in slots {
            slot.tearDown()
        }
        slots.removeAll()
    }

    func renderCGImage(
        payload: HTMLOverlayPayload,
        localTime: TimeInterval,
        duration: TimeInterval,
        canvasSize: CGSize
    ) async throws -> CGImage {
        guard canvasSize.width.isFinite,
              canvasSize.height.isFinite,
              canvasSize.width >= 1,
              canvasSize.height >= 1
        else {
            throw HTMLMotionRasterizerError.invalidCanvasSize(canvasSize)
        }

        let clampedRect = payload.rect.clamped(minSize: 0.01)
        let targetWidth = max(1, Int((canvasSize.width * clampedRect.width).rounded()))
        let targetHeight = max(1, Int((canvasSize.height * clampedRect.height).rounded()))
        let targetSize = CGSize(width: CGFloat(targetWidth), height: CGFloat(targetHeight))

        // Resolve HTML (and validate custom HTML offline safety before touching WebKit).
        let (html, schema) = try BuiltInMotionTemplates.resolveHTML(for: payload)
        let mergedParams = HTMLMotionContract.mergedParameters(payload.parameters, with: schema)
        let paramsJSON = try HTMLMotionContract.serializeParametersJSON(mergedParams)

        let sanitizedTime = localTime.isFinite ? max(0, localTime) : 0
        let sanitizedDuration = duration.isFinite ? max(0, duration) : 0
        let quantizedTimeBucket = Int((sanitizedTime * quantizationFPS).rounded())
        let quantizedDurationBucket = Int((sanitizedDuration * quantizationFPS).rounded())
        let quantizedTime = Double(quantizedTimeBucket) / quantizationFPS

        let templateHash = sha256Hex(html)
        let paramsHash = sha256Hex(paramsJSON)

        let cacheKey = FrameCacheKey(
            templateHash: templateHash,
            paramsHash: paramsHash,
            quantizedTimeBucket: quantizedTimeBucket,
            quantizedDurationBucket: quantizedDurationBucket,
            targetWidth: targetWidth,
            targetHeight: targetHeight
        )

        let frameCache = ensureCache()
        if let cached = frameCache.get(cacheKey) {
            return cached
        }

        let ruleList = await resolveOfflineRuleList()
        let slot = await acquireSlot(
            preferredTemplateHash: templateHash,
            targetSize: targetSize,
            contentRuleList: ruleList
        )
        defer { releaseSlot(slot) }

        // Check cache once more after waiting on a pooled slot in case an identical frame just landed.
        if let cached = frameCache.get(cacheKey) {
            return cached
        }
        frameCache.recordMiss()

        slot.resizeIfNeeded(to: targetSize)

        if slot.loadedTemplateHash != templateHash {
            try await slot.delegate.waitForLoad {
                slot.webView.loadHTMLString(html, baseURL: nil)
            }
            slot.loadedTemplateHash = templateHash
            slot.appliedParamsHash = nil
        }

        if slot.appliedParamsHash != paramsHash {
            try await applyParameters(paramsJSON: paramsJSON, in: slot.webView)
            slot.appliedParamsHash = paramsHash
        }

        try await seekAndSettle(
            localTime: quantizedTime,
            duration: sanitizedDuration,
            in: slot.webView
        )

        let snapshotImage = try await captureSnapshot(
            from: slot.webView,
            targetWidth: targetWidth,
            targetHeight: targetHeight
        )

        snapshotCount += 1
        frameCache.set(snapshotImage, for: cacheKey)
        return snapshotImage
    }

    // MARK: - Pool Management

    private func resolveOfflineRuleList() async -> WKContentRuleList? {
        if hasAttemptedRuleCompilation {
            return compiledRuleList
        }
        hasAttemptedRuleCompilation = true
        compiledRuleList = try? await HTMLMotionValidator.compileOfflineContentRuleList()
        return compiledRuleList
    }

    private func acquireSlot(
        preferredTemplateHash: String,
        targetSize: CGSize,
        contentRuleList: WKContentRuleList?
    ) async -> WebViewSlot {
        usageSequence &+= 1

        // 1. Prefer an idle slot already loaded with the same template.
        if let warmSlot = slots.first(where: { !$0.isBusy && $0.loadedTemplateHash == preferredTemplateHash }) {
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

        // 3. Reuse least-recently-used idle slot.
        if let lruSlot = slots.filter({ !$0.isBusy }).min(by: { $0.lastUsedSequence < $1.lastUsedSequence }) {
            lruSlot.isBusy = true
            lruSlot.lastUsedSequence = usageSequence
            return lruSlot
        }

        // 4. All slots busy: suspend until one is released.
        return await withCheckedContinuation { continuation in
            slotWaiters.append(continuation)
        }
    }

    private func releaseSlot(_ slot: WebViewSlot) {
        usageSequence &+= 1
        slot.lastUsedSequence = usageSequence

        if !slotWaiters.isEmpty {
            let waiter = slotWaiters.removeFirst()
            slot.isBusy = true
            waiter.resume(returning: slot)
        } else {
            slot.isBusy = false
        }
    }

    // MARK: - JavaScript Bridge & Snapshot

    private func applyParameters(paramsJSON: String, in webView: WKWebView) async throws {
        do {
            _ = try await webView.callAsyncJavaScript(
                """
                if (!window.capso || typeof window.capso.applyParams !== 'function') {
                  throw new Error('Capso runtime is not available.');
                }
                const parsed = JSON.parse(paramsJSON);
                window.capso.applyParams(parsed);
                return true;
                """,
                arguments: ["paramsJSON": paramsJSON],
                in: nil,
                contentWorld: .page
            )
        } catch {
            throw HTMLMotionRasterizerError.scriptEvaluationFailed(error.localizedDescription)
        }
    }

    private func seekAndSettle(
        localTime: TimeInterval,
        duration: TimeInterval,
        in webView: WKWebView
    ) async throws {
        do {
            _ = try await webView.callAsyncJavaScript(
                """
                if (!window.capso || typeof window.capso.seek !== 'function') {
                  throw new Error('Capso runtime is not available.');
                }
                window.capso.seek(localTime, duration);
                if (typeof window.capso.settle === 'function') {
                  return await window.capso.settle();
                }
                await new Promise((resolve) => requestAnimationFrame(() => requestAnimationFrame(resolve)));
                return true;
                """,
                arguments: [
                    "localTime": localTime,
                    "duration": duration,
                ],
                in: nil,
                contentWorld: .page
            )
        } catch {
            throw HTMLMotionRasterizerError.scriptEvaluationFailed(error.localizedDescription)
        }
    }

    private func captureSnapshot(
        from webView: WKWebView,
        targetWidth: Int,
        targetHeight: Int
    ) async throws -> CGImage {
        let config = WKSnapshotConfiguration()
        config.rect = CGRect(x: 0, y: 0, width: CGFloat(targetWidth), height: CGFloat(targetHeight))
        config.snapshotWidth = NSNumber(value: targetWidth)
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

        // Normalize into exact target pixel dimensions with RGBA premultipliedLast alpha channel,
        // ensuring consistent 1:1 dimensions on both 1x headless and 2x Retina displays.
        return try normalizeToExactRGBA(rawCGImage, width: targetWidth, height: targetHeight)
    }

    private func normalizeToExactRGBA(_ image: CGImage, width: Int, height: Int) throws -> CGImage {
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

    private func sha256Hex(_ string: String) -> String {
        let digest = SHA256.hash(data: Data(string.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }
}
