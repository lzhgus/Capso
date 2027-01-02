// App/Sources/History/HistoryCoordinator.swift
import AccountKit
import AppKit
import AVFoundation
import ImageIO
import UniformTypeIdentifiers
import Observation
import PDFKit
import CaptureKit
import EditorKit
import ExportKit
import HistoryKit
import struct RecordingKit.AgentRecordingSource
import struct RecordingKit.RecordingSave
import struct RecordingKit.InterruptedRecording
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

    private enum HistorySaveError: Error {
        case pngEncodingFailed
    }

    let settings: AppSettings
    private let store: HistoryStore?
    @ObservationIgnored private var timeline: [HistoryEntry] = []
    private(set) var allEntries: [HistoryEntry] = []
    private(set) var filtered = HistoryFiltering.Result()
    var entries: [HistoryEntry] { filtered.entries }
    @ObservationIgnored private var searchTask: Task<Void, Never>?
    private(set) var searchText = ""
    var filterState = HistoryFilterState() {
        didSet {
            guard oldValue != filterState else { return }
            if oldValue.search != filterState.search {
                searchTask?.cancel()
                searchText = filterState.search
            }
            applyFilters()
        }
    }
    private let now: () -> Date
    private let currentCalendar: () -> Calendar
    private var agentAccessEnabled: Bool
    private(set) var referenceDate: Date
    private(set) var calendar: Calendar
    let sidebar: HistorySidebarVisibility
    private(set) var showsGridFocusRing = false
    @ObservationIgnored var pendingGridTab = false
    @ObservationIgnored weak var browserWindow: NSWindow?
    var returnToCollectionID: UUID?
    private(set) var collections: [HistoryCollectionSummary] = []
    private(set) var activeCollectionID: UUID?
    private(set) var activeCollectionEntries: [HistoryEntry] = []
    private(set) var pdfImportProgress: PDFImportProgress?
    private(set) var pdfImportError: String?
    private(set) var totalSize: Int64 = 0
    private(set) var currentFilter: HistoryFilter = .all
    /// Cloud sharing coordinator — set by AppDelegate after creation.
    /// Non-nil only when cloud sharing is configured.
    var shareCoordinator: ShareCoordinator?
    /// Test seam. Production presents the panel on a later run-loop turn;
    /// tests record the request instead of calling `runModal`.
    @ObservationIgnored
    var savePanelPresentation = SavePanelPresentation.live
    let recordingExports = HistoryRecordingExports()
    @ObservationIgnored var transcriptPages: [UUID: TranscriptPage] = [:]

    func recordingEntry(_ id: UUID) -> HistoryEntry? {
        timeline.first { $0.id == id && $0.isRecording }
    }

    // A card can leave the grid and be recreated while its upload is queued.
    let uploads = UploadRegistry()
    /// A nil ID revokes every recording when history is cleared.
    @ObservationIgnored var onRecordingRevoked: ((UUID?, Bool) -> Void)?
    /// Opens a recording from history in the video editor.
    var onEditRecording: ((HistoryRecordingSource) -> Void)?
    var onReviewBlur: ((HistoryRecordingSource, BlurExportWarning) -> Void)?

    func reviewBlur(_ entry: HistoryEntry, warning: BlurExportWarning) {
        guard let url = fullImageURL(for: entry) else { return }
        onRecordingRevoked?(entry.id, false)
        onReviewBlur?(HistoryRecordingSource(entry: entry, videoURL: url), warning)
    }

    private var historyWindow: HistoryWindow?
    @ObservationIgnored private var editors: [UUID: AnnotationEditorWindow] = [:]
    @ObservationIgnored private var saves: [UUID: Task<Bool, Never>] = [:]
    @ObservationIgnored private var reopenAfterSave: UUID?
    // A hidden save or a restored draft must survive switching entries.
    @ObservationIgnored private var regularEditorID: UUID?
    @ObservationIgnored var presentEditor: (AnnotationEditorWindow) -> Void = { $0.show() }
    @ObservationIgnored var reportSaveFailure: (AnnotationEditorWindow) -> Void = {
        EditedImageUpload.showFailure(String(localized: "Failed to save screenshot"), editor: $0)
    }
    private var pinnedControllers: [PinnedScreenshotController] = []
    private let dragFileStore = QuickAccessDragFileStore()
    private let networkPolicy: NetworkPolicy
    private var dragFileURLs: [UUID: URL] = [:]
    private var dragPreparationTasks: [UUID: Task<Void, Never>] = [:]
    private var pendingCloudURLs = PendingHistoryCloudURLTracker()
    private var pdfImportTask: Task<Void, Never>?
    /// How often each entry's image was replaced. A link belongs to the revision that was uploaded.
    private var imageRevisions: [UUID: Int] = [:]
    /// Quick Access can open while the background encoder is still running.
    private struct PendingCapture {
        var edit: HistoryEdit?
    }
    @ObservationIgnored private var pendingCaptures: [UUID: PendingCapture] = [:]
    /// Inserts with agent access, edits and replacements commit in request order.
    private var imageReplacement: Task<Bool, Never>?

    init(
        settings: AppSettings, store: HistoryStore? = nil, networkPolicy: NetworkPolicy = .process,
        now: @escaping () -> Date = { Date() }, calendar: @escaping () -> Calendar = { .current },
        sidebarDefaults: UserDefaults = .standard
    ) {
        self.now = now
        self.currentCalendar = calendar
        self.agentAccessEnabled = settings.aiAgentsEnabled
        self.referenceDate = now()
        self.calendar = calendar()
        self.sidebar = HistorySidebarVisibility(defaults: sidebarDefaults)
        self.settings = settings
        self.networkPolicy = networkPolicy
        self.store = store ?? (try? HistoryStore())
        for name in [Notification.Name.NSCalendarDayChanged, .NSSystemTimeZoneDidChange,
                     NSLocale.currentLocaleDidChangeNotification, .NSSystemClockDidChange] {
            NotificationCenter.default.addObserver(self, selector: #selector(clockChanged), name: name, object: nil)
        }
    }

    var activeCollection: HistoryCollectionSummary? {
        guard let activeCollectionID else { return nil }
        return collections.first { $0.id == activeCollectionID }
    }

    // MARK: - Window

    func gridFocusChanged(isFocused: Bool, hasSelection: Bool) {
        showsGridFocusRing = isFocused && !hasSelection && pendingGridTab
        // A delayed focus loss can arrive after the next Tab keyDown.
        if isFocused { pendingGridTab = false }
    }

    func resetGridFocusRing() {
        pendingGridTab = false
        showsGridFocusRing = false
    }

    func prepareToShowHistory() {
        guard browserWindow?.isVisible != true, browserWindow?.isMiniaturized != true else { return }
        clearFilters()
        sidebar.overlay = false
        if historyWindow != nil { loadEntries() }
    }

    func showWindow() {
        prepareToShowHistory()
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
            prepareToShowHistory()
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

    func loadEntries() {
        guard let store else { return }
        persistHeldCloudURLs(using: store)
        do {
            timeline = try store.fetchAll()
            collections = try store.fetchCollectionSummaries()
            refreshCategory()
            if let activeCollectionID {
                if collections.contains(where: { $0.id == activeCollectionID }) {
                    activeCollectionEntries = try store.fetchCollectionEntries(collectionID: activeCollectionID)
                } else {
                    self.activeCollectionID = nil
                    activeCollectionEntries = []
                }
            } else {
                activeCollectionEntries = []
            }
            totalSize = try store.totalFileSize()
        } catch {
            print("Failed to load history: \(error)")
        }
    }

    func updateSearch(_ text: String) {
        searchTask?.cancel()
        searchText = text
        guard !text.isEmpty else {
            filterState.search = ""
            return
        }
        searchTask = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(150)) } catch { return }
            self?.filterState.search = text
        }
    }

    func clearFilters() {
        searchTask?.cancel()
        searchText = ""
        filterState = HistoryFilterState()
    }

    /// Return focus to the grid only when Escape was pressed in an empty field.
    func escapeSearch() -> Bool {
        guard !searchText.isEmpty else { return true }
        updateSearch("")
        return false
    }

    func setFilter(_ filter: HistoryFilter) {
        currentFilter = filter
        sidebar.overlay = false
        refreshCategory()
    }

    private func refreshCategory() {
        switch currentFilter {
        case .all: allEntries = timeline
        case .screenshots: allEntries = timeline.filter(isScreenshot)
        case .recordings: allEntries = timeline.filter(\.isRecording)
        case .collections: allEntries = []
        }
        applyFilters()
    }

    @objc private nonisolated func clockChanged() {
        if Thread.isMainThread {
            MainActor.assumeIsolated { applyFilters() }
        } else {
            Task { @MainActor in self.applyFilters() }
        }
    }

    private func applyFilters() {
        refreshAgentAccess()
        referenceDate = now()
        calendar = currentCalendar()
        filtered = HistoryFiltering.apply(
            timeline, state: filterState, calendar: calendar, now: referenceDate,
            category: currentFilter, collectionCount: collections.count
        )
    }

    var sidebarEnabled: Bool { currentFilter != .collections }

    var showsCollectionsSection: Bool {
        currentFilter == .collections || (currentFilter == .all && !filterState.isActive && !collections.isEmpty)
    }

    var showsNoMatches: Bool {
        currentFilter != .collections && filterState.isActive && entries.isEmpty
            && (!timeline.isEmpty || !collections.isEmpty)
    }

    func refreshAgentAccess() {
        if settings.aiAgentsEnabled != agentAccessEnabled {
            agentAccessEnabled = settings.aiAgentsEnabled
        }
    }

    var showsAnnotationFilters: Bool {
        agentAccessEnabled || filtered.hasAnnotationHistory
    }

    var showsAnnotationNote: Bool {
        currentFilter != .collections && filterState.requiresAnnotationHistory
    }

    func visibleSelection(_ ids: Set<UUID>) -> [HistoryEntry] {
        entries.filter { ids.contains($0.id) }
    }

    /// Returns all regular screenshots in history (used by the "Add Screenshots to Deck" picker).
    func availableScreenshots() -> [HistoryEntry] {
        guard let store else { return [] }
        return (try? store.fetchAll(filter: .screenshots)) ?? []
    }

    // MARK: - PDF Collections

    func openCollection(_ id: UUID) {
        returnToCollectionID = id
        activeCollectionID = id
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
            removeEntryDirectories(for: orphanedPages, in: store)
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
        let screenshotIDs = entries.filter { isScreenshot($0) }.map(\.id)
        guard !screenshotIDs.isEmpty else { return }
        do {
            try store.addEntries(screenshotIDs, toCollection: collectionID, insertAt: index)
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
            let orphanedPages = try store.removeEntries(entries.map(\.id), fromCollection: collectionID)
            removeEntryDirectories(for: orphanedPages, in: store)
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

    func addImageFiles(_ urls: [URL], toCollection collectionID: UUID, insertAt index: Int? = nil) {
        let supported = urls.filter { ImageFileReader.isSupported($0) }
        guard !supported.isEmpty else { return }
        var currentIndex = index
        for url in supported {
            guard let cgImage = ImageFileReader.image(at: url) else { continue }
            let title = url.deletingPathExtension().lastPathComponent
            addImage(cgImage, displayName: title, toCollection: collectionID, insertAt: currentIndex)
            if let idx = currentIndex {
                currentIndex = idx + 1
            }
        }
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
                await MainActor.run { self.loadEntries() }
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

        pdfImportTask?.cancel()
        pdfImportError = nil
        pdfImportTask = Task { @MainActor [weak self] in
            guard let self else { return }
            var currentInsertIndex = index
            var lastCreatedCollectionID: UUID?
            for url in pdfURLs {
                if Task.isCancelled { break }
                if let collectionID = await self.importPDF(
                    from: url,
                    intoCollectionID: intoCollectionID,
                    insertAt: currentInsertIndex
                ) {
                    lastCreatedCollectionID = collectionID
                    if let idx = currentInsertIndex, let count = PDFDocument(url: url)?.pageCount {
                        currentInsertIndex = idx + count
                    }
                }
            }
            self.pdfImportProgress = nil
            self.pdfImportTask = nil
            if let lastCreatedCollectionID, intoCollectionID == nil {
                self.openCollection(lastCreatedCollectionID)
            }
        }
    }

    func cancelPDFImport() {
        pdfImportTask?.cancel()
        pdfImportTask = nil
        pdfImportProgress = nil
    }

    /// Imports every page of `url` into a new collection (or into `intoCollectionID` when provided).
    /// Returns the target collection ID on success.
    @discardableResult
    func importPDF(
        from url: URL,
        intoCollectionID: UUID? = nil,
        insertAt index: Int? = nil,
        password: String? = nil
    ) async -> UUID? {
        guard let store else { return nil }
        guard let document = PDFDocument(url: url) else {
            pdfImportError = String(localized: "Could not open PDF file \"\(url.lastPathComponent)\".")
            return nil
        }

        let resolvedPassword: String?
        if document.isLocked {
            if let password {
                resolvedPassword = password
            } else if let prompted = promptForPDFPassword(fileName: url.lastPathComponent) {
                resolvedPassword = prompted
            } else {
                return nil
            }
            guard let resolvedPassword, document.unlock(withPassword: resolvedPassword) else {
                pdfImportError = String(localized: "Incorrect password for \"\(url.lastPathComponent)\".")
                return nil
            }
        } else {
            resolvedPassword = nil
        }

        let pageCount = document.pageCount
        guard pageCount > 0 else {
            pdfImportError = String(localized: "PDF file \"\(url.lastPathComponent)\" has no pages.")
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
                pdfImportError = error.localizedDescription
                return nil
            }
        }

        let fileName = url.lastPathComponent
        pdfImportProgress = PDFImportProgress(fileName: fileName, completedPages: 0, totalPages: pageCount)
        loadEntries()

        let entriesDirectory = store.entriesDirectory
        var importedAnyPage = false

        for pageIndex in 0..<pageCount {
            if Task.isCancelled { break }
            let targetInsertIndex = index.map { $0 + pageIndex }
            let renderedSuccess: Bool = await Task.detached(priority: .userInitiated) {
                autoreleasepool {
                    guard let doc = PDFDocument(url: url) else { return false }
                    if doc.isLocked, let resolvedPassword {
                        guard doc.unlock(withPassword: resolvedPassword) else { return false }
                    }
                    guard let page = doc.page(at: pageIndex),
                          let image = Self.renderPDFPage(page),
                          let pngData = ImageUtilities.pngData(from: image) else {
                        return false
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
                        return true
                    } catch {
                        try? FileManager.default.removeItem(at: entryDir)
                        return false
                    }
                }
            }.value

            if renderedSuccess {
                importedAnyPage = true
            }
            pdfImportProgress = PDFImportProgress(
                fileName: fileName,
                completedPages: pageIndex + 1,
                totalPages: pageCount
            )
            if pageIndex == 0 || (pageIndex + 1) % 5 == 0 || pageIndex + 1 == pageCount {
                loadEntries()
            }
        }

        if !importedAnyPage, createdNewCollection {
            _ = try? store.deleteCollection(id: collectionID)
            loadEntries()
            return nil
        }

        loadEntries()
        return collectionID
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

    private func removeEntryDirectories(for entries: [HistoryEntry], in store: HistoryStore) {
        let fm = FileManager.default
        for entry in entries {
            let entryDir = store.entriesDirectory.appendingPathComponent(entry.id.uuidString, isDirectory: true)
            try? fm.removeItem(at: entryDir)
            clearDragFileCache(for: entry)
        }
    }

    // MARK: - Cloud URL

    /// Persist the cloud-share URL for a history entry after a successful upload.
    /// Can be called from any context (e.g. QuickAccess upload callback).
    /// `imageRevision` is the revision that was uploaded; 0 is the image as captured.
    /// The link is dropped if the image was replaced since.
    @discardableResult
    func setCloudURL(id: UUID, url: String, imageRevision: Int = 0, version: String? = nil,
                     allowPendingInsert: Bool = true) -> Bool {
        guard let store, imageRevisions[id, default: 0] == imageRevision else { return false }
        do {
            if try store.setCloudURL(id: id, url: url, version: version) {
                pendingCloudURLs.completePersistence(id: id)
                // Refresh in-memory list so the History UI reflects the change.
                loadEntries()
                return true
            }
        } catch {
            print("Failed to persist cloud URL")
        }
        // A fast upload can finish before the detached history insert.
        if allowPendingInsert { pendingCloudURLs.hold(url: url, for: id, version: version) }
        return false
    }

    func uploadIsObsolete(_ history: UploadHistory) -> Bool {
        guard let store, !pendingCloudURLs.contains(history.id),
              let exists = try? store.containsEntry(history.id) else { return false }
        return !exists || recordingVersionChanged(history)
    }

    private func recordingVersionChanged(_ history: UploadHistory) -> Bool {
        guard let version = history.version, let manifest = storedManifestURL(for: history.id) else { return false }
        return recordingExports.version(at: manifest) != version
    }

    @discardableResult
    func recoverUpload(_ result: UploadResult) async -> Bool {
        guard let item = result.history, let store else { return false }
        let link = result.link.absoluteString
        return await store.restoreCloudURLWhenReady(id: item.id, url: link, version: item.version) {
            !pendingCloudURLs.contains(item.id) && imageRevisions[item.id, default: 0] == 0
                && !recordingVersionChanged(item)
        } didRestore: {
            updateCachedLinks(where: { $0.id == item.id && ($0.cloudURL == nil || $0.cloudURL == link) },
                              url: link, version: item.version)
        }
    }

    func removeUploadedLink(_ link: URL) {
        let url = link.absoluteString
        for (id, held) in pendingCloudURLs.heldURLsForPersistence where held == url {
            pendingCloudURLs.completePersistence(id: id)
        }
        guard let store, (try? store.clearCloudURL(url)) != nil else { return }
        for page in transcriptPages.values where page.link == link { page.detach() }
        updateCachedLinks(where: { $0.cloudURL == url }, url: nil, version: nil)
    }

    private func updateCachedLinks(where matches: (HistoryEntry) -> Bool, url: String?, version: String?) {
        func update(_ rows: inout [HistoryEntry]) {
            for index in rows.indices where matches(rows[index]) {
                rows[index].cloudURL = url
                rows[index].cloudVersion = version
            }
        }
        update(&timeline)
        update(&activeCollectionEntries)
        refreshCategory()
    }

    func uploadHandle(for id: UUID, revision: Int = 0) -> UploadRegistry.Handle {
        .init(uploads, id: id, revision: revision)
    }

    private func imageUploadHandle(for entry: HistoryEntry) -> UploadRegistry.Handle {
        var handle = uploadHandle(for: entry.id, revision: imageRevisions[entry.id, default: 0])
        handle.editedImage = entry.sourceRevision != nil
        return handle
    }

    func recordingUploadHandle(for id: UUID, version: String) -> UploadRegistry.Handle {
        .init(uploads, id: id, recordingVersion: version)
    }

    func uploadActivity(for id: UUID) -> UploadActivity? {
        uploadHandle(for: id, revision: imageRevisions[id, default: 0]).activity ?? uploads.draftActivity(id)
    }

    func uploadActivity(for entry: HistoryEntry) -> UploadActivity? {
        guard entry.isRecording else { return uploadActivity(for: entry.id) }
        guard uploads[entry.id] != nil, let url = storedManifestURL(for: entry.id) else { return nil }
        let version = recordingExports.version(at: url)
        return recordingUploadHandle(for: entry.id, version: version).activity
    }

    // An automatic transfer does not own a render slot. A manual raw upload
    // does, so its replacement waits for it to release that slot.
    func replaceableRecordingTransfer(_ entry: HistoryEntry) -> UploadActivity? {
        guard entry.isRecording, recordingExports.phases[entry.id] == .uploading,
              let original = recordingUploadHandle(for: entry.id, version: "raw").activity,
              recordingState(entry) != .untouched else { return nil }
        return original
    }

    func startUpload(
        _ entry: HistoryEntry, deleteOld: Bool = false, onFailure: @escaping (Error) -> Void
    ) {
        let previous = replaceableRecordingTransfer(entry)
        guard recordingExports.phases[entry.id] == nil || previous != nil else { return }
        let snapshot: HistoryRecordingExport?
        do {
            // Flush pending edits before matching an in-flight request. Render
            // these same bytes even if another save lands before the task runs.
            snapshot = entry.isRecording ? try recordingSnapshot(entry, action: .upload) : nil
        } catch {
            // An unreadable edit must not leave its original uploading instead.
            if let original = recordingUploadHandle(for: entry.id, version: "raw").activity {
                original.cancel()
                onFailure(RecordingDeliveryError.originalStopped(error.localizedDescription))
            } else {
                onFailure(error)
            }
            return
        }
        let handle = snapshot.map { recordingUploadHandle(for: entry.id, version: $0.version) }
            ?? imageUploadHandle(for: entry)
        handle.start { activity in
            do {
                _ = await previous?.task?.value
                try Task.checkCancellation()
                return try await self.uploadEntry(
                    entry, deletePrevious: deleteOld, snapshot: snapshot, progress: activity.report
                )
            } catch {
                if CaptureCoordinator.uploadFailureMessage(error) != nil { onFailure(error) }
                throw error
            }
        }
    }

    func uploadEntry(
        _ entry: HistoryEntry, deletePrevious: Bool = false,
        snapshot: HistoryRecordingExport? = nil,
        progress: @escaping @MainActor (UploadProgress) -> Void = { _ in }
    ) async throws -> URL {
        guard let coord = shareCoordinator else { throw ShareError.notConfigured }
        if entry.isRecording {
            let recording = try snapshot ?? recordingSnapshot(entry, action: .upload)
            var previous = entry
            // The card may predate a just-finished automatic upload. Respect an
            // explicit choice to keep a link that was already shown.
            if recording.version != "raw", previous.cloudURL == nil,
               let saved = timeline.first(where: { $0.id == entry.id }), saved.cloudVersion == "raw" {
                previous = saved
            }
            return try await uploadHistoryRecording(
                previous, snapshot: recording, using: coord,
                deletePrevious: deletePrevious || previous.cloudURL != entry.cloudURL, progress: progress
            )
        }
        guard let sourceURL = fullImageURL(for: entry) else {
            throw ShareError.unknown("Source file not found")
        }

        let imageRevision = imageRevisions[entry.id, default: 0]
        let prepared = try await prepareUpload(sourceURL: sourceURL, mode: entry.captureMode)
        defer { withExtendedLifetime(prepared) {} }

        var saved = false
        let link = try await coord.upload(file: prepared.url, contentType: prepared.contentType, progress: progress) { url in
            saved = self.setCloudURL(id: entry.id, url: url.absoluteString, imageRevision: imageRevision)
        }
        if saved && deletePrevious && UploadActivity.current?.publishedAfterCancel != true, let warning = await deletePreviousFile(entry, replacingWith: link, using: coord) {
            recordingExports.notify(entry.id, warning)
        }
        return link
    }

    /// Upload a just-completed recording without waiting for its asynchronous
    /// history insert. The pending-entry bridge above persists the URL once the
    /// row exists, while history-disabled users still get the share link.
    func uploadRecording(url: URL, mode: HistoryCaptureMode, entryID: UUID,
                         using captured: ShareCoordinator? = nil,
                         progress: @escaping @MainActor (UploadProgress) -> Void = { _ in },
                         waitForCopy: @MainActor () async -> Void = {}) async throws -> URL {
        guard let coord = captured ?? shareCoordinator else {
            throw ShareError.notConfigured
        }

        try checkBlurAnalysis(entryID)
        let prepared = try await prepareUpload(sourceURL: url, mode: mode)
        defer { withExtendedLifetime(prepared) {} }

        // Prepare both files in parallel, but let the automatic file copy
        // finish before the transfer can put its link on the clipboard.
        await waitForCopy()
        try checkBlurAnalysis(entryID)
        let link = try await coord.upload(file: prepared.url, contentType: prepared.contentType, progress: progress) { url in
            self.setCloudURL(id: entryID, url: url.absoluteString, version: "raw")
        }
        if mode == .recording, let cloud = coord.destination as? CloudDestination,
           UploadActivity.current?.publishedAfterCancel != true {
            let file = UploadActivity.current?.cloudFile
            recordingPublished(entryID, link: link, uploaded: nil, access: cloud.access,
                               owner: file?.owner, file: file?.id)
        }
        return link
    }

    func deletePreviousFile(_ entry: HistoryEntry, replacingWith link: URL, using sharing: ShareCoordinator) async -> String? {
        guard let old = entry.cloudURL.flatMap(URL.init(string:)), old != link else { return nil }
        let key = old.lastPathComponent
        do {
            if let cloud = sharing.destination as? CloudDestination {
                try await cloud.delete(links: [old])
                return nil
            }
            guard !key.isEmpty, sharing.destination.publicURL(for: key) == old else {
                throw ShareError.notConfigured
            }
            try await sharing.destination.delete(key: key)
            return nil
        } catch {
            return String(localized: "Couldn’t delete the previous cloud file.")
        }
    }

    private struct PreparedUpload {
        let url: URL
        let contentType: String
        let staging: UploadStaging?
    }

    private func prepareUpload(sourceURL: URL, mode: HistoryCaptureMode) async throws -> PreparedUpload {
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
                staging: nil
            )
        }

        let quality = settings.exportQuality
        let codec = settings.videoExportCodec
        let staging = try UploadStaging()
        let temporaryURL = staging.directory.appending(path: "export." + fileExtension)
        let export = Task.detached(priority: .userInitiated) {
            try await Self.exportVideo(
                from: sourceURL, to: temporaryURL, format: format, exportQuality: quality, codec: codec
            )
        }
        try await withTaskCancellationHandler {
            try await export.value
        } onCancel: { export.cancel() }
        return PreparedUpload(url: temporaryURL, contentType: contentType, staging: staging)
    }

    /// Delete only from the selected destination. A batch gets one notice,
    /// even when several files were shared through the other destination.
    func deleteEntries(_ entries: [HistoryEntry], alsoDeleteCloud: Bool,
                       notices: CloudUploadNotices = CloudAccess.shared.notices) async {
        let links = alsoDeleteCloud ? Set(entries.compactMap { $0.cloudURL.flatMap(URL.init(string:)) }) : []
        var missingCloud = false
        var failedCloud = false
        var skippedCloud = false
        var skippedOwn = false
        var failed = false
        if !links.isEmpty {
            let cloudLinks = links.filter(CloudDestination.isShareLink)
            let ownLinks = links.subtracting(cloudLinks)
            if let destination = shareCoordinator?.destination as? CloudDestination {
                skippedOwn = !ownLinks.isEmpty
                do { try await destination.delete(links: cloudLinks) { missingCloud = true } }
                catch { failedCloud = true }
            } else if let destination = shareCoordinator?.destination {
                skippedCloud = !cloudLinks.isEmpty
                for link in ownLinks {
                    guard !link.lastPathComponent.isEmpty else { failed = true; continue }
                    do { try await destination.delete(key: link.lastPathComponent) }
                    catch { failed = true }
                }
            } else {
                failed = true
            }
        }
        deleteLocalEntries(entries)
        var messages: [String] = []
        if skippedCloud {
            messages.append(String(localized: "Capso Cloud files are still public. Delete them in Manage Files."))
        }
        if skippedOwn {
            messages.append(String(localized: "Files in your own storage are still public. Delete them there."))
        }
        if missingCloud {
            messages.append(String(localized: "Some files weren’t found in this account. They may already be deleted or belong to another account."))
        }
        if failed || failedCloud {
            messages.append(String(localized: "Some files couldn’t be deleted and may still be public."))
        }
        guard !messages.isEmpty else { return }
        var actions: [CloudUploadNotices.Action] = []
        if skippedCloud || failedCloud {
            actions.append((String(localized: "Manage Files…"), { CloudUploadProblem.Action.files.open() }))
        }
        notices.present(messages.joined(separator: "\n"), actions: actions)
    }

    // MARK: - Save Capture to History

    /// Save a capture result to history.
    /// - Parameter entryID: A pre-generated UUID so the caller can reference
    ///   this entry before the async save completes (e.g. to wire the cloud URL).
    /// - Returns: The UUID used for the new entry.
    @discardableResult
    func saveCapture(
        result: CaptureResult, entryID: UUID = UUID(),
        snapshot: AnnotationSnapshot? = nil, eligible: Bool = true, parent: HistoryEdit? = nil,
        sequence: HistoryExportSequence? = nil
    ) -> UUID {
        _ = enqueueCapture(result: result, entryID: entryID, snapshot: snapshot, eligible: eligible,
                           parent: parent, sequence: sequence)
        return entryID
    }

    func saveAgentWindow(_ result: CaptureResult, agentName: String) async -> UUID? {
        let id = UUID()
        guard recordsAnnotations,
              let insert = enqueueCapture(result: result, entryID: id, agentName: agentName),
              await insert.value else { return nil }
        return id
    }

    private func enqueueCapture(
        result: CaptureResult, entryID: UUID, agentName: String? = nil,
        snapshot: AnnotationSnapshot? = nil, eligible: Bool = true, parent: HistoryEdit? = nil,
        sequence: HistoryExportSequence? = nil
    ) -> Task<Bool, Never>? {
        guard settings.historyEnabled, let store else { return nil }

        pendingCloudURLs.begin(id: entryID)
        let entryDir = store.entriesDirectory.appendingPathComponent(entryID.uuidString, isDirectory: true)
        let fm = FileManager.default

        let start = settings.agentHistoryStart
        let activation = start.flatMap { date in
            eligible && result.mode != .scrolling && result.timestamp >= date ? date : nil
        }
        let previous = start == nil ? nil : imageReplacement
        let canOpenEarly = start != nil && snapshot == nil
        if canOpenEarly { pendingCaptures[entryID] = PendingCapture() }
        let task = Task.detached(priority: .utility) { () -> Bool in
            do {
                try fm.createDirectory(at: entryDir, withIntermediateDirectories: true)

                // Save full image
                let fullImageName = "capture.png"
                let fullImageURL = entryDir.appendingPathComponent(fullImageName)
                // Record the capture's density so exports and drags keep it.
                guard let pngData = ImageUtilities.pngData(from: result.image, pixelScale: result.pixelScale) else {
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
                case .scrolling: .area
                }

                let appName = result.appName
                    ?? NSWorkspace.shared.frontmostApplication?.localizedName

                let entry = HistoryEntry(
                    id: entryID,
                    captureMode: mode,
                    imageWidth: result.image.width,
                    imageHeight: result.image.height,
                    sourceAppName: appName,
                    sourceAppBundleID: result.appBundleIdentifier
                        ?? NSWorkspace.shared.frontmostApplication?.bundleIdentifier,
                    sourceWindowTitle: result.windowName,
                    thumbnailFileName: thumbName,
                    fullImageFileName: fullImageName,
                    fileSize: Int64(pngData.count),
                    agentName: agentName,
                    agentHistoryStart: activation
                )

                _ = await previous?.value
                if start != nil, let snapshot {
                    try store.insert(entry, exporting: snapshot, parent: parent, sequence: sequence)
                } else if canOpenEarly {
                    let edit = await MainActor.run { self.pendingCaptures.removeValue(forKey: entryID)?.edit }
                    try store.insert(entry, editing: edit)
                } else {
                    try store.insert(entry)
                }

                await MainActor.run { self.finishPendingHistoryInsert(id: entryID) }
                return true
            } catch {
                _ = await previous?.value
                print("Failed to save capture to history: \(error)")
                await MainActor.run { self.cancelPendingHistoryInsert(id: entryID) }
                return false
            }
        }
        if start != nil { imageReplacement = task }
        return task
    }

    // MARK: - Save Recording to History

    @discardableResult
    func saveRecording(
        url: URL,
        mode: HistoryCaptureMode,
        entryID: UUID = UUID(),
        cursorTelemetryURL: URL? = nil,
        cameraVideoURL: URL? = nil,
        info: HistoryRecordingInfo? = nil,
        agentSource: AgentRecordingSource? = nil
    ) -> UUID {
        _ = enqueueRecording(url: url, mode: mode, entryID: entryID, cursorTelemetryURL: cursorTelemetryURL,
                             cameraVideoURL: cameraVideoURL, info: info, agentSource: agentSource)
        return entryID
    }

    func containsRecording(_ id: UUID) throws -> Bool {
        guard let store else { throw AgentReadError.storageFailure }
        return try store.containsEntry(id)
    }

    func saveAgentRecording(id: UUID, url: URL, cursor: URL?, info: HistoryRecordingInfo,
                            source: AgentRecordingSource) async -> URL? {
        await enqueueRecording(url: url, mode: .recording, entryID: id, cursorTelemetryURL: cursor,
                               cameraVideoURL: nil, info: info, agentSource: source)?.value
    }

    func needsRecordingInsert(_ recording: InterruptedRecording, defaults: UserDefaults) throws -> Bool {
        guard let store else { throw AgentReadError.storageFailure }
        return try recording.needsInsert(entries: store.entriesDirectory, defaults: defaults, contains: store.containsEntry)
    }

    func enqueueRecording(
        url: URL, mode: HistoryCaptureMode, entryID: UUID, cursorTelemetryURL: URL?, cameraVideoURL: URL?,
        info: HistoryRecordingInfo?, agentSource: AgentRecordingSource?, pendingSave: RecordingSave? = nil
    ) -> Task<URL?, Never>? {
        guard settings.historyEnabled, let store else { return nil }

        pendingCloudURLs.begin(id: entryID)
        let entryDir = store.entriesDirectory.appendingPathComponent(entryID.uuidString, isDirectory: true)
        let fm = FileManager.default

        return Task.detached(priority: .utility) {
            var created = false
            do {
                try fm.createDirectory(at: entryDir, withIntermediateDirectories: false)
                created = true
                try pendingSave?.beginCopy(in: entryDir)

                let fileName = url.lastPathComponent
                let destURL = entryDir.appendingPathComponent(fileName)
                try fm.copyItem(at: url, to: destURL)

                let fileSize = (try? fm.attributesOfItem(atPath: destURL.path)[.size] as? Int64) ?? 0
                if let cursorTelemetryURL {
                    let destination = entryDir.appendingPathComponent(HistoryRecordingSource.cursorFileName)
                    try fm.copyItem(at: cursorTelemetryURL, to: destination)
                }
                if let cameraVideoURL {
                    try fm.copyItem(at: cameraVideoURL, to: entryDir.appendingPathComponent(HistoryRecordingSource.cameraFileName))
                }
                if let info {
                    let destination = entryDir.appendingPathComponent(HistoryRecordingSource.infoFileName)
                    try JSONEncoder().encode(info).write(to: destination)
                }

                let thumbName = "thumbnail.jpg"
                let thumbURL = entryDir.appendingPathComponent(thumbName)
                let preview = await Self.recordingPreview(from: destURL)
                if let thumbImage = preview.frame,
                   let thumbData = ThumbnailGenerator.generateThumbnail(from: thumbImage) {
                    try thumbData.write(to: thumbURL)
                }

                let frontmost = agentSource == nil ? NSWorkspace.shared.frontmostApplication : nil
                let entry = HistoryEntry(
                    id: entryID,
                    captureMode: mode,
                    imageWidth: Int(exactly: preview.size.width.rounded()) ?? 0,
                    imageHeight: Int(exactly: preview.size.height.rounded()) ?? 0,
                    sourceAppName: agentSource?.appName ?? frontmost?.localizedName,
                    sourceAppBundleID: agentSource?.bundleID ?? frontmost?.bundleIdentifier,
                    sourceWindowTitle: agentSource?.windowTitle,
                    thumbnailFileName: thumbName,
                    fullImageFileName: fileName,
                    fileSize: fileSize,
                    agentName: agentSource?.agentName
                )

                if agentSource != nil {
                    let duration = try await AVURLAsset(url: destURL).load(.duration).seconds
                    guard duration.isFinite, duration > 0 else { throw RecordingDeliveryError.missing }
                    let area = info.map { CGSize(width: $0.recordingAreaWidth, height: $0.recordingAreaHeight) }
                    let manifest = try CapsoProjectManifest.agentRecording(
                        video: destURL, cursor: cursorTelemetryURL.map { _ in
                            entryDir.appendingPathComponent(HistoryRecordingSource.cursorFileName)
                        }, duration: duration, pixels: preview.size, area: area ?? preview.size
                    )
                    try CapsoProjectBundle.saveManifest(manifest, to: entryDir.appendingPathComponent(HistoryRecordingSource.projectFileName))
                    guard self.settings.historyEnabled else { throw CancellationError() }
                }
                try store.insert(entry)
                await MainActor.run { self.finishPendingHistoryInsert(id: entryID) }
                return destURL
            } catch {
                if agentSource != nil, created { try? fm.removeItem(at: entryDir) }
                await MainActor.run { self.cancelPendingHistoryInsert(id: entryID) }
                return nil
            }
        }
    }

    /// Where the editor keeps a recording's edits. `nil` when history is off.
    func projectManifestURL(for entryID: UUID) -> URL? {
        guard settings.historyEnabled else { return nil }
        return storedManifestURL(for: entryID)
    }

    func storedManifestURL(for entryID: UUID) -> URL? {
        guard let store else { return nil }
        return store.entriesDirectory
            .appendingPathComponent(entryID.uuidString, isDirectory: true)
            .appendingPathComponent(HistoryRecordingSource.projectFileName)
    }

    private func finishPendingHistoryInsert(id: UUID) {
        _ = pendingCloudURLs.finish(id: id)
        loadEntries()
    }

    private func cancelPendingHistoryInsert(id: UUID) {
        pendingCaptures[id] = nil
        pendingCloudURLs.cancel(id: id)
    }

    private func persistHeldCloudURLs(using store: HistoryStore) {
        for (id, cloudURL) in pendingCloudURLs.heldURLsForPersistence {
            do {
                if try store.setCloudURL(id: id, url: cloudURL, version: pendingCloudURLs.heldVersions[id]) {
                    pendingCloudURLs.completePersistence(id: id)
                }
            } catch {
                // Keep the URL in the tracker so a later load can retry.
                print("Failed to persist pending cloud URL")
            }
        }
    }

    private nonisolated static func recordingPreview(from url: URL) async -> (size: CGSize, frame: CGImage?) {
        let asset = AVURLAsset(url: url)
        // Both recording modes keep the source movie. Its thumbnail is scaled independently.
        var size = CGSize.zero
        if let track = try? await asset.loadTracks(withMediaType: .video).first,
           let (natural, transform) = try? await track.load(.naturalSize, .preferredTransform) {
            size = CGRect(origin: .zero, size: natural).applying(transform).standardized.size
        }
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 640, height: 640)
        let frame = try? await generator.image(at: .zero).image
        return (size, frame)
    }

    // MARK: - Actions

    func deleteEntry(_ entry: HistoryEntry) {
        deleteLocalEntries([entry])
    }

    private func deleteLocalEntries(_ entries: [HistoryEntry]) {
        guard let store, !entries.isEmpty else { return }
        do {
            for entry in entries {
                uploads.cancel(entry.id)
                recordingExports.cancel(entry.id)
            }
            try store.delete(ids: entries.map(\.id))
            for entry in entries {
                transcriptPages.removeValue(forKey: entry.id)?.detach()
                if entry.isRecording { onRecordingRevoked?(entry.id, true) }
                clearDragFileCache(for: entry)
            }
            loadEntries()
        } catch {
            print("Failed to delete history entry: \(error)")
        }
    }

    struct ClearSummary: Equatable {
        let screenshots: Int
        let recordings: Int
        let collections: Int
        let filtered: Bool
    }

    var clearSummary: ClearSummary {
        // The timeline excludes PDF pages and includes every category before filtering.
        let recordings = timeline.count(where: \.isRecording)
        return ClearSummary(screenshots: timeline.count - recordings, recordings: recordings,
                            collections: collections.count, filtered: currentFilter != .all || filterState.isActive)
    }

    func clearAll() {
        guard let store else { return }
        do {
            uploads.cancelAll()
            recordingExports.cancelAll()
            try HistoryCleanup.clearAll(store: store)
            for page in transcriptPages.values { page.detach() }
            transcriptPages.removeAll()
            onRecordingRevoked?(nil, true)
            clearDragFileCaches()
            loadEntries()
        } catch {
            print("Failed to clear history: \(error)")
        }
    }

    /// The density recorded in the entry's stored image, or 1 for entries
    /// saved before Capso wrote one.
    private func pixelScale(for entry: HistoryEntry) -> CGFloat {
        fullImageURL(for: entry).map(ImagePixelScale.ofImageFile(at:)) ?? 1
    }

    func fullImageURL(for entry: HistoryEntry) -> URL? {
        guard let store else { return nil }
        let url = store.entriesDirectory
            .appendingPathComponent(entry.id.uuidString, isDirectory: true)
            .appendingPathComponent(entry.fullImageFileName)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    func thumbnailURL(for entry: HistoryEntry) -> URL? {
        guard let store else { return nil }
        let url = store.entriesDirectory
            .appendingPathComponent(entry.id.uuidString, isDirectory: true)
            .appendingPathComponent(entry.thumbnailFileName)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    func loadFullImage(for entry: HistoryEntry) -> CGImage? {
        guard let url = fullImageURL(for: entry) else { return nil }
        return Self.loadCGImage(from: url)
    }

    func prepareDragFile(for entry: HistoryEntry) {
        guard isScreenshot(entry) else { return }
        if let cachedURL = dragFileURLs[entry.id] {
            if FileManager.default.isReadableFile(atPath: cachedURL.path) {
                return
            }
            dragFileURLs[entry.id] = nil
        }

        guard dragFileURLs[entry.id] == nil,
              dragPreparationTasks[entry.id] == nil,
              let fullURL = fullImageURL(for: entry) else { return }

        let id = entry.id
        let output = settings.screenshotOutputOptions
        let date = entry.createdAt
        let sourceAppName = entry.sourceAppName
        let sourceWindowTitle = entry.sourceWindowTitle
        let template = settings.screenshotFilenameTemplate

        dragPreparationTasks[id] = Task { [weak self] in
            let preparedURL = await Task.detached(priority: .utility) { () -> URL? in
                guard let image = Self.loadCGImage(from: fullURL) else { return nil }
                let store = QuickAccessDragFileStore()
                return try? store.fileURL(
                    for: image,
                    id: id,
                    output: output,
                    date: date,
                    sourceAppName: sourceAppName,
                    sourceWindowTitle: sourceWindowTitle,
                    template: template,
                    pixelScale: ImagePixelScale.ofImageFile(at: fullURL)
                )
            }.value
            let wasCancelled = Task.isCancelled

            await MainActor.run {
                guard let self else {
                    if let preparedURL {
                        try? FileManager.default.removeItem(at: preparedURL)
                    }
                    return
                }

                self.dragPreparationTasks[id] = nil
                guard let preparedURL else { return }
                if wasCancelled || self.dragFileURLs[id] != nil {
                    try? FileManager.default.removeItem(at: preparedURL)
                    return
                }
                self.dragFileURLs[id] = preparedURL
            }
        }
    }

    func dragFileURL(for entry: HistoryEntry) -> URL? {
        guard isScreenshot(entry) else { return nil }
        if let cachedURL = dragFileURLs[entry.id] {
            if FileManager.default.isReadableFile(atPath: cachedURL.path) {
                return cachedURL
            }
            dragFileURLs[entry.id] = nil
        }

        dragPreparationTasks[entry.id]?.cancel()
        dragPreparationTasks[entry.id] = nil

        guard let image = loadFullImage(for: entry) else { return nil }

        do {
            let fileURL = try dragFileStore.fileURL(
                for: image,
                id: entry.id,
                output: settings.screenshotOutputOptions,
                date: entry.createdAt,
                sourceAppName: entry.sourceAppName,
                sourceWindowTitle: entry.sourceWindowTitle,
                template: settings.screenshotFilenameTemplate,
                pixelScale: pixelScale(for: entry)
            )
            dragFileURLs[entry.id] = fileURL
            return fileURL
        } catch {
            return nil
        }
    }

    var recordsAnnotations: Bool {
        settings.aiAgentsEnabled && settings.historyEnabled && store != nil
    }

    private func enqueueEdit(
        onMissing: (@MainActor @Sendable () -> Void)? = nil,
        _ work: @escaping @Sendable (HistoryStore) throws -> Void
    ) {
        guard let store else { return }
        let previous = imageReplacement
        imageReplacement = Task.detached(priority: .utility) {
            _ = await previous?.value
            do {
                try work(store)
                return true
            } catch AgentReadError.notFound where onMissing != nil {
                await onMissing?()
                return true
            } catch {
                print("History edit failed: \(error)")
                return false
            }
        }
    }

    func beginAnnotationEdit(
        id: UUID, sourceRevision: UUID? = nil, onMissing: (@MainActor @Sendable () -> Void)? = nil
    ) -> HistoryEdit? {
        // A previously saved capture can become readable again when history is re-enabled.
        guard settings.aiAgentsEnabled, store != nil else { return nil }
        let edit = HistoryEdit(entryID: id, sourceRevision: sourceRevision)
        if pendingCaptures[id] != nil {
            pendingCaptures[id]?.edit = edit
        } else {
            enqueueEdit(onMissing: onMissing) { try $0.beginEditing(edit) }
        }
        return edit
    }

    /// Wait for the durable editing marker before accepting any user edits.
    func showEditor(_ window: AnnotationEditorWindow, editing edit: HistoryEdit?, fromHistory: Bool = false) {
        guard let edit, pendingCaptures[edit.entryID] == nil else { presentEditor(window); return }
        let pending = imageReplacement
        Task { [weak window] in
            let marked = await pending?.value == true
            guard let window, !fromHistory || editors[edit.entryID] === window else { return }
            guard marked else { window.close(); return }
            presentEditor(window)
        }
    }

    func closeUnchanged(_ edit: HistoryEdit?) {
        guard let edit else { return }
        enqueueEdit { try $0.closeUnchanged(edit) }
    }

    func recordExport(_ export: AnnotationExport, for edit: HistoryEdit?) {
        guard recordsAnnotations, let edit, let snapshot = export.snapshot else { return }
        enqueueEdit { store in
            try store.prepareExport(edit)
            try store.publish(snapshot, for: edit)
        }
    }

    func agentCapture(id: UUID) async throws(AgentReadError) -> AgentCapture {
        guard settings.historyEnabled, let store else { throw .historyDisabled }
        guard let start = settings.agentHistoryStart else { throw .disabled }
        let pending = imageReplacement
        let result = await Task.detached(priority: .utility) {
            _ = await pending?.value
            return Result { () throws(AgentReadError) in
                try store.agentCapture(id: id, enabledSince: start)
            }
        }.value
        guard settings.historyEnabled else { throw .historyDisabled }
        guard settings.agentHistoryStart == start else { throw .disabled }
        guard pending == imageReplacement else { throw .editing }
        return try result.get()
    }

    var savingHistoryEdits: Bool { !saves.isEmpty }

    // Snapshot synchronously so a failure between Quit and the first await
    // cannot disappear from the set of saves that must succeed.
    func finishHistoryEdits() -> Task<Bool, Never> {
        let pending = Array(saves.values)
        return Task {
            var success = true
            var batch = pending
            while !batch.isEmpty {
                for task in batch {
                    if !(await task.value) { success = false }
                }
                batch = Array(saves.values)
            }
            return success
        }
    }

    private func saveEdit(_ rendered: AnnotationExport, entry: HistoryEntry, pixelScale: CGFloat, edit: HistoryEdit?) {
        let id = entry.id
        guard let editor = editors[id], saves[id] == nil else { return }
        if regularEditorID == id { regularEditorID = nil }
        editor.orderOut(nil)
        let write = replaceImage(for: entry, with: rendered.renderedImage, pixelScale: pixelScale,
                                 edit: edit, snapshot: rendered.snapshot)
        saves[id] = Task {
            let saved = await write.value
            saves[id] = nil
            let reopen = reopenAfterSave == id
            if reopen { reopenAfterSave = nil }
            // A failed read is not proof that the user deleted the entry.
            if !saved, (try? store?.containsEntry(id)) != false {
                presentEditor(editor)
                reportSaveFailure(editor)
                return false
            }
            editor.closeAfterExport()
            if saved, reopen, let latest = timeline.first(where: { $0.id == id })
                ?? activeCollectionEntries.first(where: { $0.id == id }) {
                editEntry(latest)
            }
            return true
        }
    }

    func editEntry(_ entry: HistoryEntry) {
        if !isScreenshot(entry) {
            if let videoURL = fullImageURL(for: entry) {
                onRecordingRevoked?(entry.id, false)
                onEditRecording?(HistoryRecordingSource(entry: entry, videoURL: videoURL))
            }
            return
        }
        reopenAfterSave = nil
        if regularEditorID != entry.id, let draft = editors[entry.id] {
            if let regularEditorID { editors[regularEditorID]?.close() }
            if saves[entry.id] != nil { reopenAfterSave = entry.id }
            else { presentEditor(draft) }
            return
        }
        guard let image = loadFullImage(for: entry) else { return }
        if let regularEditorID { editors[regularEditorID]?.close() }
        let pixelScale = pixelScale(for: entry)

        let screen = NSScreen.screens.first { NSMouseInRect(NSEvent.mouseLocation, $0.frame, false) }
            ?? NSScreen.main

        let edit = entry.captureMode == .pdfPage ? nil : beginAnnotationEdit(id: entry.id, sourceRevision: entry.sourceRevision)
        let transfers = EditorUploads(source: imageUploadHandle(for: entry))
        let window = AnnotationEditorWindow(
            image: image,
            anchorScreen: screen,
            sourceAppName: entry.sourceAppName,
            sourceWindowTitle: entry.sourceWindowTitle,
            captureDate: entry.createdAt,
            pixelScale: pixelScale,
            screenshotOutput: settings.screenshotOutputOptions,
            screenshotFilenameTemplate: settings.screenshotFilenameTemplate,
            includeAnnotations: edit != nil,
            transfers: transfers,
            onExternalExport: { [weak self] in self?.recordExport($0, for: edit) },
            onCloseUnchanged: { [weak self] in self?.closeUnchanged(edit) },
            onSave: { [weak self] rendered in
                self?.saveEdit(rendered, entry: entry, pixelScale: pixelScale, edit: edit)
                // The coordinator closes the retained editor only after commit.
                return false
            },
            onCopy: { [weak self] rendered in
                self?.recordExport(rendered, for: edit)
                self?.copyScreenshotToClipboard(rendered.renderedImage, pixelScale: pixelScale)
            },
            onPin: { [weak self] rendered, frame in
                self?.recordExport(rendered, for: edit)
                self?.pinImage(
                    rendered.renderedImage,
                    anchor: frame,
                    sourceAppName: entry.sourceAppName,
                    sourceWindowTitle: entry.sourceWindowTitle,
                    date: entry.createdAt,
                    pixelScale: pixelScale
                )
            },
            onUpload: { [weak self] rendered in
                guard let self, let editor = self.editors[entry.id] else { return false }
                guard let url = await EditedImageUpload.uploadFromEditor(
                    rendered.renderedImage,
                    pixelScale: pixelScale,
                    output: self.settings.screenshotOutputOptions,
                    using: self.shareCoordinator,
                    networkPolicy: self.networkPolicy,
                    editor: editor, handle: transfers.selected
                ) else { return false }
                // Saved or discarded meanwhile: the entry must keep that outcome.
                guard self.editors[entry.id] === editor, self.saves[entry.id] == nil else { return false }
                let saved = await self.replaceImage(
                    for: entry, with: rendered.renderedImage, pixelScale: pixelScale, cloudURL: url.absoluteString,
                    edit: edit, snapshot: rendered.snapshot
                ).value
                if !saved {
                    EditedImageUpload.showFailure(String(localized: "Failed to save screenshot"), editor: editor)
                }
                return saved
            },
            onClose: { [weak self] in
                self?.editors[entry.id] = nil
                if self?.regularEditorID == entry.id { self?.regularEditorID = nil }
            }
        )
        editors[entry.id] = window
        regularEditorID = entry.id
        showEditor(window, editing: edit, fromHistory: true)
    }

    /// Replaces an entry's image. `cloudURL` is the link to `image` itself; a link to the
    /// previous bitmap no longer applies. The task returns whether the entry was updated.
    @discardableResult
    func replaceImage(
        for entry: HistoryEntry,
        with image: CGImage,
        pixelScale: CGFloat,
        cloudURL: String? = nil,
        edit: HistoryEdit? = nil, snapshot: AnnotationSnapshot? = nil
    ) -> Task<Bool, Never> {
        guard isScreenshot(entry), let store, fullImageURL(for: entry) != nil else {
            return Task { false }
        }
        let activeEdit = recordsAnnotations ? edit : nil
        let previous = imageReplacement
        // Counted at both ends: an upload that starts in between may read either image.
        imageRevisions[entry.id, default: 0] += 1

        let task = Task { () -> Bool in
            _ = await previous?.value
            let saved = await Task.detached(priority: .userInitiated) { () -> Bool in
                guard let png = ImageUtilities.pngData(from: image, pixelScale: pixelScale),
                      let thumbnail = ThumbnailGenerator.generateThumbnail(from: image) else { return false }
                do {
                    try await store.saveEditedImage(id: entry.id, png: png, thumbnail: thumbnail,
                                                    width: image.width, height: image.height, cloudURL: cloudURL,
                                                    edit: activeEdit, snapshot: snapshot)
                    return true
                } catch {
                    print("Failed to save history edit (code \((error as NSError).code))")
                    return false
                }
            }.value
            imageRevisions[entry.id, default: 0] += 1
            if saved {
                clearDragFileCache(for: entry)
                loadEntries()
            }
            return saved
        }
        imageReplacement = task
        return task
    }

    private func isScreenshot(_ entry: HistoryEntry) -> Bool {
        switch entry.captureMode {
        case .area, .fullscreen, .window, .pdfPage:
            return true
        case .recording, .gif:
            return false
        }
    }

    nonisolated private static func loadCGImage(from url: URL) -> CGImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        return CGImageSourceCreateImageAtIndex(source, 0, nil)
    }

    private func clearDragFileCache(for entry: HistoryEntry) {
        clearDragFileCache(for: entry.id)
    }

    private func clearDragFileCache(for id: UUID) {
        dragPreparationTasks[id]?.cancel()
        dragPreparationTasks[id] = nil
        if let fileURL = dragFileURLs.removeValue(forKey: id) {
            try? FileManager.default.removeItem(at: fileURL)
        }
        try? dragFileStore.removeFile(for: id)
    }

    private func clearDragFileCaches() {
        for task in dragPreparationTasks.values {
            task.cancel()
        }
        dragPreparationTasks.removeAll()
        for fileURL in dragFileURLs.values {
            try? FileManager.default.removeItem(at: fileURL)
        }
        dragFileURLs.removeAll()
    }

    @discardableResult
    func copyScreenshotToClipboard(
        _ image: CGImage,
        preferredFileURL: URL? = nil,
        pixelScale: CGFloat = 1,
        pasteboard: NSPasteboard = .general
    ) -> Bool {
        let temporaryFileStore = QuickAccessDragFileStore()
        return ScreenshotClipboard.copy(
            image,
            content: settings.screenshotClipboardContent,
            imageFormat: settings.screenshotClipboardFormat,
            pixelScale: pixelScale,
            pasteboard: pasteboard
        ) {
            if let preferredFileURL,
               FileManager.default.isReadableFile(atPath: preferredFileURL.path) {
                return preferredFileURL
            }
            return try temporaryFileStore.fileURL(
                for: image,
                id: UUID(),
                output: self.settings.screenshotOutputOptions,
                template: self.settings.screenshotFilenameTemplate,
                pixelScale: pixelScale
            )
        }
    }

    private func pinImage(
        _ image: CGImage,
        anchor: CGRect?,
        sourceAppName: String?,
        sourceWindowTitle: String?,
        date: Date,
        pixelScale: CGFloat
    ) {
        let controller = PinnedScreenshotController(
            image: image,
            anchorRect: anchor,
            onCopy: { [weak self] in
                self?.copyScreenshotToClipboard(image, pixelScale: pixelScale)
            },
            onSave: { [weak self] in
                self?.saveImageToExportLocation(
                    image,
                    sourceAppName: sourceAppName,
                    sourceWindowTitle: sourceWindowTitle,
                    date: date,
                    pixelScale: pixelScale
                )
            },
            onDidClose: { [weak self] controllerID in
                self?.pinnedControllers.removeAll { $0.id == controllerID }
            }
        )
        pinnedControllers.append(controller)
        controller.show()
    }

    private func saveImageToExportLocation(
        _ image: CGImage,
        sourceAppName: String?,
        sourceWindowTitle: String?,
        date: Date,
        pixelScale: CGFloat
    ) {
        let output = settings.screenshotOutputOptions
        guard let data = ImageEncoders.default.encode(
            image, format: output.format, quality: output.quality, pixelScale: pixelScale
        ) else { return }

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
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try? data.write(to: url)
    }

    func copyToClipboard(_ entry: HistoryEntry) {
        if entry.isRecording {
            deliverRecording(entry) { try await self.copyRecording(entry) }
            return
        }
        guard let sourceURL = fullImageURL(for: entry),
              let image = Self.loadCGImage(from: sourceURL) else { return }
        copyScreenshotToClipboard(
            image, preferredFileURL: sourceURL, pixelScale: ImagePixelScale.ofImageFile(at: sourceURL)
        )
    }

    private func deliverRecording(_ entry: HistoryEntry, operation: @escaping @MainActor () async throws -> Void) {
        Task {
            do {
                try await operation()
            } catch is CancellationError {
            } catch {
                recordingExports.notify(entry.id, error.localizedDescription)
            }
        }
    }

    func saveToFile(_ entry: HistoryEntry) {
        let fileFormat: FileFormat
        let requiresProject: Bool
        if entry.isRecording {
            do {
                let snapshot = try recordingSnapshot(entry, action: .save)
                fileFormat = snapshot.fileFormat
                requiresProject = snapshot.project != nil
            } catch is CancellationError {
                return
            } catch {
                recordingExports.notify(entry.id, error.localizedDescription)
                return
            }
        } else {
            guard let sourceURL = fullImageURL(for: entry) else { return }
            fileFormat = FileFormat(pathExtension: sourceURL.pathExtension) ?? .png
            requiresProject = false
        }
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
            if entry.isRecording {
                self.deliverRecording(entry) {
                    try await self.saveRecording(entry, to: destURL, requiresProject: requiresProject)
                }
                return
            }
            guard let sourceURL = self.fullImageURL(for: entry) else { return }
            Task.detached(priority: .utility) {
                do {
                    try Self.copyItemReplacingExisting(from: sourceURL, to: destURL)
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

    nonisolated static func writePDF(pages imageURLs: [URL], to destinationURL: URL) -> Bool {
        let document = PDFDocument()
        for url in imageURLs {
            guard let image = NSImage(contentsOf: url), let page = PDFPage(image: image) else { continue }
            document.insert(page, at: document.pageCount)
        }
        return document.pageCount > 0 && document.write(to: destinationURL)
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

    private static func exportVideo(
        from sourceURL: URL,
        to destinationURL: URL,
        format: ExportFormat,
        exportQuality: ExportQuality,
        codec: VideoCodec
    ) async throws {
        _ = try await VideoExporter.export(
            source: sourceURL,
            options: ExportOptions(
                format: format,
                quality: exportQuality,
                codec: codec,
                destination: destinationURL
            )
        )
    }

    nonisolated private static func copyItemReplacingExisting(from sourceURL: URL, to destinationURL: URL) throws {
        try removeExistingItemIfNeeded(at: destinationURL)
        try FileManager.default.copyItem(at: sourceURL, to: destinationURL)
    }

    nonisolated private static func removeExistingItemIfNeeded(at url: URL) throws {
        let fileManager = FileManager.default
        if fileManager.fileExists(atPath: url.path) {
            try fileManager.removeItem(at: url)
        }
    }

    func runCleanup() {
        guard let store else { return }
        let retention = HistoryRetention(rawValue: settings.historyRetention) ?? .oneMonth
        do {
            let removed = try HistoryCleanup.enforce(store: store, retention: retention) { entry in
                transcriptPages.removeValue(forKey: entry.id)?.detach()
                if entry.isRecording { onRecordingRevoked?(entry.id, true) }
            }
            if removed > 0 {
                print("History cleanup: removed \(removed) expired entries")
                loadEntries()
            }
        } catch {
            print("History cleanup failed: \(error)")
        }
    }

    func entryCount(for filter: HistoryFilter) -> Int {
        filtered.count(for: filter)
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
    static let cameraFileName = "camera.mov"
    static let infoFileName = "recording.json"
    static let projectFileName = CapsoProjectBundle.manifestFileName

    let videoURL: URL
    let mode: HistoryCaptureMode
    let cursorTelemetryURL: URL?
    let cameraVideoURL: URL?
    let info: HistoryRecordingInfo?

    var entryDirectory: URL { videoURL.deletingLastPathComponent() }
    var projectManifestURL: URL { entryDirectory.appendingPathComponent(Self.projectFileName) }
    var hasSavedProject: Bool { Self.editState(at: projectManifestURL) == .edited }

    /// Keeps a project that can't be read, such as one from a newer version, from being
    /// overwritten by the next autosave.
    func setAsideSavedProject() -> Bool {
        let backup = entryDirectory.appendingPathComponent(Self.unreadableFileName)
        try? FileManager.default.removeItem(at: backup)
        do {
            try FileManager.default.moveItem(at: projectManifestURL, to: backup)
            NotificationCenter.default.post(name: .historyRecordingProjectChanged, object: projectManifestURL)
            return true
        } catch {
            return false
        }
    }

    init(entry: HistoryEntry, videoURL: URL) {
        let dir = videoURL.deletingLastPathComponent()
        func existingFile(named name: String) -> URL? {
            let url = dir.appendingPathComponent(name)
            return FileManager.default.fileExists(atPath: url.path) ? url : nil
        }
        self.videoURL = videoURL
        self.mode = entry.captureMode
        self.cursorTelemetryURL = existingFile(named: Self.cursorFileName)
        self.cameraVideoURL = existingFile(named: Self.cameraFileName)
        self.info = (try? Data(contentsOf: dir.appendingPathComponent(Self.infoFileName)))
            .flatMap { try? JSONDecoder().decode(HistoryRecordingInfo.self, from: $0) }
    }
}

