import Darwin
import Foundation
import Testing
import os
@testable import AccountKit

@Suite(.serialized)
struct UploadTests {
    @Test(arguments: ["recovered", "rejected", "expired", "offline"])
    func retryConfirmsOriginalSubmissionWithoutStagingOrAnotherStart(_ outcome: String) async throws {
        let s = try UploadTestServer(size: 4)
        let session = try await s.makeSession()
        let uploader = s.uploader(session: session)
        s.log.withLock { $0.timeouts = 6 }
        do {
            _ = try await uploader.upload(file: s.file, type: "video/quicktime", trackCompletion: true)
            Issue.record("Expected an unconfirmed upload")
        } catch let receipt as UploadConfirmation {
            try FileManager.default.removeItem(at: s.file)
            let id = try #require(s.snapshot.ids.first)
            switch outcome {
            case "expired":
                let calls = s.snapshot.calls
                s.f.advance(86400)
                await #expect(throws: UploadError.expired) { try await uploader.confirm(receipt) }
                #expect(s.snapshot.calls == calls)
            case "rejected":
                s.log.withLock { $0.reject = (410, "expired", nil) }
                #expect(try await uploader.confirm(receipt) == nil)
                #expect(try s.records.records(now: s.f.now()).isEmpty)
            default:
                if outcome == "recovered" {
                    #expect(await uploader.confirmPending().first?.id == id)
                } else {
                    s.log.withLock { $0.timeouts = 6 }
                    await #expect(throws: UploadError.unavailable) { try await uploader.confirm(receipt) }
                    #expect(Array(s.f.sleeps.suffix(5)) == [10, 10, 10, 10, 16])
                }
                let calls = s.snapshot.calls
                s.f.advance(9)
                await #expect(throws: UploadError.busy) { try await uploader.confirm(receipt) }
                #expect(await uploader.confirmPending().isEmpty)
                #expect(s.snapshot.calls == calls)
                s.f.advance(1)
                #expect(try await uploader.confirm(receipt)?.id == id)
            }
            #expect(Set(s.snapshot.ids) == [id])
            #expect(s.snapshot.calls.filter { $0 == "start" }.count == 1)
            #expect(s.snapshot.puts == [1])
        }
    }

    @Test(arguments: [true, false])
    func recoverPublicationWithoutOriginalFile(expired: Bool) async throws {
        let s = try UploadTestServer(size: 4)
        let session = try await s.makeSession()
        let uploader = s.uploader(session: session)
        let item = UploadHistory(id: UUID(), version: "raw")
        s.log.withLock { $0.pause = "complete"; $0.timeouts = 6 }
        let task = Task { try await uploader.upload(file: s.file, type: "video/quicktime", history: item) }
        try await s.wait { $0.started }
        task.cancel()
        s.log.withLock { $0.pause = nil }
        await #expect(throws: UploadError.completionPending) { try await task.value }
        let pending = try #require(try s.records.records(now: s.f.now()).first)
        #expect(pending.cancellationRequested == true)
        try FileManager.default.removeItem(at: s.file)
        if expired { s.f.advance(86400) }
        s.log.withLock { $0.calls = [] }
        let next = s.uploader(session: session)
        let result = await next.confirmPending()
        #expect(result.count == (expired ? 0 : 1))
        if !expired {
            #expect(result.first?.cancellationRequested == true)
            #expect(result.first?.history == item)
            #expect(result.first?.kind == .originalRecording && result.first?.bytes == s.size)
            #expect(result.first?.id == pending.id)
        }
        #expect(await next.confirmPending().isEmpty)
        #expect(s.snapshot.calls == (expired ? [] : ["complete"]))
        #expect(s.snapshot.puts == [1])
    }

    @Test(arguments: [true, false])
    func reexportRetiresEarlierTransferFirst(cancelFails: Bool) async throws {
        let s = try UploadTestServer(size: 3)
        let session = try await s.makeSession()
        let client = s.uploader(session: session)
        let history = UploadHistory(id: UUID(), version: "raw")
        s.log.withLock { $0.putErrors = Array(repeating: 500, count: 6) }
        await #expect(throws: UploadError.unavailable) {
            try await client.upload(file: s.file, type: "video/quicktime", history: history)
        }
        let copy = s.dir.appending(path: "new.mov")
        try FileManager.default.copyItem(at: s.file, to: copy)
        s.log.withLock { $0.calls = []; $0.failCancel = cancelFails }
        _ = try await client.upload(file: copy, type: "video/quicktime", history: history)
        #expect(s.snapshot.calls == ["cancel", "start", "complete"])
        #expect(try s.records.records(now: s.f.now()).count == (cancelFails ? 1 : 0))
    }

    @Test(arguments: [true, false])
    func nextUploadReclaimsOnlyAbandonedTemporarySources(temporary: Bool) async throws {
        let s = try UploadTestServer(size: 3)
        let session = try await s.makeSession()
        let client = s.uploader(session: session)
        s.log.withLock { $0.putErrors = Array(repeating: 500, count: 6) }
        await #expect(throws: UploadError.unavailable) {
            try await client.upload(file: s.file, type: "video/quicktime", history: .init(id: UUID()),
                                    temporarySource: temporary)
        }
        let old = try #require(s.records.records(now: s.f.now()).first)
        #expect((old.temporaryWorkspace != nil) == temporary)
        let copy = s.dir.appending(path: "next.mov")
        try FileManager.default.copyItem(at: s.file, to: copy)
        if temporary { try FileManager.default.removeItem(at: s.file) }
        let next = s.uploader(session: session)
        await next.cleanup()
        s.log.withLock { $0.calls = [] }
        // A new snapshot can share the original's history ID, but not its bytes.
        let history = temporary ? UploadHistory(id: UUID()) : old.history
        _ = try await next.upload(file: copy, type: "video/quicktime", history: history, temporarySource: true)
        #expect(s.snapshot.calls == (temporary ? ["cancel", "start", "complete"] : ["start", "complete"]))
        #expect(s.snapshot.cancelled == (temporary ? [old.id] : []))
        if !temporary {
            let resumed = try await s.run(next)
            #expect(resumed.id == old.id)
        }
    }

    @Test func startupSweepsCrashedWorkspaceAndReclaimsOnlyUnsubmittedCopies() async throws {
        let s = try UploadTestServer(size: 4)
        let client = s.uploader(session: try await s.makeSession())
        try s.records.prepare()
        var abandoned = record(created: s.f.now())
        abandoned.history = .init(id: UUID())
        let workspace = UUID()
        abandoned.temporaryWorkspace = workspace
        let directory = s.root.appending(path: workspace.uuidString + ".parts")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        try s.records.save(abandoned)
        var pending = record(created: s.f.now())
        pending.temporaryWorkspace = UUID()
        pending.phase = .completing
        try s.records.save(pending)
        await client.cleanup()
        #expect(!FileManager.default.fileExists(atPath: directory.path))
        #expect(s.snapshot.calls.isEmpty)
        #expect(await client.cancelAbandoned { _ in false })
        #expect(s.snapshot.cancelled == [abandoned.id])
        #expect(try s.records.records(now: s.f.now()).map(\.id) == [pending.id])
    }

    @Test func liveTemporaryWorkspaceAndPendingPublicationAreNotReclaimed() async throws {
        let s = try UploadTestServer(size: 4)
        let session = try await s.makeSession()
        let client = s.uploader(session: session)
        let other = s.uploader(session: session)
        s.log.withLock { $0.pause = "put"; $0.timeouts = 6 }
        let job = Task {
            try await client.upload(file: s.file, type: "video/quicktime", history: .init(id: UUID()),
                                    temporarySource: true)
        }
        try await s.wait { $0.inflight > 0 }
        await other.cleanup()
        #expect(await !other.cancelAbandoned { _ in true })
        s.log.withLock { $0.pause = nil }
        await #expect(throws: UploadError.completionPending) { try await job.value }
        await other.cleanup()
        #expect(await !other.cancelAbandoned { _ in true })
        let copy = s.dir.appending(path: "next.mov")
        try FileManager.default.copyItem(at: s.file, to: copy)
        _ = try await s.run(other, file: copy)
        #expect(s.snapshot.cancelled.isEmpty)
        #expect(try s.records.records(now: s.f.now()).map(\.phase) == [.completing])
        #expect(await other.confirmPending().count == 1)
    }

    @Test func onlyKnownAbandonedTransfersAreReleased() async throws {
        let s = try UploadTestServer(size: 5)
        let session = try await s.makeSession()
        let client = s.uploader(session: session)
        try s.records.prepare()
        var stale = record(created: s.f.now())
        stale.history = .init(id: UUID())
        let history = stale.history
        try s.records.save(stale)
        let draft = record(created: s.f.now())
        try s.records.save(draft)
        var unknown = record(created: s.f.now())
        unknown.history = .init(id: UUID())
        try s.records.save(unknown)
        #expect(await client.cancelAbandoned { $0 == history })
        #expect(Set(s.snapshot.cancelled) == [stale.id, draft.id])
        #expect(try s.records.records(now: s.f.now()).map(\.id) == [unknown.id])
    }

    @Test func slotPressureCannotRetireAnActiveDraft() async throws {
        let s = try UploadTestServer(size: 5)
        let client = s.uploader(session: try await s.makeSession())
        s.log.withLock { $0.pause = "put" }
        let job = Task { try await s.run(client) }
        try await s.wait { $0.inflight > 0 }
        #expect(await !client.cancelAbandoned { _ in true })
        #expect(s.snapshot.cancelled.isEmpty)
        s.log.withLock { $0.pause = nil }
        _ = try await job.value
        #expect(s.snapshot.calls.last == "complete")
    }

    @Test func batchesAndProgress() async throws {
        let s = try UploadTestServer(size: 63, batch: 3)
        let client = s.uploader(session: try await s.makeSession())
        s.log.withLock { $0.pause = "put" }
        let job = Task { try await s.run(client) }
        try await s.wait { $0.inflight == 3 }
        #expect(s.snapshot.links.count == 1)
        #expect(try slices(s).count == 3)
        s.log.withLock { $0.pause = nil }
        let result = try await job.value
        #expect(s.snapshot.links == [result.link])
        #expect(!result.cancellationRequested)
        #expect(s.snapshot.urls == [[4,5,6], [7,8]])
        #expect(s.snapshot.peak == 3)
        #expect(s.snapshot.progress.last == 63)
        #expect(s.snapshot.progress == s.snapshot.progress.sorted())
        #expect(try slices(s).isEmpty)
        #expect(try s.records.records(now: s.f.now()).isEmpty)
    }

    private func slices(_ s: UploadTestServer) throws -> [URL] {
        let urls = try FileManager.default.contentsOfDirectory(at: s.root, includingPropertiesForKeys: nil)
        return try urls.filter { $0.pathExtension == "parts" }.flatMap {
            try FileManager.default.contentsOfDirectory(at: $0, includingPropertiesForKeys: nil)
        }
    }

    @Test func singlePartReusesSourceAndRefreshesExpiredAddress() async throws {
        let s = try UploadTestServer(size: 3)
        let client = s.uploader(session: try await s.makeSession())
        s.log.withLock {
            $0.putErrors = [0, 500, 403, 500, 500, 500, 500]
            $0.disconnect = true
        }
        _ = try await s.run(client)
        #expect(s.snapshot.singleFile == s.file)
        #expect(s.snapshot.urls == [[1]])
        #expect(s.f.sleeps == [2, 2, 1, 2, 4, 8, 16])
        #expect(s.snapshot.puts.count == 8)
        #expect(FileManager.default.fileExists(atPath: s.file.path))
    }

    @Test func resumeAfterRenameValidatesTagsAndDoesNotPersistSecrets() async throws {
        let s = try UploadTestServer(size: 25, batch: 1)
        let session = try await s.makeSession()
        s.log.withLock { $0.putErrors = [200, 200] + Array(repeating: 500, count: 6) }
        await #expect(throws: UploadError.unavailable) { try await s.run(s.uploader(session: session)) }
        let record = try #require(try s.records.records(now: s.f.now()).first)
        #expect(record.tags.count == 2)
        let raw = try String(contentsOf: s.records.root.appending(path: record.id.uuidString + ".json"), encoding: .utf8)
        for secret in [s.file.path, s.file.lastPathComponent, "short-one", "long-one", "https:", "signed="] {
            #expect(!raw.contains(secret))
        }
        let renamed = s.dir.appending(path: "moved.mov")
        try FileManager.default.moveItem(at: s.file, to: renamed)
        s.log.withLock { $0.tags[2] = "different"; $0.puts = []; $0.calls = [] }
        let restarted = s.f.session(send: s.send)
        _ = try await restarted.identity()
        s.f.enqueue("/auth/v1/token", 200, s.f.login("fresh"))
        _ = try await s.run(s.uploader(session: restarted), file: renamed)
        #expect(s.snapshot.calls.first == "parts")
        #expect(s.snapshot.puts == [2,3,4])
        #expect(Set(s.snapshot.ids) == [record.id])
    }

    @Test func diskFullKeepsCompletedPartsAndRemovesPartialSlice() async throws {
        let s = try UploadTestServer(batch: 1)
        let session = try await s.makeSession()
        let client = s.uploader(session: session) { handle, data in
            try handle.write(contentsOf: data)
            if !s.snapshot.tags.isEmpty { throw POSIXError(.ENOSPC) }
        }
        await #expect(throws: UploadError.diskFull) { try await s.run(client) }
        #expect(try slices(s).isEmpty)
        let record = try #require(try s.records.records(now: s.f.now()).first)
        #expect(record.tags == [1: "opaque-1"])
        _ = try await s.run(s.uploader(session: session))
        #expect(s.snapshot.puts == [1,2,3,4,5])
    }

    @Test func editingWhileSlicingInvalidatesUpload() async throws {
        let s = try UploadTestServer(batch: 1)
        let session = try await s.makeSession()
        let client = s.uploader(session: session) { handle, data in
            try handle.write(contentsOf: data)
            try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 10)],
                                                  ofItemAtPath: s.file.path)
        }
        await #expect(throws: UploadError.sourceChanged) { try await s.run(client) }
        try await waitForRelease(s)
        #expect(try s.records.records(now: s.f.now()).isEmpty)
        #expect(s.snapshot.puts.isEmpty && !s.snapshot.ready)
        #expect(try slices(s).isEmpty)
        _ = try await s.run(s.uploader(session: session))
        #expect(Set(s.snapshot.ids).count == 2)
    }

    @Test(arguments: [false, true])
    func lostCompletionNeverResendsBytes(disconnected: Bool) async throws {
        let s = try UploadTestServer(size: 1)
        let client = s.uploader(session: try await s.makeSession())
        s.log.withLock { $0.timeouts = 1; $0.lostConnection = disconnected }
        let result = try await s.run(client)
        #expect(result.id == s.snapshot.ids.first)
        #expect(s.snapshot.calls == ["start", "complete", "complete"])
        #expect(Set(s.snapshot.ids).count == 1)
        #expect(s.snapshot.puts == [1])
    }

    @Test(arguments: [false, true])
    func pendingCompletionHasDeadline(expired: Bool) async throws {
        let s = try UploadTestServer(size: 1)
        let session = try await s.makeSession()
        s.log.withLock { $0.timeouts = 6 }
        await #expect(throws: UploadError.completionPending) { try await s.run(s.uploader(session: session)) }
        let record = try #require(try s.records.records(now: s.f.now()).first)
        if expired {
            s.f.advance(86400)
            s.f.enqueue("/auth/v1/token", 200, s.f.login("new"))
        }
        s.log.withLock { $0.ids = []; $0.calls = [] }
        _ = try await s.run(s.uploader(session: session))
        #expect(s.snapshot.calls.first == (expired ? "start" : "complete"))
        #expect(s.snapshot.ids.contains(record.id) == !expired)
        #expect(s.snapshot.puts.count == (expired ? 2 : 1))
    }

    private func waitForRelease(_ s: UploadTestServer, attempts: Int = 1) async throws {
        // Receiving /cancel precedes processing its reply. The background release
        // holds UploadFiles.inUse()'s shared lock until it finishes with the journal.
        let fd = open(s.records.root.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        try #require(fd >= 0)
        defer { close(fd) }
        try await s.wait { log in
            log.cancelled.count == attempts && flock(fd, LOCK_EX | LOCK_NB) == 0
        }
    }

    @Test func cancelDuringTransferDefersFailedRelease() async throws {
        let s = try UploadTestServer(size: 10)
        let client = s.uploader(session: try await s.makeSession())
        s.log.withLock { $0.pause = "put"; $0.failCancel = true }
        let job = Task { try await s.run(client) }
        try await s.wait { $0.started }
        job.cancel()
        await #expect(throws: CancellationError.self) { try await job.value }
        try await waitForRelease(s)
        let pending = try s.records.records(now: s.f.now())
        #expect(pending.map(\.id) == s.snapshot.cancelled)
        #expect(pending.first?.phase == .cancelling)
        #expect(s.snapshot.networkCancelled)
        #expect(s.snapshot.completed.isEmpty)
        #expect(try slices(s).isEmpty)
        s.log.withLock { $0.pause = nil; $0.failCancel = false }
        _ = try await s.run(client)
        try await waitForRelease(s, attempts: 2)
        #expect(try s.records.records(now: s.f.now()).isEmpty)
        #expect(Set(s.snapshot.cancelled).count == 1)
        #expect(Set(s.snapshot.ids).count == 2)
    }

    @Test(arguments: [true, false])
    func lateCancellationKeepsRecordingSnapshot(edited: Bool) async throws {
        let s = try UploadTestServer(size: 55)
        let client = s.uploader(session: try await s.makeSession())
        let history = UploadHistory(id: UUID(), version: edited ? "snapshot" : "raw")
        s.log.withLock { $0.pause = "complete" }
        let task = Task { try await client.upload(file: s.file, type: "video/quicktime", history: history) }
        try await s.wait { $0.started }
        task.cancel()
        s.log.withLock { $0.pause = nil }
        let result = try await task.value
        #expect(result.cancellationRequested && result.bytes == 55)
        #expect(result.kind == (edited ? .editedRecording : .originalRecording))
    }

    @Test(arguments: ["raw", "snapshot"])
    func exportedGIFKeepsItsFormatWhenRecovered(version: String) async throws {
        let s = try UploadTestServer(size: 4)
        let client = s.uploader(session: try await s.makeSession())
        try s.records.prepare()
        var record = UploadRecord(id: UUID(), created: s.f.now(), identity: "file", bytes: 4, modified: 0,
                                  generation: "first", type: "image/gif", history: UploadHistory(id: UUID(), version: version))
        record.tags = [1: "opaque-1"]
        record.cancellationRequested = true
        record.phase = .completing
        try s.records.save(record)
        let results = await client.confirmPending()
        let result = try #require(results.first)
        #expect(result.id == record.id && result.cancellationRequested)
        #expect(result.kind == .gif)
    }

    @Test(arguments: [true, false, nil] as [Bool?])
    func screenshotReviewSurvivesRestartWithoutGuessingLegacyVersion(edited: Bool?) async throws {
        let s = try UploadTestServer(size: 4)
        let client = s.uploader(session: try await s.makeSession())
        try s.records.prepare()
        var old = UploadRecord(id: UUID(), created: s.f.now(), identity: "file", bytes: 4, modified: 0,
                               generation: "first", type: "image/png", editedImage: edited)
        old.tags = [1:"opaque-1"]
        old.cancellationRequested = true
        old.phase = .completing
        try s.records.save(old)
        if edited == nil {
            #expect(!String(decoding: try JSONEncoder().encode(old), as: UTF8.self).contains("editedImage"))
        }
        try FileManager.default.removeItem(at: s.file)
        let results = await client.confirmPending()
        let result = try #require(results.first)
        #expect(result.id == old.id && result.bytes == 4 && result.cancellationRequested)
        let expected: UploadResult.Kind = edited.map { $0 ? .editedScreenshot : .originalScreenshot } ?? .screenshot
        #expect(result.kind == expected)
    }

    @Test func cancelAfterSubmissionReportsPublishedLink() async throws {
        let s = try UploadTestServer(size: 3)
        let client = s.uploader(session: try await s.makeSession())
        s.log.withLock { $0.pause = "complete"; $0.timeouts = 1 }
        let job = Task { try await s.run(client) }
        try await s.wait { $0.started }
        job.cancel()
        s.log.withLock { $0.pause = nil }
        let result = try await job.value
        #expect(result.cancellationRequested && s.snapshot.ready)
        #expect(result.link == s.snapshot.links.first)
        #expect(s.snapshot.cancelled.isEmpty)
    }

    private func record(created: Date) -> UploadRecord {
        UploadRecord(id: UUID(), created: created, identity: "file", bytes: 8, modified: 0,
                     generation: "one", type: "image/png")
    }

    @Test func damagedRecordsDoNotBlockUploadsOrRemoveUnrelatedFiles() async throws {
        let s = try UploadTestServer(size: 5)
        let client = s.uploader(session: try await s.makeSession())
        try s.records.prepare()
        let root = s.records.root
        let other = UploadFiles(root: s.root.appending(path: UUID().uuidString))
        try other.prepare()
        let bad = root.appending(path: UUID().uuidString + ".json")
        let wrong = root.appending(path: UUID().uuidString + ".json")
        let valid = record(created: s.f.now())
        try s.records.save(valid)
        try JSONEncoder().encode(valid).write(to: wrong)
        let unrelated = root.appending(path: "notes.json")
        let foreign = other.root.appending(path: bad.lastPathComponent)
        let link = root.appending(path: UUID().uuidString + ".json")
        let folder = root.appending(path: UUID().uuidString + ".json")
        let manager = FileManager.default
        for url in [bad, unrelated, foreign] { try Data([0xff]).write(to: url) }
        try manager.createDirectory(at: folder, withIntermediateDirectories: false)
        try manager.createSymbolicLink(at: link, withDestinationURL: foreign)
        _ = try await s.run(client)
        #expect(!manager.fileExists(atPath: bad.path))
        #expect(!manager.fileExists(atPath: wrong.path))
        for url in [unrelated, foreign, link, folder] { #expect(manager.fileExists(atPath: url.path)) }
        #expect(try s.records.records(now: s.f.now()).map(\.id) == [valid.id])
        #expect(s.snapshot.calls == ["start", "complete"])
    }

    @Test func startupCleanupIsLocalAndSkipsLockedDirectories() async throws {
        let s = try UploadTestServer()
        let client = s.uploader(session: s.f.session(send: s.send))
        await client.cleanup()
        let fm = FileManager.default
        #expect(!fm.fileExists(atPath: s.root.path))
        try s.records.prepare()
        let previous = UploadFiles(root: s.root.appending(path: UUID().uuidString))
        try previous.prepare()
        let old = record(created: s.f.now().addingTimeInterval(-UploadAPI.lifetime))
        let recent = record(created: old.created.addingTimeInterval(1))
        try s.records.save(old)
        try previous.save(old)
        try previous.save(recent)
        let broken = s.records.root.appending(path: UUID().uuidString + ".json")
        try Data([0xff]).write(to: broken)
        let name = old.id.uuidString + ".json"
        let abandoned = s.root.appending(path: UUID().uuidString + ".parts")
        let unrelated = s.root.appending(path: "keep.parts")
        do {
            let live = try UploadWorkspace(root: s.root)
            let pinned = try s.records.inUse()
            let marker = live.directory.appending(path: "1")
            try Data([1]).write(to: marker)
            let values = try live.directory.resourceValues(forKeys: [.isExcludedFromBackupKey])
            #expect(values.isExcludedFromBackup == true)
            for url in [abandoned, unrelated] {
                try fm.createDirectory(at: url, withIntermediateDirectories: false)
                try Data([2]).write(to: url.appending(path: "2"))
            }
            await client.cleanup()
            withExtendedLifetime((live, pinned)) {
                #expect(fm.fileExists(atPath: broken.path))
                #expect(fm.fileExists(atPath: marker.path))
                #expect(fm.fileExists(atPath: s.records.root.appending(path: name).path))
            }
            #expect(!fm.fileExists(atPath: abandoned.path))
            #expect(fm.fileExists(atPath: unrelated.path))
            #expect(!fm.fileExists(atPath: previous.root.appending(path: name).path))
            #expect(fm.fileExists(atPath: previous.root.appending(path: recent.id.uuidString + ".json").path))
        }
        await client.cleanup()
        #expect(!fm.fileExists(atPath: broken.path))
        #expect(!fm.fileExists(atPath: s.records.root.appending(path: name).path))
        #expect(s.f.store.reads == 0)
        #expect(s.snapshot.calls.isEmpty && s.f.requests.isEmpty && s.f.sleeps.isEmpty)
    }

    @Test func workspaceSkipsLiveDirectoriesAndRemovesAbandonedSlices() throws {
        let s = try UploadTestServer()
        try s.records.prepare()
        let abandoned = s.records.root.appending(path: UUID().uuidString + ".parts")
        let live = try UploadWorkspace(root: s.records.root)
        let marker = live.directory.appending(path: "1")
        try Data([2]).write(to: marker)
        try FileManager.default.createDirectory(at: abandoned, withIntermediateDirectories: false)
        try Data([1]).write(to: abandoned.appending(path: "2"))
        let other = try UploadWorkspace(root: s.records.root)
        withExtendedLifetime((live, other)) {
            #expect(FileManager.default.fileExists(atPath: marker.path))
            #expect(!FileManager.default.fileExists(atPath: abandoned.path))
        }
    }

    @Test func idleOfflineAndSignedOutDoNotLoadCredentials() async throws {
        let s = try UploadTestServer()
        let client = s.uploader(session: s.f.session(send: s.send))
        await #expect(throws: UploadError.notSignedIn) { try await s.run(client) }
        s.f.offline = true
        await #expect(throws: UploadError.offlineMode) { try await s.run(client) }
        #expect(s.f.store.reads == 0)
        #expect(s.snapshot.calls.isEmpty && s.f.requests.isEmpty && s.f.sleeps.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: s.root.path))
    }

    @Test func tokenRotationAndTemporaryFailurePreserveLogin() async throws {
        let s = try UploadTestServer()
        let session = try await s.makeSession()
        let client = s.uploader(session: session)
        s.log.withLock { $0.unauthorized = true }
        s.f.enqueue("/auth/v1/token", 503)
        await #expect(throws: UploadError.unavailable) { try await s.run(client) }
        #expect(s.f.store.item != nil && s.f.store.deletes == 0)
        s.log.withLock { $0.unauthorized = true }
        s.f.enqueue("/auth/v1/token", 200, s.f.login("rotated"))
        _ = try await s.run(client)
        #expect(s.f.store.item?.refreshToken == "long-rotated")
        #expect(s.f.logs.isEmpty)
        #expect(Set(s.snapshot.ids).count == 1)
    }

    @Test func explicitMaintenanceDuringRefreshIsNotAnOrdinaryOutage() async throws {
        let server = try UploadTestServer()
        let client = server.uploader(session: try await server.makeSession())
        server.f.advance(3600)
        server.f.enqueue("/auth/v1/token", 503, #"{"ok":false,"maintenance":true}"#)
        await #expect(throws: UploadError.maintenance) { try await server.run(client) }
        server.f.enqueue("/auth/v1/token", 503, #"{"code":"unavailable"}"#)
        await #expect(throws: UploadError.unavailable) { try await server.run(client) }
        #expect(server.f.store.item != nil && server.snapshot.calls.isEmpty)
    }

    @Test func refreshRateLimitKeepsCredentialsAndReturnsRemainingDelay() async throws {
        let s = try UploadTestServer()
        let session = try await s.makeSession()
        let client = s.uploader(session: session)
        s.f.advance(3600)
        s.f.enqueue("/auth/v1/token", 429, retryAfter: 120)
        await #expect(throws: UploadError.rateLimited(retryAfter: 120)) { try await s.run(client) }
        s.f.advance(45)
        await #expect(throws: UploadError.rateLimited(retryAfter: 75)) { try await s.run(client) }
        #expect(s.f.store.item != nil && s.f.store.deletes == 0)
        #expect(s.f.paths.filter { $0 == "/auth/v1/token" }.count == 1)
    }

    @Test func accountSwitchNeverAdoptsOldUpload() async throws {
        let s = try UploadTestServer(batch: 1)
        let session = try await s.makeSession()
        let client = s.uploader(session: session)
        s.log.withLock { $0.putErrors = [200] + Array(repeating: 500, count: 6) }
        await #expect(throws: UploadError.unavailable) { try await s.run(client) }
        let oldID = try #require(s.snapshot.ids.first)
        s.f.enqueue("/auth/v1/logout", 204)
        try await session.signOut()
        await #expect(throws: UploadError.notSignedIn) { try await s.run(client) }
        let secondID = UUID()
        s.f.enqueue("/auth/v1/verify", 200, s.f.login(id: secondID))
        _ = try await session.verify(email: "user@example.invalid", code: "000000")
        s.log.withLock { $0.calls = []; $0.puts = []; $0.ids = [] }
        _ = try await s.run(client)
        #expect(!s.snapshot.ids.contains(oldID))
        #expect(!s.snapshot.calls.contains("parts"))
        #expect(s.snapshot.puts == [1,2,3,4,5])
    }

    @Test func mapsWorkerErrorsWithoutLeakingDetails() async throws {
        let s = try UploadTestServer()
        let client = s.uploader(session: try await s.makeSession())
        let cases: [(Int, String, UploadError)] = [
            (409, "quota_exceeded", .quotaExceeded), (413, "file_too_large", .fileTooLarge),
            (403, "access_required", .accessRequired), (409, "too_many_uploads", .tooManyUploads),
            (429, "daily_limit", .dailyUploadLimit), (429, "", .rateLimited(retryAfter: 72)),
            (503, "maintenance", .maintenance), (422, "invalid_file", .invalidFile),
            (307, "", .invalidResponse)
        ]
        for (status, code, expected) in cases {
            s.log.withLock { $0.reject = (status, code, 72) }
            await #expect(throws: expected) { try await s.run(client) }
        }
        #expect(s.f.logs.isEmpty)
        #expect(s.snapshot.puts.isEmpty)
    }

    @Test func storageRejectsRedirectsAndUntrustedOrigins() async throws {
        let s = try UploadTestServer(size: 3)
        let client = s.uploader(session: try await s.makeSession())
        s.log.withLock { $0.putErrors = [307] }
        await #expect(throws: UploadError.invalidResponse) { try await s.run(client) }
        #expect(s.snapshot.puts == [1])
        let invalid = UploadAPI.Part(number: 1, bytes: 3, etag: nil, url: URL(string: "https://storage.invalid/x"))
        let transport = UploadTransport(put: s.put)
        await #expect(throws: UploadError.invalidResponse) {
            try await transport.send(invalid, file: s.file, progress: UploadBytes(total: 3) { _, _ in })
        }
        #expect(s.snapshot.puts == [1])
    }

    @Test func progressBoundIncludesFinalUpdateAndRetries() {
        let samples = OSAllocatedUnfairLock(initialState: [Int64]())
        let clock = ContinuousClock.now
        let reporter = UploadBytes(total: 1000) { sent, _ in samples.withLock { $0.append(sent) } }
        for n in 1...1000 {
            let now = clock + .milliseconds(n)
            reporter.report(1, sent: Int64(n), now: now)
            reporter.report(1, sent: Int64(n / 2), now: now)
        }
        let values = samples.withLock { $0 }
        #expect(values.count <= 10)
        #expect(values == values.sorted() && values.last == 1000)
    }

    @Test func restoredModificationTimeCannotHideRewrittenContent() throws {
        let s = try UploadTestServer()
        let fixed = Date(timeIntervalSince1970: 1_800_000_000)
        try FileManager.default.setAttributes([.modificationDate: fixed], ofItemAtPath: s.file.path)
        let before = try UploadSource(s.file)
        let record = UploadRecord(id: UUID(), created: s.f.now(), identity: before.identity, bytes: before.size,
                                  modified: before.modified, generation: before.generation, type: "video/quicktime")
        let handle = try FileHandle(forWritingTo: s.file)
        try handle.write(contentsOf: Data([123]))
        try handle.close()
        try FileManager.default.setAttributes([.modificationDate: fixed], ofItemAtPath: s.file.path)
        let after = try UploadSource(s.file)
        #expect(before.modified == after.modified && before.size == after.size)
        #expect(!record.matches(after, type: "video/quicktime"))
    }

    @Test func changedSizeStartsOverAndReleasesOldReservation() async throws {
        let s = try UploadTestServer(batch: 1)
        let client = s.uploader(session: try await s.makeSession())
        let handle = try FileHandle(forWritingTo: s.file)
        defer { try? handle.close() }
        try handle.truncate(atOffset: UInt64(s.size + 1))
        let source = try UploadSource(s.file)
        try s.records.prepare()
        let old = UploadRecord(id: UUID(), created: s.f.now(), identity: source.identity, bytes: source.size,
                               modified: source.modified, generation: source.generation, type: "video/quicktime", phase: .open)
        try s.records.save(old)
        try handle.truncate(atOffset: UInt64(s.size))
        _ = try await s.run(client)
        #expect(s.snapshot.cancelled == [old.id])
        #expect(s.snapshot.puts == [1,2,3,4,5])
        #expect(!s.snapshot.calls.contains("parts"))
    }

    @Test func twoTransfersShareThreeSlotsAndKeepEachOthersFiles() async throws {
        let s = try UploadTestServer(batch: 2)
        let client = s.uploader(session: try await s.makeSession())
        let other = s.dir.appending(path: "second.mov")
        try FileManager.default.copyItem(at: s.file, to: other)
        s.log.withLock { $0.pause = "put" }
        let first = Task { try await s.run(client) }
        try await s.wait { $0.inflight == 2 }
        let second = Task { try await s.run(client, file: other) }
        try await s.wait { $0.inflight == 3 }
        #expect(try slices(s).count == 3)
        s.log.withLock { $0.pause = nil }
        _ = try await (first.value, second.value)
        #expect(s.snapshot.peak == 3)
        #expect(try slices(s).isEmpty)
    }

    @Test func repeatedDisconnectsWithTheSamePrefixStopAndKeepCompletedParts() async throws {
        let s = try UploadTestServer(size: 12, batch: 1)
        let session = try await s.makeSession()
        let attempts = OSAllocatedUnfairLock(initialState: 0)
        let client = s.uploader(session: session, transport: UploadTransport { request, file, progress in
            if request.url?.lastPathComponent == "1" { return try await s.put(request, file, progress) }
            let attempt = attempts.withLock { $0 += 1; return $0 }
            // After the first advance, five replays send no new bytes.
            if attempt > 6 { return try await s.put(request, file, progress) }
            progress(2)
            throw URLError(.networkConnectionLost)
        })
        await #expect(throws: UploadError.unavailable) { try await s.run(client) }
        #expect(attempts.withLock { $0 } == 6)
        #expect(try slices(s).isEmpty)
        let saved = try #require(try s.records.records(now: s.f.now()).first)
        #expect(saved.tags == [1: "opaque-1"])
        #expect(s.snapshot.cancelled.isEmpty)
        let result = try await s.run(s.uploader(session: session))
        #expect(result.id == saved.id)
        #expect(s.snapshot.puts == [1, 2])
    }

    @Test func newBytesOnTheSamePartResetTheDisconnectLimit() async throws {
        let s = try UploadTestServer(size: 6)
        let attempts = OSAllocatedUnfairLock(initialState: 0)
        let client = s.uploader(session: try await s.makeSession(), transport: UploadTransport { request, file, progress in
            let attempt = attempts.withLock { $0 += 1; return $0 }
            if attempt <= 9 {
                progress(attempt < 5 ? 0 : 2)
                throw URLError(.networkConnectionLost)
            }
            return try await s.put(request, file, progress)
        })
        _ = try await s.run(client)
        #expect(attempts.withLock { $0 } == 10)
        #expect(s.snapshot.ready)
    }

    @Test func confirmedOfflineWaitsDoNotConsumeTheDisconnectLimit() async throws {
        let s = try UploadTestServer(size: 6)
        let client = s.uploader(session: try await s.makeSession())
        s.log.withLock {
            $0.offlineRecoveries = 6
            $0.putErrors = Array(repeating: 0, count: 10)
        }
        _ = try await s.run(client)
        #expect(s.snapshot.puts.count == 11)
        #expect(s.snapshot.ready)
    }

    @Test func disconnectedTransferWaitsForConnectivityAndRetainsReservation() async throws {
        let s = try UploadTestServer(size: 5)
        let client = s.uploader(session: try await s.makeSession())
        s.log.withLock { $0.putErrors = [0]; $0.pause = "offline" }
        let transitions = OSAllocatedUnfairLock(initialState: [Bool]())
        let job = Task {
            try await client.upload(file: s.file, type: "video/quicktime", waiting: { waiting in
                transitions.withLock { $0.append(waiting) }
            })
        }
        try await s.wait { $0.started }
        #expect(transitions.withLock { $0 } == [true])
        #expect(s.snapshot.puts == [1])
        #expect(s.snapshot.completed.isEmpty)
        s.log.withLock { $0.pause = nil }
        _ = try await job.value
        #expect(transitions.withLock { $0 } == [true, false])
        #expect(s.snapshot.puts == [1,1])
        #expect(s.snapshot.calls == ["start", "complete"])
    }

    @Test func cancellationBeforeCompletionHandoffDoesNotPublish() async throws {
        let s = try UploadTestServer(size: 3)
        let session = try await s.makeSession()
        let client = s.uploader(session: session)
        s.log.withLock { $0.pause = "put" }
        let job = Task { try await s.run(client) }
        try await s.wait { $0.started }
        s.f.advance(3600)
        s.f.enqueue("/auth/v1/token", 200, s.f.login("new"))
        s.log.withLock { $0.started = false; $0.pause = "rotation" }
        try await s.wait { $0.started }
        job.cancel()
        s.log.withLock { $0.pause = nil }
        await #expect(throws: CancellationError.self) { try await job.value }
        try await waitForRelease(s)
        #expect(try s.records.records(now: s.f.now()).isEmpty)
        #expect(s.snapshot.completed.isEmpty)
        #expect(s.f.store.item?.refreshToken == "long-new")
    }

    @Test func pendingCompletionCannotBeCancelledAsAnOpenUpload() async throws {
        let s = try UploadTestServer(size: 3)
        let session = try await s.makeSession()
        s.log.withLock { $0.timeouts = 6 }
        await #expect(throws: UploadError.completionPending) { try await s.run(s.uploader(session: session)) }
        s.log.withLock { $0.pause = "complete" }
        let job = Task { try await s.run(s.uploader(session: session)) }
        try await s.wait { $0.started }
        job.cancel()
        s.log.withLock { $0.pause = nil }
        let result = try await job.value
        #expect(result.cancellationRequested)
        #expect(s.snapshot.cancelled.isEmpty && s.snapshot.puts == [1])
    }
}
