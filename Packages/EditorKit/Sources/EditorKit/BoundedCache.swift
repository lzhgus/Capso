// Packages/EditorKit/Sources/EditorKit/BoundedCache.swift

import CoreGraphics
import Foundation
import os

/// Thread-safe O(1) LRU-bounded in-memory cache with optional byte-cost budget
/// shared by EditorKit renderers.
///
/// Uses an `OSAllocatedUnfairLock` and a Structure-of-Arrays index-backed doubly-linked list
/// (`prev: [Int]`, `next: [Int]`) so `get`, `touch`, `insert`, and `evictOldest` all execute
/// in strict `O(1)` with zero linear scans, zero array shifts, and zero generic struct copies
/// during pointer relinking.
final class BoundedCache<Key: Hashable & Sendable, Value: Sendable>: @unchecked Sendable {
    private struct State {
        var keyToIndex: [Key: Int] = [:]
        var keys: [Key?] = []
        var values: [Value?] = []
        var costs: [Int] = []
        var prev: [Int] = []
        var next: [Int] = []
        var freeIndices: [Int] = []
        var head: Int = -1 // Least recently used (oldest)
        var tail: Int = -1 // Most recently used (newest)
        var totalCost = 0
        var hits = 0
        var misses = 0
    }

    private let state: OSAllocatedUnfairLock<State>
    private let maxEntries: Int
    private let maxCost: Int?

    init(maxEntries: Int, maxCost: Int? = nil) {
        self.maxEntries = max(1, maxEntries)
        self.maxCost = maxCost.map { max(0, $0) }
        var initial = State()
        let reserve = min(self.maxEntries, 256)
        initial.keyToIndex.reserveCapacity(reserve)
        initial.keys.reserveCapacity(reserve)
        initial.values.reserveCapacity(reserve)
        initial.costs.reserveCapacity(reserve)
        initial.prev.reserveCapacity(reserve)
        initial.next.reserveCapacity(reserve)
        self.state = OSAllocatedUnfairLock(initialState: initial)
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
        if let existing = state.withLock({ s -> Value? in
            guard let idx = s.keyToIndex[key], let val = s.values[idx] else { return nil }
            s.hits += 1
            Self.moveToTail(&s, idx)
            return val
        }) {
            return existing
        }

        guard let created = create() else { return nil }
        let computedCost = max(0, cost?(created) ?? 0)

        return state.withLock { s in
            if let idx = s.keyToIndex[key], let val = s.values[idx] {
                s.hits += 1
                Self.moveToTail(&s, idx)
                return val
            }
            s.misses += 1

            // Avoid evicting the entire cache for a single entry that exceeds maxCost.
            if let maxCost, computedCost > maxCost {
                return created
            }

            Self.insert(&s, key: key, value: created, cost: computedCost)
            Self.evictIfNeeded(&s, maxEntries: maxEntries, maxCost: maxCost)
            return created
        }
    }

    func stats() -> (hits: Int, misses: Int, count: Int) {
        state.withLock { ($0.hits, $0.misses, $0.keyToIndex.count) }
    }

    func totalCostBytes() -> Int {
        state.withLock { $0.totalCost }
    }

    func trim(toCost targetCost: Int) {
        let clampedTarget = max(0, targetCost)
        state.withLock { s in
            if clampedTarget == 0 {
                s.keyToIndex.removeAll()
                s.keys.removeAll()
                s.values.removeAll()
                s.costs.removeAll()
                s.prev.removeAll()
                s.next.removeAll()
                s.freeIndices.removeAll()
                s.head = -1
                s.tail = -1
                s.totalCost = 0
                return
            }
            while s.head != -1 && s.totalCost > clampedTarget {
                Self.evictOldest(&s)
            }
        }
    }

    func clear() {
        state.withLock { s in
            s.keyToIndex.removeAll()
            s.keys.removeAll()
            s.values.removeAll()
            s.costs.removeAll()
            s.prev.removeAll()
            s.next.removeAll()
            s.freeIndices.removeAll()
            s.head = -1
            s.tail = -1
            s.totalCost = 0
            s.hits = 0
            s.misses = 0
        }
    }

    // MARK: - O(1) Doubly-Linked List Operations (Lock Held)

    private static func insert(_ s: inout State, key: Key, value: Value, cost: Int) {
        let idx: Int
        if let reused = s.freeIndices.popLast() {
            idx = reused
            s.keys[idx] = key
            s.values[idx] = value
            s.costs[idx] = cost
            s.prev[idx] = s.tail
            s.next[idx] = -1
        } else {
            idx = s.keys.count
            s.keys.append(key)
            s.values.append(value)
            s.costs.append(cost)
            s.prev.append(s.tail)
            s.next.append(-1)
        }

        if s.tail != -1 {
            s.next[s.tail] = idx
        } else {
            s.head = idx
        }
        s.tail = idx
        s.keyToIndex[key] = idx
        s.totalCost = saturatingAdd(s.totalCost, cost)
    }

    private static func moveToTail(_ s: inout State, _ idx: Int) {
        guard idx != s.tail else { return }
        let prevIdx = s.prev[idx]
        let nextIdx = s.next[idx]

        if prevIdx != -1 {
            s.next[prevIdx] = nextIdx
        } else {
            s.head = nextIdx
        }
        if nextIdx != -1 {
            s.prev[nextIdx] = prevIdx
        }

        s.prev[idx] = s.tail
        s.next[idx] = -1
        if s.tail != -1 {
            s.next[s.tail] = idx
        } else {
            s.head = idx
        }
        s.tail = idx
    }

    private static func evictIfNeeded(_ s: inout State, maxEntries: Int, maxCost: Int?) {
        while s.keyToIndex.count > maxEntries && s.head != -1 {
            evictOldest(&s)
        }
        if let maxCost {
            while s.head != -1 && s.totalCost > maxCost {
                evictOldest(&s)
            }
        }
    }

    private static func evictOldest(_ s: inout State) {
        let oldestIdx = s.head
        guard oldestIdx != -1 else { return }

        let nextIdx = s.next[oldestIdx]
        s.head = nextIdx
        if nextIdx != -1 {
            s.prev[nextIdx] = -1
        } else {
            s.tail = -1
        }

        if let evictedKey = s.keys[oldestIdx] {
            s.keyToIndex.removeValue(forKey: evictedKey)
        }
        s.totalCost = max(0, s.totalCost - s.costs[oldestIdx])
        s.keys[oldestIdx] = nil
        s.values[oldestIdx] = nil
        s.costs[oldestIdx] = 0
        s.freeIndices.append(oldestIdx)
    }
}
