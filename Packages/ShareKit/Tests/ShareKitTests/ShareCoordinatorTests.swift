// Packages/ShareKit/Tests/ShareKitTests/ShareCoordinatorTests.swift

import Testing
import Synchronization
import Foundation
import AppKit
import SharedKit
@testable import ShareKit

@Suite("ShareCoordinator", .serialized)
@MainActor
struct ShareCoordinatorTests {
    actor StubDestination: ShareDestination {
        var shouldFail: ShareError?
        var lastContentType: String?
        var uploadCallCount = 0
        func setShouldFail(_ err: ShareError?) { shouldFail = err }

        func upload(file: URL, key: String, contentType: String, events: UploadEvents) async throws -> URL {
            uploadCallCount += 1
            lastContentType = contentType
            if let err = shouldFail { throw err }
            return URL(string: "https://stub/\(key)")!
        }
        func delete(key: String) async throws {
            if let err = shouldFail { throw err }
        }
        nonisolated func publicURL(for key: String) -> URL? { URL(string: "https://stub/\(key)")! }
        func validateConfig() async throws {
            if let err = shouldFail { throw err }
        }
    }

    actor BlockingDestination: ShareDestination {
        private let failFirst: Bool
        private var started: [String] = []
        private(set) var keys: [String] = []
        private(set) var deleted: [String] = []
        private var firstFinished = false
        private let deletionGate: AsyncStream<Void>?
        private var firstStarted = false
        private var firstStartedWaiters: [CheckedContinuation<Void, Never>] = []
        private var releaseFirstContinuation: CheckedContinuation<Void, Never>?

        init(failFirst: Bool = false, deletionGate: AsyncStream<Void>? = nil) {
            self.deletionGate = deletionGate
            self.failFirst = failFirst
        }

        func upload(file: URL, key: String, contentType: String, events: UploadEvents) async throws -> URL {
            let callIndex = started.count
            started.append(file.lastPathComponent)
            keys.append(key)

            if callIndex == 0 {
                defer { firstFinished = true }
                events.report(sent: 1, total: 2)
                firstStarted = true
                firstStartedWaiters.forEach { $0.resume() }
                firstStartedWaiters.removeAll()
                await withCheckedContinuation { continuation in
                    releaseFirstContinuation = continuation
                }
                if failFirst {
                    throw ShareError.network(underlying: "first failed")
                }
            }

            return URL(string: "https://stub/\(file.lastPathComponent)")!
        }

        func delete(key: String) async throws {
            #expect(firstFinished)
            #expect(!Task.isCancelled)
            deleted.append(key)
            if let deletionGate {
                for await _ in deletionGate { break }
            }
        }
        func validateConfig() async throws {}
        nonisolated func publicURL(for key: String) -> URL? { URL(string: "https://stub/\(key)")! }

        func waitUntilFirstStarts() async {
            if firstStarted { return }
            await withCheckedContinuation { continuation in
                firstStartedWaiters.append(continuation)
            }
        }

        func releaseFirst() {
            releaseFirstContinuation?.resume()
            releaseFirstContinuation = nil
        }

        func startedFiles() -> [String] {
            started
        }
    }

    @Test("starts idle")
    func startsIdle() {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let coord = ShareCoordinator(pasteboard: board, destination: StubDestination())
        if case .idle = coord.state {} else { Issue.record("expected idle, got \(coord.state)") }
    }

    @Test("upload success transitions idle → uploading → succeeded")
    func successPath() async throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let stub = StubDestination()
        let coord = ShareCoordinator(pasteboard: board, destination: stub)

        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("test.png")
        try Data([0x89, 0x50, 0x4E, 0x47]).write(to: tmp)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let url = try await coord.upload(file: tmp, contentType: "image/png")
        #expect(url.absoluteString.hasPrefix("https://stub/"))
        if case .succeeded(let u) = coord.state { #expect(u == url) } else {
            Issue.record("expected succeeded, got \(coord.state)")
        }
    }

    @Test("upload network failure transitions to failed")
    func failurePath() async throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let stub = StubDestination()
        await stub.setShouldFail(.network(underlying: "boom"))
        let coord = ShareCoordinator(pasteboard: board, destination: stub)

        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("test.png")
        try Data([0]).write(to: tmp)
        defer { try? FileManager.default.removeItem(at: tmp) }

        await #expect(throws: ShareError.self) {
            try await coord.upload(file: tmp, contentType: "image/png")
        }
        if case .failed = coord.state {} else {
            Issue.record("expected failed, got \(coord.state)")
        }
    }

    @Test("reset from succeeded returns to idle")
    func resetFromSucceeded() async throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let stub = StubDestination()
        let coord = ShareCoordinator(pasteboard: board, destination: stub)
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("test.png")
        try Data([0x89]).write(to: tmp)
        defer { try? FileManager.default.removeItem(at: tmp) }

        _ = try await coord.upload(file: tmp, contentType: "image/png")
        if case .succeeded = coord.state {} else {
            Issue.record("expected succeeded before reset, got \(coord.state)")
        }

        coord.reset()
        if case .idle = coord.state {} else {
            Issue.record("expected idle after reset, got \(coord.state)")
        }
    }

    @Test("reset from failed returns to idle")
    func resetFromFailed() async throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let stub = StubDestination()
        await stub.setShouldFail(.network(underlying: "boom"))
        let coord = ShareCoordinator(pasteboard: board, destination: stub)
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("test.png")
        try Data([0]).write(to: tmp)
        defer { try? FileManager.default.removeItem(at: tmp) }

        _ = try? await coord.upload(file: tmp, contentType: "image/png")
        if case .failed = coord.state {} else {
            Issue.record("expected failed before reset, got \(coord.state)")
        }

        coord.reset()
        if case .idle = coord.state {} else {
            Issue.record("expected idle after reset, got \(coord.state)")
        }
    }

    @Test("contentType is forwarded to destination")
    func contentTypeIsForwarded() async throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let stub = StubDestination()
        let coord = ShareCoordinator(pasteboard: board, destination: stub)
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("test.png")
        try Data([0x89]).write(to: tmp)
        defer { try? FileManager.default.removeItem(at: tmp) }

        _ = try await coord.upload(file: tmp, contentType: "image/png")
        let received = await stub.lastContentType
        #expect(received == "image/png")
    }

    @Test("concurrent uploads are processed in FIFO order")
    func concurrentUploadsAreSerialized() async throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let destination = BlockingDestination()
        let coord = ShareCoordinator(pasteboard: board, destination: destination)
        let firstURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("first-\(UUID().uuidString).png")
        let secondURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("second-\(UUID().uuidString).png")

        let first = Task { @MainActor in
            try await coord.upload(file: firstURL, contentType: "image/png")
        }
        await destination.waitUntilFirstStarts()

        let second = Task { @MainActor in
            try await coord.upload(file: secondURL, contentType: "image/png")
        }
        await Task.yield()

        #expect(await destination.startedFiles() == [firstURL.lastPathComponent])

        await destination.releaseFirst()
        _ = try await first.value
        _ = try await second.value

        #expect(await destination.startedFiles() == [
            firstURL.lastPathComponent,
            secondURL.lastPathComponent,
        ])
    }

    @Test("a failed upload does not block the next queued upload")
    func failedUploadDoesNotBlockQueue() async throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let destination = BlockingDestination(failFirst: true)
        let coord = ShareCoordinator(pasteboard: board, destination: destination)
        let firstURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("first-failure-\(UUID().uuidString).png")
        let secondURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("second-success-\(UUID().uuidString).png")

        let first = Task { @MainActor in
            try await coord.upload(file: firstURL, contentType: "image/png")
        }
        await destination.waitUntilFirstStarts()
        let second = Task { @MainActor in
            try await coord.upload(file: secondURL, contentType: "image/png")
        }

        await destination.releaseFirst()

        await #expect(throws: ShareError.self) {
            try await first.value
        }
        _ = try await second.value
        #expect(await destination.startedFiles() == [
            firstURL.lastPathComponent,
            secondURL.lastPathComponent,
        ])
    }

    @Test("upload attempt gate rejects duplicates until the active attempt finishes")
    func uploadAttemptGateRejectsDuplicates() {
        var gate = UploadAttemptGate()

        let firstStarted = gate.begin()
        let duplicateStarted = gate.begin()
        #expect(firstStarted)
        #expect(!duplicateStarted)

        gate.finish()
        let retryStarted = gate.begin()
        #expect(retryStarted)
    }

    @Test("Copy-when-upload-starts puts the link on the clipboard while the upload is still running")
    func copiesLinkWhenUploadStarts() async throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let destination = BlockingDestination()
        let coord = ShareCoordinator(pasteboard: board, destination: destination) { true }
        board.clearContents()
        board.setString("before", forType: .string)

        let upload = Task { @MainActor in
            try await coord.upload(file: URL(fileURLWithPath: "/tmp/shot.png"), contentType: "image/png")
        }
        await destination.waitUntilFirstStarts()
        let early = try #require(board.string(forType: .string))
        #expect(early.hasPrefix("https://stub/") && early.hasSuffix(".png"))

        await destination.releaseFirst()
        _ = try await upload.value
        #expect(board.string(forType: .string) == early)
    }

    @Test("By default the link is only copied once the upload finishes")
    func copiesLinkAfterUploadByDefault() async throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let destination = BlockingDestination()
        let coord = ShareCoordinator(pasteboard: board, destination: destination)
        board.clearContents()
        board.setString("before", forType: .string)

        let upload = Task { @MainActor in
            try await coord.upload(file: URL(fileURLWithPath: "/tmp/shot.png"), contentType: "image/png")
        }
        await destination.waitUntilFirstStarts()
        #expect(board.string(forType: .string) == "before")

        await destination.releaseFirst()
        let url = try await upload.value
        #expect(board.string(forType: .string) == url.absoluteString)
    }

    @Test("Every provider knows its public URL before uploading", arguments: [
        ShareConfig(provider: .r2, urlPrefix: "https://cdn.example.com", bucket: "capso", fields: ["accountID": "abc123", "pathPrefix": "shots"]),
        ShareConfig(provider: .s3, urlPrefix: "https://cdn.example.com", bucket: "capso", fields: ["region": "us-east-1", "pathPrefix": "shots"]),
        ShareConfig(provider: .tencentCOS, urlPrefix: "https://cdn.example.com", bucket: "capso-123456", fields: ["region": "ap-guangzhou", "pathPrefix": "shots"]),
        ShareConfig(provider: .aliyunOSS, urlPrefix: "https://cdn.example.com", bucket: "capso", fields: ["region": "oss-cn-hangzhou", "pathPrefix": "shots"]),
    ])
    func publicURLBeforeUpload(config: ShareConfig) throws {
        let destination = try ShareDestinationFactory.make(config: config, accessKey: "AK", secretKey: "SK")
        #expect(destination.publicURL(for: "Ab3x9.png")?.absoluteString == "https://cdn.example.com/shots/Ab3x9.png")
    }

    @Test("Offline policy rejects uploads immediately without calling destination or changing clipboard")
    func offlinePolicyBlocksUpload() async {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let stub = StubDestination()
        let coord = ShareCoordinator(
            pasteboard: board,
            destination: stub,
            networkPolicy: NetworkPolicy(isOffline: true),
            copiesLinkWhenUploadStarts: { true }
        )
        board.clearContents()
        board.setString("untouched", forType: .string)

        await #expect(throws: ShareError.offline) {
            try await coord.upload(file: URL(fileURLWithPath: "/tmp/nonexistent.png"), contentType: "image/png")
        }

        #expect(await stub.uploadCallCount == 0)
        #expect(board.string(forType: .string) == "untouched")
        if case .failed(.offline) = coord.state {} else {
            Issue.record("expected failed(.offline), got \(coord.state)")
        }
    }

    @Test("Offline policy blocks underlying ShareHTTP, S3CompatibleHTTP, and destinations before network I/O")
    func offlinePolicyBlocksUnderlyingTransports() async throws {
        let offline = NetworkPolicy(isOffline: true)
        let missingFile = URL(fileURLWithPath: "/nonexistent/offline-test-\(UUID().uuidString).png")
        let request = URLRequest(url: URL(string: "https://example.invalid/object.png")!)

        await #expect(throws: ShareError.offline) {
            try await ShareHTTP.upload(request: request, file: missingFile, networkPolicy: offline)
        }
        await #expect(throws: ShareError.offline) {
            try await ShareHTTP.data(request: request, networkPolicy: offline)
        }

        let target = S3CompatibleHTTP.r2Target(accountID: "acct", bucket: "bucket", objectKey: "a.png")
        await #expect(throws: ShareError.offline) {
            try await S3CompatibleHTTP.putObject(
                file: missingFile,
                target: target,
                region: "auto",
                accessKeyId: "AK",
                secretAccessKey: "SK",
                contentType: "image/png",
                networkPolicy: offline
            )
        }
        await #expect(throws: ShareError.offline) {
            try await S3CompatibleHTTP.deleteObject(
                target: target,
                region: "auto",
                accessKeyId: "AK",
                secretAccessKey: "SK",
                networkPolicy: offline
            )
        }

        let r2Config = ShareConfig(provider: .r2, urlPrefix: "https://cdn.example.com", bucket: "capso", fields: ["accountID": "acct"])
        let r2 = R2Destination(config: r2Config, accessKey: "AK", secretKey: "SK", networkPolicy: offline)
        await #expect(throws: ShareError.offline) {
            try await r2.validateConfig()
        }
        await #expect(throws: ShareError.offline) {
            try await r2.upload(file: missingFile, key: "a.png", contentType: "image/png")
        }
        await #expect(throws: ShareError.offline) {
            try await r2.delete(key: "a.png")
        }

        let s3Config = ShareConfig(provider: .s3, urlPrefix: "https://cdn.example.com", bucket: "capso", fields: ["region": "us-east-1"])
        let s3 = try ShareDestinationFactory.make(config: s3Config, accessKey: "AK", secretKey: "SK", networkPolicy: offline)
        await #expect(throws: ShareError.offline) {
            try await s3.validateConfig()
        }
        await #expect(throws: ShareError.offline) {
            try await s3.upload(file: missingFile, key: "a.png", contentType: "image/png")
        }
        await #expect(throws: ShareError.offline) {
            try await s3.delete(key: "a.png")
        }

        let cosConfig = ShareConfig(provider: .tencentCOS, urlPrefix: "https://cdn.example.com", bucket: "capso-123456", fields: ["region": "ap-guangzhou"])
        let cos = try ShareDestinationFactory.make(config: cosConfig, accessKey: "AK", secretKey: "SK", networkPolicy: offline)
        await #expect(throws: ShareError.offline) {
            try await cos.validateConfig()
        }

        let ossConfig = ShareConfig(provider: .aliyunOSS, urlPrefix: "https://cdn.example.com", bucket: "capso", fields: ["region": "oss-cn-hangzhou"])
        let oss = try ShareDestinationFactory.make(config: ossConfig, accessKey: "AK", secretKey: "SK", networkPolicy: offline)
        await #expect(throws: ShareError.offline) {
            try await oss.validateConfig()
        }

        let stub = StubDestination()
        await #expect(throws: ShareError.offline) {
            try await stub.validateConfig(networkPolicy: offline)
        }
        #expect(await stub.uploadCallCount == 0)
    }

    private struct ReportingDestination: ShareDestination {
        var onDelete: @Sendable (String) async throws -> Void = { _ in Issue.record("Unexpected deletion") }
        let transfer: @Sendable (UploadEvents) async throws -> URL

        func publicURL(for key: String) -> URL? { nil }
        func upload(file: URL, key: String, contentType: String, events: UploadEvents) async throws -> URL {
            try await transfer(events)
        }
        func delete(key: String) async throws { try await onDelete(key) }
        func validateConfig() async throws {}
    }

    @Test("A cancelled queue slot returns before the active upload finishes and can be retried")
    func cancelQueued() async throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let destination = BlockingDestination()
        let coordinator = ShareCoordinator(pasteboard: board, destination: destination)
        let first = Task { try await coordinator.upload(file: URL(filePath: "/first.png"), contentType: "image/png") }
        await destination.waitUntilFirstStarts()
        let file = URL(filePath: "/next.png")
        let (ready, signal) = AsyncStream<Void>.makeStream()
        let queued = Task {
            signal.yield()
            return try await coordinator.upload(file: file, contentType: "image/png")
        }
        for await _ in ready { break }
        for _ in 0..<10 { queued.cancel() }
        await #expect(throws: CancellationError.self) { try await queued.value }
        if case .uploading = coordinator.state {} else { Issue.record("Lost active upload") }
        #expect(await destination.startedFiles() == ["first.png"])
        await destination.releaseFirst()
        _ = try await first.value
        try await coordinator.upload(file: file, contentType: "image/png")
        #expect(await destination.startedFiles() == ["first.png", "next.png"])
        #expect(await destination.deleted.isEmpty)
    }

    @Test("Cancellation wins before publication, even if a delayed transfer returns success")
    func cancelAtCompletion() async throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let (gate, release) = AsyncStream<Void>.makeStream()
        defer { release.finish() }
        let destination = BlockingDestination(deletionGate: gate)
        let coordinator = ShareCoordinator(pasteboard: board, destination: destination)
        let file = URL(filePath: "/retry.png")
        let transfer = Task {
            try await coordinator.upload(file: file, contentType: "image/png", progress: { _ in }) { _ in
                Issue.record("Cancelled transfer reached the commit callback")
            }
        }
        await destination.waitUntilFirstStarts()
        let changes = board.changeCount
        for _ in 0..<10 { transfer.cancel() }
        #expect(await destination.deleted.isEmpty)
        await destination.releaseFirst()
        let deadline = ContinuousClock.now + .seconds(2)
        while await destination.deleted.isEmpty, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        guard case .idle = coordinator.state else {
            Issue.record("Cancelled upload was published or still holds the queue slot")
            return
        }
        await #expect(throws: CancellationError.self) { try await transfer.value }
        #expect(board.changeCount == changes)
        let retry = Task { try await coordinator.upload(file: file, contentType: "image/png") }
        let url = try await retry.value
        let keys = await destination.keys
        #expect(keys.count == 2)
        #expect(await destination.deleted == Array(keys.prefix(1)))
        #expect(keys.first != file.lastPathComponent)
        #expect(Set(keys).count == 2)
        release.finish()
        retry.cancel()
        guard case .succeeded(let published) = coordinator.state else {
            Issue.record("Late cancellation undid success")
            return
        }
        #expect(published == url)
    }

    @Test("A cancellation after commit cannot undo publication", arguments: ["png", "mp4"])
    func cancellationAfterCommit(_ ext: String) async throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let destination = BlockingDestination()
        let coordinator = ShareCoordinator(pasteboard: board, destination: destination)
        let task = Task {
            var committed: [URL] = []
            let link = try await coordinator.upload(
                file: URL(filePath: "/capture.\(ext)"), contentType: ext == "png" ? "image/png" : "video/mp4",
                progress: { _ in }
            ) { url in
                committed.append(url)
                // Cancel in the same turn, before the caller can resume.
                withUnsafeCurrentTask { $0?.cancel() }
            }
            #expect(Task.isCancelled)
            #expect(committed == [link])
            return link
        }
        await destination.waitUntilFirstStarts()
        await destination.releaseFirst()
        let link = try await task.value
        guard case .succeeded(let published) = coordinator.state else {
            Issue.record("Commit was lost")
            return
        }
        #expect(published == link)
        #expect(board.string(forType: .string) == link.absoluteString)
        #expect(await destination.deleted.isEmpty)
    }

    @Test("A rejected commit cleans up only its own file and early copy", arguments: [false, true])
    func rejectedCommit(_ copiedAgain: Bool) async throws {
        enum Rejection: Error { case declined }
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let destination = BlockingDestination()
        let coordinator = ShareCoordinator(pasteboard: board, destination: destination) { true }
        let task = Task {
            try await coordinator.upload(
                file: URL(filePath: "/capture.mp4"), contentType: "video/mp4", progress: { _ in }
            ) { _ in throw Rejection.declined }
        }
        await destination.waitUntilFirstStarts()
        let keys = await destination.keys
        #expect(keys.count == 1)
        #expect(board.string(forType: .string) == keys.first.flatMap { destination.publicURL(for: $0)?.absoluteString })
        if copiedAgain {
            board.clearContents()
            board.setString("new copy", forType: .string)
        }
        await destination.releaseFirst()
        await #expect(throws: Rejection.self) { try await task.value }
        guard case .failed = coordinator.state else {
            Issue.record("Rejected commit did not report failure")
            return
        }
        let deadline = ContinuousClock.now + .seconds(2)
        while await destination.deleted.isEmpty, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(await destination.deleted == keys)
        #expect(board.string(forType: .string) == (copiedAgain ? "new copy" : nil))
    }

    @Test("Cancellation before transmission does not delete anything")
    func cancelBeforeSending() async {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let destination = ReportingDestination { events in
            events.report(sent: 0, total: 100)
            #expect(!events.requestWasSent)
            throw CancellationError()
        }
        let coordinator = ShareCoordinator(pasteboard: board, destination: destination)
        await #expect(throws: CancellationError.self) {
            try await coordinator.upload(file: URL(filePath: "/shot.png"), contentType: "image/png")
        }
        if case .idle = coordinator.state {} else { Issue.record("Cancellation was reported as failure") }
    }

    @Test("Deletion errors do not interrupt bounded cleanup after a disconnect")
    func cancelAfterSending() async throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let attempts = Mutex(0)
        let destination = ReportingDestination(onDelete: { _ in
            attempts.withLock { $0 += 1 }
            throw ShareError.network(underlying: "Delete failed")
        }) { events in
            events.report(sent: 1, total: 2)
            throw URLError(.cancelled)
        }
        let coordinator = ShareCoordinator(pasteboard: board, destination: destination)
        coordinator.cleanupDelay = { _ in }
        await #expect(throws: CancellationError.self) {
            try await coordinator.upload(file: URL(filePath: "/shot.png"), contentType: "image/png")
        }
        let deadline = ContinuousClock.now + .seconds(2)
        while attempts.withLock({ $0 }) < 3, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(attempts.withLock { $0 } == 3)
        if case .idle = coordinator.state {} else { Issue.record("Cleanup failure changed upload state") }
    }

    @Test("A server commit after either delete is removed without touching the retry", arguments: [1, 2])
    func lateCommit(after attempt: Int) async throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let server = Mutex((deleted: [String](), stored: Set(["unrelated"])))
        let waits = Mutex<[Duration]>([])
        let (gate, resume) = AsyncStream<Void>.makeStream()
        defer { resume.finish() }
        let calls = Mutex(0)
        let destination = ReportingDestination(onDelete: { key in
            server.withLock { state in
                state.deleted.append(key)
                state.stored.remove(key)
                if state.deleted.count == attempt { state.stored.insert(key) }
            }
        }) { events in
            if calls.withLock({ $0 += 1; return $0 == 1 }) {
                events.report(sent: 100, total: 100)
                throw URLError(.cancelled)
            }
            return URL(string: "https://example.invalid/retry.png")!
        }
        let coordinator = ShareCoordinator(pasteboard: board, destination: destination)
        coordinator.cleanupDelay = { delay in
            waits.withLock { $0.append(delay) }
            if delay == .seconds(5) { for await _ in gate { break } }
        }
        let file = URL(filePath: "/shot.png")
        await #expect(throws: CancellationError.self) {
            try await coordinator.upload(file: file, contentType: "image/png")
        }
        let retry = try await coordinator.upload(file: file, contentType: "image/png")
        server.withLock { _ = $0.stored.insert(retry.lastPathComponent) }
        resume.finish()
        let deadline = ContinuousClock.now + .seconds(2)
        while server.withLock({ $0.deleted.count }) < 3, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(waits.withLock { $0 } == [.seconds(5), .seconds(25)])
        let deleted = server.withLock { $0.deleted }
        #expect(deleted.count == 3)
        #expect(Set(deleted).count == 1)
        #expect(server.withLock { $0.stored } == Set(["unrelated", "retry.png"]))
        guard case .succeeded(let link) = coordinator.state else {
            Issue.record("Cleanup interfered with the retry")
            return
        }
        #expect(link == retry)
    }

    @Test("Cancelling clears only the original early copy", arguments: [nil, "other", "same"] as [String?])
    func cancelEarlyCopy(replacement: String?) async throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let destination = BlockingDestination()
        let coordinator = ShareCoordinator(pasteboard: board, destination: destination, copiesLinkWhenUploadStarts: { true })
        let transfer = Task { try await coordinator.upload(file: URL(filePath: "/shot.png"), contentType: "image/png") }
        await destination.waitUntilFirstStarts()
        let link = board.string(forType: .string)
        let key = await destination.keys.first
        #expect(link == key.map { "https://stub/" + $0 })
        let expected = replacement == "same" ? link : replacement
        if let expected {
            board.clearContents()
            board.setString(expected, forType: .string)
        }
        transfer.cancel()
        await destination.releaseFirst()
        await #expect(throws: CancellationError.self) { try await transfer.value }
        #expect(board.string(forType: .string) == expected)
    }

    @Test("A link discovered during transfer is copied at most once", arguments: [true, false])
    func discoveredLink(early: Bool) async throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let url = URL(string: "https://example.invalid/ready")!
        let changes = board.changeCount
        let checkCopy: @MainActor @Sendable () -> Void = {
            if early {
                #expect(board.string(forType: .string) == url.absoluteString)
                board.clearContents()
                board.setString("new selection", forType: .string)
            } else {
                #expect(board.changeCount == changes)
            }
        }
        let destination = ReportingDestination { events in
            await events.linkReady(url)
            await checkCopy()
            await events.linkReady(url)
            return url
        }
        let coordinator = ShareCoordinator(pasteboard: board, destination: destination, copiesLinkWhenUploadStarts: { early })
        let result = try await coordinator.upload(file: URL(filePath: "/shot.png"), contentType: "image/png")
        #expect(result == url)
        #expect(board.string(forType: .string) == (early ? "new selection" : url.absoluteString))
    }

    @Test(arguments: [0, 1, 2])
    func cancellationAfterPublicationKeepsHistoryWithoutCopying(mode: Int) async throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let link = URL(string: "https://example.invalid/s/published")!
        // Xcode 26.6 rejects a local Mutex captured by the nested main actor closure.
        final class Notices: Sendable { let count = Mutex(0) }
        let notices = Notices()
        let replace: @MainActor @Sendable () -> Void = {
            if mode == 2 { board.clearContents(); board.setString("new", forType: .string) }
        }
        let destination = ReportingDestination { events in
            await events.linkReady(link)
            await replace()
            events.published(cancellationRequested: mode == 0, onLateCancel: {
                notices.count.withLock { $0 += 1 }
            }, discard: { Issue.record("Discarded a published link") })
            if mode != 0 { withUnsafeCurrentTask { $0?.cancel() } }
            return link
        }
        let coordinator = ShareCoordinator(pasteboard: board, destination: destination, copiesLinkWhenUploadStarts: { mode != 0 })
        let task = Task {
            var saved: URL?
            try await coordinator.upload(file: URL(filePath: "/shot.png"), contentType: "image/png", progress: { _ in }) {
                saved = $0
            }
            return saved
        }
        #expect(try await task.value == link)
        #expect(notices.count.withLock { $0 } == 1)
        #expect(board.string(forType: .string) == (mode == 2 ? "new" : nil))
    }

    @Test("A failed transfer leaves an early link alone")
    func failureAfterEarlyLink() async {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let url = URL(string: "https://example.invalid/early")!
        let destination = ReportingDestination { events in
            await events.linkReady(url)
            throw ShareError.network(underlying: "Transfer failed")
        }
        let coordinator = ShareCoordinator(pasteboard: board, destination: destination, copiesLinkWhenUploadStarts: { true })
        await #expect(throws: ShareError.self) {
            try await coordinator.upload(file: URL(filePath: "/shot.png"), contentType: "image/png")
        }
        #expect(board.string(forType: .string) == url.absoluteString)
    }

    @Test("The file delegate reports cumulative bytes rather than the last chunk")
    func byteProgress() {
        let events = UploadEvents()
        let delegate = UploadDelegate(events)
        let task = URLSession.shared.dataTask(with: URL(string: "https://example.invalid/bytes")!)
        delegate.urlSession(.shared, task: task, didSendBodyData: 32, totalBytesSent: 128,
                            totalBytesExpectedToSend: 512)
        #expect(events.latest?.sent == 128)
        #expect(events.latest?.total == 512)
        #expect(events.latest?.fraction == 0.25)
        #expect(events.requestWasSent)
    }

    @Test("Bytes sent with no known length still require cleanup on cancellation")
    func unknownBodyLength() {
        let events = UploadEvents()
        let delegate = UploadDelegate(events)
        let task = URLSession.shared.dataTask(with: URL(string: "https://example.invalid/bytes")!)
        delegate.urlSession(.shared, task: task, didSendBodyData: 32, totalBytesSent: 32,
                            totalBytesExpectedToSend: NSURLSessionTransferSizeUnknown)
        #expect(events.requestWasSent)
        #expect(events.latest == nil)
    }

    @Test("A link known only at completion is copied even when early copying is enabled")
    func finalLink() async throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let url = URL(string: "https://example.invalid/final")!
        let changes = board.changeCount
        let checkCopy: @MainActor @Sendable () -> Void = { #expect(board.changeCount == changes) }
        let destination = ReportingDestination { events in
            await checkCopy()
            events.report(sent: 20, total: 100)
            events.report(sent: 100, total: 100)
            return url
        }
        let coordinator = ShareCoordinator(pasteboard: board, destination: destination, copiesLinkWhenUploadStarts: { true })
        var values = [Double]()
        try await coordinator.upload(file: URL(filePath: "/shot.png"), contentType: "image/png") {
            values.append($0.fraction)
        }
        #expect(values.last == 1)
        #expect(values == values.sorted())
        #expect(board.string(forType: .string) == url.absoluteString)
    }

    @Test("Byte progress rejects regressions and throttles updates before dispatch")
    func progressSamples() {
        let samples = Mutex<[Int64]>([])
        let events = UploadEvents(progress: { value in samples.withLock { $0.append(value.sent) } })
        let start = ContinuousClock.now
        for sent in 1...99 {
            events.report(sent: Int64(sent), total: 100, now: start + .milliseconds(sent))
        }
        events.report(sent: 55, total: 100, now: start + .milliseconds(101))
        events.report(sent: 20, total: 100, now: start + .milliseconds(210))
        events.report(sent: 90, total: 90, now: start + .milliseconds(220))
        events.report(sent: 98, total: 100, now: start + .milliseconds(230))
        events.report(sent: 100, total: 100, now: start + .milliseconds(231))
        events.report(sent: 100, total: 100, now: start + .milliseconds(232))
        #expect(samples.withLock { $0 } == [1, 55, 98, 100])
    }

    private final class StalledRequest: URLProtocol, @unchecked Sendable {
        static let started = Mutex(false)
        static let stopped = Mutex(false)
        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
        override func startLoading() { Self.started.withLock { $0 = true } }
        override func stopLoading() { Self.stopped.withLock { $0 = true } }
    }

    @Test("Cancelling in flight stops the underlying file request and clears the early copy")
    func cancelRequest() async throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StalledRequest.self]
        configuration.timeoutIntervalForRequest = 5
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let url = URL(string: "https://example.invalid/early")!
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data(repeating: 42, count: 512).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let destination = ReportingDestination(onDelete: { _ in
            #expect(StalledRequest.stopped.withLock { $0 })
        }) { events in
            await events.linkReady(url)
            var request = URLRequest(url: url)
            request.httpMethod = "PUT"
            _ = try await session.upload(for: request, fromFile: file, delegate: UploadDelegate(events))
            return url
        }
        let coordinator = ShareCoordinator(pasteboard: board, destination: destination, copiesLinkWhenUploadStarts: { true })
        let transfer = Task { try await coordinator.upload(file: file, contentType: "image/png") }
        let startedDeadline = ContinuousClock.now + .seconds(2)
        while !StalledRequest.started.withLock({ $0 }), ContinuousClock.now < startedDeadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(StalledRequest.started.withLock { $0 })
        #expect(board.string(forType: .string) == url.absoluteString)
        for _ in 0..<20 { transfer.cancel() }
        await #expect(throws: CancellationError.self) { try await transfer.value }
        let stoppedDeadline = ContinuousClock.now + .seconds(2)
        while !StalledRequest.stopped.withLock({ $0 }), ContinuousClock.now < stoppedDeadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(StalledRequest.stopped.withLock { $0 })
        if case .idle = coordinator.state {} else { Issue.record("Cancellation was reported as failure") }
        #expect(board.string(forType: .string) == nil)
    }
}
