import AppKit
import HistoryKit
import SharedKit
import XCTest
@testable import Capso

final class HistoryRecordingSourceTests: XCTestCase {
    private var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: dir)
    }

    private func entry(_ mode: HistoryCaptureMode) -> HistoryEntry {
        HistoryEntry(captureMode: mode, imageWidth: 0, imageHeight: 0, thumbnailFileName: "thumbnail.jpg", fullImageFileName: "rec.mp4", fileSize: 0)
    }

    func testReadsCursorDataAndInfoSavedNextToTheVideo() throws {
        let info = HistoryRecordingInfo(showsCursor: false, recordingAreaWidth: 1440, recordingAreaHeight: 900)
        try JSONEncoder().encode(info).write(to: dir.appendingPathComponent(HistoryRecordingSource.infoFileName))
        try Data("{}".utf8).write(to: dir.appendingPathComponent(HistoryRecordingSource.cursorFileName))

        let source = HistoryRecordingSource(entry: entry(.gif), videoURL: dir.appendingPathComponent("rec.mp4"))
        XCTAssertEqual(source.info, info)
        XCTAssertEqual(source.cursorTelemetryURL?.lastPathComponent, HistoryRecordingSource.cursorFileName)
        XCTAssertEqual(source.mode, .gif)
    }

    func testOlderRecordingsOpenWithoutExtras() {
        let source = HistoryRecordingSource(entry: entry(.recording), videoURL: dir.appendingPathComponent("rec.mp4"))
        XCTAssertNil(source.info)
        XCTAssertNil(source.cursorTelemetryURL)
    }

    @MainActor
    func testDragFileURLReturnsOriginalDiskFileDirectlyWhenFormatMatches() throws {
        let settings = makeSettings()
        settings.screenshotOutputFormat = .png
        let store = try HistoryStore(directory: dir.appendingPathComponent("store", isDirectory: true))
        let (entry, sourceURL) = try insertPNGScreenshot(in: store, width: 24, height: 16)
        let coordinator = HistoryCoordinator(settings: settings, store: store)

        // Same-format entries require no background preparation task.
        coordinator.prepareDragFile(for: entry)
        XCTAssertNil(coordinator.dragPreparationTask(for: entry.id))

        let dragURL = try XCTUnwrap(coordinator.dragFileURL(for: entry))
        XCTAssertEqual(dragURL.standardizedFileURL, sourceURL.standardizedFileURL)
        XCTAssertTrue(FileManager.default.isReadableFile(atPath: sourceURL.path))
    }

    @MainActor
    func testDragFileURLConvertsWhenOutputFormatDiffersFromDiskPNG() throws {
        let settings = makeSettings()
        settings.screenshotOutputFormat = .jpeg
        let store = try HistoryStore(directory: dir.appendingPathComponent("store", isDirectory: true))
        let (entry, sourceURL) = try insertPNGScreenshot(in: store, width: 24, height: 16)
        let coordinator = HistoryCoordinator(settings: settings, store: store)

        let dragURL = try XCTUnwrap(coordinator.dragFileURL(for: entry))
        XCTAssertNotEqual(dragURL.standardizedFileURL, sourceURL.standardizedFileURL)
        XCTAssertEqual(dragURL.pathExtension.lowercased(), "jpeg")
        XCTAssertTrue(FileManager.default.isReadableFile(atPath: dragURL.path))
        XCTAssertEqual(coordinator.dragFileURL(for: entry), dragURL)
    }

    @MainActor
    func testCopyToClipboardSameFormatCopiesExactRawPNGBytesOffMain() async throws {
        let settings = makeSettings()
        settings.screenshotClipboardContent = .image
        settings.screenshotClipboardFormat = .png
        let store = try HistoryStore(directory: dir.appendingPathComponent("store", isDirectory: true))
        let (entry, sourceURL) = try insertPNGScreenshot(in: store, width: 18, height: 12)
        let originalBytes = try Data(contentsOf: sourceURL)
        let coordinator = HistoryCoordinator(settings: settings, store: store)
        let pasteboard = makePasteboard()

        let task = try XCTUnwrap(coordinator.copyToClipboard(entry, pasteboard: pasteboard))
        await task.value

        let copiedData = try XCTUnwrap(pasteboard.data(forType: .png))
        XCTAssertEqual(copiedData, originalBytes)
    }

    @MainActor
    func testCopyToClipboardDifferentFormatTranscodesOffMain() async throws {
        let settings = makeSettings()
        settings.screenshotClipboardContent = .image
        settings.screenshotClipboardFormat = .jpeg
        let store = try HistoryStore(directory: dir.appendingPathComponent("store", isDirectory: true))
        let (entry, _) = try insertPNGScreenshot(in: store, width: 18, height: 12)
        let coordinator = HistoryCoordinator(settings: settings, store: store)
        let pasteboard = makePasteboard()

        let task = try XCTUnwrap(coordinator.copyToClipboard(entry, pasteboard: pasteboard))
        await task.value

        let jpegType = NSPasteboard.PasteboardType("public.jpeg")
        let copiedData = try XCTUnwrap(pasteboard.data(forType: jpegType))
        let metadata = try XCTUnwrap(ImageFileReader.containerMetadata(for: copiedData))
        XCTAssertTrue(metadata.type.conforms(to: .jpeg))
    }

    @MainActor
    func testAddImageFilesImportsImagesAsynchronouslyInOrder() async throws {
        let settings = makeSettings()
        let store = try HistoryStore(directory: dir.appendingPathComponent("store", isDirectory: true))
        let collection = HistoryCollection(title: "Dropped")
        try store.createCollection(collection)
        let coordinator = HistoryCoordinator(settings: settings, store: store)
        coordinator.openCollection(collection.id)

        let firstURL = try writeTestPNG(width: 20, height: 10, to: dir.appendingPathComponent("first.png"))
        let secondURL = try writeTestPNG(width: 30, height: 15, to: dir.appendingPathComponent("second.png"))

        let task = try XCTUnwrap(coordinator.addImageFiles([firstURL, secondURL], toCollection: collection.id))
        await task.value

        XCTAssertEqual(coordinator.activeCollectionEntries.map(\.sourceAppName), ["first", "second"])
        XCTAssertEqual(coordinator.activeCollectionEntries.map(\.imageWidth), [20, 30])
        XCTAssertEqual(coordinator.activeCollectionEntries.map(\.imageHeight), [10, 15])
    }

    @MainActor
    func testSaveImageToExportLocationWritesAsynchronously() async throws {
        let settings = makeSettings()
        let exportDir = dir.appendingPathComponent("exports", isDirectory: true)
        settings.setExportLocation(exportDir)
        settings.screenshotMonthlyFolders = false
        settings.screenshotOutputFormat = .png
        let coordinator = HistoryCoordinator(settings: settings)
        let image = try makeTestCGImage(width: 16, height: 12)

        let savedURL = await coordinator.saveImageToExportLocation(
            image,
            sourceAppName: "Safari",
            sourceWindowTitle: nil,
            date: Date(timeIntervalSince1970: 1_700_000_000)
        ).value

        let url = try XCTUnwrap(savedURL)
        XCTAssertTrue(FileManager.default.isReadableFile(atPath: url.path))
        let decoded = try XCTUnwrap(ImageFileReader.image(at: url))
        XCTAssertEqual(decoded.width, 16)
        XCTAssertEqual(decoded.height, 12)
    }

    @MainActor
    func testBatchDeleteEntriesDeletesRowsAndFilesWithSingleRefresh() async throws {
        let settings = makeSettings()
        let store = try HistoryStore(directory: dir.appendingPathComponent("store", isDirectory: true))
        var entries: [HistoryEntry] = []
        for index in 0..<5 {
            let (entry, _) = try insertPNGScreenshot(in: store, width: 20 + index, height: 14)
            entries.append(entry)
        }

        let coordinator = HistoryCoordinator(settings: settings, store: store)
        await coordinator.reloadEntries()
        XCTAssertEqual(coordinator.entries.count, 5)

        let toDelete = Array(entries.prefix(4))
        let survivor = entries[4]
        let loadCountBeforeDelete = coordinator.loadEntriesCallCountForTesting

        let deleteTask = try XCTUnwrap(coordinator.deleteEntries(Set(toDelete.map(\.id))))
        await deleteTask.value

        XCTAssertEqual(coordinator.loadEntriesCallCountForTesting, loadCountBeforeDelete + 1)
        XCTAssertEqual(coordinator.entries.map(\.id), [survivor.id])
        XCTAssertEqual(coordinator.entryCount(for: .screenshots), 1)
        for deleted in toDelete {
            XCTAssertFalse(FileManager.default.fileExists(atPath: store.entryDirectory(for: deleted.id).path))
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: store.entryDirectory(for: survivor.id).path))
    }

    @MainActor
    func testRapidFilterSwitchCancelsStaleLoadAndKeepsLatestFilterState() async throws {
        let settings = makeSettings()
        let store = try HistoryStore(directory: dir.appendingPathComponent("store", isDirectory: true))
        let (shot, _) = try insertPNGScreenshot(in: store, width: 20, height: 12)
        let recording = HistoryEntry(
            captureMode: .recording,
            imageWidth: 1920,
            imageHeight: 1080,
            sourceAppName: "Screen",
            thumbnailFileName: "thumbnail.jpg",
            fullImageFileName: "rec.mp4",
            fileSize: 4096
        )
        try store.insert(recording)

        let coordinator = HistoryCoordinator(settings: settings, store: store)
        let firstTask = coordinator.setFilter(.screenshots)
        let latestTask = coordinator.setFilter(.recordings)

        await firstTask?.value
        await latestTask?.value

        XCTAssertEqual(coordinator.currentFilter, .recordings)
        XCTAssertEqual(coordinator.entries.map(\.id), [recording.id])
        XCTAssertFalse(coordinator.entries.contains { $0.id == shot.id })
        XCTAssertEqual(coordinator.entryCount(for: .screenshots), 1)
        XCTAssertEqual(coordinator.entryCount(for: .recordings), 1)
    }

    @MainActor
    func testAsyncRunCleanupAndClearAllRemoveFilesAndRefreshCoordinator() async throws {
        let settings = makeSettings()
        settings.historyRetention = HistoryRetention.oneWeek.rawValue
        let store = try HistoryStore(directory: dir.appendingPathComponent("store", isDirectory: true))

        let oldDate = Calendar.current.date(byAdding: .day, value: -30, to: Date())!
        let (expiredEntry, _) = try insertPNGScreenshot(in: store, width: 16, height: 12, createdAt: oldDate)
        let (recentEntry, _) = try insertPNGScreenshot(in: store, width: 24, height: 16, createdAt: Date())

        let coordinator = HistoryCoordinator(settings: settings, store: store)
        await coordinator.reloadEntries()
        XCTAssertEqual(coordinator.entries.count, 2)

        let removed = await coordinator.runCleanup()?.value
        XCTAssertEqual(removed, 1)
        XCTAssertEqual(coordinator.entries.map(\.id), [recentEntry.id])
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.entryDirectory(for: expiredEntry.id).path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: store.entryDirectory(for: recentEntry.id).path))

        await coordinator.clearAll()?.value
        XCTAssertTrue(coordinator.entries.isEmpty)
        XCTAssertTrue(coordinator.collections.isEmpty)
        XCTAssertEqual(coordinator.totalSize, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.entryDirectory(for: recentEntry.id).path))
    }

    private func makeSettings() -> AppSettings {
        let suite = "HistoryRecordingSourceTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        return AppSettings(defaults: defaults)
    }

    private func makePasteboard() -> NSPasteboard {
        let pasteboard = NSPasteboard(
            name: NSPasteboard.Name("HistoryRecordingSourceTests.\(UUID().uuidString)")
        )
        pasteboard.clearContents()
        return pasteboard
    }

    private func makeTestCGImage(width: Int, height: Int) throws -> CGImage {
        let context = try XCTUnwrap(CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.setFillColor(CGColor(red: 0.2, green: 0.6, blue: 0.9, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return try XCTUnwrap(context.makeImage())
    }

    private func writeTestPNG(width: Int, height: Int, to url: URL) throws -> URL {
        let image = try makeTestCGImage(width: width, height: height)
        let data = try XCTUnwrap(ImageUtilities.pngData(from: image))
        try data.write(to: url)
        return url
    }

    private func insertPNGScreenshot(
        in store: HistoryStore,
        width: Int,
        height: Int,
        createdAt: Date = Date()
    ) throws -> (HistoryEntry, URL) {
        let id = UUID()
        let entryDir = store.entriesDirectory.appendingPathComponent(id.uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: entryDir, withIntermediateDirectories: true)
        let sourceURL = try writeTestPNG(width: width, height: height, to: entryDir.appendingPathComponent("capture.png"))
        let size = (try FileManager.default.attributesOfItem(atPath: sourceURL.path)[.size] as? Int64) ?? 0
        let entry = HistoryEntry(
            id: id,
            createdAt: createdAt,
            captureMode: .area,
            imageWidth: width,
            imageHeight: height,
            sourceAppName: "TestApp",
            thumbnailFileName: "thumbnail.jpg",
            fullImageFileName: "capture.png",
            fileSize: size
        )
        try store.insert(entry)
        return (entry, sourceURL)
    }
}
