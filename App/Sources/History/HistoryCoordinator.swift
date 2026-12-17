// App/Sources/History/HistoryCoordinator.swift
import AppKit
import AVFoundation
import ImageIO
import UniformTypeIdentifiers
import Observation
import PDFKit
import CaptureKit
import ExportKit
import HistoryKit
import ShareKit
import SharedKit

@MainActor
@Observable
final class HistoryCoordinator {
    struct PDFImportProgress: Equatable {
        let fileName: String
        let completedPages: Int
        let totalPages: Int

        var fraction: Double {
            guard totalPages > 0 else { return 0 }
            return Double(completedPages) / Double(totalPages)
        }
    }

    private struct LoadedHistorySnapshot: Sendable {
        let snapshot: HistorySnapshot
        let groupedEntries: [(String, [HistoryEntry])]
        let persistedCloudURLs: [(UUID, String)]
    }

    private struct DetachedDragCleanup: Sendable {
        let ids: [UUID]
        let managedURLs: [URL]
    }

    private enum PreparedHistoryClipboardPayload: Sendable {
        case image(PreparedClipboardPayload)
        case fileURL(URL, temporaryDragFileID: UUID?)
    }

    @MainActor
    private final class InFlightThumbnailLoad {
        let entryID: UUID
        let workerTask: Task<CGImage?, Never>
        private var activeWaiterIDs: Set<UUID> = []
        private var cancelledWaiterIDs: Set<UUID> = []
        private var continuations: [UUID: CheckedContinuation<NSImage?, Never>] = [:]
        private(set) var isFinished = false
        private(set) var result: NSImage?

        init(entryID: UUID, workerTask: Task<CGImage?, Never>) {
            self.entryID = entryID
            self.workerTask = workerTask
        }

        func registerWaiter(_ waiterID: UUID) {
            activeWaiterIDs.insert(waiterID)
        }

        func attachContinuation(
            _ continuation: CheckedContinuation<NSImage?, Never>,
            for waiterID: UUID
        ) {
            if cancelledWaiterIDs.contains(waiterID) {
                continuation.resume(returning: nil)
                return
            }
            if isFinished {
                continuation.resume(returning: result)
                return
            }
            continuations[waiterID] = continuation
        }

        /// Removes a cancelled waiter and wakes its continuation immediately.
        /// Returns `true` when the last active waiter cancelled and the underlying
        /// detached decode task should be cancelled.
        func cancelWaiter(_ waiterID: UUID) -> Bool {
            cancelledWaiterIDs.insert(waiterID)
            activeWaiterIDs.remove(waiterID)
            if let continuation = continuations.removeValue(forKey: waiterID) {
                continuation.resume(returning: nil)
            }
            guard !isFinished, activeWaiterIDs.isEmpty else {
                return false
            }
            isFinished = true
            result = nil
            return true
        }

        func finish(with image: NSImage?) {
            guard !isFinished else { return }
            isFinished = true
            result = image
            let pending = continuations
            continuations.removeAll()
            activeWaiterIDs.removeAll()
            for continuation in pending.values {
                continuation.resume(returning: image)
            }
        }
    }

    private enum HistorySaveError: Error {
        case pngEncodingFailed
        case imageEncodingFailed
    }

    let settings: AppSettings
    private let store: HistoryStore?
    private(set) var entries: [HistoryEntry] = []
    private(set) var groupedEntries: [(String, [HistoryEntry])] = []
    private(set) var collections: [HistoryCollectionSummary] = []
    private(set) var activeCollectionID: UUID?
    private(set) var activeCollectionEntries: [HistoryEntry] = []
    private(set) var pdfImportProgress: PDFImportProgress?
    private(set) var pdfImportError: String?
    private(set) var totalSize: Int64 = 0
    private var filterCounts: [HistoryFilter: Int] = [:]
    @ObservationIgnored private var loadTask: Task<Void, Never>?
    @ObservationIgnored private var loadGeneration: UInt64 = 0
    #if DEBUG
    @ObservationIgnored private(set) var loadEntriesCallCountForTesting: Int = 0
    #endif
    @ObservationIgnored
    private let thumbnailCache: NSCache<NSString, NSImage> = {
        let cache = NSCache<NSString, NSImage>()
        cache.countLimit = 400
        cache.totalCostLimit = 64 * 1024 * 1024
        return cache
    }()
    @ObservationIgnored private var inFlightThumbnailLoads: [String: InFlightThumbnailLoad] = [:]
    /// Test seam. Production decodes thumbnails via ImageIO off the main actor;
    /// tests can override this to observe deduplication and cancellation.
    @ObservationIgnored
    var thumbnailDecoder: @Sendable (URL) async -> CGImage? = { url in
        HistoryCoordinator.decodeThumbnailImage(at: url)
    }
    var currentFilter: HistoryFilter = .all
    /// Cloud sharing coordinator — set by AppDelegate after creation.
    /// Non-nil only when cloud sharing is configured.
    var shareCoordinator: ShareCoordinator?
    /// Test seam. Production presents the panel on a later run-loop turn;
    /// tests record the request instead of calling `runModal`.
    @ObservationIgnored
    var savePanelPresentation = SavePanelPresentation.live
    /// Opens a recording from history in the video editor.
    var onEditRecording: ((HistoryRecordingSource) -> Void)?

    private var historyWindow: HistoryWindow?
    private var annotationWindow: AnnotationEditorWindow?
    private var pinnedControllers: [PinnedScreenshotController] = []
    private let dragFileStore: QuickAccessDragFileStore
    private var dragFileURLs: [UUID: URL] = [:]
    @ObservationIgnored private var dragFileOutputOptions: [UUID: ScreenshotOutputOptions] = [:]
    @ObservationIgnored private var copyTask: Task<Void, Never>?
    @ObservationIgnored private var activeCopyToken: UUID?
    @ObservationIgnored private var editLoadTask: Task<Void, Never>?
    @ObservationIgnored private var activeEditLoadToken: UUID?
    @ObservationIgnored private var activeEditEntryID: UUID?
    private var pendingCloudURLs = PendingHistoryCloudURLTracker()
    @ObservationIgnored private(set) var pdfImportTask: Task<Void, Never>?
    @ObservationIgnored private var cancellingPDFImportTask: Task<Void, Never>?
    @ObservationIgnored private var activePDFImportToken: UUID?

    init(
        settings: AppSettings,
        store: HistoryStore? = nil,
        dragFileStore: QuickAccessDragFileStore? = nil
    ) {
        self.settings = settings
        self.store = store ?? (try? HistoryStore())
        self.dragFileStore = dragFileStore ?? .shared
    }

    #if DEBUG
    var dragFileStoreForTesting: QuickAccessDragFileStore {
        dragFileStore
    }
    #endif

    var activeCollection: HistoryCollectionSummary? {
        guard let activeCollectionID else { return nil }
        return collections.first { $0.id == activeCollectionID }
    }

    // MARK: - Window

    func showWindow() {
        if let historyWindow {
            historyWindow.show()
            return
        }
        let window = HistoryWindow(coordinator: self)
        self.historyWindow = window
        window.show()
    }

    func toggleWindow() {
        if let historyWindow {
            historyWindow.toggle()
            return
        }
        showWindow()
    }

#if DEBUG
    var isWindowVisibleForTesting: Bool {
        historyWindow?.isVisibleForTesting == true
    }
#endif

    // MARK: - Data Loading

    @discardableResult
    func loadEntries() -> Task<Void, Never>? {
        guard let store else { return nil }

        loadTask?.cancel()
        loadGeneration &+= 1
        let generation = loadGeneration
        let filter = currentFilter
        let requestedActiveCollectionID = activeCollectionID
        let heldURLs = pendingCloudURLs.heldURLsForPersistence

        #if DEBUG
        loadEntriesCallCountForTesting += 1
        #endif

        let task = Task { @MainActor [weak self] in
            let workerTask = Task.detached(priority: .userInitiated) { () -> LoadedHistorySnapshot? in
                guard !Task.isCancelled else { return nil }
                var persistedCloudURLs: [(UUID, String)] = []
                for (id, cloudURL) in heldURLs {
                    guard !Task.isCancelled else { return nil }
                    do {
                        if try store.setCloudURL(id: id, url: cloudURL) {
                            persistedCloudURLs.append((id, cloudURL))
                        }
                    } catch {
                        // Keep the URL in the tracker so a later load can retry.
                        print("Failed to persist pending cloud URL: \(error)")
                    }
                }
                guard !Task.isCancelled else { return nil }
                do {
                    let snapshot = try store.fetchSnapshot(
                        filter: filter,
                        activeCollectionID: requestedActiveCollectionID
                    )
                    guard !Task.isCancelled else { return nil }
                    let grouped = Self.groupEntriesByDate(snapshot.entries)
                    guard !Task.isCancelled else { return nil }
                    return LoadedHistorySnapshot(
                        snapshot: snapshot,
                        groupedEntries: grouped,
                        persistedCloudURLs: persistedCloudURLs
                    )
                } catch {
                    print("Failed to load history: \(error)")
                    return nil
                }
            }

            let loaded = await withTaskCancellationHandler {
                await workerTask.value
            } onCancel: {
                workerTask.cancel()
            }

            guard let self else { return }
            if let loaded {
                for (id, cloudURL) in loaded.persistedCloudURLs {
                    if self.pendingCloudURLs.heldURL(for: id) == cloudURL {
                        self.pendingCloudURLs.completePersistence(id: id)
                    }
                }
            }

            guard !Task.isCancelled, self.loadGeneration == generation else { return }
            self.loadTask = nil

            guard let loaded else { return }
            self.applyLoadedSnapshot(
                loaded.snapshot,
                groupedEntries: loaded.groupedEntries,
                requestedActiveCollectionID: requestedActiveCollectionID
            )
        }

        loadTask = task
        return task
    }

    /// Triggers a fresh asynchronous snapshot load and suspends until MainActor state is updated.
    func reloadEntries() async {
        guard let task = loadEntries() else { return }
        await task.value
    }

    /// Suspends until the latest in-flight load (if any) finishes.
    func awaitCurrentLoad() async {
        await loadTask?.value
    }

    private func applyLoadedSnapshot(
        _ snapshot: HistorySnapshot,
        groupedEntries: [(String, [HistoryEntry])],
        requestedActiveCollectionID: UUID?
    ) {
        entries = snapshot.entries
        self.groupedEntries = groupedEntries
        collections = snapshot.collections
        if activeCollectionID == requestedActiveCollectionID {
            activeCollectionID = snapshot.activeCollectionID
            activeCollectionEntries = snapshot.activeCollectionEntries
        }
        totalSize = snapshot.totalFileSize
        filterCounts = snapshot.filterCounts
    }

    private nonisolated static func groupEntriesByDate(_ entries: [HistoryEntry]) -> [(String, [HistoryEntry])] {
        let calendar = Calendar.current
        let now = Date()
        let todayLabel = String(localized: "Today")
        let yesterdayLabel = String(localized: "Yesterday")
        var weekdayFormatter: DateFormatter?
        var mediumDateFormatter: DateFormatter?
        var groups: [String: [HistoryEntry]] = [:]
        var order: [String] = []

        for entry in entries {
            let key: String
            if calendar.isDateInToday(entry.createdAt) {
                key = todayLabel
            } else if calendar.isDateInYesterday(entry.createdAt) {
                key = yesterdayLabel
            } else if let daysAgo = calendar.dateComponents([.day], from: entry.createdAt, to: now).day, daysAgo < 7 {
                let formatter = weekdayFormatter ?? {
                    let formatter = DateFormatter()
                    formatter.dateFormat = "EEEE"
                    weekdayFormatter = formatter
                    return formatter
                }()
                key = formatter.string(from: entry.createdAt)
            } else {
                let formatter = mediumDateFormatter ?? {
                    let formatter = DateFormatter()
                    formatter.dateFormat = "MMM d, yyyy"
                    mediumDateFormatter = formatter
                    return formatter
                }()
                key = formatter.string(from: entry.createdAt)
            }

            if groups[key] == nil {
                order.append(key)
            }
            groups[key, default: []].append(entry)
        }

        return order.compactMap { key in
            guard let items = groups[key] else { return nil }
            return (key, items)
        }
    }

    @discardableResult
    func setFilter(_ filter: HistoryFilter) -> Task<Void, Never>? {
        currentFilter = filter
        return loadEntries()
    }

    /// Returns all regular screenshots in history (used by the "Add Screenshots to Deck" picker).
    func availableScreenshots() -> [HistoryEntry] {
        guard let store else { return [] }
        return (try? store.fetchAll(filter: .screenshots)) ?? []
    }

    // MARK: - PDF Collections

    func openCollection(_ id: UUID) {
        activeCollectionID = id
        if let store, let detail = try? store.fetchCollectionDetail(collectionID: id) {
            if let summary = detail.summary {
                if let existingIndex = collections.firstIndex(where: { $0.id == id }) {
                    collections[existingIndex] = summary
                } else {
                    collections.insert(summary, at: 0)
                }
                activeCollectionEntries = detail.entries
            } else {
                activeCollectionID = nil
                activeCollectionEntries = []
            }
        }
        loadEntries()
    }

    func closeCollection() {
        activeCollectionID = nil
        activeCollectionEntries = []
    }

    func dismissPDFImportError() {
        pdfImportError = nil
    }

    func renameCollection(_ id: UUID, to title: String) {
        guard let store else { return }
        do {
            try store.renameCollection(id: id, title: title)
            loadEntries()
        } catch {
            print("Failed to rename collection: \(error)")
        }
    }

    func deleteCollection(_ id: UUID) {
        guard let store else { return }
        do {
            let orphanedPages = try store.deleteCollection(id: id)
            removeEntryDirectoriesInBackground(for: orphanedPages, in: store)
            collections.removeAll { $0.id == id }
            if activeCollectionID == id {
                activeCollectionID = nil
                activeCollectionEntries = []
            }
            loadEntries()
        } catch {
            print("Failed to delete collection: \(error)")
        }
    }

    func addEntries(_ entries: [HistoryEntry], toCollection collectionID: UUID, insertAt index: Int? = nil) {
        guard let store else { return }
        let screenshots = entries.filter { isScreenshot($0) }
        let screenshotIDs = screenshots.map(\.id)
        guard !screenshotIDs.isEmpty else { return }
        do {
            try store.addEntries(screenshotIDs, toCollection: collectionID, insertAt: index)
            if activeCollectionID == collectionID {
                var existingIDs = Set(activeCollectionEntries.map(\.id))
                let inserted = screenshots.filter { existingIDs.insert($0.id).inserted }
                if !inserted.isEmpty {
                    let targetIndex = max(0, min(index ?? activeCollectionEntries.count, activeCollectionEntries.count))
                    activeCollectionEntries.insert(contentsOf: inserted, at: targetIndex)
                }
            }
            loadEntries()
        } catch {
            print("Failed to add entries to collection: \(error)")
        }
    }

    func reorderCollection(_ collectionID: UUID, orderedEntryIDs: [UUID]) {
        guard let store else { return }
        do {
            try store.reorderCollection(collectionID: collectionID, orderedEntryIDs: orderedEntryIDs)
            loadEntries()
        } catch {
            print("Failed to reorder collection: \(error)")
        }
    }

    func moveEntry(
        _ entryID: UUID,
        before targetEntryID: UUID,
        inCollection collectionID: UUID
    ) {
        guard entryID != targetEntryID else { return }
        var ids = (try? store?.fetchCollectionEntries(collectionID: collectionID).map(\.id)) ?? []
        guard let sourceIndex = ids.firstIndex(of: entryID),
              let targetIndex = ids.firstIndex(of: targetEntryID) else { return }
        ids.remove(at: sourceIndex)
        ids.insert(entryID, at: targetIndex)
        reorderCollection(collectionID, orderedEntryIDs: ids)
    }

    func moveEntry(
        _ entryID: UUID,
        by offset: Int,
        inCollection collectionID: UUID
    ) {
        var ids = (try? store?.fetchCollectionEntries(collectionID: collectionID).map(\.id)) ?? []
        guard let sourceIndex = ids.firstIndex(of: entryID) else { return }
        let targetIndex = max(0, min(ids.count - 1, sourceIndex + offset))
        guard targetIndex != sourceIndex else { return }
        ids.remove(at: sourceIndex)
        ids.insert(entryID, at: targetIndex)
        reorderCollection(collectionID, orderedEntryIDs: ids)
    }

    func removeEntries(_ entries: [HistoryEntry], fromCollection collectionID: UUID) {
        guard let store, !entries.isEmpty else { return }
        do {
            let removedIDs = Set(entries.map(\.id))
            let orphanedPages = try store.removeEntries(entries.map(\.id), fromCollection: collectionID)
            removeEntryDirectoriesInBackground(for: orphanedPages, in: store)
            if activeCollectionID == collectionID {
                activeCollectionEntries.removeAll { removedIDs.contains($0.id) }
            }
            loadEntries()
        } catch {
            print("Failed to remove entries from collection: \(error)")
        }
    }

    @discardableResult
    func pasteImageIntoCollection(_ collectionID: UUID, insertAt index: Int? = nil) -> Bool {
        guard let cgImage = ClipboardImageReader.image(from: .general) else { return false }
        addImage(cgImage, displayName: String(localized: "Pasted Image"), toCollection: collectionID, insertAt: index)
        return true
    }

    @discardableResult
    func addImageFiles(
        _ urls: [URL],
        toCollection collectionID: UUID,
        insertAt index: Int? = nil
    ) -> Task<Void, Never>? {
        guard let store else { return nil }
        let supported = urls.filter { ImageFileReader.isSupported($0) }
        guard !supported.isEmpty else { return nil }
        let entriesDirectory = store.entriesDirectory

        return Task.detached(priority: .userInitiated) { [weak self] in
            var currentIndex = index
            var insertedAny = false

            for url in supported {
                guard !Task.isCancelled else { break }
                let didInsert = autoreleasepool { () -> Bool in
                    guard let cgImage = ImageFileReader.image(at: url) else { return false }
                    let title = url.deletingPathExtension().lastPathComponent
                    let entryID = UUID()
                    let entryDir = entriesDirectory.appendingPathComponent(entryID.uuidString, isDirectory: true)
                    do {
                        try FileManager.default.createDirectory(at: entryDir, withIntermediateDirectories: true)
                        let fullImageName = "capture.png"
                        let fullImageURL = entryDir.appendingPathComponent(fullImageName)

                        let fullImageData: Data
                        if let rawData = Self.reusablePNGDataIfUnrotated(at: url) {
                            fullImageData = rawData
                        } else if let encoded = ImageUtilities.pngData(from: cgImage) {
                            fullImageData = encoded
                        } else {
                            throw HistorySaveError.pngEncodingFailed
                        }
                        try fullImageData.write(to: fullImageURL, options: [.atomic])

                        let thumbName = "thumbnail.jpg"
                        let thumbURL = entryDir.appendingPathComponent(thumbName)
                        if let thumbData = ThumbnailGenerator.generateThumbnail(from: cgImage) {
                            try thumbData.write(to: thumbURL, options: [.atomic])
                        }

                        let entry = HistoryEntry(
                            id: entryID,
                            captureMode: .pdfPage,
                            imageWidth: cgImage.width,
                            imageHeight: cgImage.height,
                            sourceAppName: title,
                            thumbnailFileName: thumbName,
                            fullImageFileName: fullImageName,
                            fileSize: Int64(fullImageData.count)
                        )
                        try store.insertEntryAndAddToCollection(
                            entry,
                            collectionID: collectionID,
                            insertAt: currentIndex
                        )
                        return true
                    } catch {
                        try? FileManager.default.removeItem(at: entryDir)
                        print("Failed to add image file to collection: \(error)")
                        return false
                    }
                }

                if didInsert {
                    insertedAny = true
                    if let idx = currentIndex {
                        currentIndex = idx + 1
                    }
                }
            }

            if insertedAny {
                await self?.reloadEntries()
            }
        }
    }

    private nonisolated static func reusablePNGDataIfUnrotated(at url: URL) -> Data? {
        guard let type = UTType(filenameExtension: url.pathExtension.lowercased()),
              type.conforms(to: .png),
              let data = try? Data(contentsOf: url),
              let metadata = ImageFileReader.containerMetadata(for: data),
              metadata.type.conforms(to: .png),
              metadata.orientation == .up else {
            return nil
        }
        return data
    }

    func addImage(_ image: CGImage, displayName: String, toCollection collectionID: UUID, insertAt index: Int? = nil) {
        guard let store else { return }
        let entryID = UUID()
        let entryDir = store.entriesDirectory.appendingPathComponent(entryID.uuidString, isDirectory: true)
        Task.detached(priority: .userInitiated) {
            do {
                try FileManager.default.createDirectory(at: entryDir, withIntermediateDirectories: true)
                let fullImageName = "capture.png"
                let fullImageURL = entryDir.appendingPathComponent(fullImageName)
                guard let pngData = ImageUtilities.pngData(from: image) else {
                    throw HistorySaveError.pngEncodingFailed
                }
                try pngData.write(to: fullImageURL, options: [.atomic])

                let thumbName = "thumbnail.jpg"
                let thumbURL = entryDir.appendingPathComponent(thumbName)
                if let thumbData = ThumbnailGenerator.generateThumbnail(from: image) {
                    try thumbData.write(to: thumbURL, options: [.atomic])
                }

                let entry = HistoryEntry(
                    id: entryID,
                    captureMode: .pdfPage,
                    imageWidth: image.width,
                    imageHeight: image.height,
                    sourceAppName: displayName,
                    thumbnailFileName: thumbName,
                    fullImageFileName: fullImageName,
                    fileSize: Int64(pngData.count)
                )
                try store.insertEntryAndAddToCollection(entry, collectionID: collectionID, insertAt: index)
                await self.reloadEntries()
            } catch {
                try? FileManager.default.removeItem(at: entryDir)
                print("Failed to add image to collection: \(error)")
            }
        }
    }

    func importPDFWithPanel(intoCollectionID: UUID? = nil, insertAt index: Int? = nil) {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.pdf]
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.title = String(localized: "Import PDF")
        panel.prompt = String(localized: "Import")
        SavePanelPresentation.presentOpenPanel(panel) { [weak self] urls in
            guard let self, !urls.isEmpty else { return }
            self.importPDFFiles(urls, openHistoryWindow: false, intoCollectionID: intoCollectionID, insertAt: index)
        }
    }

    func importPDFFiles(
        _ urls: [URL],
        openHistoryWindow: Bool = false,
        intoCollectionID: UUID? = nil,
        insertAt index: Int? = nil
    ) {
        let pdfURLs = urls.filter { $0.isFileURL && $0.pathExtension.lowercased() == "pdf" }
        guard !pdfURLs.isEmpty else { return }
        if openHistoryWindow {
            showWindow()
        }

        let previousTask = pdfImportTask ?? cancellingPDFImportTask
        previousTask?.cancel()
        cancellingPDFImportTask = nil
        pdfImportError = nil
        let batchToken = UUID()
        activePDFImportToken = batchToken
        pdfImportTask = Task { @MainActor [weak self] in
            await previousTask?.value
            guard let self, !Task.isCancelled, self.activePDFImportToken == batchToken else { return }
            var currentInsertIndex = index
            var lastCreatedCollectionID: UUID?
            for url in pdfURLs {
                guard !Task.isCancelled, self.activePDFImportToken == batchToken else { break }
                if let result = await self.importPDF(
                    from: url,
                    intoCollectionID: intoCollectionID,
                    insertAt: currentInsertIndex,
                    importToken: batchToken
                ) {
                    lastCreatedCollectionID = result.collectionID
                    if let idx = currentInsertIndex {
                        currentInsertIndex = idx + result.importedCount
                    }
                }
            }
            if self.activePDFImportToken == batchToken {
                self.activePDFImportToken = nil
                self.pdfImportProgress = nil
                self.pdfImportTask = nil
                if !Task.isCancelled, let lastCreatedCollectionID, intoCollectionID == nil {
                    self.openCollection(lastCreatedCollectionID)
                    await self.reloadEntries()
                }
            }
        }
    }

    func cancelPDFImport() {
        activePDFImportToken = nil
        if let currentTask = pdfImportTask {
            currentTask.cancel()
            cancellingPDFImportTask = currentTask
            pdfImportTask = nil
        }
        pdfImportProgress = nil
    }

    /// Imports every page of `url` into a new collection (or into `intoCollectionID` when provided).
    /// Returns the target collection ID and imported page count on success.
    @discardableResult
    func importPDF(
        from url: URL,
        intoCollectionID: UUID? = nil,
        insertAt index: Int? = nil,
        password: String? = nil,
        importToken: UUID? = nil
    ) async -> (collectionID: UUID, importedCount: Int)? {
        guard let store else { return nil }

        let resolvedToken: UUID
        let ownsImportToken: Bool
        if let importToken {
            guard !Task.isCancelled, activePDFImportToken == importToken else { return nil }
            resolvedToken = importToken
            ownsImportToken = false
        } else {
            resolvedToken = UUID()
            activePDFImportToken = resolvedToken
            ownsImportToken = true
        }

        func recordErrorIfActive(_ message: String) {
            if activePDFImportToken == resolvedToken {
                pdfImportError = message
            }
        }

        func clearOwnedTokenIfActive() {
            if ownsImportToken, activePDFImportToken == resolvedToken {
                activePDFImportToken = nil
                pdfImportProgress = nil
            }
        }

        guard let document = PDFDocument(url: url) else {
            recordErrorIfActive(String(localized: "Could not open PDF file \"\(url.lastPathComponent)\"."))
            clearOwnedTokenIfActive()
            return nil
        }

        let resolvedPassword: String?
        if document.isLocked {
            if let password {
                resolvedPassword = password
            } else if let prompted = promptForPDFPassword(fileName: url.lastPathComponent) {
                resolvedPassword = prompted
            } else {
                clearOwnedTokenIfActive()
                return nil
            }
            guard !Task.isCancelled, activePDFImportToken == resolvedToken else {
                clearOwnedTokenIfActive()
                return nil
            }
            guard let resolvedPassword, document.unlock(withPassword: resolvedPassword) else {
                recordErrorIfActive(String(localized: "Incorrect password for \"\(url.lastPathComponent)\"."))
                clearOwnedTokenIfActive()
                return nil
            }
        } else {
            resolvedPassword = nil
        }

        let pageCount = document.pageCount
        guard pageCount > 0 else {
            recordErrorIfActive(String(localized: "PDF file \"\(url.lastPathComponent)\" has no pages."))
            clearOwnedTokenIfActive()
            return nil
        }

        guard !Task.isCancelled, activePDFImportToken == resolvedToken else {
            clearOwnedTokenIfActive()
            return nil
        }

        let title = url.deletingPathExtension().lastPathComponent
        let collectionID: UUID
        let createdNewCollection: Bool
        if let intoCollectionID {
            collectionID = intoCollectionID
            createdNewCollection = false
        } else {
            let collection = HistoryCollection(title: title)
            do {
                try store.createCollection(collection)
                collectionID = collection.id
                createdNewCollection = true
            } catch {
                recordErrorIfActive(error.localizedDescription)
                clearOwnedTokenIfActive()
                return nil
            }
        }

        let fileName = url.lastPathComponent
        pdfImportProgress = PDFImportProgress(fileName: fileName, completedPages: 0, totalPages: pageCount)
        await reloadEntries()

        let entriesDirectory = store.entriesDirectory
        let workerTask = Task.detached(priority: .userInitiated) { [weak self] () -> (importedAny: Bool, importedCount: Int) in
            // Open and unlock the PDF ONCE instead of re-parsing the entire file on every page.
            guard let doc = PDFDocument(url: url) else {
                return (false, 0)
            }
            if doc.isLocked, let resolvedPassword {
                guard doc.unlock(withPassword: resolvedPassword) else {
                    return (false, 0)
                }
            }

            var importedAny = false
            var importedCount = 0
            for pageIndex in 0..<pageCount {
                if Task.isCancelled { break }
                let targetInsertIndex = index.map { $0 + importedCount }
                let insertedEntry: HistoryEntry? = autoreleasepool {
                    guard !Task.isCancelled,
                          let page = doc.page(at: pageIndex),
                          let image = Self.renderPDFPage(page),
                          let pngData = ImageUtilities.pngData(from: image) else {
                        return nil
                    }

                    let entryID = UUID()
                    let entryDir = entriesDirectory.appendingPathComponent(entryID.uuidString, isDirectory: true)
                    do {
                        try FileManager.default.createDirectory(at: entryDir, withIntermediateDirectories: true)
                        let fullImageName = "capture.png"
                        try pngData.write(to: entryDir.appendingPathComponent(fullImageName), options: [.atomic])

                        let thumbName = "thumbnail.jpg"
                        if let thumbData = ThumbnailGenerator.generateThumbnail(from: image) {
                            try thumbData.write(to: entryDir.appendingPathComponent(thumbName), options: [.atomic])
                        }

                        guard !Task.isCancelled else {
                            try? FileManager.default.removeItem(at: entryDir)
                            return nil
                        }

                        let entry = HistoryEntry(
                            id: entryID,
                            captureMode: .pdfPage,
                            imageWidth: image.width,
                            imageHeight: image.height,
                            sourceAppName: title,
                            sourceWindowTitle: String(localized: "Page \(pageIndex + 1)"),
                            thumbnailFileName: thumbName,
                            fullImageFileName: fullImageName,
                            fileSize: Int64(pngData.count)
                        )
                        try store.insertEntryAndAddToCollection(
                            entry,
                            collectionID: collectionID,
                            insertAt: targetInsertIndex
                        )
                        return entry
                    } catch {
                        try? FileManager.default.removeItem(at: entryDir)
                        return nil
                    }
                }

                if insertedEntry != nil {
                    importedAny = true
                    importedCount += 1
                }

                if Task.isCancelled { break }
                await MainActor.run {
                    self?.recordImportedPDFPage(
                        entry: insertedEntry,
                        importToken: resolvedToken,
                        fileName: fileName,
                        completedPages: pageIndex + 1,
                        totalPages: pageCount,
                        collectionID: collectionID,
                        insertAt: targetInsertIndex
                    )
                }
            }
            return (importedAny, importedCount)
        }

        let workerResult = await withTaskCancellationHandler {
            await workerTask.value
        } onCancel: {
            workerTask.cancel()
        }

        clearOwnedTokenIfActive()

        if !workerResult.importedAny, createdNewCollection {
            _ = try? store.deleteCollection(id: collectionID)
            await reloadEntries()
            return nil
        }

        await reloadEntries()
        return (collectionID: collectionID, importedCount: workerResult.importedCount)
    }

    private func recordImportedPDFPage(
        entry: HistoryEntry?,
        importToken: UUID,
        fileName: String,
        completedPages: Int,
        totalPages: Int,
        collectionID: UUID,
        insertAt targetInsertIndex: Int?
    ) {
        guard activePDFImportToken == importToken else { return }
        pdfImportProgress = PDFImportProgress(
            fileName: fileName,
            completedPages: completedPages,
            totalPages: totalPages
        )
        guard let entry else { return }
        totalSize += entry.fileSize
        if activeCollectionID == collectionID,
           !activeCollectionEntries.contains(where: { $0.id == entry.id }) {
            if let idx = targetInsertIndex {
                let clamped = max(0, min(activeCollectionEntries.count, idx))
                activeCollectionEntries.insert(entry, at: clamped)
            } else {
                activeCollectionEntries.append(entry)
            }
        }
    }

    /// Renders a PDF page onto an opaque white sRGB bitmap suitable for annotation.
    nonisolated static func renderPDFPage(
        _ page: PDFPage,
        scale: CGFloat = 2.0,
        maxDimension: CGFloat = 2400
    ) -> CGImage? {
        let cropBounds = page.bounds(for: .cropBox)
        let rawBounds = cropBounds.isEmpty ? page.bounds(for: .mediaBox) : cropBounds
        guard rawBounds.width > 0, rawBounds.height > 0 else { return nil }

        let rotation = ((page.rotation % 360) + 360) % 360
        let rotatedSize = (rotation == 90 || rotation == 270)
            ? CGSize(width: rawBounds.height, height: rawBounds.width)
            : rawBounds.size

        let longest = max(rotatedSize.width, rotatedSize.height)
        let effectiveScale = min(scale, maxDimension / longest)
        let pixelWidth = max(1, Int((rotatedSize.width * effectiveScale).rounded()))
        let pixelHeight = max(1, Int((rotatedSize.height * effectiveScale).rounded()))

        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(
                data: nil,
                width: pixelWidth,
                height: pixelHeight,
                bitsPerComponent: 8,
                bytesPerRow: 0,
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ) else {
            return nil
        }

        ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: pixelWidth, height: pixelHeight))
        ctx.interpolationQuality = .high
        ctx.scaleBy(
            x: CGFloat(pixelWidth) / rotatedSize.width,
            y: CGFloat(pixelHeight) / rotatedSize.height
        )
        let box: PDFDisplayBox = cropBounds.isEmpty ? .mediaBox : .cropBox
        let transform = page.transform(for: box)
        ctx.concatenate(transform)
        page.draw(with: box, to: ctx)
        return ctx.makeImage()
    }

    private func promptForPDFPassword(fileName: String) -> String? {
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = String(localized: "Password Required")
        alert.informativeText = String(localized: "Enter the password to unlock \"\(fileName)\".")
        let field = NSSecureTextField(frame: NSRect(x: 0, y: 0, width: 240, height: 24))
        alert.accessoryView = field
        alert.addButton(withTitle: String(localized: "Unlock"))
        alert.addButton(withTitle: String(localized: "Cancel"))
        guard alert.runModal() == .alertFirstButtonReturn else { return nil }
        return field.stringValue
    }

    private func removeEntryDirectoriesInBackground(for entries: [HistoryEntry], in store: HistoryStore) {
        guard !entries.isEmpty else { return }
        let entryIDs = entries.map(\.id)
        let dragCleanup = detachDragFileCacheState(for: entryIDs)
        let dragFileStore = self.dragFileStore
        let directories = entryIDs.map { store.entryDirectory(for: $0) }
        Task.detached(priority: .utility) {
            let fm = FileManager.default
            for dir in directories {
                try? fm.removeItem(at: dir)
            }
            for fileURL in dragCleanup.managedURLs {
                try? fm.removeItem(at: fileURL)
            }
            for id in dragCleanup.ids {
                try? dragFileStore.removeFile(for: id)
            }
        }
    }

    // MARK: - Cloud URL

    /// Persist the cloud-share URL for a history entry after a successful upload.
    /// Can be called from any context (e.g. QuickAccess upload callback).
    func setCloudURL(id: UUID, url: String) {
        guard let store else { return }
        do {
            if try store.setCloudURL(id: id, url: url) {
                pendingCloudURLs.completePersistence(id: id)
                // Refresh in-memory list so the History UI reflects the change.
                loadEntries()
            } else if pendingCloudURLs.hold(url: url, for: id) {
                // A fast upload can finish before the detached history insert.
                // Hold the URL until that specific insert completes.
            }
        } catch {
            _ = pendingCloudURLs.hold(url: url, for: id)
            print("Failed to persist cloud URL: \(error)")
        }
    }

    /// Upload a history entry to the cloud and persist the resulting URL.
    /// Returns the cloud URL on success. Throws on failure.
    ///
    /// For recordings and GIFs, transcodes the on-disk .mov to a web-friendly
    /// format (H.264 .mp4 or actual .gif) BEFORE upload. Without this, Chrome
    /// and Firefox often fail to play .mov inline even when the codec is H.264 —
    /// the user gets a blank page when opening the share link. Screenshots
    /// upload as-is in their stored format.
    func uploadEntry(_ entry: HistoryEntry) async throws -> URL {
        guard let coord = shareCoordinator else {
            throw ShareError.notConfigured
        }
        guard let sourceURL = fullImageURL(for: entry) else {
            throw ShareError.unknown("Source file not found")
        }

        let prepared = try await prepareUpload(sourceURL: sourceURL, mode: entry.captureMode, quality: settings.exportQuality)
        defer { prepared.removeTemporaryFile() }

        let cloudURL = try await coord.upload(file: prepared.url, contentType: prepared.contentType)
        setCloudURL(id: entry.id, url: cloudURL.absoluteString)
        return cloudURL
    }

    /// Upload a just-completed recording without waiting for its asynchronous
    /// history insert. The pending-entry bridge above persists the URL once the
    /// row exists, while history-disabled users still get the share link.
    func uploadRecording(url: URL, mode: HistoryCaptureMode, entryID: UUID) async throws -> URL {
        guard let coord = shareCoordinator else {
            throw ShareError.notConfigured
        }

        let prepared = try await prepareUpload(sourceURL: url, mode: mode, quality: .maximum)
        defer { prepared.removeTemporaryFile() }

        let cloudURL = try await coord.upload(file: prepared.url, contentType: prepared.contentType)
        setCloudURL(id: entryID, url: cloudURL.absoluteString)
        return cloudURL
    }

    private struct PreparedUpload {
        let url: URL
        let contentType: String
        let temporaryURL: URL?

        func removeTemporaryFile() {
            if let temporaryURL {
                try? FileManager.default.removeItem(at: temporaryURL)
            }
        }
    }

    private func prepareUpload(sourceURL: URL, mode: HistoryCaptureMode, quality: ExportQuality) async throws -> PreparedUpload {
        let format: ExportFormat
        let fileExtension: String
        let contentType: String

        switch mode {
        case .recording:
            format = .mp4
            fileExtension = "mp4"
            contentType = "video/mp4"
        case .gif:
            format = .gif
            fileExtension = "gif"
            contentType = "image/gif"
        case .area, .fullscreen, .window, .pdfPage:
            let type = UTType(filenameExtension: sourceURL.pathExtension.lowercased())
            return PreparedUpload(
                url: sourceURL,
                contentType: type?.preferredMIMEType ?? "image/png",
                temporaryURL: nil
            )
        }

        let temporaryURL = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
            .appendingPathExtension(fileExtension)
        try await Task.detached(priority: .userInitiated) {
            try await Self.exportVideo(
                from: sourceURL,
                to: temporaryURL,
                format: format,
                exportQuality: quality
            )
        }.value
        return PreparedUpload(
            url: temporaryURL,
            contentType: contentType,
            temporaryURL: temporaryURL
        )
    }

    /// Delete the cloud copy for an entry using the last path component of its cloudURL as the key.
    /// Failure is silently swallowed — the local delete proceeds regardless.
    func deleteCloudCopy(for entry: HistoryEntry) async {
        guard let coord = shareCoordinator,
              let cloudURLString = entry.cloudURL,
              let key = URL(string: cloudURLString)?.lastPathComponent,
              !key.isEmpty else { return }
        do {
            try await coord.destination.delete(key: key)
        } catch {
            print("Cloud delete failed (proceeding with local delete): \(error)")
        }
    }

    // MARK: - Save Capture to History

    var canSaveCaptures: Bool { settings.historyEnabled && store != nil }

    /// Save a capture result to history.
    /// - Parameter entryID: A pre-generated UUID so the caller can reference
    ///   this entry before the async save completes (e.g. to wire the cloud URL).
    /// - Returns: The UUID used for the new entry.
    @discardableResult
    func saveCapture(result: CaptureResult, entryID: UUID = UUID()) -> UUID {
        guard settings.historyEnabled, let store, !pendingCloudURLs.contains(entryID) else { return entryID }

        pendingCloudURLs.begin(id: entryID)
        let entryDir = store.entriesDirectory.appendingPathComponent(entryID.uuidString, isDirectory: true)
        // Capture frontmost app metadata on MainActor before detaching.
        // Subtitle editing can finish long after selection, or start from a local movie.
        let fallbackApp = result.mode == .subtitles ? nil : NSWorkspace.shared.frontmostApplication
        let resolvedAppName = result.appName ?? fallbackApp?.localizedName
        let resolvedAppBundleID = result.appBundleIdentifier ?? fallbackApp?.bundleIdentifier

        Task.detached(priority: .utility) {
            let fm = FileManager.default
            do {
                // Retry an unsuccessful History insert, but never overwrite a saved composition.
                if result.mode == .subtitles, try store.contains(id: entryID) {
                    await MainActor.run { self.finishPendingHistoryInsert(id: entryID, inserted: false) }
                    return
                }
                try fm.createDirectory(at: entryDir, withIntermediateDirectories: true)

                // Save full image via ImageIO (avoids extra NSBitmapImageRep buffer copy)
                let fullImageName = "capture.png"
                let fullImageURL = entryDir.appendingPathComponent(fullImageName)
                guard let pngData = ImageUtilities.pngData(from: result.image) else {
                    throw HistorySaveError.pngEncodingFailed
                }
                try pngData.write(to: fullImageURL)

                // Generate and save thumbnail
                let thumbName = "thumbnail.jpg"
                let thumbURL = entryDir.appendingPathComponent(thumbName)
                if let thumbData = ThumbnailGenerator.generateThumbnail(from: result.image) {
                    try thumbData.write(to: thumbURL)
                }

                let mode: HistoryCaptureMode = switch result.mode {
                case .area: .area
                case .fullscreen: .fullscreen
                case .window: .window
                case .scrolling, .subtitles: .area
                }

                let entry = HistoryEntry(
                    id: entryID,
                    captureMode: mode,
                    imageWidth: result.image.width,
                    imageHeight: result.image.height,
                    sourceAppName: resolvedAppName,
                    sourceAppBundleID: resolvedAppBundleID,
                    sourceWindowTitle: result.windowName,
                    thumbnailFileName: thumbName,
                    fullImageFileName: fullImageName,
                    fileSize: Int64(pngData.count)
                )

                try store.insert(entry)

                await MainActor.run { self.finishPendingHistoryInsert(id: entryID) }
            } catch {
                print("Failed to save capture to history: \(error)")
                await MainActor.run { self.cancelPendingHistoryInsert(id: entryID) }
            }
        }
        return entryID
    }

    // MARK: - Save Recording to History

    /// Saves a recording into History concurrently.
    /// Returns a task that completes as soon as the source video and cursor telemetry
    /// have been copied into History storage (before thumbnail extraction and DB insert),
    /// so callers may clean up the temporary source file once that copy finishes.
    @discardableResult
    func saveRecording(
        url: URL,
        mode: HistoryCaptureMode,
        entryID: UUID = UUID(),
        cursorTelemetryURL: URL? = nil,
        info: HistoryRecordingInfo? = nil
    ) -> Task<Void, Never>? {
        guard settings.historyEnabled, let store else { return nil }

        pendingCloudURLs.begin(id: entryID)
        let entryDir = store.entriesDirectory.appendingPathComponent(entryID.uuidString, isDirectory: true)
        let sourceAppName = NSWorkspace.shared.frontmostApplication?.localizedName
        let sourceAppBundleID = NSWorkspace.shared.frontmostApplication?.bundleIdentifier

        struct CopiedRecording: Sendable {
            let destURL: URL
            let fileName: String
            let fileSize: Int64
        }

        let copyTask = Task.detached(priority: .utility) { () -> CopiedRecording? in
            let fm = FileManager.default
            do {
                try fm.createDirectory(at: entryDir, withIntermediateDirectories: true)

                let fileName = url.lastPathComponent
                let destURL = entryDir.appendingPathComponent(fileName)
                try fm.copyItem(at: url, to: destURL)

                let fileSize = (try? fm.attributesOfItem(atPath: destURL.path)[.size] as? Int64) ?? 0
                if let cursorTelemetryURL {
                    try? fm.copyItem(at: cursorTelemetryURL, to: entryDir.appendingPathComponent(HistoryRecordingSource.cursorFileName))
                }
                if let info, let data = try? JSONEncoder().encode(info) {
                    try? data.write(to: entryDir.appendingPathComponent(HistoryRecordingSource.infoFileName))
                }
                return CopiedRecording(destURL: destURL, fileName: fileName, fileSize: fileSize)
            } catch {
                return nil
            }
        }

        Task.detached(priority: .utility) { [weak self] in
            guard let copied = await copyTask.value else {
                await MainActor.run { self?.cancelPendingHistoryInsert(id: entryID) }
                return
            }
            do {
                let thumbName = "thumbnail.jpg"
                let thumbURL = entryDir.appendingPathComponent(thumbName)
                if let thumbImage = await VideoThumbnail.extractThumbnail(from: copied.destURL, at: .zero),
                   let thumbData = ThumbnailGenerator.generateThumbnail(from: thumbImage) {
                    try thumbData.write(to: thumbURL)
                }

                let entry = HistoryEntry(
                    id: entryID,
                    captureMode: mode,
                    imageWidth: 0,
                    imageHeight: 0,
                    sourceAppName: sourceAppName,
                    sourceAppBundleID: sourceAppBundleID,
                    thumbnailFileName: thumbName,
                    fullImageFileName: copied.fileName,
                    fileSize: copied.fileSize
                )

                try store.insert(entry)
                await MainActor.run { self?.finishPendingHistoryInsert(id: entryID) }
            } catch {
                await MainActor.run { self?.cancelPendingHistoryInsert(id: entryID) }
            }
        }

        return Task { _ = await copyTask.value }
    }

    private func finishPendingHistoryInsert(id: UUID, inserted: Bool = true) {
        let heldURL = pendingCloudURLs.finish(id: id)
        if inserted || heldURL != nil { loadEntries() }
    }

    private func cancelPendingHistoryInsert(id: UUID) {
        pendingCloudURLs.cancel(id: id)
    }

    // MARK: - Actions

    @discardableResult
    func deleteEntry(_ entry: HistoryEntry) -> Task<Void, Never>? {
        deleteEntries([entry.id])
    }

    @discardableResult
    func deleteEntries(_ ids: Set<UUID>) -> Task<Void, Never>? {
        guard let store, !ids.isEmpty else { return nil }

        loadTask?.cancel()
        loadGeneration &+= 1
        cancelInFlightThumbnailLoads(for: ids)
        let dragCleanup = detachDragFileCacheState(for: ids)
        let dragFileStore = self.dragFileStore
        let targetIDs = Array(ids)

        return Task { @MainActor [weak self] in
            let didDelete = await Task.detached(priority: .userInitiated) { () -> Bool in
                let fm = FileManager.default
                for fileURL in dragCleanup.managedURLs {
                    try? fm.removeItem(at: fileURL)
                }
                for id in dragCleanup.ids {
                    try? dragFileStore.removeFile(for: id)
                }
                do {
                    let directories = try store.deleteEntries(ids: targetIDs)
                    for entryDir in directories {
                        try? fm.removeItem(at: entryDir)
                    }
                    return true
                } catch {
                    print("Failed to delete history entries: \(error)")
                    return false
                }
            }.value

            guard didDelete, let self else { return }
            await self.reloadEntries()
        }
    }

    @discardableResult
    func clearAll() -> Task<Void, Never>? {
        guard let store else { return nil }

        loadTask?.cancel()
        loadGeneration &+= 1
        let dragCleanup = detachAllDragFileCacheState()
        let dragFileStore = self.dragFileStore
        cancelAllInFlightThumbnailLoads()
        thumbnailCache.removeAllObjects()

        return Task { @MainActor [weak self] in
            let didClear = await Task.detached(priority: .userInitiated) { () -> Bool in
                let fm = FileManager.default
                for fileURL in dragCleanup.managedURLs {
                    try? fm.removeItem(at: fileURL)
                }
                for id in dragCleanup.ids {
                    try? dragFileStore.removeFile(for: id)
                }
                do {
                    try HistoryCleanup.clearAll(store: store)
                    return true
                } catch {
                    print("Failed to clear history: \(error)")
                    return false
                }
            }.value

            guard didClear, let self else { return }
            await self.reloadEntries()
        }
    }

    private func entryFullImageURL(for entry: HistoryEntry) -> URL? {
        guard let store else { return nil }
        return store.entriesDirectory
            .appendingPathComponent(entry.id.uuidString, isDirectory: true)
            .appendingPathComponent(entry.fullImageFileName)
    }

    private func entryThumbnailURL(for entry: HistoryEntry) -> URL? {
        guard let store else { return nil }
        return store.entriesDirectory
            .appendingPathComponent(entry.id.uuidString, isDirectory: true)
            .appendingPathComponent(entry.thumbnailFileName)
    }

    func fullImageURL(for entry: HistoryEntry) -> URL? {
        guard let url = entryFullImageURL(for: entry) else { return nil }
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    func thumbnailURL(for entry: HistoryEntry) -> URL? {
        guard let url = entryThumbnailURL(for: entry) else { return nil }
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    private func thumbnailCacheKeyString(for entry: HistoryEntry) -> String {
        "\(entry.id.uuidString):\(entry.fileSize):\(entry.imageWidth)x\(entry.imageHeight)"
    }

    private func thumbnailCacheKey(for entry: HistoryEntry) -> NSString {
        thumbnailCacheKeyString(for: entry) as NSString
    }

    func cachedThumbnail(for entry: HistoryEntry) -> NSImage? {
        thumbnailCache.object(forKey: thumbnailCacheKey(for: entry))
    }

    func loadThumbnail(for entry: HistoryEntry) async -> NSImage? {
        let keyString = thumbnailCacheKeyString(for: entry)
        let cacheKey = keyString as NSString
        if let cached = thumbnailCache.object(forKey: cacheKey) {
            return cached
        }
        guard !Task.isCancelled else { return nil }
        guard let url = entryThumbnailURL(for: entry) else { return nil }

        let load = inFlightThumbnailLoad(forKey: keyString, entryID: entry.id, url: url)
        let waiterID = UUID()
        load.registerWaiter(waiterID)

        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if Task.isCancelled {
                    self.cancelThumbnailWaiter(waiterID, forKey: keyString, load: load)
                    continuation.resume(returning: nil)
                    return
                }
                load.attachContinuation(continuation, for: waiterID)
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                if let self {
                    self.cancelThumbnailWaiter(waiterID, forKey: keyString, load: load)
                } else if load.cancelWaiter(waiterID) {
                    load.workerTask.cancel()
                }
            }
        }
    }

    private func inFlightThumbnailLoad(forKey key: String, entryID: UUID, url: URL) -> InFlightThumbnailLoad {
        if let existing = inFlightThumbnailLoads[key] {
            return existing
        }
        let decoder = thumbnailDecoder
        let workerTask = Task.detached(priority: .utility) { () -> CGImage? in
            guard !Task.isCancelled else { return nil }
            return await decoder(url)
        }
        let load = InFlightThumbnailLoad(entryID: entryID, workerTask: workerTask)
        inFlightThumbnailLoads[key] = load
        Task { @MainActor [weak self] in
            let cgImage = await workerTask.value
            if let self {
                self.finishThumbnailLoad(forKey: key, load: load, cgImage: cgImage)
            } else {
                load.finish(with: nil)
            }
        }
        return load
    }

    private func finishThumbnailLoad(forKey key: String, load: InFlightThumbnailLoad, cgImage: CGImage?) {
        guard !load.isFinished else { return }
        let isCurrent = inFlightThumbnailLoads[key] === load
        if isCurrent {
            inFlightThumbnailLoads.removeValue(forKey: key)
        }
        guard isCurrent, !load.workerTask.isCancelled, let cgImage else {
            load.finish(with: nil)
            return
        }
        let nsImage = NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height))
        let cost = cgImage.bytesPerRow * cgImage.height
        thumbnailCache.setObject(nsImage, forKey: key as NSString, cost: cost)
        load.finish(with: nsImage)
    }

    private func cancelThumbnailWaiter(_ waiterID: UUID, forKey key: String, load: InFlightThumbnailLoad) {
        if load.cancelWaiter(waiterID) {
            if inFlightThumbnailLoads[key] === load {
                inFlightThumbnailLoads.removeValue(forKey: key)
            }
            load.workerTask.cancel()
        }
    }

    private func cancelInFlightThumbnailLoads(for entryIDs: Set<UUID>) {
        let matchingKeys = inFlightThumbnailLoads.compactMap { key, load in
            entryIDs.contains(load.entryID) ? key : nil
        }
        for key in matchingKeys {
            if let load = inFlightThumbnailLoads.removeValue(forKey: key) {
                load.workerTask.cancel()
                load.finish(with: nil)
            }
        }
    }

    private func cancelAllInFlightThumbnailLoads() {
        let loads = Array(inFlightThumbnailLoads.values)
        inFlightThumbnailLoads.removeAll()
        for load in loads {
            load.workerTask.cancel()
            load.finish(with: nil)
        }
    }

    private nonisolated static func decodeThumbnailImage(at url: URL) -> CGImage? {
        guard !Task.isCancelled else { return nil }
        let sourceOptions = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithURL(url as CFURL, sourceOptions) else { return nil }
        let decodeOptions: [CFString: Any] = [
            kCGImageSourceShouldCache: true,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        return CGImageSourceCreateImageAtIndex(source, 0, decodeOptions as CFDictionary)
    }

    func loadFullImage(for entry: HistoryEntry) -> CGImage? {
        guard let url = fullImageURL(for: entry) else { return nil }
        return ImageFileReader.image(at: url)
    }

    private func canUseDirectSourceForDrag(sourceURL: URL, output: ScreenshotOutputOptions) -> Bool {
        guard let sourceFormat = FileFormat(pathExtension: sourceURL.pathExtension) else { return false }
        return sourceFormat == output.format.fileFormat
    }

    func dragFileURL(for entry: HistoryEntry) -> URL? {
        guard isScreenshot(entry),
              let fullURL = fullImageURL(for: entry) else { return nil }

        let output = settings.screenshotOutputOptions
        if canUseDirectSourceForDrag(sourceURL: fullURL, output: output) {
            return fullURL
        }

        if let cachedURL = dragFileURLs[entry.id] {
            if dragFileOutputOptions[entry.id] == output,
               FileManager.default.isReadableFile(atPath: cachedURL.path) {
                return cachedURL
            }
            clearDragFileCache(for: entry.id)
        }

        guard let image = ImageFileReader.image(at: fullURL) else { return nil }

        do {
            let fileURL = try dragFileStore.fileURL(
                for: image,
                id: entry.id,
                output: output,
                date: entry.createdAt,
                sourceAppName: entry.sourceAppName,
                sourceWindowTitle: entry.sourceWindowTitle,
                template: settings.screenshotFilenameTemplate
            )
            dragFileURLs[entry.id] = fileURL
            dragFileOutputOptions[entry.id] = output
            return fileURL
        } catch {
            return nil
        }
    }

    func editEntry(_ entry: HistoryEntry) {
        if !isScreenshot(entry) {
            cancelPendingEditLoad()
            if let videoURL = fullImageURL(for: entry) {
                onEditRecording?(HistoryRecordingSource(entry: entry, videoURL: videoURL))
            }
            return
        }

        // Prevent duplicate concurrent loads for the same entry while decoding is already in flight.
        if editLoadTask != nil, activeEditEntryID == entry.id {
            return
        }

        guard let sourceURL = entryFullImageURL(for: entry) else { return }

        cancelPendingEditLoad()

        let screen = NSScreen.screens.first { NSMouseInRect(NSEvent.mouseLocation, $0.frame, false) }
            ?? NSScreen.main
        let token = UUID()
        activeEditLoadToken = token
        activeEditEntryID = entry.id

        editLoadTask = Task { @MainActor [weak self] in
            let workerTask = Task.detached(priority: .userInitiated) { () -> CGImage? in
                guard !Task.isCancelled else { return nil }
                return ImageFileReader.image(at: sourceURL)
            }
            let image = await withTaskCancellationHandler {
                await workerTask.value
            } onCancel: {
                workerTask.cancel()
            }

            guard let self, !Task.isCancelled, self.activeEditLoadToken == token else { return }
            self.activeEditLoadToken = nil
            self.activeEditEntryID = nil
            self.editLoadTask = nil

            guard let image else { return }
            self.presentAnnotationEditor(for: entry, image: image, anchorScreen: screen)
        }
    }

    private func cancelPendingEditLoad() {
        editLoadTask?.cancel()
        editLoadTask = nil
        activeEditLoadToken = nil
        activeEditEntryID = nil
    }

    private func presentAnnotationEditor(
        for entry: HistoryEntry,
        image: CGImage,
        anchorScreen: NSScreen?
    ) {
        annotationWindow?.close()
        annotationWindow = nil
        let window = AnnotationEditorWindow(
            image: image,
            anchorScreen: anchorScreen,
            sourceAppName: entry.sourceAppName,
            sourceWindowTitle: entry.sourceWindowTitle,
            captureDate: entry.createdAt,
            screenshotOutput: settings.screenshotOutputOptions,
            screenshotFilenameTemplate: settings.screenshotFilenameTemplate,
            onSave: { [weak self] rendered in
                self?.replaceImage(for: entry, with: rendered)
                self?.annotationWindow = nil
                return true
            },
            onCopy: { [weak self] rendered in
                self?.copyScreenshotToClipboardAsync(rendered)
                self?.annotationWindow = nil
            },
            onPin: { [weak self] rendered, frame in
                self?.pinImage(
                    rendered,
                    anchor: frame,
                    sourceAppName: entry.sourceAppName,
                    sourceWindowTitle: entry.sourceWindowTitle,
                    date: entry.createdAt
                )
                self?.annotationWindow = nil
            },
            onClose: { [weak self] in
                self?.annotationWindow = nil
            }
        )
        annotationWindow = window
        window.show()
    }

    private func replaceImage(for entry: HistoryEntry, with image: CGImage) {
        guard isScreenshot(entry),
              let store,
              let fullURL = fullImageURL(for: entry),
              let thumbnailURL = thumbnailURL(for: entry) else { return }

        Task.detached(priority: .utility) {
            guard let pngData = ImageUtilities.pngData(from: image) else { return }
            do {
                try pngData.write(to: fullURL, options: [.atomic])
                if let thumbnailData = ThumbnailGenerator.generateThumbnail(from: image) {
                    try thumbnailData.write(to: thumbnailURL, options: [.atomic])
                }

                let updated = HistoryEntry(
                    id: entry.id,
                    createdAt: entry.createdAt,
                    captureMode: entry.captureMode,
                    imageWidth: image.width,
                    imageHeight: image.height,
                    sourceAppName: entry.sourceAppName,
                    sourceAppBundleID: entry.sourceAppBundleID,
                    sourceWindowTitle: entry.sourceWindowTitle,
                    thumbnailFileName: entry.thumbnailFileName,
                    fullImageFileName: entry.fullImageFileName,
                    annotationFileName: entry.annotationFileName,
                    fileSize: Int64(pngData.count),
                    // The edited bitmap no longer matches any existing uploaded object.
                    cloudURL: nil
                )
                try store.update(updated)
                await MainActor.run {
                    self.clearDragFileCache(for: entry)
                    self.loadEntries()
                }
            } catch {
                return
            }
        }
    }

    private func isScreenshot(_ entry: HistoryEntry) -> Bool {
        switch entry.captureMode {
        case .area, .fullscreen, .window, .pdfPage:
            return true
        case .recording, .gif:
            return false
        }
    }

    private func detachDragFileCacheState(for ids: some Sequence<UUID>) -> DetachedDragCleanup {
        var removedIDs: [UUID] = []
        var managedURLs: [URL] = []
        let managedRoot = dragFileStore.directory.standardizedFileURL.path
        for id in ids {
            dragFileOutputOptions[id] = nil
            if let fileURL = dragFileURLs.removeValue(forKey: id),
               fileURL.standardizedFileURL.path.hasPrefix(managedRoot + "/") {
                managedURLs.append(fileURL)
            }
            removedIDs.append(id)
        }
        return DetachedDragCleanup(ids: removedIDs, managedURLs: managedURLs)
    }

    private func detachAllDragFileCacheState() -> DetachedDragCleanup {
        dragFileOutputOptions.removeAll()
        let managedRoot = dragFileStore.directory.standardizedFileURL.path
        var ids: [UUID] = []
        var managedURLs: [URL] = []
        ids.reserveCapacity(dragFileURLs.count)
        for (id, fileURL) in dragFileURLs {
            ids.append(id)
            if fileURL.standardizedFileURL.path.hasPrefix(managedRoot + "/") {
                managedURLs.append(fileURL)
            }
        }
        dragFileURLs.removeAll()
        return DetachedDragCleanup(ids: ids, managedURLs: managedURLs)
    }

    private func clearDragFileCache(for entry: HistoryEntry) {
        clearDragFileCache(for: entry.id)
    }

    private func clearDragFileCache(for id: UUID) {
        dragFileOutputOptions[id] = nil
        if let fileURL = dragFileURLs.removeValue(forKey: id) {
            removeManagedDragFileIfSafe(fileURL)
        }
        try? dragFileStore.removeFile(for: id)
    }

    private func removeManagedDragFileIfSafe(_ fileURL: URL) {
        let managedRoot = dragFileStore.directory.standardizedFileURL.path
        let targetPath = fileURL.standardizedFileURL.path
        guard targetPath.hasPrefix(managedRoot + "/") else { return }
        try? FileManager.default.removeItem(at: fileURL)
    }

    @discardableResult
    func copyScreenshotToClipboard(
        _ image: CGImage,
        preferredFileURL: URL? = nil,
        pasteboard: NSPasteboard = .general
    ) -> Bool {
        copyTask?.cancel()
        copyTask = nil
        activeCopyToken = nil

        return ScreenshotClipboard.copy(
            image,
            content: settings.screenshotClipboardContent,
            imageFormat: settings.screenshotClipboardFormat,
            pasteboard: pasteboard
        ) {
            if let preferredFileURL,
               FileManager.default.isReadableFile(atPath: preferredFileURL.path) {
                return preferredFileURL
            }
            let tempID = UUID()
            let fileURL = try self.dragFileStore.fileURL(
                for: image,
                id: tempID,
                output: self.settings.screenshotOutputOptions,
                template: self.settings.screenshotFilenameTemplate
            )
            self.dragFileStore.releaseCacheEntry(for: tempID)
            return fileURL
        }
    }

    @discardableResult
    func copyScreenshotToClipboardAsync(
        _ image: CGImage,
        preferredFileURL: URL? = nil,
        pasteboard: NSPasteboard = .general
    ) -> Task<Void, Never> {
        copyTask?.cancel()
        copyTask = nil

        let token = UUID()
        activeCopyToken = token
        let clipboardContent = settings.screenshotClipboardContent
        let imageFormat = settings.screenshotClipboardFormat
        let outputOptions = settings.screenshotOutputOptions
        let filenameTemplate = settings.screenshotFilenameTemplate
        let dragFileStore = self.dragFileStore
        let initialChangeCount = pasteboard.changeCount

        let task = Task { @MainActor [weak self] in
            let workerTask = Task.detached(priority: .userInitiated) { () -> PreparedHistoryClipboardPayload? in
                guard !Task.isCancelled else { return nil }
                switch clipboardContent {
                case .image:
                    guard let payload = ScreenshotClipboard.prepareImagePayload(
                        from: image,
                        format: imageFormat
                    ) else {
                        return nil
                    }
                    return .image(payload)

                case .filePath:
                    if let preferredFileURL,
                       preferredFileURL.isFileURL,
                       FileManager.default.isReadableFile(atPath: preferredFileURL.path) {
                        return .fileURL(preferredFileURL, temporaryDragFileID: nil)
                    }
                    let tempID = UUID()
                    guard let fileURL = try? dragFileStore.fileURL(
                        for: image,
                        id: tempID,
                        output: outputOptions,
                        template: filenameTemplate
                    ) else {
                        return nil
                    }
                    if Task.isCancelled {
                        try? dragFileStore.removeFile(for: tempID)
                        return nil
                    }
                    return .fileURL(fileURL, temporaryDragFileID: tempID)
                }
            }

            let prepared = await withTaskCancellationHandler {
                await workerTask.value
            } onCancel: {
                workerTask.cancel()
            }

            guard let self else {
                if case .fileURL(_, let tempID?) = prepared {
                    Task.detached(priority: .utility) {
                        try? dragFileStore.removeFile(for: tempID)
                    }
                }
                return
            }

            let isCurrent = !Task.isCancelled && self.activeCopyToken == token
            if isCurrent {
                self.activeCopyToken = nil
                self.copyTask = nil
            }

            guard isCurrent, pasteboard.changeCount == initialChangeCount, let prepared else {
                if case .fileURL(_, let tempID?) = prepared {
                    Task.detached(priority: .utility) {
                        try? dragFileStore.removeFile(for: tempID)
                    }
                }
                return
            }

            switch prepared {
            case .image(let payload):
                ScreenshotClipboard.writePreparedPayload(payload, to: pasteboard)
            case .fileURL(let fileURL, let tempID):
                ScreenshotClipboard.writeFilePath(fileURL, to: pasteboard)
                if let tempID {
                    dragFileStore.releaseCacheEntry(for: tempID)
                }
            }
        }

        copyTask = task
        return task
    }

    private func pinImage(
        _ image: CGImage,
        anchor: CGRect?,
        sourceAppName: String?,
        sourceWindowTitle: String?,
        date: Date
    ) {
        let controller = PinnedScreenshotController(
            image: image,
            anchorRect: anchor,
            onCopy: { [weak self] in
                self?.copyScreenshotToClipboardAsync(image)
            },
            onSave: { [weak self] in
                self?.saveImageToExportLocation(
                    image,
                    sourceAppName: sourceAppName,
                    sourceWindowTitle: sourceWindowTitle,
                    date: date
                )
            },
            onDidClose: { [weak self] controllerID in
                self?.pinnedControllers.removeAll { $0.id == controllerID }
            }
        )
        pinnedControllers.append(controller)
        controller.show()
    }

    @discardableResult
    func saveImageToExportLocation(
        _ image: CGImage,
        sourceAppName: String?,
        sourceWindowTitle: String?,
        date: Date
    ) -> Task<URL?, Never> {
        let output = settings.screenshotOutputOptions
        let directory = settings.screenshotMonthlyFolders
            ? FileNaming.monthlyDirectory(in: settings.exportLocation)
            : settings.exportLocation
        let url = FileNaming.generateFileURL(
            in: directory,
            type: .screenshot,
            format: output.format.fileFormat,
            date: date,
            sourceAppName: sourceAppName,
            sourceWindowTitle: sourceWindowTitle,
            template: settings.screenshotFilenameTemplate
        )

        return Task { @MainActor in
            let result = await Task.detached(priority: .userInitiated) { () -> Result<URL, Error> in
                guard let data = ImageEncoders.default.encode(
                    image,
                    format: output.format,
                    quality: output.quality
                ) else {
                    return .failure(HistorySaveError.imageEncodingFailed)
                }
                do {
                    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                    try data.write(to: url, options: [.atomic])
                    return .success(url)
                } catch {
                    return .failure(error)
                }
            }.value

            switch result {
            case .success(let savedURL):
                return savedURL
            case .failure(let error):
                print("Failed to save pinned image to export location: \(error)")
                return nil
            }
        }
    }

    @discardableResult
    func copyToClipboard(
        _ entry: HistoryEntry,
        pasteboard: NSPasteboard = .general
    ) -> Task<Void, Never>? {
        copyTask?.cancel()
        copyTask = nil
        activeCopyToken = nil

        guard let sourceURL = entryFullImageURL(for: entry) else { return nil }

        switch entry.captureMode {
        case .recording, .gif:
            guard FileManager.default.fileExists(atPath: sourceURL.path) else { return nil }
            pasteboard.clearContents()
            pasteboard.writeObjects([sourceURL as NSURL])
            return nil

        case .area, .fullscreen, .window, .pdfPage:
            let clipboardContent = settings.screenshotClipboardContent
            let imageFormat = settings.screenshotClipboardFormat

            if clipboardContent == .filePath {
                ScreenshotClipboard.writeFilePath(sourceURL, to: pasteboard)
                return nil
            }

            let token = UUID()
            let initialChangeCount = pasteboard.changeCount
            activeCopyToken = token
            let task = Task { @MainActor [weak self] in
                let workerTask = Task.detached(priority: .userInitiated) { () -> PreparedClipboardPayload? in
                    guard !Task.isCancelled else { return nil }
                    return ScreenshotClipboard.prepareImagePayload(fromFileURL: sourceURL, format: imageFormat)
                }
                let payload = await withTaskCancellationHandler {
                    await workerTask.value
                } onCancel: {
                    workerTask.cancel()
                }

                guard let self, !Task.isCancelled, self.activeCopyToken == token else { return }
                self.activeCopyToken = nil
                self.copyTask = nil

                guard pasteboard.changeCount == initialChangeCount, let payload else { return }
                ScreenshotClipboard.writePreparedPayload(payload, to: pasteboard)
            }
            copyTask = task
            return task
        }
    }

    func saveToFile(_ entry: HistoryEntry) {
        guard let sourceURL = fullImageURL(for: entry) else { return }
        let fileFormat = preferredFileFormat(for: entry, sourceURL: sourceURL)
        let captureType = preferredCaptureType(for: entry)
        let sourceAppName: String? = switch captureType {
        case .screenshot:
            entry.sourceAppName
        case .recording:
            nil
        }
        let sourceWindowTitle: String? = switch captureType {
        case .screenshot:
            entry.sourceWindowTitle
        case .recording:
            nil
        }
        let filenameTemplate: String? = switch captureType {
        case .screenshot:
            settings.screenshotFilenameTemplate
        case .recording:
            nil
        }

        let panel = NSSavePanel()
        panel.nameFieldStringValue = FileNaming.generateFileName(
            for: captureType,
            format: fileFormat,
            date: entry.createdAt,
            sourceAppName: sourceAppName,
            sourceWindowTitle: sourceWindowTitle,
            template: filenameTemplate
        )
        panel.allowedContentTypes = [fileFormat.contentType]
        panel.canCreateDirectories = true

        savePanelPresentation.present(panel) { destURL in
            guard let destURL else { return }
            let exportQuality = self.settings.exportQuality
            Task.detached(priority: .utility) {
                do {
                    try await Self.writeHistoryEntry(
                        from: sourceURL,
                        to: destURL,
                        as: fileFormat,
                        exportQuality: exportQuality
                    )
                } catch {
                    print("Failed to save history entry to file: \(error)")
                }
            }
        }
    }

    /// Combines the screenshots among `entries` into one PDF, one capture per page.
    /// By default sorts oldest-first (for chronological history groups); pass `preserveOrder: true`
    /// for ordered PDF collections.
    func exportAsPDF(
        _ entries: [HistoryEntry],
        preserveOrder: Bool = false,
        defaultFileName: String? = nil
    ) {
        let filtered = entries.filter { preferredCaptureType(for: $0) == .screenshot }
        let screenshots = preserveOrder ? filtered : filtered.sorted { $0.createdAt < $1.createdAt }
        let imageURLs = screenshots.compactMap { fullImageURL(for: $0) }
        guard let first = screenshots.first, !imageURLs.isEmpty else { return }

        let panel = NSSavePanel()
        if let defaultFileName, !defaultFileName.isEmpty {
            panel.nameFieldStringValue = defaultFileName.lowercased().hasSuffix(".pdf")
                ? defaultFileName
                : "\(defaultFileName).pdf"
        } else {
            panel.nameFieldStringValue = "Capso \(first.createdAt.formatted(Date.ISO8601FormatStyle(timeZone: .current).year().month().day())).pdf"
        }
        panel.allowedContentTypes = [.pdf]
        panel.canCreateDirectories = true
        savePanelPresentation.present(panel) { destURL in
            guard let destURL else { return }
            Task.detached(priority: .utility) {
                if !Self.writePDF(pages: imageURLs, to: destURL) {
                    print("Failed to export history as PDF")
                }
            }
        }
    }

    func exportCollectionAsPDF(_ collection: HistoryCollection) {
        guard let store,
              let entries = try? store.fetchCollectionEntries(collectionID: collection.id),
              !entries.isEmpty else { return }
        exportAsPDF(entries, preserveOrder: true, defaultFileName: collection.title)
    }

    /// Writes `collection`'s ordered pages directly to `destinationURL`. Used by export and tests.
    @discardableResult
    func writeCollectionPDF(_ collectionID: UUID, to destinationURL: URL) -> Bool {
        guard let store,
              let entries = try? store.fetchCollectionEntries(collectionID: collectionID) else {
            return false
        }
        let urls = entries.compactMap { fullImageURL(for: $0) }
        return Self.writePDF(pages: urls, to: destinationURL)
    }

    /// Streams each image directly into a PDF `CGContext` one page at a time (`O(1)` memory)
    /// instead of buffering all decoded full-res `NSImage`s in a `PDFDocument`.
    nonisolated static func writePDF(pages imageURLs: [URL], to destinationURL: URL) -> Bool {
        var pdfContext: CGContext?
        var pageCount = 0

        for url in imageURLs {
            autoreleasepool {
                guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
                      let cgImage = CGImageSourceCreateImageAtIndex(source, 0, nil),
                      cgImage.width > 0,
                      cgImage.height > 0 else {
                    return
                }

                var pageBox = CGRect(x: 0, y: 0, width: cgImage.width, height: cgImage.height)
                if pdfContext == nil {
                    pdfContext = CGContext(destinationURL as CFURL, mediaBox: &pageBox, nil)
                }
                guard let ctx = pdfContext else { return }

                let boxData = withUnsafeBytes(of: &pageBox) { Data($0) } as CFData
                let pageInfo = [kCGPDFContextMediaBox: boxData] as CFDictionary
                ctx.beginPDFPage(pageInfo)
                ctx.draw(cgImage, in: pageBox)
                ctx.endPDFPage()
                pageCount += 1
            }
        }

        guard let pdfContext, pageCount > 0 else { return false }
        pdfContext.closePDF()
        return true
    }

    func showInFinder(_ entry: HistoryEntry) {
        guard let url = fullImageURL(for: entry) else { return }
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    private func preferredCaptureType(for entry: HistoryEntry) -> CaptureType {
        switch entry.captureMode {
        case .recording, .gif:
            return .recording
        case .area, .fullscreen, .window, .pdfPage:
            return .screenshot
        }
    }

    private func preferredFileFormat(for entry: HistoryEntry, sourceURL: URL) -> FileFormat {
        switch entry.captureMode {
        case .gif:
            return .gif
        case .recording:
            return .mp4
        case .area, .fullscreen, .window, .pdfPage:
            return FileFormat(pathExtension: sourceURL.pathExtension) ?? .png
        }
    }

    private static func writeHistoryEntry(
        from sourceURL: URL,
        to destinationURL: URL,
        as fileFormat: FileFormat,
        exportQuality: ExportQuality
    ) async throws {
        switch fileFormat {
        case .gif:
            if FileFormat(pathExtension: sourceURL.pathExtension) == .gif {
                try copyItemReplacingExisting(from: sourceURL, to: destinationURL)
            } else {
                try await exportVideo(from: sourceURL, to: destinationURL, format: .gif, exportQuality: exportQuality)
            }
        case .mp4:
            if FileFormat(pathExtension: sourceURL.pathExtension) == .mp4 {
                try copyItemReplacingExisting(from: sourceURL, to: destinationURL)
            } else {
                try await exportVideo(from: sourceURL, to: destinationURL, format: .mp4, exportQuality: exportQuality)
            }
        case .png, .jpeg, .heic, .mov:
            try copyItemReplacingExisting(from: sourceURL, to: destinationURL)
        }
    }

    private static func exportVideo(
        from sourceURL: URL,
        to destinationURL: URL,
        format: ExportFormat,
        exportQuality: ExportQuality
    ) async throws {
        try removeExistingItemIfNeeded(at: destinationURL)
        _ = try await VideoExporter.export(
            source: sourceURL,
            options: ExportOptions(
                format: format,
                quality: exportQuality,
                destination: destinationURL
            )
        )
    }

    private static func copyItemReplacingExisting(from sourceURL: URL, to destinationURL: URL) throws {
        try removeExistingItemIfNeeded(at: destinationURL)
        try FileManager.default.copyItem(at: sourceURL, to: destinationURL)
    }

    private static func removeExistingItemIfNeeded(at url: URL) throws {
        let fileManager = FileManager.default
        if fileManager.fileExists(atPath: url.path) {
            try fileManager.removeItem(at: url)
        }
    }

    @discardableResult
    func runCleanup() -> Task<Int, Never>? {
        guard let store else { return nil }
        let retention = HistoryRetention(rawValue: settings.historyRetention) ?? .oneMonth
        guard retention.days != nil else { return nil }

        return Task { @MainActor [weak self] in
            let removed = await Task.detached(priority: .utility) { () -> Int in
                do {
                    return try HistoryCleanup.enforce(store: store, retention: retention)
                } catch {
                    print("History cleanup failed: \(error)")
                    return 0
                }
            }.value

            guard removed > 0 else { return 0 }
            print("History cleanup: removed \(removed) expired entries")
            if let self {
                await self.reloadEntries()
            }
            return removed
        }
    }

    func entryCount(for filter: HistoryFilter) -> Int {
        filterCounts[filter] ?? 0
    }
}

/// How a recording was made, kept next to it in history so it can be edited again later.
struct HistoryRecordingInfo: Codable, Equatable {
    var showsCursor: Bool
    var recordingAreaWidth: Double
    var recordingAreaHeight: Double
}

/// A recording in history, with whatever the editor needs that was saved alongside it.
struct HistoryRecordingSource {
    static let cursorFileName = "cursor.json"
    static let infoFileName = "recording.json"

    let videoURL: URL
    let mode: HistoryCaptureMode
    let cursorTelemetryURL: URL?
    let info: HistoryRecordingInfo?

    init(entry: HistoryEntry, videoURL: URL) {
        let dir = videoURL.deletingLastPathComponent()
        let cursorURL = dir.appendingPathComponent(Self.cursorFileName)
        self.videoURL = videoURL
        self.mode = entry.captureMode
        self.cursorTelemetryURL = FileManager.default.fileExists(atPath: cursorURL.path) ? cursorURL : nil
        self.info = (try? Data(contentsOf: dir.appendingPathComponent(Self.infoFileName)))
            .flatMap { try? JSONDecoder().decode(HistoryRecordingInfo.self, from: $0) }
    }
}

