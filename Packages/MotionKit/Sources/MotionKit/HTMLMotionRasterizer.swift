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
    case webViewReleased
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
        case .webViewReleased:
            return "Offscreen WKWebView pool was released during rasterization."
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

    typealias OfflineRuleListCompiler = @MainActor @Sendable () async throws -> WKContentRuleList

    private let engine: MainActorRasterEngine

    /// Creates an HTML motion rasterizer.
    ///
    /// - Parameters:
    ///   - maxCacheEntries: Maximum number of quantized frames retained in the LRU cache.
    ///   - quantizationFPS: Frame-rate grid used to quantize `localTime` (default `60.0` = 1/60s buckets).
    ///   - maxPoolSize: Maximum number of offscreen `WKWebView` instances kept in the pool.
    public convenience init(
        maxCacheEntries: Int = 128,
        quantizationFPS: Double = 60.0,
        maxPoolSize: Int = 2
    ) {
        self.init(
            maxCacheEntries: maxCacheEntries,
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
        quantizationFPS: Double = 60.0,
        maxPoolSize: Int = 2,
        offlineRuleListCompiler: @escaping OfflineRuleListCompiler,
        onSlotWaiterEnqueued: (@MainActor @Sendable () -> Void)? = nil
    ) {
        self.engine = MainActorRasterEngine(
            maxCacheEntries: max(1, maxCacheEntries),
            quantizationFPS: max(1.0, quantizationFPS),
            maxPoolSize: max(1, maxPoolSize),
            offlineRuleListCompiler: offlineRuleListCompiler,
            onSlotWaiterEnqueued: onSlotWaiterEnqueued
        )
    }

    /// Renders a single frame of an HTML motion overlay.
    ///
    /// - Parameter canvasSize: Full composition canvas dimensions in pixels. The rasterizer
    ///   multiplies `canvasSize` by `payload.rect` exactly once to derive the overlay's output size.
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

        func tearDown() {
            guard !isTornDown else { return }
            isTornDown = true
            isBusy = false
            delegate.cancelPending(with: HTMLMotionRasterizerError.webViewReleased)
            webView.navigationDelegate = nil
            webView.stopLoading()
            window.contentView = nil
            window.orderOut(nil)
        }
    }

    private let maxCacheEntries: Int
    private let quantizationFPS: Double
    private let maxPoolSize: Int
    private let offlineRuleListCompiler: HTMLMotionRasterizer.OfflineRuleListCompiler
    private let onSlotWaiterEnqueued: (@MainActor @Sendable () -> Void)?

    private var cache: LRUFrameCache?
    private var slots: [WebViewSlot] = []
    private var slotWaiters: [CheckedContinuation<WebViewSlot, Error>] = []
    private var usageSequence: UInt64 = 0
    private var snapshotCount: Int = 0
    private var compiledRuleList: WKContentRuleList?
    private var ruleCompilationTask: Task<WKContentRuleList, Error>?

    nonisolated init(
        maxCacheEntries: Int,
        quantizationFPS: Double,
        maxPoolSize: Int,
        offlineRuleListCompiler: @escaping HTMLMotionRasterizer.OfflineRuleListCompiler,
        onSlotWaiterEnqueued: (@MainActor @Sendable () -> Void)?
    ) {
        self.maxCacheEntries = maxCacheEntries
        self.quantizationFPS = quantizationFPS
        self.maxPoolSize = maxPoolSize
        self.offlineRuleListCompiler = offlineRuleListCompiler
        self.onSlotWaiterEnqueued = onSlotWaiterEnqueued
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
        let activeSlots = slots
        slots.removeAll()
        for slot in activeSlots {
            slot.tearDown()
        }

        let pendingWaiters = slotWaiters
        slotWaiters.removeAll()
        for waiter in pendingWaiters {
            waiter.resume(throwing: HTMLMotionRasterizerError.webViewReleased)
        }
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

        let ruleList = try await resolveOfflineRuleList()
        let slot = try await acquireSlot(
            preferredTemplateHash: templateHash,
            targetSize: targetSize,
            contentRuleList: ruleList
        )
        defer { releaseSlot(slot) }

        guard !slot.isTornDown else {
            throw HTMLMotionRasterizerError.webViewReleased
        }

        // Check cache once more after waiting on a pooled slot in case an identical frame just landed.
        if let cached = frameCache.get(cacheKey) {
            return cached
        }
        frameCache.recordMiss()

        slot.resizeIfNeeded(to: targetSize)

        if slot.loadedTemplateHash != templateHash {
            guard !slot.isTornDown else {
                throw HTMLMotionRasterizerError.webViewReleased
            }
            do {
                try await slot.delegate.waitForLoad {
                    slot.webView.loadHTMLString(html, baseURL: nil)
                }
            } catch {
                if slot.isTornDown {
                    throw HTMLMotionRasterizerError.webViewReleased
                }
                throw error
            }
            guard !slot.isTornDown else {
                throw HTMLMotionRasterizerError.webViewReleased
            }
            slot.loadedTemplateHash = templateHash
            slot.appliedParamsHash = nil
        }

        if slot.appliedParamsHash != paramsHash {
            guard !slot.isTornDown else {
                throw HTMLMotionRasterizerError.webViewReleased
            }
            do {
                try await applyParameters(paramsJSON: paramsJSON, in: slot.webView)
            } catch {
                if slot.isTornDown {
                    throw HTMLMotionRasterizerError.webViewReleased
                }
                throw error
            }
            guard !slot.isTornDown else {
                throw HTMLMotionRasterizerError.webViewReleased
            }
            slot.appliedParamsHash = paramsHash
        }

        guard !slot.isTornDown else {
            throw HTMLMotionRasterizerError.webViewReleased
        }
        do {
            try await seekAndSettle(
                localTime: quantizedTime,
                duration: sanitizedDuration,
                in: slot.webView
            )
        } catch {
            if slot.isTornDown {
                throw HTMLMotionRasterizerError.webViewReleased
            }
            throw error
        }

        guard !slot.isTornDown else {
            throw HTMLMotionRasterizerError.webViewReleased
        }
        let snapshotImage: CGImage
        do {
            snapshotImage = try await captureSnapshot(
                from: slot.webView,
                targetWidth: targetWidth,
                targetHeight: targetHeight
            )
        } catch {
            if slot.isTornDown {
                throw HTMLMotionRasterizerError.webViewReleased
            }
            throw error
        }

        guard !slot.isTornDown else {
            throw HTMLMotionRasterizerError.webViewReleased
        }

        snapshotCount += 1
        frameCache.set(snapshotImage, for: cacheKey)
        return snapshotImage
    }

    // MARK: - Pool Management

    private func resolveOfflineRuleList() async throws -> WKContentRuleList {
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
            compiledRuleList = ruleList
            ruleCompilationTask = nil
            return ruleList
        } catch {
            ruleCompilationTask = nil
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

        // 4. All slots busy: suspend until one is released or pool teardown fails waiters.
        return try await withCheckedThrowingContinuation { continuation in
            slotWaiters.append(continuation)
            onSlotWaiterEnqueued?()
        }
    }

    private func releaseSlot(_ slot: WebViewSlot) {
        if slot.isTornDown {
            slot.isBusy = false
            slots.removeAll { $0 === slot }
            return
        }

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

public extension HTMLMotionValidator {
    /// Compiles (or loads from store) the runtime `WKContentRuleList` blocking all remote network traffic.
    @MainActor
    static func compileOfflineContentRuleList(
        store: WKContentRuleListStore? = nil
    ) async throws -> WKContentRuleList {
        let resolvedStore = store ?? makeDefaultRuleListStore()
        return try await withCheckedThrowingContinuation { continuation in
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
