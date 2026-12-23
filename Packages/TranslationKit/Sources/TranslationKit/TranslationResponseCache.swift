import CryptoKit
import Foundation
import os
import SharedKit

/// 256-bit SHA-256 digest of normalized UTF-8 text stored inline as four `UInt64` words
/// (zero heap allocation, O(1) hashing/equality, cryptographically collision-free).
public struct TranslationTextHash: Hashable, Sendable {
    public let w0: UInt64
    public let w1: UInt64
    public let w2: UInt64
    public let w3: UInt64

    public init(w0: UInt64, w1: UInt64, w2: UInt64, w3: UInt64) {
        self.w0 = w0
        self.w1 = w1
        self.w2 = w2
        self.w3 = w3
    }

    /// Computes the SHA-256 digest of `text` after trimming outer whitespace/newlines
    /// and normalizing `\r\n` / `\r` line endings to `\n`, streaming directly into
    /// `SHA256` without allocating a normalized copy.
    public static func compute(for text: String) -> TranslationTextHash {
        var hasher = SHA256()
        let trimmed = trimOuterWhitespaceSlice(text)

        let feedSlice: (UnsafeBufferPointer<UInt8>) -> Void = { buf in
            guard let base = buf.baseAddress else { return }
            let count = buf.count
            var chunkStart = 0
            var i = 0
            var lf: UInt8 = 0x0A
            while i < count {
                if base[i] == 0x0D { // '\r'
                    if i > chunkStart {
                        hasher.update(bufferPointer: UnsafeRawBufferPointer(
                            start: base.advanced(by: chunkStart),
                            count: i - chunkStart
                        ))
                    }
                    // Normalize both "\r\n" and standalone "\r" to "\n".
                    withUnsafeBytes(of: &lf) { hasher.update(bufferPointer: $0) }
                    if i &+ 1 < count && base[i &+ 1] == 0x0A {
                        i &+= 2
                    } else {
                        i &+= 1
                    }
                    chunkStart = i
                } else {
                    i &+= 1
                }
            }
            if count > chunkStart {
                hasher.update(bufferPointer: UnsafeRawBufferPointer(
                    start: base.advanced(by: chunkStart),
                    count: count - chunkStart
                ))
            }
        }

        if trimmed.utf8.withContiguousStorageIfAvailable(feedSlice) == nil {
            var copy = String(trimmed)
            copy.withUTF8(feedSlice)
        }

        let digest = hasher.finalize()
        return digest.withUnsafeBytes { raw in
            let w0 = raw.loadUnaligned(fromByteOffset: 0, as: UInt64.self)
            let w1 = raw.loadUnaligned(fromByteOffset: 8, as: UInt64.self)
            let w2 = raw.loadUnaligned(fromByteOffset: 16, as: UInt64.self)
            let w3 = raw.loadUnaligned(fromByteOffset: 24, as: UInt64.self)
            return TranslationTextHash(w0: w0, w1: w1, w2: w2, w3: w3)
        }
    }

    @inline(__always)
    private static func isASCIIWhitespace(_ b: UInt8) -> Bool {
        b == 0x20 || b == 0x09 || b == 0x0A || b == 0x0D
    }

    private static func trimOuterWhitespaceSlice(_ text: String) -> Substring {
        guard !text.isEmpty else { return text[...] }
        let utf8 = text.utf8
        var start = utf8.startIndex
        var end = utf8.endIndex
        while start < end {
            let b = utf8[start]
            if isASCIIWhitespace(b) {
                start = utf8.index(after: start)
            } else if b < 0x80 {
                break
            } else if text.unicodeScalars[start].properties.isWhitespace {
                start = text.unicodeScalars.index(after: start)
            } else {
                break
            }
        }
        while end > start {
            let prev = utf8.index(before: end)
            let b = utf8[prev]
            if isASCIIWhitespace(b) {
                end = prev
            } else if b < 0x80 {
                break
            } else {
                let sIdx = text.unicodeScalars.index(before: end)
                if text.unicodeScalars[sIdx].properties.isWhitespace {
                    end = sIdx
                } else {
                    break
                }
            }
        }
        return text[start..<end]
    }
}

/// Composite lookup key for ``TranslationResponseCache``.
public struct TranslationCacheKey: Hashable, Sendable {
    public let provider: TranslationProviderKind
    public let model: String
    public let targetLanguage: String
    public let normalizedTextHash: TranslationTextHash
    public let endpoint: String

    public init(
        provider: TranslationProviderKind,
        model: String,
        targetLanguage: String,
        normalizedTextHash: TranslationTextHash,
        endpoint: String = ""
    ) {
        self.provider = provider
        self.model = model
        self.targetLanguage = targetLanguage
        self.normalizedTextHash = normalizedTextHash
        self.endpoint = endpoint
    }

    public init(
        provider: TranslationProviderKind,
        model: String,
        targetLanguage: String,
        text: String,
        endpoint: String = ""
    ) {
        self.provider = provider
        self.model = model
        self.targetLanguage = targetLanguage
        self.normalizedTextHash = TranslationTextHash.compute(for: text)
        self.endpoint = endpoint
    }
}

/// Thread-safe, bounded O(1) LRU cache for provider translation responses.
///
/// Backed by `OSAllocatedUnfairLock` and a flat Structure-of-Arrays (SoA) doubly-linked list
/// so lookups, promotions, insertions, and evictions perform zero per-node heap allocations.
public final class TranslationResponseCache: Sendable {
    public struct Stats: Sendable, Equatable {
        public let count: Int
        public let totalUTF8Bytes: Int
        public let hits: UInt64
        public let misses: UInt64
        public let evictions: UInt64

        public var hitRate: Double {
            let total = hits &+ misses
            return total == 0 ? 0.0 : Double(hits) / Double(total)
        }
    }

    /// Process-wide opt-in shared cache. Callers must pass it explicitly to
    /// `ProviderTranslationService.translate` / `translateBatch` / `translationUpdates`.
    public static let shared = TranslationResponseCache()

    public let capacity: Int
    public let maxTotalUTF8Bytes: Int

    private struct State {
        let capacity: Int
        let maxTotalUTF8Bytes: Int

        var keys: [TranslationCacheKey?] = []
        var values: [ProviderTranslationResult?] = []
        var byteCosts: [Int] = []
        var prev: [Int] = []
        var next: [Int] = []
        var freeSlots: [Int] = []
        var indexByKey: [TranslationCacheKey: Int] = [:]

        var head: Int = -1 // most recently used
        var tail: Int = -1 // least recently used
        var count: Int = 0
        var totalBytes: Int = 0

        var hits: UInt64 = 0
        var misses: UInt64 = 0
        var evictions: UInt64 = 0

        init(capacity: Int, maxTotalUTF8Bytes: Int) {
            self.capacity = capacity
            self.maxTotalUTF8Bytes = maxTotalUTF8Bytes
            let initialReserve = min(capacity, 64)
            if initialReserve > 0 {
                keys.reserveCapacity(initialReserve)
                values.reserveCapacity(initialReserve)
                byteCosts.reserveCapacity(initialReserve)
                prev.reserveCapacity(initialReserve)
                next.reserveCapacity(initialReserve)
                indexByKey.reserveCapacity(initialReserve)
            }
        }

        mutating func get(_ key: TranslationCacheKey) -> ProviderTranslationResult? {
            guard capacity > 0, let slot = indexByKey[key] else {
                misses &+= 1
                return nil
            }
            hits &+= 1
            moveToHead(slot)
            return values[slot]
        }

        mutating func set(_ value: ProviderTranslationResult, for key: TranslationCacheKey) {
            guard capacity > 0, maxTotalUTF8Bytes > 0 else { return }
            let cost = value.text.utf8.count &+ (value.detectedSource?.utf8.count ?? 0)
            guard cost <= maxTotalUTF8Bytes else {
                // Single oversized entry: remove stale entry if present, do not flush cache.
                remove(key)
                return
            }

            if let existing = indexByKey[key] {
                totalBytes = totalBytes - byteCosts[existing] + cost
                values[existing] = value
                byteCosts[existing] = cost
                moveToHead(existing)
                while totalBytes > maxTotalUTF8Bytes && tail != -1 && tail != existing {
                    evictTail()
                }
                return
            }

            while count >= capacity || (totalBytes + cost > maxTotalUTF8Bytes && count > 0) {
                evictTail()
            }

            let slot: Int
            if let recycled = freeSlots.popLast() {
                slot = recycled
                keys[slot] = key
                values[slot] = value
                byteCosts[slot] = cost
                prev[slot] = -1
                next[slot] = -1
            } else {
                slot = keys.count
                keys.append(key)
                values.append(value)
                byteCosts.append(cost)
                prev.append(-1)
                next.append(-1)
            }

            indexByKey[key] = slot
            insertAtHead(slot)
            count &+= 1
            totalBytes &+= cost
        }

        mutating func remove(_ key: TranslationCacheKey) {
            guard let slot = indexByKey.removeValue(forKey: key) else { return }
            removeSlot(slot)
        }

        mutating func removeAll() {
            keys.removeAll(keepingCapacity: true)
            values.removeAll(keepingCapacity: true)
            byteCosts.removeAll(keepingCapacity: true)
            prev.removeAll(keepingCapacity: true)
            next.removeAll(keepingCapacity: true)
            freeSlots.removeAll(keepingCapacity: true)
            indexByKey.removeAll(keepingCapacity: true)
            head = -1
            tail = -1
            count = 0
            totalBytes = 0
        }

        private mutating func insertAtHead(_ slot: Int) {
            prev[slot] = -1
            next[slot] = head
            if head != -1 {
                prev[head] = slot
            } else {
                tail = slot
            }
            head = slot
        }

        private mutating func moveToHead(_ slot: Int) {
            guard slot != head else { return }
            let p = prev[slot]
            let n = next[slot]
            if p != -1 {
                next[p] = n
            }
            if n != -1 {
                prev[n] = p
            } else {
                tail = p
            }
            prev[slot] = -1
            next[slot] = head
            if head != -1 {
                prev[head] = slot
            } else {
                tail = slot
            }
            head = slot
        }

        private mutating func removeSlot(_ slot: Int) {
            let p = prev[slot]
            let n = next[slot]
            if p != -1 {
                next[p] = n
            } else {
                head = n
            }
            if n != -1 {
                prev[n] = p
            } else {
                tail = p
            }
            prev[slot] = -1
            next[slot] = -1
            keys[slot] = nil
            values[slot] = nil
            totalBytes -= byteCosts[slot]
            byteCosts[slot] = 0
            count -= 1
            freeSlots.append(slot)
        }

        private mutating func evictTail() {
            guard tail != -1 else { return }
            let victim = tail
            if let key = keys[victim] {
                indexByKey.removeValue(forKey: key)
            }
            removeSlot(victim)
            evictions &+= 1
        }
    }

    private let state: OSAllocatedUnfairLock<State>

    public init(
        capacity: Int = 512,
        maxTotalUTF8Bytes: Int = 16 * 1024 * 1024
    ) {
        let clampedCap = max(0, capacity)
        let clampedBytes = max(0, maxTotalUTF8Bytes)
        self.capacity = clampedCap
        self.maxTotalUTF8Bytes = clampedBytes
        self.state = OSAllocatedUnfairLock(initialState: State(
            capacity: clampedCap,
            maxTotalUTF8Bytes: clampedBytes
        ))
    }

    public func get(_ key: TranslationCacheKey) -> ProviderTranslationResult? {
        state.withLock { $0.get(key) }
    }

    public func set(_ value: ProviderTranslationResult, for key: TranslationCacheKey) {
        state.withLock { $0.set(value, for: key) }
    }

    public func remove(_ key: TranslationCacheKey) {
        state.withLock { $0.remove(key) }
    }

    public func removeAll() {
        state.withLock { $0.removeAll() }
    }

    public var count: Int {
        state.withLock { $0.count }
    }

    public var stats: Stats {
        state.withLock { s in
            Stats(
                count: s.count,
                totalUTF8Bytes: s.totalBytes,
                hits: s.hits,
                misses: s.misses,
                evictions: s.evictions
            )
        }
    }
}
