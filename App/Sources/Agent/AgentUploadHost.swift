import AccountKit
import AgentKit
import Foundation
import SharedKit

extension UploadStaging: AgentUploadStaging {}

extension AgentService {
    static func uploadHost(history: HistoryCoordinator, defaults: UserDefaults) -> AgentUploadHost {
        let access = CloudAccess.shared
        return AgentUploadHost(stage: { try UploadStaging() }, enabled: {
            access.isAvailable && defaults.bool(forKey: "agentAllowUploads")
        }, prepare: {
            try await access.prepareAgentUpload()
        }, upload: { owner, id, file, agent, cancel, progress in
            try await access.publishAgentFile(file, owner: owner, entry: id, history: history,
                                              agent: agent, onCancel: cancel, progress: progress)
        })
    }
}

extension CloudAccess {
    private func uploadAccount() throws -> CloudAccount {
        guard selected, let account = openPage() else { throw AgentUploadFailure.destination }
        guard !NetworkPolicy.process.isOffline, !NetworkPolicy().isOffline else { throw AgentUploadFailure.offline }
        return account
    }

    func prepareAgentUpload() async throws -> UUID {
        let account = try uploadAccount()
        do {
            try await account.restoreUploadSession()
            guard let owner = account.accountID else { throw AgentUploadFailure.signedOut }
            let status = try await account.uploadStatus()
            guard status.availableUntil != nil else { throw AgentUploadFailure.subscription }
            guard selected, owner == account.accountID else { throw AgentUploadFailure.changed }
            return owner
        } catch let error as UploadError {
            throw agentFailure(error)
        }
    }

    // Never copy an agent link to the clipboard or expose it before completion.
    func publishAgentFile(_ file: URL, owner: UUID, entry: UUID, history: HistoryCoordinator,
                          agent: String, display: AgentUploadProgress = AgentUploadProgress(),
                          onCancel: @escaping @Sendable () -> Void,
                          progress: @escaping AgentUploadHost.Progress) async throws -> URL {
        let account = try uploadAccount()
        guard owner == account.accountID else { throw AgentUploadFailure.changed }
        let reviews = reviews(for: account)
        let video = file.pathExtension == "mp4"
        let version = video ? history.storedManifestURL(for: entry).map { history.recordingExports.version(at: $0) } : nil
        let task = Task {
            guard owner == account.accountID, selected else { throw AgentUploadFailure.changed }
            if video && history.blurAnalysisInProgress(for: entry) { throw AgentUploadFailure.analyzingBlur }
            return try await account.upload(file: file, contentType: video ? "video/mp4" : "image/png",
                                     history: UploadHistory(id: entry, version: version), trackCompletion: true,
                                     temporarySource: true,
                                     progress: { sent, total in
                progress(sent, total)
                Task { @MainActor in display.update(sent, total) }
            })
        }
        display.begin(agent: agent) {
            onCancel()
            task.cancel()
        }
        let result: UploadResult
        do {
            defer { display.finish() }
            result = try await task.value
        } catch let receipt as UploadConfirmation {
            checkPending()
            if display.cancelled {
                throw CancellationError()
            }
            throw PendingAgentUpload { [self] in
                guard Date.now < receipt.expires else { throw AgentUploadFailure.unconfirmed }
                guard try uploadAccount() === account, account.accountID == owner else { throw AgentUploadFailure.changed }
                let confirmation: UploadResult?
                do { confirmation = try await account.confirmUpload(receipt) }
                catch let error as UploadError where [.notSignedIn, .accessRequired, .offlineMode].contains(error) {
                    throw agentFailure(error)
                }
                guard let result = confirmation else { return nil }
                guard account.accountID == owner else { throw AgentUploadFailure.changed }
                if await !history.recoverUpload(result) {
                    notices.published(result, account: account, history: history, reviews: reviews, unattached: true)
                }
                return result.link
            }
        } catch let error as UploadError {
            throw agentFailure(error)
        }

        let attached = await history.recoverUpload(result)
        let cancelled = result.cancellationRequested || display.cancelled
        if !attached || cancelled {
            notices.published(result, account: account, history: history, reviews: reviews, unattached: !cancelled)
        }
        if cancelled { throw CancellationError() }
        return result.link
    }

    private func agentFailure(_ error: UploadError) -> AgentUploadFailure {
        switch error {
        case .notSignedIn: .signedOut
        case .accessRequired: .subscription
        case .offlineMode: .offline
        default: .unavailable
        }
    }
}
