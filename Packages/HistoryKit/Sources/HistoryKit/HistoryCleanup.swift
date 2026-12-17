// Packages/HistoryKit/Sources/HistoryKit/HistoryCleanup.swift
import Foundation

/// Retention policy for history entries.
public enum HistoryRetention: String, CaseIterable, Sendable {
    case oneWeek
    case twoWeeks
    case oneMonth
    case unlimited

    public var label: String {
        switch self {
        case .oneWeek: "1 Week"
        case .twoWeeks: "2 Weeks"
        case .oneMonth: "1 Month"
        case .unlimited: "Unlimited"
        }
    }

    /// Number of days to keep entries, or nil for unlimited.
    public var days: Int? {
        switch self {
        case .oneWeek: 7
        case .twoWeeks: 14
        case .oneMonth: 30
        case .unlimited: nil
        }
    }
}

/// Enforces retention policy by deleting expired entries and their files.
public enum HistoryCleanup: Sendable {
    /// Delete entries older than the retention period.
    /// Returns the number of entries removed.
    @discardableResult
    public static func enforce(store: HistoryStore, retention: HistoryRetention) throws -> Int {
        guard let days = retention.days else { return 0 }

        let cutoff = Calendar.current.date(byAdding: .day, value: -days, to: Date()) ?? Date()
        let expired = try store.deleteOlderThan(cutoff)

        let fm = FileManager.default
        for entry in expired {
            let entryDir = store.entryDirectory(for: entry.id)
            try? fm.removeItem(at: entryDir)
        }

        return expired.count
    }

    /// Asynchronously deletes entries older than the retention period on a detached background task.
    @discardableResult
    public static func enforceAsync(
        store: HistoryStore,
        retention: HistoryRetention,
        priority: TaskPriority = .utility
    ) async throws -> Int {
        guard retention.days != nil else { return 0 }
        return try await Task.detached(priority: priority) {
            try Self.enforce(store: store, retention: retention)
        }.value
    }

    /// Delete all history entries, collections, and their files.
    public static func clearAll(store: HistoryStore) throws {
        let directories = try store.deleteAllRecords()
        let fm = FileManager.default
        for entryDir in directories {
            try? fm.removeItem(at: entryDir)
        }
    }

    /// Asynchronously deletes all history entries, collections, and their files on a detached background task.
    public static func clearAllAsync(
        store: HistoryStore,
        priority: TaskPriority = .userInitiated
    ) async throws {
        try await Task.detached(priority: priority) {
            try Self.clearAll(store: store)
        }.value
    }
}
