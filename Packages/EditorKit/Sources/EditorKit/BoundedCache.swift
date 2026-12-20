// Packages/EditorKit/Sources/EditorKit/BoundedCache.swift

import CoreGraphics
import Foundation

/// Thread-safe FIFO/LRU-bounded in-memory cache with optional byte-cost budget
/// shared by EditorKit renderers.
final class BoundedCache<Key: Hashable & Sendable, Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private let maxEntries: Int
    private let maxCost: Int?
    private var entries: [Key: Value] = [:]
    private var entryCosts: [Key: Int] = [:]
    private var order: [Key] = []
    private var totalCost = 0
    private var hits = 0
    private var misses = 0

    init(maxEntries: Int, maxCost: Int? = nil) {
        self.maxEntries = max(1, maxEntries)
        self.maxCost = maxCost.map { max(0, $0) }
    }

    static func imageByteCost(_ image: CGImage) -> Int {
        let (bytes, overflow) = image.bytesPerRow.multipliedReportingOverflow(by: image.height)
        return overflow ? Int.max : max(0, bytes)
    }

    static func saturatingAdd(_ lhs: Int, _ rhs: Int) -> Int {
        let (sum, overflow) = lhs.addingReportingOverflow(rhs)
        return overflow ? Int.max : sum
    }

    func value(
        for key: Key,
        cost: ((Value) -> Int)? = nil,
        create: () -> Value?
    ) -> Value? {
        lock.lock()
        if let existing = entries[key] {
            hits += 1
            touchLocked(key)
            lock.unlock()
            return existing
        }
        lock.unlock()

        guard let created = create() else { return nil }
        let computedCost = max(0, cost?(created) ?? 0)

        lock.lock()
        if let existing = entries[key] {
            hits += 1
            touchLocked(key)
            lock.unlock()
            return existing
        }
        misses += 1

        // Avoid evicting the entire cache for a single entry that exceeds maxCost.
        if let maxCost, computedCost > maxCost {
            lock.unlock()
            return created
        }

        entries[key] = created
        entryCosts[key] = computedCost
        totalCost = Self.saturatingAdd(totalCost, computedCost)
        order.append(key)
        evictIfNeededLocked()
        lock.unlock()
        return created
    }

    func stats() -> (hits: Int, misses: Int, count: Int) {
        lock.lock()
        defer { lock.unlock() }
        return (hits, misses, entries.count)
    }

    func totalCostBytes() -> Int {
        lock.lock()
        defer { lock.unlock() }
        return totalCost
    }

    func trim(toCost targetCost: Int) {
        let clampedTarget = max(0, targetCost)
        lock.lock()
        defer { lock.unlock() }
        if clampedTarget == 0 {
            entries.removeAll()
            entryCosts.removeAll()
            order.removeAll()
            totalCost = 0
            return
        }
        while !order.isEmpty && totalCost > clampedTarget {
            evictOldestLocked()
        }
    }

    func trim(toEntries targetEntries: Int) {
        let clampedTarget = max(0, targetEntries)
        lock.lock()
        defer { lock.unlock() }
        if clampedTarget == 0 {
            entries.removeAll()
            entryCosts.removeAll()
            order.removeAll()
            totalCost = 0
            return
        }
        while order.count > clampedTarget {
            evictOldestLocked()
        }
    }

    func clear() {
        lock.lock()
        entries.removeAll()
        entryCosts.removeAll()
        order.removeAll()
        totalCost = 0
        hits = 0
        misses = 0
        lock.unlock()
    }

    private func touchLocked(_ key: Key) {
        guard order.last != key, let idx = order.firstIndex(of: key) else { return }
        order.remove(at: idx)
        order.append(key)
    }

    private func evictIfNeededLocked() {
        while order.count > maxEntries {
            evictOldestLocked()
        }
        if let maxCost {
            while !order.isEmpty && totalCost > maxCost {
                evictOldestLocked()
            }
        }
    }

    private func evictOldestLocked() {
        let evicted = order.removeFirst()
        entries.removeValue(forKey: evicted)
        if let removedCost = entryCosts.removeValue(forKey: evicted) {
            totalCost = max(0, totalCost - removedCost)
        }
    }
}
