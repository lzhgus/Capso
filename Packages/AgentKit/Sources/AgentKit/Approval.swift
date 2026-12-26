import Foundation
import SharedKit

public struct Signer: Codable, Hashable, Sendable {
    public let team: String
    public let identifier: String

    public init(team: String, identifier: String) {
        self.team = team
        self.identifier = identifier
    }
}

public struct AgentIdentity: Equatable, Sendable {
    public let executable: String
    public let signer: Signer?
    public let parentPID: Int32
    let started: UInt64

    public init(executable: String, signer: Signer?, parentPID: Int32, started: UInt64 = 0) {
        self.executable = executable
        self.signer = signer
        self.parentPID = parentPID
        self.started = started
    }

    public var persistentSigner: Signer? {
        guard let signer, !signer.team.isEmpty, !signer.identifier.isEmpty else { return nil }
        let runtime = #"^(?:node(?:js)?|pythonw?|pypy|sh|bash|zsh|dash|fish|ksh|tcsh|csh|pwsh|ruby|perl|php|deno|bun|java|osascript|swift)(?:[-.]?\d+)*$"#
        for name in [executable, signer.identifier.split(separator: ".").last.map(String.init) ?? ""] {
            if name.lowercased().range(of: runtime, options: .regularExpression) != nil { return nil }
        }
        return signer
    }
}

public struct Approval: Codable, Sendable {
    public let signer: Signer
    public let name: String
    public let lastUsed: Date
}

public protocol ApprovalStore: Sendable {
    func load() throws -> [Approval]
    func save(_ approvals: [Approval]) throws
}

public struct KeychainApprovalStore: ApprovalStore {
    private let helper: KeychainHelper
    private let account = "approved-clients-v1"

    public init(bundleID: String) {
        helper = KeychainHelper(service: bundleID + ".agents")
    }

    public func load() throws -> [Approval] {
        guard let value = try helper.get(account: account) else { return [] }
        return try JSONDecoder().decode([Approval].self, from: Data(value.utf8))
    }

    public func save(_ approvals: [Approval]) throws {
        if approvals.isEmpty {
            try helper.delete(account: account)
        } else {
            let data = try JSONEncoder().encode(approvals)
            try helper.set(String(decoding: data, as: UTF8.self), account: account)
        }
    }
}

public enum ApprovalChoice: Sendable { case allow, session, deny }

/// Consent follows the bridge's direct parent. A client name is only a label.
public actor ApprovalCenter {
    public typealias Prompt = @MainActor @Sendable (String, AgentIdentity) async -> ApprovalChoice
    private let store: any ApprovalStore
    private let prompt: Prompt
    private let timeout: Duration
    private var sessions: [UUID: AgentIdentity] = [:]
    private var pending: [UUID: Pending] = [:]

    private struct Pending {
        let answer: CheckedContinuation<ApprovalChoice?, Never>
        let prompt: Task<Void, Never>
        let timer: Task<Void, Never>
        let identity: AgentIdentity
    }

    public init(store: any ApprovalStore, timeout: Duration = .seconds(45), prompt: @escaping Prompt) {
        self.store = store
        self.timeout = timeout
        self.prompt = prompt
    }

    public func approvals() throws -> [Approval] { try store.load() }

    public func remove(_ signer: Signer) throws {
        try store.save(store.load().filter { $0.signer != signer })
        sessions = sessions.filter { $0.value.signer != signer }
        for id in pending.keys where pending[id]?.identity.signer == signer {
            finish(id, .deny)
        }
    }

    func end(_ session: UUID) {
        sessions[session] = nil
        finish(session, .deny)
    }

    private func finish(_ id: UUID, _ choice: ApprovalChoice?) {
        guard let item = pending.removeValue(forKey: id) else { return }
        item.timer.cancel()
        item.prompt.cancel()
        item.answer.resume(returning: choice)
    }

    private func ask(_ session: UUID, name: String, identity: AgentIdentity) async -> ApprovalChoice? {
        await withCheckedContinuation { answer in
            let request = Task {
                let choice = await prompt(name, identity)
                if !Task.isCancelled { finish(session, choice) }
            }
            let timer = Task {
                try? await Task.sleep(for: timeout)
                if !Task.isCancelled { finish(session, nil) }
            }
            pending[session] = Pending(answer: answer, prompt: request, timer: timer, identity: identity)
        }
    }

    func check(session: UUID, name: String, identity: AgentIdentity,
               isCurrent: @Sendable () -> Bool) async throws {
        guard identity.parentPID > 1, isCurrent() else { throw AgentFailure.parentExited }
        if sessions[session] == identity { return }
        let signer = identity.persistentSigner
        if let signer {
            var saved = try store.load()
            if let index = saved.firstIndex(where: { $0.signer == signer }) {
                saved[index] = Approval(signer: signer, name: saved[index].name, lastUsed: Date())
                try store.save(saved)
                return
            }
        }
        guard let choice = await ask(session, name: name, identity: identity) else { throw AgentFailure.timeout }
        guard isCurrent() else { throw AgentFailure.parentExited }
        switch choice {
        case .deny: throw AgentFailure.denied
        case .allow where signer != nil:
            if let signer {
                var saved = try store.load().filter { $0.signer != signer }
                saved.append(Approval(signer: signer, name: name, lastUsed: Date()))
                try store.save(saved)
            }
        case .allow, .session:
            sessions[session] = identity
        }
    }

    func stillApproved(session: UUID, identity: AgentIdentity) throws -> Bool {
        if sessions[session] == identity { return true }
        guard let signer = identity.persistentSigner else { return false }
        return try store.load().contains { $0.signer == signer }
    }
}
