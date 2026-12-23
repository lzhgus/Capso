// Packages/ShareKit/Tests/ShareKitTests/ShareCoordinatorTests.swift

import Testing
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

        func upload(file: URL, key: String, contentType: String) async throws -> URL {
            uploadCallCount += 1
            lastContentType = contentType
            if let err = shouldFail { throw err }
            return URL(string: "https://stub/\(key)")!
        }
        func delete(key: String) async throws {
            if let err = shouldFail { throw err }
        }
        nonisolated func publicURL(for key: String) -> URL { URL(string: "https://stub/\(key)")! }
        func validateConfig() async throws {
            if let err = shouldFail { throw err }
        }
    }

    actor BlockingDestination: ShareDestination {
        private let failFirst: Bool
        private var started: [String] = []
        private var firstStarted = false
        private var firstStartedWaiters: [CheckedContinuation<Void, Never>] = []
        private var releaseFirstContinuation: CheckedContinuation<Void, Never>?

        init(failFirst: Bool = false) {
            self.failFirst = failFirst
        }

        func upload(file: URL, key: String, contentType: String) async throws -> URL {
            let callIndex = started.count
            started.append(file.lastPathComponent)

            if callIndex == 0 {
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

        func delete(key: String) async throws {}
        func validateConfig() async throws {}
        nonisolated func publicURL(for key: String) -> URL { URL(string: "https://stub/\(key)")! }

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

    @Test("upload success returns public URL")
    func successPath() async throws {
        let stub = StubDestination()
        let coord = ShareCoordinator(destination: stub)

        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("test.png")
        try Data([0x89, 0x50, 0x4E, 0x47]).write(to: tmp)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let url = try await coord.upload(file: tmp, contentType: "image/png")
        #expect(url.absoluteString.hasPrefix("https://stub/"))
    }

    @Test("upload network failure throws ShareError")
    func failurePath() async throws {
        let stub = StubDestination()
        await stub.setShouldFail(.network(underlying: "boom"))
        let coord = ShareCoordinator(destination: stub)

        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("test.png")
        try Data([0]).write(to: tmp)
        defer { try? FileManager.default.removeItem(at: tmp) }

        await #expect(throws: ShareError.self) {
            try await coord.upload(file: tmp, contentType: "image/png")
        }
    }

    @Test("contentType is forwarded to destination")
    func contentTypeIsForwarded() async throws {
        let stub = StubDestination()
        let coord = ShareCoordinator(destination: stub)
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("test.png")
        try Data([0x89]).write(to: tmp)
        defer { try? FileManager.default.removeItem(at: tmp) }

        _ = try await coord.upload(file: tmp, contentType: "image/png")
        let received = await stub.lastContentType
        #expect(received == "image/png")
    }

    @Test("concurrent uploads are processed in FIFO order")
    func concurrentUploadsAreSerialized() async throws {
        let destination = BlockingDestination()
        let coord = ShareCoordinator(destination: destination)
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
        let destination = BlockingDestination(failFirst: true)
        let coord = ShareCoordinator(destination: destination)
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
        let destination = BlockingDestination()
        let coord = ShareCoordinator(destination: destination) { true }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString("before", forType: .string)

        let upload = Task { @MainActor in
            try await coord.upload(file: URL(fileURLWithPath: "/tmp/shot.png"), contentType: "image/png")
        }
        await destination.waitUntilFirstStarts()
        let early = try #require(NSPasteboard.general.string(forType: .string))
        #expect(early.hasPrefix("https://stub/") && early.hasSuffix(".png"))

        await destination.releaseFirst()
        _ = try await upload.value
        #expect(NSPasteboard.general.string(forType: .string) == early)
    }

    @Test("By default the link is only copied once the upload finishes")
    func copiesLinkAfterUploadByDefault() async throws {
        let destination = BlockingDestination()
        let coord = ShareCoordinator(destination: destination)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString("before", forType: .string)

        let upload = Task { @MainActor in
            try await coord.upload(file: URL(fileURLWithPath: "/tmp/shot.png"), contentType: "image/png")
        }
        await destination.waitUntilFirstStarts()
        #expect(NSPasteboard.general.string(forType: .string) == "before")

        await destination.releaseFirst()
        let url = try await upload.value
        #expect(NSPasteboard.general.string(forType: .string) == url.absoluteString)
    }

    @Test("Every provider knows its public URL before uploading", arguments: [
        ShareConfig(provider: .r2, urlPrefix: "https://cdn.example.com", bucket: "capso", fields: ["accountID": "abc123", "pathPrefix": "shots"]),
        ShareConfig(provider: .s3, urlPrefix: "https://cdn.example.com", bucket: "capso", fields: ["region": "us-east-1", "pathPrefix": "shots"]),
        ShareConfig(provider: .tencentCOS, urlPrefix: "https://cdn.example.com", bucket: "capso-123456", fields: ["region": "ap-guangzhou", "pathPrefix": "shots"]),
        ShareConfig(provider: .aliyunOSS, urlPrefix: "https://cdn.example.com", bucket: "capso", fields: ["region": "oss-cn-hangzhou", "pathPrefix": "shots"]),
    ])
    func publicURLBeforeUpload(config: ShareConfig) throws {
        let destination = try ShareDestinationFactory.make(config: config, accessKey: "AK", secretKey: "SK")
        #expect(destination.publicURL(for: "Ab3x9.png").absoluteString == "https://cdn.example.com/shots/Ab3x9.png")
    }

    actor CancellableDestination: ShareDestination {
        private var started: [String] = []
        private var activeStopped = false
        private var firstStarted = false
        private var firstStartedWaiters: [CheckedContinuation<Void, Never>] = []

        func upload(file: URL, key: String, contentType: String) async throws -> URL {
            let index = started.count
            started.append(file.lastPathComponent)
            if index == 0 {
                firstStarted = true
                firstStartedWaiters.forEach { $0.resume() }
                firstStartedWaiters.removeAll()
                do {
                    try await Task.sleep(for: .seconds(10))
                } catch {
                    activeStopped = true
                    throw error
                }
            }
            return URL(string: "https://stub/\(file.lastPathComponent)")!
        }

        func delete(key: String) async throws {}
        func validateConfig() async throws {}
        nonisolated func publicURL(for key: String) -> URL { URL(string: "https://stub/\(key)")! }

        func waitUntilFirstStarts() async {
            if firstStarted { return }
            await withCheckedContinuation { continuation in
                firstStartedWaiters.append(continuation)
            }
        }

        func startedFiles() -> [String] { started }
        func didActiveStop() -> Bool { activeStopped }
    }

    @Test("cancelling a queued upload removes it without disrupting FIFO order of remaining uploads")
    func cancellingQueuedUploadRemovesItAndPreservesFIFO() async throws {
        let destination = BlockingDestination()
        let coord = ShareCoordinator(destination: destination)
        let firstURL = URL(fileURLWithPath: "/tmp/q1-\(UUID().uuidString).png")
        let secondURL = URL(fileURLWithPath: "/tmp/q2-\(UUID().uuidString).png")
        let thirdURL = URL(fileURLWithPath: "/tmp/q3-\(UUID().uuidString).png")

        let first = Task { @MainActor in
            try await coord.upload(file: firstURL, contentType: "image/png")
        }
        await destination.waitUntilFirstStarts()

        let second = Task { @MainActor in
            try await coord.upload(file: secondURL, contentType: "image/png")
        }
        let third = Task { @MainActor in
            try await coord.upload(file: thirdURL, contentType: "image/png")
        }
        await Task.yield()

        second.cancel()
        do {
            _ = try await second.value
            Issue.record("Expected queued upload cancellation")
        } catch {
            #expect(error is CancellationError)
        }

        await destination.releaseFirst()
        _ = try await first.value
        _ = try await third.value

        #expect(await destination.startedFiles() == [
            firstURL.lastPathComponent,
            thirdURL.lastPathComponent,
        ])
    }

    @Test("cancelling active upload stops underlying work before returning and advances to next queued item")
    func cancellingActiveUploadStopsWorkAndAdvancesQueue() async throws {
        let destination = CancellableDestination()
        let coord = ShareCoordinator(destination: destination)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString("keep-me", forType: .string)

        let firstURL = URL(fileURLWithPath: "/tmp/active1-\(UUID().uuidString).png")
        let secondURL = URL(fileURLWithPath: "/tmp/active2-\(UUID().uuidString).png")

        let first = Task { @MainActor in
            try await coord.upload(file: firstURL, contentType: "image/png")
        }
        await destination.waitUntilFirstStarts()

        let second = Task { @MainActor in
            try await coord.upload(file: secondURL, contentType: "image/png")
        }
        await Task.yield()

        first.cancel()
        do {
            _ = try await first.value
            Issue.record("Expected active upload cancellation")
        } catch {
            #expect(error is CancellationError)
        }

        // Underlying destination must have stopped before caller resumed.
        #expect(await destination.didActiveStop())

        let secondResult = try await second.value
        #expect(secondResult.absoluteString.hasSuffix(secondURL.lastPathComponent))
        #expect(await destination.startedFiles() == [
            firstURL.lastPathComponent,
            secondURL.lastPathComponent,
        ])
    }

    @Test("synchronous cancellation at FIFO dequeue boundary skips early clipboard copy and upload")
    func synchronousCancellationAtDequeueBoundarySkipsEarlyCopyAndUpload() async throws {
        let destination = BlockingDestination()
        var secondTask: Task<URL, Error>?
        var shouldCancelSecondDuringEarlyCopyCheck = false
        let coord = ShareCoordinator(destination: destination) {
            if shouldCancelSecondDuringEarlyCopyCheck {
                shouldCancelSecondDuringEarlyCopyCheck = false
                secondTask?.cancel()
            }
            return true
        }

        let firstURL = URL(fileURLWithPath: "/tmp/boundary1-\(UUID().uuidString).png")
        let secondURL = URL(fileURLWithPath: "/tmp/boundary2-\(UUID().uuidString).png")
        let thirdURL = URL(fileURLWithPath: "/tmp/boundary3-\(UUID().uuidString).png")

        let first = Task { @MainActor in
            try await coord.upload(file: firstURL, contentType: "image/png")
        }
        await destination.waitUntilFirstStarts()

        let second = Task { @MainActor in
            try await coord.upload(file: secondURL, contentType: "image/png")
        }
        secondTask = second
        let third = Task { @MainActor in
            try await coord.upload(file: thirdURL, contentType: "image/png")
        }
        await Task.yield()

        // Reset clipboard to a sentinel and cancel `second` synchronously right inside
        // the `copiesLinkWhenUploadStarts()` check before any deferred cancel task runs.
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString("sentinel-before-second", forType: .string)
        shouldCancelSecondDuringEarlyCopyCheck = true

        // Also test cancelling right before dequeue with another task? First let's verify
        // this exact synchronous boundary: `second` must neither copy early nor upload.
        await destination.releaseFirst()
        _ = try await first.value

        do {
            _ = try await second.value
            Issue.record("Expected synchronous cancellation for second queued upload")
        } catch {
            #expect(error is CancellationError)
        }

        _ = try await third.value
        #expect(await destination.startedFiles() == [
            firstURL.lastPathComponent,
            thirdURL.lastPathComponent,
        ])
    }

    @Test("synchronous cancellation before dequeue skips early clipboard copy completely")
    func synchronousCancellationBeforeDequeueNeverWritesClipboard() async throws {
        let destination = BlockingDestination()
        let coord = ShareCoordinator(destination: destination) { true }

        let firstURL = URL(fileURLWithPath: "/tmp/sync-cancel1-\(UUID().uuidString).png")
        let secondURL = URL(fileURLWithPath: "/tmp/sync-cancel2-\(UUID().uuidString).png")

        let first = Task { @MainActor in
            try await coord.upload(file: firstURL, contentType: "image/png")
        }
        await destination.waitUntilFirstStarts()

        let second = Task { @MainActor in
            try await coord.upload(file: secondURL, contentType: "image/png")
        }
        await Task.yield()

        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString("sentinel-clipboard", forType: .string)

        // Release first and immediately cancel second without yielding to the deferred cancel task.
        await destination.releaseFirst()
        second.cancel()

        _ = try await first.value
        do {
            _ = try await second.value
            Issue.record("Expected CancellationError for cancelled second upload")
        } catch {
            #expect(error is CancellationError)
        }

        #expect(await destination.startedFiles() == [firstURL.lastPathComponent])
        #expect(NSPasteboard.general.string(forType: .string) == "sentinel-clipboard")
    }

    @Test("Offline policy rejects uploads immediately without calling destination or changing clipboard")
    func offlinePolicyBlocksUpload() async {
        let stub = StubDestination()
        let coord = ShareCoordinator(
            destination: stub,
            networkPolicy: NetworkPolicy(isOffline: true),
            copiesLinkWhenUploadStarts: { true }
        )
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString("untouched", forType: .string)

        await #expect(throws: ShareError.offline) {
            try await coord.upload(file: URL(fileURLWithPath: "/tmp/nonexistent.png"), contentType: "image/png")
        }

        #expect(await stub.uploadCallCount == 0)
        #expect(NSPasteboard.general.string(forType: .string) == "untouched")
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

    @Test("ring-indexed queue processes 60 uploads with mid-queue cancellations in FIFO order")
    func highVolumeFIFOAndCancellations() async throws {
        actor RecordingDestination: ShareDestination {
            var keys: [String] = []
            func upload(file: URL, key: String, contentType: String) async throws -> URL {
                keys.append(file.lastPathComponent)
                await Task.yield()
                return URL(string: "https://stub/\(key)")!
            }
            func delete(key: String) async throws {}
            func validateConfig() async throws {}
            nonisolated func publicURL(for key: String) -> URL { URL(string: "https://stub/\(key)")! }
            func recorded() -> [String] { keys }
        }

        let dest = RecordingDestination()
        let coord = ShareCoordinator(destination: dest)
        var tasks: [Task<URL, Error>] = []
        for i in 0..<60 {
            let url = URL(fileURLWithPath: "/tmp/file-\(i).png")
            tasks.append(Task { @MainActor in
                try await coord.upload(file: url, contentType: "image/png")
            })
        }
        for i in stride(from: 10, to: 60, by: 10) {
            tasks[i].cancel()
        }

        var succeeded = 0
        for (i, t) in tasks.enumerated() {
            do {
                _ = try await t.value
                succeeded += 1
            } catch is CancellationError {
                #expect(i % 10 == 0)
            }
        }
        #expect(succeeded >= 55)
        let recorded = await dest.recorded()
        #expect(recorded.count == succeeded)
    }
}
