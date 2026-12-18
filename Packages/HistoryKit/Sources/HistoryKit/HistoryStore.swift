// Packages/HistoryKit/Sources/HistoryKit/HistoryStore.swift
import Foundation
import GRDB

/// Filter for querying history entries.
public enum HistoryFilter: Sendable, Equatable, Hashable {
    case all
    case screenshots  // area, fullscreen, window
    case recordings   // recording, gif
    case collections  // PDF decks / collections
}

/// Consistent point-in-time snapshot of all history browser state fetched in a single read transaction.
public struct HistorySnapshot: Sendable, Equatable {
    public let entries: [HistoryEntry]
    public let collections: [HistoryCollectionSummary]
    public let activeCollectionID: UUID?
    public let activeCollectionEntries: [HistoryEntry]
    public let totalFileSize: Int64
    public let filterCounts: [HistoryFilter: Int]

    public init(
        entries: [HistoryEntry],
        collections: [HistoryCollectionSummary],
        activeCollectionID: UUID?,
        activeCollectionEntries: [HistoryEntry],
        totalFileSize: Int64,
        filterCounts: [HistoryFilter: Int]
    ) {
        self.entries = entries
        self.collections = collections
        self.activeCollectionID = activeCollectionID
        self.activeCollectionEntries = activeCollectionEntries
        self.totalFileSize = totalFileSize
        self.filterCounts = filterCounts
    }
}

/// Point-in-time detail for a single collection fetched in a single read transaction.
public struct HistoryCollectionDetail: Sendable, Equatable {
    public let summary: HistoryCollectionSummary?
    public let entries: [HistoryEntry]

    public init(summary: HistoryCollectionSummary?, entries: [HistoryEntry]) {
        self.summary = summary
        self.entries = entries
    }
}

/// Persistent store for capture history backed by SQLite via GRDB.
public final class HistoryStore: Sendable {
    private let dbWriter: any DatabaseWriter

    /// The root directory for all history data (database + entry folders).
    public let storageDirectory: URL

    /// Directory where per-entry image folders live.
    public var entriesDirectory: URL {
        storageDirectory.appendingPathComponent("entries", isDirectory: true)
    }

    /// Returns the on-disk folder URL for a specific entry ID.
    public func entryDirectory(for id: UUID) -> URL {
        entriesDirectory.appendingPathComponent(id.uuidString, isDirectory: true)
    }

    internal var usesDatabasePool: Bool {
        dbWriter is DatabasePool
    }

    public init(directory: URL? = nil, inMemory: Bool = false) throws {
        let base: URL
        if let directory {
            base = directory
        } else if inMemory {
            base = FileManager.default.temporaryDirectory
                .appendingPathComponent("capso-history-memory-\(UUID().uuidString)", isDirectory: true)
        } else {
            base = Self.defaultDirectory()
        }
        self.storageDirectory = base

        let fm = FileManager.default
        try fm.createDirectory(at: base, withIntermediateDirectories: true)
        try fm.createDirectory(
            at: base.appendingPathComponent("entries", isDirectory: true),
            withIntermediateDirectories: true
        )

        var config = Configuration()
        config.foreignKeysEnabled = true
        config.busyMode = .timeout(5)

        let dbPath = inMemory ? ":memory:" : base.appendingPathComponent("history.sqlite").path
        dbWriter = try Self.makeDatabaseWriter(path: dbPath, configuration: config)
        try migrate()
    }

    private static func makeDatabaseWriter(
        path: String,
        configuration: Configuration
    ) throws -> any DatabaseWriter {
        if path.isEmpty || path == ":memory:" {
            return try DatabaseQueue(configuration: configuration)
        }
        // DatabasePool automatically enables WAL mode on its writer connection and
        // opens a pool of concurrent read-only connections so reads never block on writes.
        return try DatabasePool(path: path, configuration: configuration)
    }

    private static func defaultDirectory() -> URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        return appSupport
            .appendingPathComponent("com.awesomemacapps.capso", isDirectory: true)
            .appendingPathComponent("history", isDirectory: true)
    }

    private func migrate() throws {
        var migrator = DatabaseMigrator()
        migrator.registerMigration("v1_create_history") { db in
            try db.create(table: HistoryEntry.databaseTableName) { t in
                t.column("id", .text).primaryKey()
                t.column("createdAt", .datetime).notNull().indexed()
                t.column("captureMode", .text).notNull()
                t.column("imageWidth", .integer).notNull()
                t.column("imageHeight", .integer).notNull()
                t.column("sourceAppName", .text)
                t.column("sourceAppBundleID", .text)
                t.column("sourceWindowTitle", .text)
                t.column("thumbnailFileName", .text).notNull()
                t.column("fullImageFileName", .text).notNull()
                t.column("annotationFileName", .text)
                t.column("fileSize", .integer).notNull()
            }
        }
        migrator.registerMigration("v2_add_cloud_url") { db in
            try db.alter(table: HistoryEntry.databaseTableName) { t in
                t.add(column: "cloudURL", .text)
            }
        }
        migrator.registerMigration("v3_add_history_collections") { db in
            try db.create(table: HistoryCollection.databaseTableName) { t in
                t.column("id", .text).primaryKey()
                t.column("title", .text).notNull()
                t.column("createdAt", .datetime).notNull().indexed()
                t.column("updatedAt", .datetime).notNull().indexed()
            }
            try db.create(table: HistoryCollectionItem.databaseTableName) { t in
                t.column("id", .text).primaryKey()
                t.column("collectionID", .text).notNull()
                    .references(HistoryCollection.databaseTableName, onDelete: .cascade)
                    .indexed()
                t.column("entryID", .text).notNull()
                    .references(HistoryEntry.databaseTableName, onDelete: .cascade)
                    .indexed()
                t.column("sortOrder", .integer).notNull()
            }
        }
        migrator.registerMigration("v4_add_capture_mode_created_at_index") { db in
            try db.create(
                index: "idx_history_entries_mode_created_at",
                on: HistoryEntry.databaseTableName,
                columns: ["captureMode", "createdAt"]
            )
        }
        try migrator.migrate(dbWriter)
    }

    // MARK: - Entry CRUD

    public func insert(_ entry: HistoryEntry) throws {
        try dbWriter.write { db in
            try entry.insert(db)
        }
    }

    public func contains(id: UUID) throws -> Bool {
        try dbWriter.read { db in try HistoryEntry.exists(db, id: id) }
    }

    public func fetchAll(filter: HistoryFilter = .all) throws -> [HistoryEntry] {
        try dbWriter.read { db in
            try Self.fetchEntries(filter: filter, in: db)
        }
    }

    /// Fetches entries, collection summaries, optional active collection entries, total file size,
    /// and all filter counts inside a single read transaction for snapshot consistency.
    public func fetchSnapshot(
        filter: HistoryFilter,
        activeCollectionID: UUID? = nil
    ) throws -> HistorySnapshot {
        try dbWriter.read { db in
            let entries = try Self.fetchEntries(filter: filter, in: db)
            let collections = try Self.fetchCollectionSummaries(in: db)

            let resolvedActiveCollectionID: UUID?
            let activeCollectionEntries: [HistoryEntry]
            if let activeCollectionID, collections.contains(where: { $0.id == activeCollectionID }) {
                resolvedActiveCollectionID = activeCollectionID
                activeCollectionEntries = try Self.fetchCollectionEntries(collectionID: activeCollectionID, in: db)
            } else {
                resolvedActiveCollectionID = nil
                activeCollectionEntries = []
            }

            let stats = try Self.fetchStats(collectionCount: collections.count, in: db)
            return HistorySnapshot(
                entries: entries,
                collections: collections,
                activeCollectionID: resolvedActiveCollectionID,
                activeCollectionEntries: activeCollectionEntries,
                totalFileSize: stats.totalFileSize,
                filterCounts: stats.filterCounts
            )
        }
    }

    /// Fetches a single collection's summary and ordered entries in one read transaction.
    public func fetchCollectionDetail(collectionID: UUID) throws -> HistoryCollectionDetail {
        try dbWriter.read { db in
            let summary = try Self.fetchCollectionSummary(collectionID: collectionID, in: db)
            guard let summary else {
                return HistoryCollectionDetail(summary: nil, entries: [])
            }
            let entries = try Self.fetchCollectionEntries(collectionID: collectionID, in: db)
            return HistoryCollectionDetail(summary: summary, entries: entries)
        }
    }

    /// Returns every entry row in the database, including `.pdfPage` rows. Used by cleanup.
    public func fetchAllIncludingCollectionPages() throws -> [HistoryEntry] {
        try dbWriter.read { db in
            try HistoryEntry
                .order(Column("createdAt").desc)
                .fetchAll(db)
        }
    }

    public func delete(id: UUID) throws {
        try dbWriter.write { db in
            _ = try HistoryEntry.deleteOne(db, id: id)
        }
    }

    /// Deletes multiple entries in a single database write transaction (chunked to respect SQLite's
    /// bind-parameter limit) and returns the on-disk entry directory URLs for the deleted rows.
    @discardableResult
    public func deleteEntries(ids: some Collection<UUID>) throws -> [URL] {
        var uniqueIDs: [UUID] = []
        uniqueIDs.reserveCapacity(ids.count)
        var seen = Set<UUID>()
        seen.reserveCapacity(ids.count)
        for id in ids where seen.insert(id).inserted {
            uniqueIDs.append(id)
        }
        guard !uniqueIDs.isEmpty else { return [] }

        let deletedIDs: [UUID] = try dbWriter.write { db in
            let existingIDs = try Self.fetchExistingEntryIDs(from: uniqueIDs, in: db)
            guard !existingIDs.isEmpty else { return [] }
            try Self.deleteEntriesInBatches(ids: existingIDs, in: db)
            return existingIDs
        }

        return deletedIDs.map { entryDirectory(for: $0) }
    }

    public func deleteAllEntries() throws {
        try dbWriter.write { db in
            _ = try HistoryEntry.deleteAll(db)
        }
    }

    /// Atomically deletes all collections and entries in a single write transaction and returns
    /// the on-disk entry directory URLs that were removed from the database.
    @discardableResult
    public func deleteAllRecords() throws -> [URL] {
        let deletedIDs: [UUID] = try dbWriter.write { db in
            let ids = try UUID.fetchAll(
                db,
                sql: "SELECT id FROM \(HistoryEntry.databaseTableName)"
            )
            _ = try HistoryCollection.deleteAll(db)
            _ = try HistoryEntry.deleteAll(db)
            return ids
        }
        return deletedIDs.map { entryDirectory(for: $0) }
    }

    /// Set or clear the cloud share URL for a capture.
    /// Returns whether a row matched `id`. Callers can use a `false` result to
    /// defer an update while an asynchronous history insert is still pending.
    @discardableResult
    public func setCloudURL(id: UUID, url: String?) throws -> Bool {
        try dbWriter.write { db in
            try HistoryEntry
                .filter(id: id)
                .updateAll(db, Column("cloudURL").set(to: url)) > 0
        }
    }

    /// Deletes entries older than `date`, excluding any entry currently referenced
    /// by a collection so imported PDFs and interleaved screenshots are protected
    /// from automatic retention cleanup.
    public func deleteOlderThan(_ date: Date) throws -> [HistoryEntry] {
        try dbWriter.write { db in
            let sql = """
                SELECT * FROM \(HistoryEntry.databaseTableName)
                WHERE createdAt < ?
                  AND id NOT IN (SELECT entryID FROM \(HistoryCollectionItem.databaseTableName))
                """
            let expired = try HistoryEntry.fetchAll(db, sql: sql, arguments: [date])
            try Self.deleteEntriesInBatches(ids: expired.map(\.id), in: db)
            return expired
        }
    }

    public func count(filter: HistoryFilter = .all) throws -> Int {
        try dbWriter.read { db in
            switch filter {
            case .all:
                let nonPDFCount = try HistoryEntry
                    .filter(Column("captureMode") != HistoryCaptureMode.pdfPage.rawValue)
                    .fetchCount(db)
                let collectionCount = try HistoryCollection.fetchCount(db)
                return nonPDFCount + collectionCount
            case .screenshots:
                let modes: [HistoryCaptureMode] = [.area, .fullscreen, .window]
                return try HistoryEntry
                    .filter(modes.map(\.rawValue).contains(Column("captureMode")))
                    .fetchCount(db)
            case .recordings:
                let modes: [HistoryCaptureMode] = [.recording, .gif]
                return try HistoryEntry
                    .filter(modes.map(\.rawValue).contains(Column("captureMode")))
                    .fetchCount(db)
            case .collections:
                return try HistoryCollection.fetchCount(db)
            }
        }
    }

    public func totalFileSize() throws -> Int64 {
        try dbWriter.read { db in
            let row = try Row.fetchOne(db, sql: "SELECT COALESCE(SUM(fileSize), 0) FROM \(HistoryEntry.databaseTableName)")
            return row?[0] as? Int64 ?? 0
        }
    }

    public func update(_ entry: HistoryEntry) throws {
        try dbWriter.write { db in
            try entry.update(db)
        }
    }

    // MARK: - Collection CRUD

    public func createCollection(_ collection: HistoryCollection) throws {
        try dbWriter.write { db in
            try collection.insert(db)
        }
    }

    public func fetchCollectionSummaries() throws -> [HistoryCollectionSummary] {
        try dbWriter.read { db in
            try Self.fetchCollectionSummaries(in: db)
        }
    }

    public func fetchCollectionEntries(collectionID: UUID) throws -> [HistoryEntry] {
        try dbWriter.read { db in
            try Self.fetchCollectionEntries(collectionID: collectionID, in: db)
        }
    }

    public func renameCollection(id: UUID, title: String) throws {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        try dbWriter.write { db in
            _ = try HistoryCollection
                .filter(id: id)
                .updateAll(
                    db,
                    Column("title").set(to: trimmed),
                    Column("updatedAt").set(to: Date())
                )
        }
    }

    /// Inserts `entry` and adds it to `collectionID` in a single atomic transaction.
    public func insertEntryAndAddToCollection(
        _ entry: HistoryEntry,
        collectionID: UUID,
        insertAt index: Int? = nil
    ) throws {
        try dbWriter.write { db in
            try entry.insert(db)
            try Self.addEntryIDs([entry.id], toCollection: collectionID, insertAt: index, in: db)
        }
    }

    /// Appends or inserts existing history entry IDs into `collectionID`, skipping duplicates already in the collection.
    public func addEntries(
        _ entryIDs: [UUID],
        toCollection collectionID: UUID,
        insertAt index: Int? = nil
    ) throws {
        guard !entryIDs.isEmpty else { return }
        try dbWriter.write { db in
            try Self.addEntryIDs(entryIDs, toCollection: collectionID, insertAt: index, in: db)
        }
    }

    /// Reorders all items in `collectionID` to match `orderedEntryIDs`.
    public func reorderCollection(collectionID: UUID, orderedEntryIDs: [UUID]) throws {
        try dbWriter.write { db in
            let existing = try HistoryCollectionItem
                .filter(Column("collectionID") == collectionID)
                .order(Column("sortOrder").asc)
                .fetchAll(db)
            let existingByEntryID = Dictionary(uniqueKeysWithValues: existing.map { ($0.entryID, $0) })

            var finalOrder: [HistoryCollectionItem] = []
            var seen = Set<UUID>()
            for entryID in orderedEntryIDs {
                if let item = existingByEntryID[entryID], seen.insert(entryID).inserted {
                    finalOrder.append(item)
                }
            }
            for item in existing where seen.insert(item.entryID).inserted {
                finalOrder.append(item)
            }

            for (idx, var item) in finalOrder.enumerated() {
                if item.sortOrder != idx {
                    item.sortOrder = idx
                    try item.update(db)
                }
            }
            _ = try HistoryCollection
                .filter(id: collectionID)
                .updateAll(db, Column("updatedAt").set(to: Date()))
        }
    }

    /// Removes `entryIDs` from `collectionID`. Returns any `.pdfPage` entries that are no longer
    /// referenced by any collection and have been removed from `history_entries` so the caller
    /// can remove their files on disk.
    @discardableResult
    public func removeEntries(
        _ entryIDs: [UUID],
        fromCollection collectionID: UUID
    ) throws -> [HistoryEntry] {
        let uniqueIDs = Array(Set(entryIDs))
        guard !uniqueIDs.isEmpty else { return [] }
        return try dbWriter.write { db in
            var start = 0
            while start < uniqueIDs.count {
                let end = min(start + Self.sqlBatchSize, uniqueIDs.count)
                let batch = Array(uniqueIDs[start..<end])
                _ = try HistoryCollectionItem
                    .filter(Column("collectionID") == collectionID)
                    .filter(batch.contains(Column("entryID")))
                    .deleteAll(db)
                start = end
            }

            try Self.renumberCollectionItems(collectionID: collectionID, in: db)
            _ = try HistoryCollection
                .filter(id: collectionID)
                .updateAll(db, Column("updatedAt").set(to: Date()))

            return try Self.deleteOrphanedPDFPages(candidateEntryIDs: uniqueIDs, in: db)
        }
    }

    /// Deletes a collection and returns any `.pdfPage` entries that are no longer referenced
    /// by any other collection so the caller can remove their files on disk.
    /// Regular screenshots linked into the collection remain untouched in History.
    @discardableResult
    public func deleteCollection(id: UUID) throws -> [HistoryEntry] {
        try dbWriter.write { db in
            let linkedEntryIDs = try UUID.fetchAll(
                db,
                sql: "SELECT entryID FROM \(HistoryCollectionItem.databaseTableName) WHERE collectionID = ?",
                arguments: [id]
            )
            _ = try HistoryCollection.deleteOne(db, id: id)
            return try Self.deleteOrphanedPDFPages(candidateEntryIDs: linkedEntryIDs, in: db)
        }
    }

    public func deleteAllCollections() throws {
        try dbWriter.write { db in
            _ = try HistoryCollection.deleteAll(db)
        }
    }

    // MARK: - Internal Query Helpers

    private static func fetchEntries(filter: HistoryFilter, in db: Database) throws -> [HistoryEntry] {
        switch filter {
        case .all:
            return try HistoryEntry
                .filter(Column("captureMode") != HistoryCaptureMode.pdfPage.rawValue)
                .order(Column("createdAt").desc)
                .fetchAll(db)
        case .screenshots:
            let modes: [HistoryCaptureMode] = [.area, .fullscreen, .window]
            return try HistoryEntry
                .filter(modes.map(\.rawValue).contains(Column("captureMode")))
                .order(Column("createdAt").desc)
                .fetchAll(db)
        case .recordings:
            let modes: [HistoryCaptureMode] = [.recording, .gif]
            return try HistoryEntry
                .filter(modes.map(\.rawValue).contains(Column("captureMode")))
                .order(Column("createdAt").desc)
                .fetchAll(db)
        case .collections:
            return []
        }
    }

    private static func fetchStats(
        collectionCount: Int,
        in db: Database
    ) throws -> (totalFileSize: Int64, filterCounts: [HistoryFilter: Int]) {
        let sql = """
            SELECT
                COALESCE(SUM(fileSize), 0) AS totalFileSize,
                COALESCE(SUM(CASE WHEN captureMode != ? THEN 1 ELSE 0 END), 0) AS nonPDFCount,
                COALESCE(SUM(CASE WHEN captureMode IN (?, ?, ?) THEN 1 ELSE 0 END), 0) AS screenshotCount,
                COALESCE(SUM(CASE WHEN captureMode IN (?, ?) THEN 1 ELSE 0 END), 0) AS recordingCount
            FROM \(HistoryEntry.databaseTableName)
            """
        let arguments: StatementArguments = [
            HistoryCaptureMode.pdfPage.rawValue,
            HistoryCaptureMode.area.rawValue,
            HistoryCaptureMode.fullscreen.rawValue,
            HistoryCaptureMode.window.rawValue,
            HistoryCaptureMode.recording.rawValue,
            HistoryCaptureMode.gif.rawValue,
        ]
        let row = try Row.fetchOne(db, sql: sql, arguments: arguments)
        let totalFileSize: Int64 = row?["totalFileSize"] ?? 0
        let nonPDFCount: Int = row?["nonPDFCount"] ?? 0
        let screenshotCount: Int = row?["screenshotCount"] ?? 0
        let recordingCount: Int = row?["recordingCount"] ?? 0

        let filterCounts: [HistoryFilter: Int] = [
            .all: nonPDFCount + collectionCount,
            .screenshots: screenshotCount,
            .recordings: recordingCount,
            .collections: collectionCount,
        ]
        return (totalFileSize, filterCounts)
    }

    private static func fetchCollectionSummaries(in db: Database) throws -> [HistoryCollectionSummary] {
        let sql = """
            SELECT e.*,
                   c.id AS _col_id,
                   c.title AS _col_title,
                   c.createdAt AS _col_createdAt,
                   c.updatedAt AS _col_updatedAt,
                   COALESCE(stats.pageCount, 0) AS _col_pageCount
            FROM \(HistoryCollection.databaseTableName) c
            LEFT JOIN (
                SELECT collectionID, COUNT(*) AS pageCount
                FROM \(HistoryCollectionItem.databaseTableName)
                GROUP BY collectionID
            ) stats ON stats.collectionID = c.id
            LEFT JOIN \(HistoryEntry.databaseTableName) e
                ON e.id = (
                    SELECT ci.entryID
                    FROM \(HistoryCollectionItem.databaseTableName) ci
                    WHERE ci.collectionID = c.id
                    ORDER BY ci.sortOrder ASC
                    LIMIT 1
                )
            ORDER BY c.updatedAt DESC, c.createdAt DESC
            """
        let rows = try Row.fetchAll(db, sql: sql)
        return try rows.map(Self.decodeCollectionSummary(from:))
    }

    private static func fetchCollectionSummary(
        collectionID: UUID,
        in db: Database
    ) throws -> HistoryCollectionSummary? {
        let sql = """
            SELECT e.*,
                   c.id AS _col_id,
                   c.title AS _col_title,
                   c.createdAt AS _col_createdAt,
                   c.updatedAt AS _col_updatedAt,
                   (SELECT COUNT(*) FROM \(HistoryCollectionItem.databaseTableName) ci WHERE ci.collectionID = c.id) AS _col_pageCount
            FROM \(HistoryCollection.databaseTableName) c
            LEFT JOIN \(HistoryEntry.databaseTableName) e
                ON e.id = (
                    SELECT ci.entryID
                    FROM \(HistoryCollectionItem.databaseTableName) ci
                    WHERE ci.collectionID = c.id
                    ORDER BY ci.sortOrder ASC
                    LIMIT 1
                )
            WHERE c.id = ?
            LIMIT 1
            """
        guard let row = try Row.fetchOne(db, sql: sql, arguments: [collectionID]) else {
            return nil
        }
        return try decodeCollectionSummary(from: row)
    }

    private static func decodeCollectionSummary(from row: Row) throws -> HistoryCollectionSummary {
        let collection = HistoryCollection(
            id: row["_col_id"],
            title: row["_col_title"],
            createdAt: row["_col_createdAt"],
            updatedAt: row["_col_updatedAt"]
        )
        let pageCount: Int = row["_col_pageCount"]
        let coverEntry: HistoryEntry? = row["id"] == nil ? nil : try HistoryEntry(row: row)
        return HistoryCollectionSummary(
            collection: collection,
            pageCount: pageCount,
            coverEntry: coverEntry
        )
    }

    private static func fetchCollectionEntries(
        collectionID: UUID,
        in db: Database
    ) throws -> [HistoryEntry] {
        let sql = """
            SELECT e.*
            FROM \(HistoryEntry.databaseTableName) e
            INNER JOIN \(HistoryCollectionItem.databaseTableName) ci
                ON ci.entryID = e.id
            WHERE ci.collectionID = ?
            ORDER BY ci.sortOrder ASC
            """
        return try HistoryEntry.fetchAll(db, sql: sql, arguments: [collectionID])
    }

    private static func fetchExistingEntryIDs(from ids: [UUID], in db: Database) throws -> [UUID] {
        var existing: [UUID] = []
        existing.reserveCapacity(ids.count)
        var start = 0
        while start < ids.count {
            let end = min(start + sqlBatchSize, ids.count)
            let batch = ids[start..<end]
            let placeholders = Array(repeating: "?", count: batch.count).joined(separator: ",")
            let sql = "SELECT id FROM \(HistoryEntry.databaseTableName) WHERE id IN (\(placeholders))"
            var arguments = StatementArguments()
            for id in batch { arguments += [id] }
            let matched = try UUID.fetchAll(db, sql: sql, arguments: arguments)
            existing.append(contentsOf: matched)
            start = end
        }
        return existing
    }

    #if DEBUG
    internal func journalModeForTesting() throws -> String {
        try dbWriter.read { db in
            try String.fetchOne(db, sql: "PRAGMA journal_mode") ?? ""
        }
    }

    internal func writeForTesting<T: Sendable>(
        _ updates: @Sendable (Database) throws -> T
    ) throws -> T {
        try dbWriter.write(updates)
    }
    #endif

    private static func addEntryIDs(
        _ entryIDs: [UUID],
        toCollection collectionID: UUID,
        insertAt index: Int?,
        in db: Database
    ) throws {
        var items = try HistoryCollectionItem
            .filter(Column("collectionID") == collectionID)
            .order(Column("sortOrder").asc)
            .fetchAll(db)

        var existingIDs = Set(items.map(\.entryID))
        var toInsert: [HistoryCollectionItem] = []
        for entryID in entryIDs where existingIDs.insert(entryID).inserted {
            toInsert.append(HistoryCollectionItem(
                collectionID: collectionID,
                entryID: entryID,
                sortOrder: 0
            ))
        }
        guard !toInsert.isEmpty else { return }

        let targetIndex = max(0, min(index ?? items.count, items.count))
        let newIDs = Set(toInsert.map(\.id))
        items.insert(contentsOf: toInsert, at: targetIndex)

        for (idx, var item) in items.enumerated() {
            if newIDs.contains(item.id) {
                item.sortOrder = idx
                try item.insert(db)
            } else if item.sortOrder != idx {
                item.sortOrder = idx
                try item.update(db)
            }
        }
        _ = try HistoryCollection
            .filter(id: collectionID)
            .updateAll(db, Column("updatedAt").set(to: Date()))
    }

    private static func renumberCollectionItems(collectionID: UUID, in db: Database) throws {
        let remaining = try HistoryCollectionItem
            .filter(Column("collectionID") == collectionID)
            .order(Column("sortOrder").asc)
            .fetchAll(db)
        for (idx, var item) in remaining.enumerated() where item.sortOrder != idx {
            item.sortOrder = idx
            try item.update(db)
        }
    }

    private static let sqlBatchSize = 400

    private static func deleteEntriesInBatches(ids: [UUID], in db: Database) throws {
        guard !ids.isEmpty else { return }
        var start = 0
        while start < ids.count {
            let end = min(start + sqlBatchSize, ids.count)
            _ = try HistoryEntry.deleteAll(db, ids: Array(ids[start..<end]))
            start = end
        }
    }

    private static func deleteOrphanedPDFPages(
        candidateEntryIDs: [UUID],
        in db: Database
    ) throws -> [HistoryEntry] {
        let uniqueIDs = Array(Set(candidateEntryIDs))
        guard !uniqueIDs.isEmpty else { return [] }
        var orphaned: [HistoryEntry] = []
        var start = 0
        while start < uniqueIDs.count {
            let end = min(start + sqlBatchSize, uniqueIDs.count)
            let batch = uniqueIDs[start..<end]
            let placeholders = Array(repeating: "?", count: batch.count).joined(separator: ",")
            let sql = """
                SELECT * FROM \(HistoryEntry.databaseTableName) e
                WHERE e.captureMode = ?
                  AND e.id IN (\(placeholders))
                  AND NOT EXISTS (
                      SELECT 1 FROM \(HistoryCollectionItem.databaseTableName) ci
                      WHERE ci.entryID = e.id
                  )
                """
            var arguments = StatementArguments([HistoryCaptureMode.pdfPage.rawValue])
            for id in batch { arguments += [id] }
            let batchOrphaned = try HistoryEntry.fetchAll(db, sql: sql, arguments: arguments)
            if !batchOrphaned.isEmpty {
                _ = try HistoryEntry.deleteAll(db, ids: batchOrphaned.map(\.id))
                orphaned.append(contentsOf: batchOrphaned)
            }
            start = end
        }
        return orphaned
    }
}
