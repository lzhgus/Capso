import AccountKit
import Foundation
import Network
import Observation
import SharedKit

/// Only a status response can opt an account into the feature. No probing the
/// transcript endpoints, including when an older service is in use.
@MainActor @Observable
final class TranscriptAccess {
    private let defaults: UserDefaults
    private weak var cloud: CloudAccess?
    private var connected = true
    @ObservationIgnored private var recoveringPages: [URL: TranscriptPage] = [:]
    @ObservationIgnored private var restoring: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored private var monitor: NWPathMonitor?
    @ObservationIgnored private let pages = NSHashTable<TranscriptPage>.weakObjects()

    @ObservationIgnored var waitForWithdrawalRetry: @MainActor (Duration) async throws -> Void = {
        try await Task.sleep(for: $0)
    }
    @ObservationIgnored private(set) var withdrawalRetry: (owner: UUID, task: Task<Void, Never>)?

    init(cloud: CloudAccess, defaults: UserDefaults) {
        self.cloud = cloud
        self.defaults = defaults
    }

    private func key(_ owner: UUID) -> String { "TranscriptAccess." + owner.uuidString }

    private var offline: Bool {
        !connected || NetworkPolicy.process.isOffline || NetworkPolicy(defaults: defaults).isOffline
    }

    var permission: TranscriptPage.Access? {
        guard let cloud, cloud.selected, let account = cloud.openedAccount,
              let owner = account.accountID, account.state != .disabled, account.state != .signingOut else { return nil }
        if let status = account.status {
            return .resolve(owner: owner, selected: cloud.selected,
                            supported: status.storage?.supportsTranscript == true, active: status.availableUntil != nil)
        }
        guard offline || account.issue == .noConnection || account.issue == .offlineMode,
              let active = defaults.object(forKey: key(owner)) as? Bool else { return nil }
        return .init(owner: owner, canUpload: active)
    }

    func observe(_ account: CloudAccount) {
        withObservationTracking {
            guard let owner = account.accountID, let status = account.status else { return }
            if status.storage?.supportsTranscript == true {
                defaults.set(status.availableUntil != nil, forKey: key(owner))
                if !offline { listen() }
            } else {
                defaults.removeObject(forKey: key(owner))
            }
        } onChange: { [weak self, weak account] in
            Task { @MainActor in
                guard let self, let account else { return }
                self.observe(account)
                if let owner = account.accountID, self.permission?.owner == owner {
                    await self.resumeWithdrawals(owner)
                }
            }
        }
    }

    /// Revalidate a previously advertised capability on session restore.
    func restore(_ account: CloudAccount) async {
        guard let owner = account.accountID, cloud?.selected == true,
              defaults.object(forKey: key(owner)) != nil || !TranscriptWithdrawals(defaults: defaults, owner: owner).entries.isEmpty,
              !NetworkPolicy.process.isOffline, !NetworkPolicy(defaults: defaults).isOffline else { return }
        listen()
        if account.status == nil { await account.refreshStatus(waitForDevices: false) }
        await resumeWithdrawals(owner)
    }

    private func scheduleWithdrawalRetry(for owner: UUID) {
        guard withdrawalRetry?.owner != owner, permission?.owner == owner else { return }
        withdrawalRetry?.task.cancel()
        let queue = TranscriptWithdrawals(defaults: defaults, owner: owner)
        // Keep the task registered while draining the queue so a failed retry
        // cannot start another sequence. A new owner gets a separate budget.
        let task = Task { [weak self, waitForWithdrawalRetry] in
            defer { if !Task.isCancelled { self?.withdrawalRetry = nil } }
            for delay in [60, 300, 900] {
                guard !queue.entries.isEmpty else { return }
                do { try await waitForWithdrawalRetry(.seconds(delay)) } catch { return }
                guard !Task.isCancelled, self?.permission?.owner == owner else { return }
                await self?.resumeWithdrawals(owner)
            }
        }
        withdrawalRetry = (owner, task)
    }

    private func resumeWithdrawals(_ owner: UUID) async {
        guard !offline, cloud?.openedAccount?.status?.storage?.supportsTranscript == true,
              permission?.owner == owner else { return }
        if let active = restoring[owner] {
            await active.value
            return
        }
        let queue = TranscriptWithdrawals(defaults: defaults, owner: owner)
        let links = queue.entries.keys.compactMap { URL(string: $0) }
        guard !links.isEmpty else { return }
        let task = Task { @MainActor in
            for link in links {
                guard !offline, permission?.owner == owner else { return }
                // Reuse a live page so an earlier PUT and a later opt-in
                // remain serialized with this withdrawal.
                let page = pages.allObjects.first { $0.link == link } ?? makePage()
                recoveringPages[link] = page
                await page.resumeWithdrawal(for: link, owner: owner)
                recoveringPages[link] = nil
            }
        }
        restoring[owner] = task
        await task.value
        restoring[owner] = nil
    }

    private func listen() {
        guard monitor == nil else { return }
        let watcher = NWPathMonitor()
        monitor = watcher
        watcher.pathUpdateHandler = { [weak self] path in
            let reachable = path.status == .satisfied
            Task { @MainActor in
                guard let self, self.connected != reachable else { return }
                self.connected = reachable
                guard reachable, let cloud = self.cloud, cloud.selected, let account = cloud.openedAccount else { return }
                await self.restore(account)
                for page in self.pages.allObjects { page.reconnect() }
            }
        }
        watcher.start(queue: DispatchQueue(label: "Transcript connectivity"))
    }

    func makePage(for link: URL? = nil) -> TranscriptPage {
        if let link, let page = recoveringPages[link] { return page }
        let page = TranscriptPage(defaults: defaults, access: { [weak self] in self?.permission },
            offline: { [weak self] in self?.offline ?? true },
            read: { [weak self] url, owner, file in
                guard let account = self?.cloud?.openedAccount else { throw UploadError.notSignedIn }
                return try await account.transcriptFile(for: url, accountID: owner, knownID: file).map {
                    TranscriptPage.Remote(id: $0.id, published: $0.transcript == true)
                }
            }, write: { [weak self] data, url, id, owner in
                guard let account = self?.cloud?.openedAccount else { throw UploadError.notSignedIn }
                do {
                    return try await account.setTranscript(data, for: url, fileID: id, accountID: owner)
                } catch {
                    if data == nil { self?.scheduleWithdrawalRetry(for: owner) }
                    throw error
                }
            })
        pages.add(page)
        return page
    }

    deinit {
        withdrawalRetry?.task.cancel()
        monitor?.cancel()
    }
}
