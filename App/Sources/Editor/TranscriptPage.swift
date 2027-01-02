import AccountKit
import CryptoKit
import EditorKit
import Foundation
import Observation

/// Indexed by account, independently of history and editor lifetimes. Store
/// only the public link and its known file ID, never any transcript text.
@MainActor
struct TranscriptWithdrawals {
    let defaults: UserDefaults
    let owner: UUID
    private var key: String { "TranscriptWithdrawals." + owner.uuidString }

    var entries: [String: String] {
        defaults.dictionary(forKey: key) as? [String: String] ?? [:]
    }

    func enqueue(_ link: URL, file: UUID?) {
        var items = entries
        items[link.absoluteString] = file?.uuidString ?? items[link.absoluteString] ?? ""
        defaults.set(items, forKey: key)
    }

    func remove(_ link: URL) {
        var items = entries
        guard items.removeValue(forKey: link.absoluteString) != nil else { return }
        if items.isEmpty { defaults.removeObject(forKey: key) }
        else { defaults.set(items, forKey: key) }
    }
}

/// One recording's current link. Only the saved project supplies text. Neither
/// the upload receipt nor the project contains a cached public document.
@MainActor @Observable
final class TranscriptPage {
    struct Access: Equatable {
        let owner: UUID
        let canUpload: Bool

        static func resolve(owner: UUID?, selected: Bool, supported: Bool, active: Bool) -> Self? {
            guard selected, supported, let owner else { return nil }
            return Access(owner: owner, canUpload: active)
        }
    }

    enum State: Equatable {
        case hidden, off, noTranscript, nextUpload, updated(Date), updating, failed, offline
        case lookupFailed, limit(ShareTranscript.Limit)
        case changed, mutedTrack, soundOff, published, removeOnly, removalFailed, initialFailure
    }

    struct Remote: Equatable {
        let id: UUID
        let published: Bool
    }

    typealias Read = @MainActor (URL, UUID, UUID?) async throws -> Remote?
    typealias Write = @MainActor (Data?, URL, UUID?, UUID) async throws -> UUID?
    private struct Receipt: Codable {
        var timeline: String?
        var cc: Bool
        var silentTracks: [Int]?
        var owner: UUID?
        var file: UUID?
        var updated: Date?
        var digest: String?
        var published = false
        var unconfirmed = false
        var removing = false
        var failed = false
    }

    private struct Change {
        let owner: UUID
        let document: Data?
        let digest: String?
    }

    private let defaults: UserDefaults
    private let access: () -> Access?
    private let read: Read
    private let write: Write
    private let offline: () -> Bool
    private let sleep: (TimeInterval) async throws -> Void
    private(set) var link: URL?
    private var receipt: Receipt?
    private var confirmedOwner: UUID?
    private var disconnected = false
    private var lookupFailure: UUID?
    private var checking = false
    private var limit: ShareTranscript.Limit?
    @ObservationIgnored private var revision = 0
    private(set) var updating = false
    @ObservationIgnored private var pending: Change?
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var generation = 0

    init(defaults: UserDefaults, access: @escaping () -> Access?, offline: @escaping () -> Bool,
         sleep: @escaping (TimeInterval) async throws -> Void = { try await Task.sleep(for: .seconds($0)) },
         read: @escaping Read, write: @escaping Write) {
        self.defaults = defaults
        self.access = access
        self.offline = offline
        self.sleep = sleep
        self.read = read
        self.write = write
    }

    var enabled: Bool { access()?.canUpload == true }

    private static func digest(_ data: Data) -> String {
        Data(SHA256.hash(data: data)).base64EncodedString()
    }

    private static func key(_ link: URL) -> String {
        "TranscriptPage." + digest(Data(link.absoluteString.utf8))
    }

    private func persist() {
        guard let link, let receipt else { return }
        defaults.set(try? JSONEncoder().encode(receipt), forKey: Self.key(link))
    }

    // Match the actual video, ignoring edits such as chapter names and spelling.
    // An uncut recording has the same signature as a raw upload.
    private static func timeline(_ project: RecordingProject) -> String {
        guard !project.trimRegions.isEmpty || project.hasSpeedChanges else { return "raw" }
        let values: [UInt64] = project.speedMap.pieces.flatMap {
            [$0.sourceStart.bitPattern, $0.sourceEnd.bitPattern, $0.rate.bitPattern, $0.muteAudio ? 1 : 0]
        }
        return values.withUnsafeBytes { digest(Data($0)) }
    }

    func detach() {
        generation += 1
        task?.cancel()
        task = nil
        pending = nil
        updating = false
        disconnected = false
        revision += 1
        checking = false
        lookupFailure = nil
        limit = nil
        confirmedOwner = nil
        link = nil
        receipt = nil
    }

    /// For a legacy edited upload, only a matching manifest proves the original
    /// timing. Capture that evidence before the first autosave changes its hash.
    func attach(_ url: URL, raw: Bool, verified: RecordingProject?, owner: UUID? = nil, file: UUID? = nil) {
        if link != url {
            detach()
            link = url
            if let bytes = defaults.data(forKey: Self.key(url)) {
                receipt = try? JSONDecoder().decode(Receipt.self, from: bytes)
            }
        }
        if let owner = receipt?.owner {
            receipt?.removing = TranscriptWithdrawals(defaults: defaults, owner: owner).entries[url.absoluteString] != nil
        }
        guard receipt == nil || receipt?.timeline == nil else { return }
        let timing = raw ? "raw" : verified.map(Self.timeline)
        let cc = raw || verified.map { !$0.captionStyle.enabled || $0.captionVisibility.timeline.isEmpty } == true
        if receipt == nil { receipt = Receipt(timeline: timing, cc: cc, owner: owner, file: file) }
        if let timing {
            receipt?.timeline = timing
            receipt?.cc = cc
            if !raw {
                receipt?.silentTracks = verified?.audioTracks.filter { $0.effectiveVolume == 0 }.map(\.id)
            }
        }
        persist()
    }

    private func matchesUpload(_ project: RecordingProject, _ current: Receipt) -> Bool {
        guard current.timeline == Self.timeline(project) else { return false }
        // Restoring sound locally cannot put speech back into a muted upload.
        if let ids = current.silentTracks, let transcript = project.transcript,
           ids.contains(where: transcript.trackIDs.contains) { return false }
        return true
    }

    var permission: Access? { access() }

    struct Lookup: Equatable {
        let link: URL?
        let permission: Access?
        let offline: Bool
    }

    var lookup: Lookup { Lookup(link: link, permission: permission, offline: offline()) }

    /// Read the server's publication flag instead of inferring it from the local
    /// switch. A lookup started before a write must never undo that write.
    func refresh() async {
        guard let link, let access = access(), !updating else { return }
        guard !offline() else { disconnected = true; return }
        revision += 1
        let request = revision
        checking = true
        defer { if request == revision { checking = false } }
        do {
            let file = try await read(link, access.owner, receipt?.owner == access.owner ? receipt?.file : nil)
            guard request == revision, self.access() == access else { return }
            disconnected = false
            lookupFailure = nil
            confirmedOwner = access.owner
            if let file {
                receipt?.owner = access.owner
                receipt?.file = file.id
            } else if receipt?.owner != access.owner {
                return
            }
            receipt?.published = file?.published == true
            receipt?.unconfirmed = false
            if file?.published != true {
                // A remote withdrawal must not be undone by an unrelated save.
                // Keep the last sent digest until an explicit opt-in or text edit.
                receipt?.updated = nil
            }
            persist()
        } catch {
            guard request == revision, self.access() == access, !Task.isCancelled else { return }
            disconnected = Self.isOffline(error)
            lookupFailure = disconnected ? nil : access.owner
        }
    }

    private static func isOffline(_ error: Error) -> Bool {
        (error as? CloudAccount.Issue) == .noConnection || (error as? CloudAccount.Issue) == .offlineMode ||
            (error as? UploadError) == .offlineMode
    }

    func state(for project: RecordingProject) -> State {
        guard let access = access() else { return .hidden }
        let mine = receipt?.owner == access.owner
        let published = mine && receipt?.published == true && (confirmedOwner == access.owner || offline() || disconnected)
        if mine && receipt?.removing == true {
            if receipt?.failed == true || disconnected || offline() { return .removalFailed }
            if updating { return .updating }
        }
        if lookupFailure == access.owner, !offline(),
           project.showTranscriptOnSharePage || (mine && (receipt?.published == true || receipt?.removing == true)) {
            return .lookupFailed
        }
        if !access.canUpload { return published ? .removeOnly : .hidden }
        if published && (!project.showTranscriptOnSharePage || project.transcript == nil) { return .removeOnly }
        guard project.transcript != nil else { return .noTranscript }
        guard project.showTranscriptOnSharePage else { return .off }
        if updating || (checking && confirmedOwner != access.owner) { return .updating }
        if let owner = receipt?.owner, owner != access.owner { return .changed }
        if project.isAllAudioMuted || project.hasMutedTranscriptSource {
            if receipt?.published == true || receipt?.unconfirmed == true { return .changed }
            if link != nil && (offline() || disconnected) { return .offline }
            if link != nil && confirmedOwner != access.owner { return .updating }
            return project.isAllAudioMuted ? .soundOff : .mutedTrack
        }
        guard link != nil else { return .nextUpload }
        guard let receipt, matchesUpload(project, receipt) else { return .changed }
        if offline() || disconnected { return .offline }
        if let limit { return .limit(limit) }
        if receipt.failed { return receipt.published ? .failed : .initialFailure }
        if receipt.published && !published { return .updating }
        if published { return receipt.updated.map(State.updated) ?? .published }
        return .nextUpload
    }

    /// Called only after persistence succeeded, or after a video link was committed.
    func saved(_ project: RecordingProject, removing: Bool = false) {
        // A newer save always supersedes queued text, even if its new cuts,
        // mute state or account selection now prohibit publishing it.
        if updating { revision += 1 }
        pending = nil
        guard let link, let access = access(), var current = receipt,
              current.owner == nil || current.owner == access.owner else { return }
        let withdrawals = TranscriptWithdrawals(defaults: defaults, owner: access.owner)
        limit = nil
        let document: Data?
        if project.showTranscriptOnSharePage {
            guard access.canUpload else { return }
            // Opting back in cancels queued removal even if the current
            // sound or timeline prevents a replacement upload.
            if current.removing || withdrawals.entries[link.absoluteString] != nil {
                withdrawals.remove(link)
                current.removing = false
                current.failed = false
                receipt = current
                persist()
            }
            guard matchesUpload(project, current) else { return }
            do {
                guard let data = try project.transcriptForUpload(cc: current.cc) else { return }
                document = data
            } catch {
                limit = error as? ShareTranscript.Limit
                receipt?.failed = true
                persist()
                return
            }
        } else {
            guard current.removing || removing else { return }
            if !current.published && !current.unconfirmed && !current.removing {
                receipt?.digest = nil
                receipt?.failed = false
                persist()
                return
            }
            withdrawals.enqueue(link, file: current.file)
            document = nil
        }
        let digest = document.map(Self.digest)
        if document != nil && !updating && !current.failed && !current.unconfirmed && digest == current.digest { return }
        revision += 1
        checking = false
        disconnected = false
        current.owner = access.owner
        current.removing = document == nil
        receipt = current
        pending = Change(owner: access.owner, document: document, digest: digest)
        persist()
        start()
    }

    // A publication flag may disappear when the link expires. It takes a
    // successful withdrawal or an explicit opt-in to remove a queued request.
    func resumeWithdrawal(for url: URL, owner: UUID) async {
        let withdrawals = TranscriptWithdrawals(defaults: defaults, owner: owner)
        guard access()?.owner == owner, let id = withdrawals.entries[url.absoluteString] else { return }
        if link == nil { attach(url, raw: false, verified: nil, owner: owner) }
        guard link == url, receipt?.owner == nil || receipt?.owner == owner else { return }
        if !updating {
            receipt?.owner = owner
            if let file = UUID(uuidString: id) { receipt?.file = file }
            receipt?.removing = true
            pending = Change(owner: owner, document: nil, digest: nil)
            revision += 1
            checking = false
            start()
        }
        await waitForIdle()
    }

    func reconnect() {
        guard pending != nil else { return }
        disconnected = false
        start()
    }

    private func start() {
        guard !updating, let link, pending != nil else { return }
        if offline() {
            disconnected = true
            receipt?.failed = true
            persist()
            return
        }
        updating = true
        let token = generation
        task = Task { [weak self] in await self?.drain(link, token: token) }
    }

    // Serialize writes per link. A late PUT must finish before an off switch
    // sends DELETE. During a retry delay only the latest saved text is kept.
    private func drain(_ url: URL, token: Int) async {
        defer {
            if generation == token {
                updating = false
                task = nil
            }
        }
        var retried = false
        while generation == token, let change = pending {
            guard let access = access(), change.owner == access.owner,
                  change.document == nil || access.canUpload else { return }
            pending = nil
            let withdrawals = TranscriptWithdrawals(defaults: defaults, owner: change.owner)
            if change.document == nil && withdrawals.entries[url.absoluteString] == nil { continue }
            if change.document != nil && change.digest == receipt?.digest &&
                receipt?.failed != true && receipt?.unconfirmed != true { continue }
            let attempt = revision
            receipt?.unconfirmed = true
            persist()
            do {
                let file = try await write(change.document, url, receipt?.file, change.owner)
                guard generation == token else { return }
                confirmedOwner = change.owner
                lookupFailure = nil
                disconnected = false
                if change.document == nil {
                    withdrawals.remove(url)
                } else if receipt?.removing == true {
                    withdrawals.enqueue(url, file: file)
                }
                receipt?.file = file
                receipt?.digest = change.digest
                receipt?.updated = change.document == nil ? nil : Date()
                receipt?.published = change.document != nil
                receipt?.unconfirmed = false
                receipt?.failed = false
                receipt?.removing = withdrawals.entries[url.absoluteString] != nil
                persist()
                retried = false
            } catch {
                guard generation == token else { return }
                if pending == nil && revision == attempt { pending = change }
                guard pending != nil else { return }
                if case UploadError.rateLimited(let delay) = error, let delay, !retried {
                    retried = true
                    do { try await sleep(delay) } catch { return }
                    continue
                }
                if revision != attempt { continue }
                disconnected = offline() || Self.isOffline(error)
                receipt?.failed = true
                persist()
                return
            }
        }
    }

    func waitForIdle() async { await task?.value }
}
