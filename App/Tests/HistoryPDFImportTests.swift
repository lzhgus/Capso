import AppKit
import HistoryKit
import SharedKit
import XCTest
@testable import Capso

@MainActor
final class HistoryPDFImportTests: XCTestCase {
    func testReentrantImportPDFFilesCancellationPreservesReplacementStateAndInsertOrder() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        // Build a larger PDF for Batch A so it is actively importing when Batch B supersedes it.
        let batchAPages = try (0..<12).map { index in
            try writePNG(width: 240, height: 180, to: dir.appendingPathComponent("a_\(index).png"))
        }
        let batchAPDF = dir.appendingPathComponent("BatchA.pdf")
        XCTAssertTrue(HistoryCoordinator.writePDF(pages: batchAPages, to: batchAPDF))

        // Build two 2-page PDFs for Batch B inserted sequentially at index 1 in an existing collection.
        let b1Pages = [
            try writePNG(width: 120, height: 60, to: dir.appendingPathComponent("b1_0.png")),
            try writePNG(width: 120, height: 70, to: dir.appendingPathComponent("b1_1.png")),
        ]
        let b1PDF = dir.appendingPathComponent("DeckB1.pdf")
        XCTAssertTrue(HistoryCoordinator.writePDF(pages: b1Pages, to: b1PDF))

        let b2Pages = [
            try writePNG(width: 140, height: 80, to: dir.appendingPathComponent("b2_0.png")),
            try writePNG(width: 140, height: 90, to: dir.appendingPathComponent("b2_1.png")),
        ]
        let b2PDF = dir.appendingPathComponent("DeckB2.pdf")
        XCTAssertTrue(HistoryCoordinator.writePDF(pages: b2Pages, to: b2PDF))

        let store = try HistoryStore(directory: dir.appendingPathComponent("store", isDirectory: true))
        let coordinator = HistoryCoordinator(settings: AppSettings(), store: store)

        // Seed a target collection with two anchor entries so insertion at index 1 must stay between them.
        let targetCollection = HistoryCollection(title: "Target Deck")
        try store.createCollection(targetCollection)
        let anchor0 = try insertScreenshotEntry(name: "Anchor0", into: store)
        let anchor1 = try insertScreenshotEntry(name: "Anchor1", into: store)
        try store.addEntries([anchor0.id, anchor1.id], toCollection: targetCollection.id, insertAt: nil)
        coordinator.openCollection(targetCollection.id)

        // Start Batch A (creating its own collection) and wait until it enters importPDF.
        coordinator.importPDFFiles([batchAPDF], intoCollectionID: nil)
        let batchATask = try XCTUnwrap(coordinator.pdfImportTask)
        try await waitUntil {
            coordinator.pdfImportProgress?.fileName == "BatchA.pdf"
        }

        // Immediately supersede Batch A with Batch B inserting two 2-page PDFs at index 1.
        coordinator.importPDFFiles([b1PDF, b2PDF], intoCollectionID: targetCollection.id, insertAt: 1)
        let batchBTask = try XCTUnwrap(coordinator.pdfImportTask)
        XCTAssertNotEqual(batchATask, batchBTask)

        // Wait for cancelled Batch A to unwind, then wait for Batch B to finish.
        await batchATask.value
        await batchBTask.value

        // Cancelled Batch A must never hijack activeCollectionID via openCollection(...).
        XCTAssertEqual(coordinator.activeCollectionID, targetCollection.id)
        XCTAssertNil(coordinator.pdfImportProgress)
        XCTAssertNil(coordinator.pdfImportTask)

        // Verify exact insertion order: [Anchor0, DeckB1 p1, DeckB1 p2, DeckB2 p1, DeckB2 p2, Anchor1].
        let entries = try store.fetchCollectionEntries(collectionID: targetCollection.id)
        XCTAssertEqual(entries.count, 6)
        XCTAssertEqual(entries.map(\.sourceAppName), [
            "Anchor0",
            "DeckB1", "DeckB1",
            "DeckB2", "DeckB2",
            "Anchor1",
        ])
    }

    func testCancelledBatchDoesNotClearActiveReplacementStateOrOpenCancelledCollection() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let shortPages = try (0..<6).map { index in
            try writePNG(width: 180, height: 120, to: dir.appendingPathComponent("short_\(index).png"))
        }
        let batchAPDF = dir.appendingPathComponent("CancelledDeck.pdf")
        XCTAssertTrue(HistoryCoordinator.writePDF(pages: shortPages, to: batchAPDF))

        let longPages = try (0..<16).map { index in
            try writePNG(width: 220, height: 160, to: dir.appendingPathComponent("long_\(index).png"))
        }
        let batchBPDF = dir.appendingPathComponent("ReplacementDeck.pdf")
        XCTAssertTrue(HistoryCoordinator.writePDF(pages: longPages, to: batchBPDF))

        let store = try HistoryStore(directory: dir.appendingPathComponent("store", isDirectory: true))
        let coordinator = HistoryCoordinator(settings: AppSettings(), store: store)

        coordinator.importPDFFiles([batchAPDF])
        let batchATask = try XCTUnwrap(coordinator.pdfImportTask)
        try await waitUntil {
            coordinator.pdfImportProgress?.fileName == "CancelledDeck.pdf"
        }

        coordinator.importPDFFiles([batchBPDF])
        let batchBTask = try XCTUnwrap(coordinator.pdfImportTask)
        XCTAssertNotEqual(batchATask, batchBTask)

        await batchATask.value
        await batchBTask.value

        XCTAssertNil(coordinator.pdfImportProgress)
        XCTAssertNil(coordinator.pdfImportTask)

        let activeCollection = try XCTUnwrap(coordinator.activeCollection)
        XCTAssertEqual(activeCollection.collection.title, "ReplacementDeck")
        XCTAssertEqual(coordinator.activeCollectionEntries.count, 16)
    }

    func testCancelPDFImportDoesNotOpenCollectionWhenUnwinding() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let pages = try (0..<12).map { index in
            try writePNG(width: 200, height: 150, to: dir.appendingPathComponent("cancel_\(index).png"))
        }
        let pdfURL = dir.appendingPathComponent("CancelMe.pdf")
        XCTAssertTrue(HistoryCoordinator.writePDF(pages: pages, to: pdfURL))

        let store = try HistoryStore(directory: dir.appendingPathComponent("store", isDirectory: true))
        let coordinator = HistoryCoordinator(settings: AppSettings(), store: store)

        coordinator.importPDFFiles([pdfURL])
        let importTask = try XCTUnwrap(coordinator.pdfImportTask)
        try await waitUntil {
            coordinator.pdfImportProgress?.fileName == "CancelMe.pdf"
        }

        coordinator.cancelPDFImport()
        XCTAssertNil(coordinator.pdfImportProgress)
        XCTAssertNil(coordinator.pdfImportTask)

        await importTask.value
        XCTAssertNil(coordinator.activeCollectionID)
        XCTAssertNil(coordinator.pdfImportProgress)
        XCTAssertNil(coordinator.pdfImportTask)
    }

    func testSupersedingSameCollectionPDFImportSerializesWritesWithoutDuplicatesOrDoubleCountedSize() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let batchAPages = try (0..<24).map { index in
            try writePNG(width: 320, height: 240, to: dir.appendingPathComponent("same_a_\(index).png"))
        }
        let batchAPDF = dir.appendingPathComponent("BatchA.pdf")
        XCTAssertTrue(HistoryCoordinator.writePDF(pages: batchAPages, to: batchAPDF))

        let batchBPages = try (0..<10).map { index in
            try writePNG(width: 180, height: 120, to: dir.appendingPathComponent("same_b_\(index).png"))
        }
        let batchBPDF = dir.appendingPathComponent("BatchB.pdf")
        XCTAssertTrue(HistoryCoordinator.writePDF(pages: batchBPages, to: batchBPDF))

        let store = try HistoryStore(directory: dir.appendingPathComponent("store", isDirectory: true))
        let coordinator = HistoryCoordinator(settings: AppSettings(), store: store)

        let targetCollection = HistoryCollection(title: "Shared Deck")
        try store.createCollection(targetCollection)
        let anchor = try insertScreenshotEntry(name: "Anchor0", into: store)
        try store.addEntries([anchor.id], toCollection: targetCollection.id, insertAt: nil)
        coordinator.openCollection(targetCollection.id)

        // Start Batch A into the active collection and wait until it has committed at least one page.
        coordinator.importPDFFiles([batchAPDF], intoCollectionID: targetCollection.id)
        let batchATask = try XCTUnwrap(coordinator.pdfImportTask)
        try await waitUntil {
            coordinator.pdfImportProgress?.fileName == "BatchA.pdf"
                && (coordinator.pdfImportProgress?.completedPages ?? 0) >= 1
        }

        // Supersede Batch A with Batch B into the exact same collection.
        coordinator.importPDFFiles([batchBPDF], intoCollectionID: targetCollection.id)
        let batchBTask = try XCTUnwrap(coordinator.pdfImportTask)
        XCTAssertNotEqual(batchATask, batchBTask)

        while coordinator.pdfImportTask == batchBTask {
            let activeIDs = coordinator.activeCollectionEntries.map(\.id)
            XCTAssertEqual(Set(activeIDs).count, activeIDs.count)
            XCTAssertLessThanOrEqual(coordinator.totalSize, try store.totalFileSize())
            try await Task.sleep(for: .milliseconds(1))
        }

        await batchATask.value
        await batchBTask.value

        XCTAssertNil(coordinator.pdfImportProgress)
        XCTAssertNil(coordinator.pdfImportTask)
        XCTAssertEqual(coordinator.activeCollectionID, targetCollection.id)

        let dbEntries = try store.fetchCollectionEntries(collectionID: targetCollection.id)
        let activeIDs = coordinator.activeCollectionEntries.map(\.id)
        XCTAssertEqual(activeIDs, dbEntries.map(\.id))
        XCTAssertEqual(Set(activeIDs).count, activeIDs.count)
        XCTAssertEqual(coordinator.totalSize, try store.totalFileSize())

        // Writes must be strictly serialized: Anchor0, then any committed BatchA pages, then all 10 BatchB pages.
        let names = dbEntries.compactMap(\.sourceAppName)
        XCTAssertEqual(names.first, "Anchor0")
        let firstBatchBIndex = try XCTUnwrap(names.firstIndex(of: "BatchB"))
        let batchANames = Array(names[1..<firstBatchBIndex])
        let batchBNames = Array(names[firstBatchBIndex...])
        XCTAssertGreaterThanOrEqual(batchANames.count, 1)
        XCTAssertTrue(batchANames.allSatisfy { $0 == "BatchA" })
        XCTAssertEqual(batchBNames, Array(repeating: "BatchB", count: 10))
    }

    func testConcurrentTranscodedDragFileURLReusesLiveDragFileWithoutDeletingIt() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let suite = "HistoryPDFImportTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
        defer { defaults.removePersistentDomain(forName: suite) }

        let settings = AppSettings(defaults: defaults)
        // Explicit format mismatch (disk PNG vs JPEG output) exercises QuickAccessDragFileStore.
        settings.screenshotOutputFormat = .jpeg

        let store = try HistoryStore(directory: dir.appendingPathComponent("store", isDirectory: true))
        let entry = try insertScreenshotEntry(name: "Shot", into: store)
        let gate = DragEncoderGate()
        let dragFileStore = QuickAccessDragFileStore(
            directory: dir.appendingPathComponent("drag", isDirectory: true),
            encoder: { gate.encode($0) }
        )
        let coordinator = HistoryCoordinator(
            settings: settings,
            store: store,
            dragFileStore: dragFileStore
        )

        let sourceImage = try XCTUnwrap(coordinator.loadFullImage(for: entry))
        let output = settings.screenshotOutputOptions
        let template = settings.screenshotFilenameTemplate

        // Start a concurrent transcode for the same entry & output options, then invoke
        // coordinator.dragFileURL(for:) on MainActor while the encode is in flight.
        let backgroundTask = Task {
            try await dragFileStore.prepareFileURL(
                for: sourceImage,
                id: entry.id,
                output: output,
                date: entry.createdAt,
                sourceAppName: entry.sourceAppName,
                sourceWindowTitle: entry.sourceWindowTitle,
                template: template
            )
        }
        defer { gate.allowFirstEncodeToFinish() }

        let enteredFirstEncode = await Task.detached {
            gate.waitUntilFirstEncodeStarts()
        }.value
        XCTAssertTrue(enteredFirstEncode)

        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 0.03) {
            gate.allowFirstEncodeToFinish()
        }

        let liveURL = try XCTUnwrap(coordinator.dragFileURL(for: entry))
        let backgroundURL = try await backgroundTask.value

        XCTAssertEqual(liveURL.standardizedFileURL, backgroundURL.standardizedFileURL)
        XCTAssertEqual(liveURL.pathExtension.lowercased(), "jpeg")
        XCTAssertEqual(gate.callCount, 1)
        XCTAssertTrue(FileManager.default.isReadableFile(atPath: liveURL.path))
        XCTAssertEqual(coordinator.dragFileURL(for: entry), liveURL)
    }

    private func waitUntil(
        timeout: Duration = .seconds(5),
        file: StaticString = #filePath,
        line: UInt = #line,
        _ condition: () -> Bool
    ) async throws {
        let deadline = ContinuousClock.now + timeout
        while !condition() && ContinuousClock.now < deadline {
            await Task.yield()
            if condition() { break }
            try await Task.sleep(for: .milliseconds(2))
        }
        XCTAssertTrue(condition(), file: file, line: line)
    }

    private func insertScreenshotEntry(name: String, into store: HistoryStore) throws -> HistoryEntry {
        let id = UUID()
        let entryDir = store.entriesDirectory.appendingPathComponent(id.uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: entryDir, withIntermediateDirectories: true)
        _ = try writePNG(width: 40, height: 40, to: entryDir.appendingPathComponent("capture.png"))
        let entry = HistoryEntry(
            id: id,
            captureMode: .area,
            imageWidth: 40,
            imageHeight: 40,
            sourceAppName: name,
            thumbnailFileName: "thumbnail.jpg",
            fullImageFileName: "capture.png",
            fileSize: 256
        )
        try store.insert(entry)
        return entry
    }

    private func writePNG(width: Int, height: Int, to url: URL) throws -> URL {
        let rep = try XCTUnwrap(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ))
        try XCTUnwrap(rep.representation(using: .png, properties: [:])).write(to: url)
        return url
    }
}

private final class DragEncoderGate: @unchecked Sendable {
    private let lock = NSLock()
    private var encodeCount = 0
    private let enteredFirstEncode = DispatchSemaphore(value: 0)
    private let releaseFirstEncode = DispatchSemaphore(value: 0)

    var callCount: Int {
        lock.withLock { encodeCount }
    }

    func encode(_ image: CGImage) -> Data? {
        let isFirstCall = lock.withLock { () -> Bool in
            encodeCount += 1
            return encodeCount == 1
        }
        if isFirstCall {
            enteredFirstEncode.signal()
            _ = releaseFirstEncode.wait(timeout: .now() + 5)
        }
        return ImageEncoders.default.encode(image, format: .jpeg, quality: 0.85)
    }

    func waitUntilFirstEncodeStarts() -> Bool {
        enteredFirstEncode.wait(timeout: .now() + 5) == .success
    }

    func allowFirstEncodeToFinish() {
        releaseFirstEncode.signal()
    }
}
