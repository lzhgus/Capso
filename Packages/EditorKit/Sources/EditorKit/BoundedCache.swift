// Packages/EditorKit/Sources/EditorKit/BoundedCache.swift

import Foundation

/// Thread-safe FIFO-bounded in-memory cache shared by EditorKit renderers.
final class BoundedCache<Key: Hashable & Sendable, Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private let maxEntries: Int
    private var entries: [Key: Value] = [:]
    private var order: [Key] = []
    private var hits = 0
    private var misses = 0

    init(maxEntries: Int) {
        self.maxEntries = max(1, maxEntries)
    }

    func value(for key: Key, create: () -> Value?) -> Value? {
        lock.lock()
        if let existing = entries[key] {
            hits += 1
            lock.unlock()
            return existing
        }
        lock.unlock()

        guard let created = create() else { return nil }

        lock.lock()
        if let existing = entries[key] {
            hits += 1
            lock.unlock()
            return existing
        }
        misses += 1
        entries[key] = created
        order.append(key)
        if order.count > maxEntries {
            let evicted = order.removeFirst()
            entries.removeValue(forKey: evicted)
        }
        lock.unlock()
        return created
    }

    func stats() -> (hits: Int, misses: Int, count: Int) {
        lock.lock()
        defer { lock.unlock() }
        return (hits, misses, entries.count)
    }

    func clear() {
        lock.lock()
        entries.removeAll()
        order.removeAll()
        hits = 0
        misses = 0
        lock.unlock()
    }
}
