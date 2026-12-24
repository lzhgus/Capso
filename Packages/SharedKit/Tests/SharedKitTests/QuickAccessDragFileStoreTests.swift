// Packages/SharedKit/Tests/SharedKitTests/QuickAccessDragFileStoreTests.swift
import CapsoTestSupport
import CoreGraphics
import Foundation
import ImageIO
import os
import UniformTypeIdentifiers
import Testing
@testable import SharedKit

@Suite("QuickAccessDragFileStore")
struct QuickAccessDragFileStoreTests {
    @Test("creates readable PNG file in app-managed temp storage")
    func createsReadablePNGFile() throws {
        try withTemporaryDirectory(prefix: "QuickAccessDragFileStoreTests") { dir in
            let store = QuickAccessDragFileStore(directory: dir.url)
            let image = try makeSampleImage()

            let url = try store.fileURL(for: image, id: UUID())

            #expect(url.deletingLastPathComponent() == dir.url)
            #expect(url.pathExtension == "png")
            #expect(FileManager.default.isReadableFile(atPath: url.path))
            let data = try Data(contentsOf: url)
            #expect(data.starts(with: [0x89, 0x50, 0x4E, 0x47]))
        }
    }

    @Test("uses screenshot output options and filename template")
    func usesOutputOptionsAndFilenameTemplate() throws {
        try withTemporaryDirectory(prefix: "QuickAccessDragFileStoreTests") { dir in
            let store = QuickAccessDragFileStore(directory: dir.url)
            let image = try makeSampleImage()

            let url = try store.fileURL(
                for: image,
                id: UUID(),
                output: ScreenshotOutputOptions(format: .jpeg, quality: 0.85),
                date: Date(timeIntervalSince1970: 1_800),
                sourceAppName: "Safari",
                sourceWindowTitle: "Example",
                template: "Drag {app} {window}"
            )

            #expect(url.deletingLastPathComponent() == dir.url)
            #expect(url.lastPathComponent == "Drag Safari Example.jpeg")
            let data = try Data(contentsOf: url)
            #expect(data.starts(with: [0xFF, 0xD8]))
        }
    }

    @Test("writes HEIC bytes when the output format is HEIC")
    func writesHEICOutput() throws {
        guard ScreenshotOutputFormat.heic.isAvailable else { return }
        try withTemporaryDirectory(prefix: "QuickAccessDragFileStoreTests") { dir in
            let store = QuickAccessDragFileStore(directory: dir.url)
            let image = try makeSampleImage()

            let url = try store.fileURL(
                for: image,
                id: UUID(),
                output: ScreenshotOutputOptions(format: .heic, quality: 0.85),
                date: Date(timeIntervalSince1970: 1_800),
                template: "Drag"
            )

            #expect(url.lastPathComponent == "Drag.heic")
            let source = try #require(CGImageSourceCreateWithURL(url as CFURL, nil))
            #expect(CGImageSourceGetType(source) as String? == UTType.heic.identifier)
        }
    }

    @Test("returns the same readable file for repeated access")
    func returnsSameFileForRepeatedAccess() throws {
        try withTemporaryDirectory(prefix: "QuickAccessDragFileStoreTests") { dir in
            let store = QuickAccessDragFileStore(directory: dir.url)
            let image = try makeSampleImage()
            let id = UUID()

            let firstURL = try store.fileURL(for: image, id: id)
            let secondURL = try store.fileURL(for: image, id: id)

            #expect(firstURL == secondURL)
            #expect(FileManager.default.isReadableFile(atPath: secondURL.path))
        }
    }

    @Test("creates unique files for distinct captures")
    func createsUniqueFilesForDistinctCaptures() throws {
        try withTemporaryDirectory(prefix: "QuickAccessDragFileStoreTests") { dir in
            let store = QuickAccessDragFileStore(directory: dir.url)
            let image = try makeSampleImage()

            let firstURL = try store.fileURL(for: image, id: UUID())
            let secondURL = try store.fileURL(for: image, id: UUID())

            #expect(firstURL != secondURL)
            #expect(FileManager.default.fileExists(atPath: firstURL.path))
            #expect(FileManager.default.fileExists(atPath: secondURL.path))
        }
    }

    @Test("adds a suffix when generated drag filenames collide")
    func addsSuffixWhenGeneratedNamesCollide() throws {
        try withTemporaryDirectory(prefix: "QuickAccessDragFileStoreTests") { dir in
            let store = QuickAccessDragFileStore(directory: dir.url)
            let image = try makeSampleImage()

            let firstURL = try store.fileURL(
                for: image,
                id: UUID(),
                date: Date(timeIntervalSince1970: 1_800),
                template: "Same Name"
            )
            let secondURL = try store.fileURL(
                for: image,
                id: UUID(),
                date: Date(timeIntervalSince1970: 1_800),
                template: "Same Name"
            )

            #expect(firstURL.lastPathComponent == "Same Name.png")
            #expect(secondURL.lastPathComponent == "Same Name 2.png")
        }
    }

    @Test("prunes every stale output format while preserving active drag files")
    func prunesStaleFiles() throws {
        try withTemporaryDirectory(prefix: "QuickAccessDragFileStoreTests") { dir in
            let now = Date(timeIntervalSince1970: 2_000)
            let store = QuickAccessDragFileStore(directory: dir.url, staleFileAge: 60)
            let activeURL = try store.fileURL(for: try makeSampleImage(), id: UUID())
            // Drain any initial background auto-prune before creating historical-timestamp test fixtures.
            _ = try store.pruneStaleFiles(referenceDate: now)
            let staleURLs = ["stale.png", "stale.jpeg", "stale.jpg", "stale.heic"]
                .map { dir.url(named: $0) }
            let recentURL = dir.url(named: "recent.png")
            for url in staleURLs {
                try Data([1]).write(to: url)
                try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(-120)], ofItemAtPath: url.path)
            }
            try Data([2]).write(to: recentURL)
            try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(-10)], ofItemAtPath: recentURL.path)
            try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(-120)], ofItemAtPath: activeURL.path)

            let removed = try store.pruneStaleFiles(referenceDate: now)

            #expect(removed.map(\.lastPathComponent).sorted() == staleURLs.map(\.lastPathComponent).sorted())
            for url in staleURLs {
                #expect(!FileManager.default.fileExists(atPath: url.path))
            }
            #expect(FileManager.default.fileExists(atPath: recentURL.path))
            #expect(FileManager.default.fileExists(atPath: activeURL.path))
        }
    }

    @Test("expires cached entries older than staleFileAge during pruning in a long-lived store")
    func expiresStaleCachedEntriesDuringPruning() throws {
        try withTemporaryDirectory(prefix: "QuickAccessDragFileStoreTests") { dir in
            let store = QuickAccessDragFileStore(directory: dir.url, staleFileAge: 60)
            let id = UUID()
            let url = try store.fileURL(for: try makeSampleImage(), id: id)

            // Advance past staleFileAge while file modificationDate is still its creation time.
            let futureReference = Date().addingTimeInterval(120)
            let removed = try store.pruneStaleFiles(referenceDate: futureReference)

            #expect(removed.map(\.lastPathComponent) == [url.lastPathComponent])
            #expect(!FileManager.default.fileExists(atPath: url.path))
        }
    }

    @Test("releaseCacheEntry preserves fresh files on disk and allows pruning once stale")
    func releaseCacheEntryAllowsPruningOnceStale() throws {
        try withTemporaryDirectory(prefix: "QuickAccessDragFileStoreTests") { dir in
            let now = Date()
            let store = QuickAccessDragFileStore(directory: dir.url, staleFileAge: 60)
            let id = UUID()
            let url = try store.fileURL(for: try makeSampleImage(), id: id)

            store.releaseCacheEntry(for: id)

            // Fresh file remains readable for clipboard paste / drop recipients.
            let removedWhileFresh = try store.pruneStaleFiles(referenceDate: now)
            #expect(removedWhileFresh.isEmpty)
            #expect(FileManager.default.isReadableFile(atPath: url.path))

            // Once aged past staleFileAge, it is no longer pinned and is pruned.
            try FileManager.default.setAttributes(
                [.modificationDate: now.addingTimeInterval(-120)],
                ofItemAtPath: url.path
            )
            let removedWhenStale = try store.pruneStaleFiles(referenceDate: now)
            #expect(removedWhenStale.map(\.lastPathComponent) == [url.lastPathComponent])
            #expect(!FileManager.default.fileExists(atPath: url.path))
        }
    }

    @Test("reports encoding failure without creating a file")
    func reportsEncodingFailure() throws {
        try withTemporaryDirectory(prefix: "QuickAccessDragFileStoreTests") { dir in
            let store = QuickAccessDragFileStore(directory: dir.url, encoder: { _ in nil })

            #expect(throws: QuickAccessDragFileStoreError.encodingFailed) {
                _ = try store.fileURL(for: try makeSampleImage(), id: UUID())
            }
            let contents = try FileManager.default.contentsOfDirectory(atPath: dir.url.path)
            #expect(contents.isEmpty)
        }
    }

    @Test("reports storage failure when the temp directory cannot be prepared")
    func reportsStorageFailure() throws {
        try withTemporaryDirectory(prefix: "QuickAccessDragFileStoreTests") { parent in
            let fileInsteadOfDirectory = parent.url(named: "drag-files")
            try Data([1]).write(to: fileInsteadOfDirectory)
            let store = QuickAccessDragFileStore(directory: fileInsteadOfDirectory)

            #expect(throws: QuickAccessDragFileStoreError.storageUnavailable) {
                _ = try store.fileURL(for: try makeSampleImage(), id: UUID())
            }
        }
    }

    @Test("removes the cached file for a dismissed drag preview")
    func removesCachedFileForDismissedPreview() async throws {
        try await withTemporaryDirectory(prefix: "QuickAccessDragFileStoreTests") { dir in
            let store = QuickAccessDragFileStore(directory: dir.url)
            let id = UUID()
            let url = try store.fileURL(for: try makeSampleImage(), id: id)

            try await store.removeFileAsync(for: id)

            #expect(!FileManager.default.fileExists(atPath: url.path))
        }
    }

    @Test("joins an in-flight encode by default without duplicate encoding")
    func joinsInFlightEncodeByDefault() async throws {
        try await withTemporaryDirectory(prefix: "QuickAccessDragFileStoreTests") { dir in
            let gate = EncodeGate()
            let store = QuickAccessDragFileStore(directory: dir.url, encoder: { gate.encode($0) })
            let image = try makeSampleImage()
            let id = UUID()

            let backgroundTask = Task {
                try await store.prepareFileURL(for: image, id: id)
            }
            defer { gate.releaseFirst() }

            #expect(try await gate.waitForFirstStart())

            let joinTask = Task.detached(priority: .userInitiated) {
                try store.fileURL(for: image, id: id)
            }

            // Wait deterministically until both producer and joiner are registered on the in-flight operation.
            try #require(try await waitUntil(timeout: .seconds(5)) {
                store.debugInFlightWaiterCount(for: id) >= 2
            })
            gate.releaseFirst()

            let backgroundURL = try await backgroundTask.value
            let joinedURL = try await joinTask.value

            #expect(backgroundURL == joinedURL)
            #expect(gate.callCount == 1)
            #expect(FileManager.default.isReadableFile(atPath: joinedURL.path))
        }
    }

    @Test("deduplicates concurrent in-flight prepares into a single encode")
    func deduplicatesConcurrentInFlightEncodes() async throws {
        try await withTemporaryDirectory(prefix: "QuickAccessDragFileStoreTests") { dir in
            let encodeCount = OSAllocatedUnfairLock(initialState: 0)
            let enteredEncode = AsyncSignal()
            let releaseEncode = DispatchSemaphore(value: 0)
            defer { releaseEncode.signal() }

            let store = QuickAccessDragFileStore(directory: dir.url) { image in
                encodeCount.withLock { $0 += 1 }
                enteredEncode.signal()
                _ = releaseEncode.wait(timeout: .now() + 10)
                return ImageUtilities.pngData(from: image)
            }
            let image = try makeSampleImage()
            let id = UUID()

            let releaseDriver = Task.detached {
                _ = try? await enteredEncode.wait(timeout: .seconds(5))
                let allJoined = (try? await waitUntil(timeout: .seconds(5)) {
                    store.debugInFlightWaiterCount(for: id) >= 4
                }) ?? false
                releaseEncode.signal()
                return allJoined
            }
            defer { releaseDriver.cancel() }

            let urls = try await withThrowingTaskGroup(of: URL.self) { group in
                for _ in 0..<4 {
                    group.addTask {
                        try await store.prepareFileURL(for: image, id: id)
                    }
                }
                var collected: [URL] = []
                for try await url in group {
                    collected.append(url)
                }
                return collected
            }

            #expect(await releaseDriver.value)
            #expect(Set(urls.map(\.standardizedFileURL)).count == 1)
            #expect(encodeCount.withLock { $0 } == 1)
        }
    }

    @MainActor
    @Test("main-thread fileURL joins in-flight prepare without duplicate encode or priority inversion")
    func mainThreadFileURLJoinsInFlightPrepareWithoutDuplicateEncodeOrPriorityInversion() async throws {
        try await withTemporaryDirectory(prefix: "QuickAccessDragFileStoreTests") { dir in
            let encodeCount = OSAllocatedUnfairLock(initialState: 0)
            let enteredEncode = AsyncSignal()
            let releaseEncode = DispatchSemaphore(value: 0)
            let store = QuickAccessDragFileStore(directory: dir.url) { image in
                encodeCount.withLock { $0 += 1 }
                enteredEncode.signal()
                _ = releaseEncode.wait(timeout: .now() + 10)
                return ImageUtilities.pngData(from: image)
            }
            let image = try makeSampleImage()
            let id = UUID()

            let prepareTask = Task {
                try await store.prepareFileURL(for: image, id: id)
            }
            defer { releaseEncode.signal() }

            #expect(try await enteredEncode.wait(timeout: .seconds(10)))

            let releaser = Task.detached(priority: .userInitiated) {
                let joined = (try? await waitUntil(timeout: .seconds(5)) {
                    store.debugInFlightWaiterCount(for: id) >= 2
                }) ?? false
                releaseEncode.signal()
                return joined
            }
            defer { releaser.cancel() }

            // Main-thread synchronous join on an in-flight prepareFileURL must coalesce without TPC QoS warnings.
            let mainThreadURL = try store.fileURL(for: image, id: id)
            let preparedURL = try await prepareTask.value

            #expect(await releaser.value)
            #expect(mainThreadURL.standardizedFileURL == preparedURL.standardizedFileURL)
            #expect(encodeCount.withLock { $0 } == 1)
            #expect(FileManager.default.isReadableFile(atPath: mainThreadURL.path))
        }
    }

    @Test("cachedFileURL returns nil while in-flight and returns URL once cached without blocking")
    func cachedFileURLIsNonBlocking() async throws {
        try await withTemporaryDirectory(prefix: "QuickAccessDragFileStoreTests") { dir in
            let gate = EncodeGate()
            let store = QuickAccessDragFileStore(directory: dir.url, encoder: { gate.encode($0) })
            let image = try makeSampleImage()
            let id = UUID()

            #expect(store.cachedFileURL(for: id) == nil)

            let prepareTask = Task {
                try await store.prepareFileURL(for: image, id: id)
            }
            defer { gate.releaseFirst() }

            #expect(try await gate.waitForFirstStart())

            // Must return nil immediately instead of blocking on in-flight encode/IO.
            #expect(store.cachedFileURL(for: id) == nil)
            // Releasing another cache entry must also not block on in-flight work.
            store.releaseCacheEntry(for: UUID())

            gate.releaseFirst()
            let url = try await prepareTask.value
            #expect(store.cachedFileURL(for: id)?.standardizedFileURL == url.standardizedFileURL)
        }
    }

    @Test("concurrent distinct writes with same template reserve unique filenames without overwriting")
    func concurrentDistinctWritesReserveUniqueNames() async throws {
        try await withTemporaryDirectory(prefix: "QuickAccessDragFileStoreTests") { dir in
            let store = QuickAccessDragFileStore(directory: dir.url)
            let image = try makeSampleImage()
            let fixedDate = Date(timeIntervalSince1970: 1_800)

            let urls = try await withThrowingTaskGroup(of: URL.self) { group in
                for _ in 0..<8 {
                    let id = UUID()
                    group.addTask {
                        try await store.prepareFileURL(
                            for: image,
                            id: id,
                            date: fixedDate,
                            template: "Collision"
                        )
                    }
                }
                var result: [URL] = []
                for try await url in group {
                    result.append(url)
                }
                return result
            }

            #expect(Set(urls.map(\.lastPathComponent)).count == 8)
            for url in urls {
                #expect(FileManager.default.isReadableFile(atPath: url.path))
            }
        }
    }

    @Test("background auto-prune on pruneQueue does not block urgent drag-file writes")
    func backgroundAutoPruneDoesNotBlockUrgentWrites() async throws {
        try await withTemporaryDirectory(prefix: "QuickAccessDragFileStoreTests") { dir in
            let enteredPrune = AsyncSignal()
            let releasePrune = DispatchSemaphore(value: 0)

            let store = QuickAccessDragFileStore(
                directory: dir.url,
                staleFileAge: 60,
                onPruneDirectoryScan: {
                    enteredPrune.signal()
                    _ = releasePrune.wait(timeout: .now() + 5)
                }
            )
            defer { releasePrune.signal() }

            let image = try makeSampleImage()
            // First write completes and schedules background auto-prune after write finishes.
            let firstURL = try await store.prepareFileURL(for: image, id: UUID(), template: "First")
            #expect(FileManager.default.isReadableFile(atPath: firstURL.path))

            #expect(try await enteredPrune.wait(timeout: .seconds(5)))

            // While background prune is blocked inside directory scan, an urgent write must succeed immediately.
            let clock = ContinuousClock()
            let start = clock.now
            let urgentURL = try await store.prepareFileURL(for: image, id: UUID(), template: "Urgent")
            #expect(clock.now - start < .seconds(2))
            #expect(FileManager.default.isReadableFile(atPath: urgentURL.path))
        }
    }

    @Test("prepareFileURL waitAsync responds immediately to cancellation without breaking other waiters")
    func waitAsyncRespondsToTaskCancellation() async throws {
        try await withTemporaryDirectory(prefix: "QuickAccessDragFileStoreTests") { dir in
            let gate = EncodeGate()
            let store = QuickAccessDragFileStore(directory: dir.url, encoder: { gate.encode($0) })
            let image = try makeSampleImage()
            let id = UUID()

            let producer = Task {
                try await store.prepareFileURL(for: image, id: id)
            }
            defer { gate.releaseFirst() }

            #expect(try await gate.waitForFirstStart())

            let cancelledWaiter = Task {
                try await store.prepareFileURL(for: image, id: id)
            }
            try #require(try await waitUntil(timeout: .seconds(5)) {
                store.debugInFlightWaiterCount(for: id) >= 2
            })

            let clock = ContinuousClock()
            let cancelStart = clock.now
            cancelledWaiter.cancel()
            do {
                _ = try await cancelledWaiter.value
                Issue.record("Expected CancellationError for cancelled waiter")
            } catch {
                #expect(error is CancellationError)
            }
            #expect(clock.now - cancelStart < .seconds(1))

            gate.releaseFirst()
            let producedURL = try await producer.value
            #expect(FileManager.default.isReadableFile(atPath: producedURL.path))
        }
    }

    @Test("removeFileAsync deletes managed file asynchronously and never deletes a replacement file with the same name")
    func removeFileAsyncIsSerializedAndIdScoped() async throws {
        try await withTemporaryDirectory(prefix: "QuickAccessDragFileStoreTests") { dir in
            let store = QuickAccessDragFileStore(directory: dir.url)
            let image = try makeSampleImage()
            let fixedDate = Date(timeIntervalSince1970: 1_800)

            let firstID = UUID()
            let firstURL = try await store.prepareFileURL(
                for: image,
                id: firstID,
                date: fixedDate,
                template: "SharedName"
            )
            #expect(firstURL.lastPathComponent == "SharedName.png")

            try await store.removeFileAsync(for: firstID)
            #expect(!FileManager.default.fileExists(atPath: firstURL.path))

            let secondID = UUID()
            let secondURL = try await store.prepareFileURL(
                for: image,
                id: secondID,
                date: fixedDate,
                template: "SharedName"
            )
            #expect(secondURL.lastPathComponent == "SharedName.png")

            // A redundant removal for firstID must be a no-op and must never delete secondID's file.
            try await store.removeFileAsync(for: firstID)
            #expect(FileManager.default.isReadableFile(atPath: secondURL.path))
            #expect(store.cachedFileURL(for: secondID)?.standardizedFileURL == secondURL.standardizedFileURL)
        }
    }

    @Test("pruning preserves active files stored through symlinked directory using cached canonical paths")
    func pruningPreservesActiveFilesAcrossSymlinkedDirectory() throws {
        try withTemporaryDirectory(prefix: "QuickAccessDragFileStoreTests") { base in
            let realDir = try base.makeSubdirectory(named: "real")
            let symlinkDir = base.url(named: "link")
            try FileManager.default.createSymbolicLink(at: symlinkDir, withDestinationURL: realDir)

            let now = Date()
            let store = QuickAccessDragFileStore(directory: symlinkDir, staleFileAge: 60)
            let activeID = UUID()
            let activeURL = try store.fileURL(for: try makeSampleImage(), id: activeID, template: "Active")
            // Drain any initial background auto-prune before creating the test's stale file.
            _ = try store.pruneStaleFiles(referenceDate: now)

            let staleURL = realDir.appendingPathComponent("stale.png")
            try Data([1, 2, 3]).write(to: staleURL)
            try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(-120)], ofItemAtPath: staleURL.path)
            try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(-120)], ofItemAtPath: activeURL.path)

            let removed = try store.pruneStaleFiles(referenceDate: now)
            #expect(removed.map(\.lastPathComponent) == ["stale.png"])
            #expect(FileManager.default.fileExists(atPath: activeURL.path))
            #expect(!FileManager.default.fileExists(atPath: staleURL.path))
        }
    }

    private final class EncodeGate: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        private let enteredFirst = AsyncSignal()
        private let allowFirst = DispatchSemaphore(value: 0)

        var callCount: Int {
            lock.withLock { count }
        }

        func encode(_ image: CGImage) -> Data? {
            let isFirst = lock.withLock { () -> Bool in
                count += 1
                return count == 1
            }
            if isFirst {
                enteredFirst.signal()
                _ = allowFirst.wait(timeout: .now() + 10)
            }
            return ImageEncoders.default.encode(image, format: .png, quality: 0.85)
        }

        func waitForFirstStart() async throws -> Bool {
            try await enteredFirst.wait(timeout: .seconds(10))
        }

        func releaseFirst() {
            allowFirst.signal()
        }
    }

    private func makeSampleImage() throws -> CGImage {
        try makeSolidImage(width: 2, height: 2, red: 0.2, green: 0.4, blue: 0.8)
    }
}
