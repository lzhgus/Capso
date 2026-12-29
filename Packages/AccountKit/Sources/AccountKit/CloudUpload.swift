import Foundation

/// An uncertain publication, pinned to its account, upload ID and part tags.
/// It remains queryable even if startup recovery already consumed the journal.
public struct UploadConfirmation: Error {
    fileprivate let owner: UUID
    fileprivate let record: UploadRecord
    public var expires: Date { record.created.addingTimeInterval(UploadAPI.lifetime) }
}

extension CloudAccount {
    /// A nil result means the server explicitly rejected the original publication.
    public func confirmUpload(_ receipt: UploadConfirmation) async throws -> UploadResult? {
        try await uploads.confirm(receipt)
    }

    /// Local startup maintenance. No session or network access is required.
    public nonisolated static func cleanupUploads(configuration: CloudConfiguration, bundleID: String) {
        let root = UploadFiles.location(bundleID: bundleID, server: configuration.server)
        UploadWorkspace.cleanup(root: root, now: .now)
    }

    public func cleanupUploads() async {
        await uploads.cleanup()
    }

    public func confirmPendingUploads() async -> [UploadResult] {
        await uploads.confirmPending()
    }

    public func cancelAbandonedUploads(missing: @escaping @MainActor @Sendable (UploadHistory) -> Bool) async -> Bool {
        await uploads.cancelAbandoned(missing: missing)
    }

    /// Cancel the caller to interrupt a transfer. Once completion has been submitted,
    /// the server's result wins and the caller can offer to delete the published file.
    /// Set temporarySource only for a private copy that cannot be reused after exit.
    public func upload(
        file: URL, contentType: String, history: UploadHistory? = nil, trackCompletion: Bool = false,
        temporarySource: Bool = false, editedImage: Bool? = nil,
        progress: @escaping @Sendable (_ sent: Int64, _ total: Int64) -> Void = { _, _ in },
        linkReady: @escaping @Sendable (URL) async -> Void = { _ in },
        waiting: @escaping @Sendable (Bool) async -> Void = { _ in }
    ) async throws -> UploadResult {
        try await uploads.upload(file: file, type: contentType, history: history, trackCompletion: trackCompletion,
                                 temporarySource: temporarySource, editedImage: editedImage, progress: progress, linkReady: linkReady, waiting: waiting)
    }
}

actor CloudUploader {
    private let session: AccountSession
    private let client: CloudClient
    private let root: URL
    private let transport: UploadTransport
    private let writeChunk: UploadSource.Write
    private let waitForNetwork: @Sendable () async throws -> Bool
    private let now: @Sendable () -> Date
    private let sleep: @Sendable (TimeInterval) async throws -> Void
    private var active: [String: @Sendable () -> Void] = [:]
    private var confirming = Set<UUID>()
    private var nextConfirmation: [UUID: Date] = [:]
    private var cancelling = Set<UUID>()

    init(session: AccountSession, client: CloudClient, root: URL, transport: UploadTransport = .live(),
         waitForNetwork: @escaping @Sendable () async throws -> Bool = UploadAPI.reconnect,
         writeChunk: @escaping UploadSource.Write = { try $0.write(contentsOf: $1) },
         now: @escaping @Sendable () -> Date, sleep: @escaping @Sendable (TimeInterval) async throws -> Void) {
        self.session = session
        self.client = client
        self.root = root
        self.transport = transport
        self.writeChunk = writeChunk
        self.waitForNetwork = waitForNetwork
        self.now = now
        self.sleep = sleep
    }

    func cleanup() {
        UploadWorkspace.cleanup(root: root, now: now())
    }

    func cancelAll() {
        for cancel in active.values { cancel() }
    }

    private func recordAPI(_ owner: AccountSession.UploadOwner) -> UploadAPI {
        UploadAPI(session: session, owner: owner, client: client, boundary: UploadBoundary(),
                  now: now, sleep: sleep, waitForNetwork: waitForNetwork)
    }

    private func journal(_ owner: AccountSession.UploadOwner) -> UploadFiles {
        UploadFiles(root: root.appending(path: owner.id.uuidString))
    }

    func confirm(_ receipt: UploadConfirmation) async throws -> UploadResult? {
        let owner = try await session.uploadOwner()
        guard owner.id == receipt.owner else { throw UploadError.notSignedIn }
        return try await confirm(receipt.record, owner: owner, files: journal(owner).inUse())
    }

    private func confirm(_ record: UploadRecord, owner: AccountSession.UploadOwner,
                         files: UploadFiles) async throws -> UploadResult? {
        guard now().timeIntervalSince(record.created) < UploadAPI.lifetime else { throw UploadError.expired }
        // Background recovery and explicit confirmation share the same limit.
        let instant = now()
        nextConfirmation = nextConfirmation.filter { $0.value > instant }
        guard active[owner.id.uuidString + record.identity] == nil, nextConfirmation[record.id] == nil,
              confirming.insert(record.id).inserted else { throw UploadError.busy }
        defer {
            confirming.remove(record.id)
            nextConfirmation[record.id] = now().addingTimeInterval(UploadAPI.confirmationInterval)
        }
        let api = recordAPI(owner)
        try api.boundary.submit()
        do {
            let reply = try await api.request(.complete, record.completion, created: record.created)
            try await api.check()
            if reply.state == "cancelled" { files.remove(record.id); return nil }
            guard reply.state == "ready", reply.bytes == record.bytes else { throw UploadError.invalidResponse }
            let result = record.result(link: try reply.shareLink())
            files.remove(record.id)
            return result
        } catch let error as UploadError where error == .invalidFile ||
            (error == .expired && now().timeIntervalSince(record.created) < UploadAPI.lifetime) {
            files.remove(record.id)
            return nil
        }
    }

    func confirmPending() async -> [UploadResult] {
        guard !client.http.offline(), let owner = try? await session.uploadOwner(),
              let records = try? journal(owner).records(now: now()),
              let files = try? journal(owner).inUse() else { return [] }
        var results: [UploadResult] = []
        for record in records where record.phase == .completing {
            if let result = try? await confirm(record, owner: owner, files: files) { results.append(result) }
        }
        return results
    }

    func cancelAbandoned(missing: @escaping @MainActor @Sendable (UploadHistory) -> Bool) async -> Bool {
        guard !client.http.offline(), let owner = try? await session.uploadOwner(),
              let records = try? journal(owner).records(now: now()),
              let files = try? journal(owner).inUse() else { return false }
        var released = false
        for record in records where record.phase == .open || record.phase == .starting {
            // Unsaved drafts have no surviving source. Only reclaim them under
            // slot pressure, and recheck after any hop to the history owner.
            if let workspace = record.temporaryWorkspace {
                guard UploadWorkspace.isGone(workspace, in: root) else { continue }
            } else if let history = record.history, !(await missing(history)) { continue }
            guard active[owner.id.uuidString + record.identity] == nil else { continue }
            if await retire(record, files: files, owner: owner) { released = true }
        }
        return released
    }

    private func retire(_ old: UploadRecord, files: UploadFiles, owner: AccountSession.UploadOwner) async -> Bool {
        // History checks and earlier cancellations can suspend. Never overwrite
        // a journal that crossed the completion boundary in the meantime.
        guard !confirming.contains(old.id),
              var record = try? files.records(now: now()).first(where: { $0.id == old.id }),
              record.temporaryWorkspace == old.temporaryWorkspace,
              record.phase == .open || record.phase == .starting,
              cancelling.insert(old.id).inserted else { return false }
        defer { cancelling.remove(old.id) }
        record.phase = .cancelling
        do {
            try files.save(record)
            let reply = try await recordAPI(owner).request(.cancel, .init(id: old.id), created: old.created)
            guard reply.state == "cancelled" else { return false }
        } catch UploadError.expired {} catch { return false }
        files.remove(old.id)
        return true
    }

    private func rememberCancellation(_ id: UUID, files: UploadFiles) {
        guard var pending = try? files.records(now: now()).first(where: { $0.id == id && $0.phase == .completing })
        else { return }
        pending.cancellationRequested = true
        try? files.save(pending)
    }

    func upload(file: URL, type: String, history: UploadHistory? = nil, trackCompletion: Bool = false,
                temporarySource: Bool = false, editedImage: Bool? = nil,
                progress: @escaping @Sendable (Int64, Int64) -> Void = { _, _ in },
                linkReady: @escaping @Sendable (URL) async -> Void = { _ in },
                waiting: @escaping @Sendable (Bool) async -> Void = { _ in }) async throws -> UploadResult {
        try Task.checkCancellation()
        guard !client.http.offline() else { throw UploadError.offlineMode }
        let owner = try await session.uploadOwner()
        let source = try UploadSource(file, write: writeChunk)
        let key = owner.id.uuidString + source.identity
        guard active[key] == nil else { throw UploadError.busy }
        let directory = journal(owner)
        try directory.prepare()
        let workspace = try UploadWorkspace(root: root)
        let boundary = UploadBoundary()
        let api = UploadAPI(session: session, owner: owner, client: client, boundary: boundary,
                            now: now, sleep: sleep, waiting: waiting, waitForNetwork: waitForNetwork)
        let records = try directory.records(now: now())
        let files = try directory.inUse()
        let stale = records.filter { old in
            guard old.phase == .starting || old.phase == .open, !old.matches(source, type: type),
                  active[owner.id.uuidString + old.identity] == nil else { return false }
            if let id = old.temporaryWorkspace { return UploadWorkspace.isGone(id, in: root) }
            // An agent snapshot does not supersede the user's resumable original.
            return old.identity == source.identity || (!temporarySource && history != nil && old.history?.id == history?.id)
        }
        for old in records where old.phase == .cancelling { release(old, files: files, api: api) }
        let saved = records.first {
            $0.matches(source, type: type) && $0.phase != .cancelling && !cancelling.contains($0.id)
        }
        var initial = saved ?? UploadRecord(id: UUID(), created: now(), identity: source.identity,
                                            bytes: source.size, modified: source.modified,
                                            generation: source.generation, type: type, history: history,
                                            editedImage: editedImage)
        if initial.phase != .completing {
            if let id = initial.temporaryWorkspace, !UploadWorkspace.isGone(id, in: root) { throw UploadError.busy }
            initial.temporaryWorkspace = temporarySource ? workspace.id : nil
        }
        let record = initial
        guard !confirming.contains(record.id) else { throw UploadError.busy }
        // A previous process may already have delivered the completion request.
        if record.phase == .completing { try boundary.submit() }
        let job = UploadJob(trackCompletion: trackCompletion, api: api, files: files, workspace: workspace, transport: transport, source: source,
                            bytes: UploadBytes(total: source.size, callback: progress), linkReady: linkReady)
        let task = Task {
            for old in stale { _ = await retire(old, files: files, owner: owner) }
            return try await job.run(record)
        }
        let cancel: @Sendable () -> Void = {
            boundary.cancel(task)
            if boundary.submitted { Task { await self.rememberCancellation(record.id, files: files) } }
        }
        active[key] = cancel
        defer { active[key] = nil }
        return try await withTaskCancellationHandler {
            do {
                let url = try await task.value
                return record.result(link: url, cancelled: boundary.cancelled || Task.isCancelled)
            } catch {
                if boundary.submitted && boundary.cancelled { rememberCancellation(record.id, files: files) }
                if !boundary.submitted && (boundary.cancelled || error as? UploadError == .sourceChanged) {
                    var pending = record
                    pending.phase = .cancelling
                    try? files.save(pending)
                    release(pending, files: files, api: api)
                    // Device removal stops all transfers, including the one that
                    // detected it. Keep its sign-in error unless the caller cancelled.
                    if boundary.cancelled && (Task.isCancelled || error as? UploadError != .notSignedIn) {
                        throw CancellationError()
                    }
                }
                if let receipt = error as? UploadConfirmation { throw receipt }
                if let failure = error as? UploadError { throw failure }
                if error is CancellationError { throw CancellationError() }
                throw UploadError.unavailable
            }
        } onCancel: { cancel() }
    }

    private func release(_ record: UploadRecord, files: UploadFiles, api: UploadAPI) {
        guard cancelling.insert(record.id).inserted else { return }
        Task {
            defer { cancelling.remove(record.id) }
            do {
                let reply = try await api.request(.cancel, .init(id: record.id), created: record.created)
                if reply.state == "cancelled" { files.remove(record.id) }
            } catch UploadError.expired { files.remove(record.id) }
            catch UploadAPI.Failure.retryCompletion { files.remove(record.id) }
            catch { /* Retry on the next upload for this account. */ }
        }
    }
}

private extension UploadRecord {
    var completion: UploadAPI.Request {
        .init(id: id, parts: tags.sorted { $0.key < $1.key }.map { .init(number: $0.key, etag: $0.value) })
    }
}

private struct UploadJob: Sendable {
    let trackCompletion: Bool
    let api: UploadAPI
    let files: UploadFiles
    let workspace: UploadWorkspace
    let transport: UploadTransport
    let source: UploadSource
    let bytes: UploadBytes
    let linkReady: @Sendable (URL) async -> Void

    func run(_ initial: UploadRecord) async throws -> URL {
        var record = initial
        do {
            if record.phase != .completing {
                var inventory: [UploadAPI.Part] = []
                if record.phase == .open {
                    do {
                        let reply = try await api.request(.parts, .init(id: record.id), created: record.created)
                        guard let parts = reply.parts else { throw UploadError.invalidResponse }
                        inventory = parts
                    } catch UploadAPI.Failure.retryCompletion {
                        return try await complete(record)
                    }
                }
                try files.save(record)
                let start = try await api.request(.start, .init(id: record.id, type: record.type, bytes: record.bytes),
                                                  created: record.created)
                if start.state == "ready" { return try finish(start, record) }
                guard start.state == "uploading", let size = start.partSize, size > 0,
                      let count = start.partCount, count == (record.bytes - 1) / size + 1,
                      let first = start.urls, !first.isEmpty, first.count <= count else {
                    throw UploadError.invalidResponse
                }
                let link = try start.shareLink()
                record.phase = .open
                var confirmed: [Int: String] = [:]
                for part in inventory {
                    guard (1...count).contains(part.number), let tag = part.etag, !tag.isEmpty,
                          part.bytes == length(part.number, size), record.tags[part.number] == tag else { continue }
                    confirmed[part.number] = tag
                    bytes.report(part.number, sent: part.bytes)
                }
                record.tags = confirmed
                try files.save(record)
                try await api.check()
                await linkReady(link)
                try await transfer(&record, count: count, size: size, first: first)
            }
            return try await complete(record)
        } catch let error as UploadError {
            switch error {
            case .expired, .invalidFile:
                files.remove(record.id)
            case .quotaExceeded, .fileTooLarge, .accessRequired, .dailyUploadLimit, .tooManyUploads:
                if record.phase == .starting { files.remove(record.id) }
            default: break
            }
            throw error
        }
    }

    private func complete(_ record: UploadRecord) async throws -> URL {
        do {
            let reply = try await api.request(.complete, record.completion, created: record.created) {
                // A token refresh may have suspended the upload. Recheck the file
                // and journal the handoff only once authentication is ready.
                try source.validate()
                var pending = record
                pending.phase = .completing
                try files.save(pending)
            }
            return try finish(reply, record)
        } catch {
            guard api.boundary.submitted else { throw error }
            let expiredOnServer = error as? UploadError == .expired &&
                api.now().timeIntervalSince(record.created) < UploadAPI.lifetime
            if trackCompletion, !expiredOnServer, error as? UploadError != .invalidFile {
                throw UploadConfirmation(owner: api.owner.id, record: record)
            }
            if let failure = error as? UploadError, [.unavailable, .busy, .invalidResponse].contains(failure) {
                throw UploadError.completionPending
            }
            throw error
        }
    }

    private func finish(_ reply: UploadAPI.Reply, _ record: UploadRecord) throws -> URL {
        guard reply.state == "ready", reply.bytes == record.bytes else { throw UploadError.invalidResponse }
        let link = try reply.shareLink()
        files.remove(record.id)
        return link
    }

    private func length(_ number: Int, _ size: Int64) -> Int64 {
        min(size, source.size - Int64(number - 1) * size)
    }

    private func addresses(_ numbers: [Int], id: UUID, created: Date) async throws -> [UploadAPI.Part] {
        let reply = try await api.request(.urls, .init(id: id, numbers: numbers), created: created)
        guard let urls = reply.urls, urls.count == numbers.count,
              Set(urls.map(\.number)) == Set(numbers) else { throw UploadError.invalidResponse }
        return urls
    }

    private func transfer(_ record: inout UploadRecord, count: Int, size: Int64, first: [UploadAPI.Part]) async throws {
        let id = record.id, created = record.created
        guard Set(first.map(\.number)) == Set(1...first.count) else { throw UploadError.invalidResponse }
        var batch = first.filter { record.tags[$0.number] == nil }
        var next = first.count + 1
        while true {
            try await withThrowingTaskGroup(of: UploadAPI.Tag.self) { group in
                var iterator = batch.makeIterator()
                func enqueue() {
                    if let part = iterator.next() {
                        group.addTask { try await send(part, size: size, id: id, created: created) }
                    }
                }
                for _ in 0..<UploadSlots.width { enqueue() }
                while let tag = try await group.next() {
                    record.tags[tag.number] = tag.etag
                    try files.save(record)
                    enqueue()
                }
            }
            var missing: [Int] = []
            while next <= count && missing.count < first.count {
                if record.tags[next] == nil { missing.append(next) }
                next += 1
            }
            if missing.isEmpty { break }
            batch = try await addresses(missing, id: id, created: created)
        }
    }

    private func send(_ initial: UploadAPI.Part, size: Int64, id: UUID, created: Date) async throws -> UploadAPI.Tag {
        try await UploadSlots.shared.withSlot {
            let number = initial.number
            let temporary = size < source.size
            let file = temporary ? workspace.directory.appending(path: String(number)) : source.url
            defer { if temporary { try? FileManager.default.removeItem(at: file) } }
            try await api.check()
            let expected = length(number, size)
            if temporary {
                try source.slice(offset: Int64(number - 1) * size, bytes: expected, into: file)
            }
            var part = initial
            var retries = 0, renewals = 0, stalls = 0
            var highWater: Int64 = 0
            while true {
                try await api.check()
                try source.validate()
                guard api.now().timeIntervalSince(created) < UploadAPI.lifetime else { throw UploadError.expired }
                guard part.bytes == expected else { throw UploadError.invalidResponse }
                do {
                    let tag = try await transport.send(part, file: file, progress: bytes)
                    try source.validate()
                    return .init(number: number, etag: tag)
                } catch UploadAPI.Failure.refreshAddress {
                    guard renewals < 5 else { throw UploadError.unavailable }
                    renewals += 1
                    part = try await addresses([number], id: id, created: created)[0]
                } catch UploadAPI.Failure.disconnected {
                    let waited = try await api.pause()
                    // Only new bytes on this part count. Replaying its prefix
                    // on a connected but broken path must not reset the limit.
                    let sent = bytes.sent(for: number)
                    if sent > highWater {
                        highWater = sent
                        stalls = 0
                    } else if !waited {
                        stalls += 1
                        guard stalls < 5 else { throw UploadError.unavailable }
                    }
                } catch UploadAPI.Failure.retry {
                    guard retries < 5 else { throw UploadError.unavailable }
                    try await api.sleep(Double(1 << retries))
                    retries += 1
                }
            }
        }
    }
}
