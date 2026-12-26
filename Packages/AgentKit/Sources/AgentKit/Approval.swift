import Foundation
import SharedKit

public struct Signer: Codable, Hashable, Sendable {
    public let team: String
    public let identifier: String
    public let developerName: String?

    public init(team: String, identifier: String, developerName: String? = nil) {
        self.team = team
        self.identifier = identifier
        self.developerName = developerName
    }

    // Certificate display names can change. The approval key is always this exact pair.
    public static func == (lhs: Signer, rhs: Signer) -> Bool {
        lhs.team == rhs.team && lhs.identifier == rhs.identifier
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(team)
        hasher.combine(identifier)
    }

    public var displayName: String { developerName ?? team }

    public var knownClient: String? {
        switch (team, identifier) {
        case ("Q6L2SF6YDW", "com.anthropic.claude-code"): "Claude Code"
        case ("2DC432GLL2", "codex"): "Codex"
        default: nil
        }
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
    public var displayName: String { signer.knownClient ?? name }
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
    private let didChange: @Sendable () -> Void
    private let prompt: Prompt
    private let timeout: Duration
    private let shouldDefer: @MainActor @Sendable () -> Bool
    private var sessions: [UUID: (identity: AgentIdentity, name: String)] = [:]
    private var pending: [Pending] = []
    private var active: (id: UUID, task: Task<Void, Never>)?

    private struct Pending {
        let id: UUID
        let name: String
        let identity: AgentIdentity
        let answer: CheckedContinuation<ApprovalChoice?, Never>
        let watchdog: Task<Void, Never>
        let connected: @Sendable () -> Bool
        let deadline: ContinuousClock.Instant
    }

    public init(store: any ApprovalStore, timeout: Duration = .seconds(45),
                shouldDefer: @escaping @MainActor @Sendable () -> Bool = { false },
                didChange: @escaping @Sendable () -> Void = {},
                prompt: @escaping Prompt) {
        self.store = store
        self.timeout = timeout
        self.shouldDefer = shouldDefer
        self.didChange = didChange
        self.prompt = prompt
    }

    public func approvals() throws -> [Approval] { try store.load() }

    public func remove(_ signer: Signer) throws {
        try store.save(store.load().filter { $0.signer != signer })
        didChange()
        sessions = sessions.filter { $0.value.identity.signer != signer }
        for item in pending where item.identity.signer == signer {
            finish(item.id, .deny)
        }
    }

    func end(_ session: UUID) {
        sessions[session] = nil
        finish(session, .deny)
    }

    private func finish(_ id: UUID, _ choice: ApprovalChoice?) {
        guard let index = pending.firstIndex(where: { $0.id == id }) else { return }
        let item = pending.remove(at: index)
        item.watchdog.cancel()
        if active?.id == id { active?.task.cancel() }
        item.answer.resume(returning: choice)
    }

    private func presentNext() {
        guard active == nil, let item = pending.first else { return }
        let task = Task {
            let choice = await present(item)
            // Even on cancellation, wait for the window to close before showing another.
            active = nil
            if !Task.isCancelled {
                finish(item.id, .now < item.deadline ? choice : nil)
            }
            presentNext()
        }
        active = (item.id, task)
    }

    @MainActor
    private func present(_ item: Pending) async -> ApprovalChoice {
        while shouldDefer() {
            do { try await Task.sleep(for: .milliseconds(100)) } catch { return .deny }
        }
        guard !Task.isCancelled, .now < item.deadline, item.connected() else { return .deny }
        return await prompt(item.name, item.identity)
    }

    private func ask(_ session: UUID, name: String, identity: AgentIdentity,
                     connected: @escaping @Sendable () -> Bool) async -> ApprovalChoice? {
        await withCheckedContinuation { answer in
            let deadline = ContinuousClock.now.advanced(by: timeout)
            // The socket reader is waiting for this answer. Check for disconnects
            // without consuming the next request, including while queued.
            let watchdog = Task {
                while !Task.isCancelled {
                    if !connected() { finish(session, .deny); return }
                    let now = ContinuousClock.now
                    if now >= deadline { finish(session, nil); return }
                    try? await Task.sleep(until: min(deadline, now.advanced(by: .milliseconds(100))), clock: .continuous)
                }
            }
            pending.append(Pending(id: session, name: name, identity: identity, answer: answer,
                                   watchdog: watchdog, connected: connected, deadline: deadline))
            presentNext()
        }
    }

    public static func cleanLabel(_ value: String) -> String {
        let clean = value.unicodeScalars.lazy.filter {
            !$0.properties.isBidiControl && !CharacterSet.controlCharacters.contains($0)
                && !CharacterSet.newlines.contains($0)
        }.prefix(128)
        return String(String.UnicodeScalarView(clean)).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    @discardableResult
    func check(session: UUID, name: String, identity: AgentIdentity,
               connected: @escaping @Sendable () -> Bool = { true },
               isCurrent: @Sendable () -> Bool) async throws -> String {
        let name = identity.signer?.knownClient ?? Self.cleanLabel(name)
        guard !name.isEmpty else { throw AgentFailure.invalidArguments }
        guard identity.parentPID > 1, isCurrent() else { throw AgentFailure.parentExited }
        if let grant = sessions[session], grant.identity == identity { return grant.name }
        let signer = identity.persistentSigner
        if let signer {
            var saved = try store.load()
            if let index = saved.firstIndex(where: { $0.signer == signer }) {
                let approved = Self.cleanLabel(saved[index].displayName)
                guard !approved.isEmpty else { throw AgentFailure.denied }
                saved[index] = Approval(signer: signer, name: approved, lastUsed: Date())
                try store.save(saved)
                didChange()
                return approved
            }
        }
        guard let choice = await ask(session, name: name, identity: identity, connected: connected) else {
            throw AgentFailure.timeout
        }
        guard connected(), isCurrent() else { throw AgentFailure.parentExited }
        switch choice {
        case .deny: throw AgentFailure.denied
        case .allow where signer != nil:
            if let signer {
                var saved = try store.load().filter { $0.signer != signer }
                saved.append(Approval(signer: signer, name: name, lastUsed: Date()))
                try store.save(saved)
                didChange()
            }
        case .allow, .session:
            sessions[session] = (identity, name)
        }
        return name
    }

    func stillApproved(session: UUID, identity: AgentIdentity) throws -> Bool {
        if sessions[session]?.identity == identity { return true }
        guard let signer = identity.persistentSigner else { return false }
        return try store.load().contains { $0.signer == signer }
    }
}
