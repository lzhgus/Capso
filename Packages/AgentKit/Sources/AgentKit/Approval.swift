import Foundation
import SharedKit

public struct Signer: Codable, Hashable, Sendable {
    public let team: String
    public let identifier: String
    // Names cached before we checked the certificate extensions must not be displayed.
    private enum CodingKeys: String, CodingKey { case team, identifier, developerName = "developerIDName" }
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
        case ("5Y6N3AJ54S", "xai-grok-pager"): "Grok Build"
        case ("5Y6N3AJ54S", let id) where id.wholeMatch(
            of: #/agent-host-[0-9]+\.[0-9]+\.[0-9]+-macos-(?:aarch64|arm64|x86_64)/#
        ) != nil: "Grok Build"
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
    public typealias RecordingPrompt = @MainActor @Sendable (RecordingConsent) async -> ApprovalChoice
    public typealias UploadPrompt = @MainActor @Sendable (UploadConsent) async -> ApprovalChoice
    private let uploadPrompt: UploadPrompt
    private let recordingPrompt: RecordingPrompt
    private var recordingBlocks: [UUID: (denials: Int, until: ContinuousClock.Instant)] = [:]
    private let prompt: Prompt
    private let timeout: Duration
    nonisolated let now: @Sendable () -> ContinuousClock.Instant
    private let shouldDefer: @MainActor @Sendable () -> Bool
    private var sessions: [UUID: (identity: AgentIdentity, name: String)] = [:]
    private var blocked: [UUID: PromptBlock] = [:]
    private var pending: [Pending] = []
    private var active: (id: UUID, task: Task<Void, Never>)?

    private enum PromptBlock {
        case denied
        case timedOut(until: ContinuousClock.Instant)
    }

    private struct Pending {
        let id: UUID
        let name: String
        let identity: AgentIdentity
        let recording: RecordingConsent?
        let upload: UploadConsent?
        let answer: CheckedContinuation<Result<ApprovalChoice, AgentFailure>, Never>
        let watchdog: Task<Void, Never>
        let connected: @Sendable () -> Bool
        let deadline: ContinuousClock.Instant
    }

    public init(store: any ApprovalStore, timeout: Duration = .seconds(45),
                now: @escaping @Sendable () -> ContinuousClock.Instant = { .now },
                shouldDefer: @escaping @MainActor @Sendable () -> Bool = { false },
                didChange: @escaping @Sendable () -> Void = {},
                uploadPrompt: @escaping UploadPrompt = { _ in .deny },
                recordingPrompt: @escaping RecordingPrompt = { _ in .deny },
                prompt: @escaping Prompt) {
        self.store = store
        self.timeout = timeout
        self.now = now
        self.shouldDefer = shouldDefer
        self.didChange = didChange
        self.prompt = prompt
        self.recordingPrompt = recordingPrompt
        self.uploadPrompt = uploadPrompt
    }

    public func approvals() throws -> [Approval] { try store.load() }

    public func remove(_ signer: Signer) throws {
        try store.save(store.load().filter { $0.signer != signer })
        didChange()
        sessions = sessions.filter { $0.value.identity.signer != signer }
        for item in pending where item.identity.signer == signer {
            finish(item.id, .failure(.denied))
        }
    }

    func end(_ session: UUID) {
        sessions[session] = nil
        blocked[session] = nil
        recordingBlocks[session] = nil
        finish(session, .failure(.denied))
    }

    private func finish(_ id: UUID, _ result: Result<ApprovalChoice, AgentFailure>) {
        guard let index = pending.firstIndex(where: { $0.id == id }) else { return }
        let item = pending.remove(at: index)
        item.watchdog.cancel()
        if active?.id == id { active?.task.cancel() }
        // Record the outcome before resuming. Revocation and disconnect are not user choices.
        let until = now().advanced(by: .seconds(60))
        if item.recording != nil {
            let count = recordingBlocks[id]?.denials ?? 0
            switch result {
            case .success(.deny): recordingBlocks[id] = (count + 1, until)
            case .failure(.timeout): recordingBlocks[id] = (count, until)
            case .success: recordingBlocks[id] = nil
            default: break
            }
        } else if item.upload == nil {
            switch result {
            case .success(.deny): blocked[id] = .denied
            case .failure(.timeout): blocked[id] = .timedOut(until: until)
            default: break
            }
        }
        item.answer.resume(returning: result)
    }

    private func presentNext() {
        guard active == nil, let item = pending.first else { return }
        let task = Task {
            let choice = await present(item)
            // Even on cancellation, wait for the window to close before showing another.
            active = nil
            if !Task.isCancelled {
                if !item.connected() {
                    finish(item.id, .failure(.parentExited))
                } else {
                    finish(item.id, now() < item.deadline ? .success(choice) : .failure(.timeout))
                }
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
        guard !Task.isCancelled, now() < item.deadline, item.connected() else { return .deny }
        if let upload = item.upload { return await uploadPrompt(upload) }
        if let recording = item.recording { return await recordingPrompt(recording) }
        return await prompt(item.name, item.identity)
    }

    func approveUpload(_ consent: UploadConsent, session: UUID, identity: AgentIdentity,
                       connected: @escaping @Sendable () -> Bool) async throws {
        let answer = try await ask(session, name: consent.agent, identity: identity,
                                   upload: consent, connected: connected).get()
        guard answer != .deny else { throw AgentFailure.userDenied }
    }

    func approveRecording(_ consent: RecordingConsent, session: UUID, identity: AgentIdentity,
                          connected: @escaping @Sendable () -> Bool) async throws {
        if let block = recordingBlocks[session] {
            guard block.denials < 2 else { throw RecordingFailure.denied }
            guard now() >= block.until else { throw RecordingFailure.cooldown }
        }
        let choice = try await ask(session, name: consent.agent, identity: identity,
                                   recording: consent, connected: connected).get()
        if choice == .deny {
            if recordingBlocks[session]?.denials == 2 { throw RecordingFailure.denied }
            throw RecordingFailure.declined
        }
    }

    func cancelRecordingPrompt(_ session: UUID) {
        if pending.contains(where: { $0.id == session && $0.recording != nil }) {
            finish(session, .failure(.denied))
        }
    }

    private func ask(_ session: UUID, name: String, identity: AgentIdentity,
                     recording: RecordingConsent? = nil, upload: UploadConsent? = nil,
                     connected: @escaping @Sendable () -> Bool) async -> Result<ApprovalChoice, AgentFailure> {
        guard !pending.contains(where: { $0.id == session }) else { return .failure(.denied) }
        let limit = now().advanced(by: timeout + .seconds(upload?.duration ?? 0))
        let deadline = min(upload?.expires ?? limit, limit)
        guard now() < deadline else { return .failure(.timeout) }
        return await withCheckedContinuation { answer in
            // Check for disconnects without consuming the next request, even while queued.
            let watchdog = Task {
                while !Task.isCancelled {
                    if !connected() { finish(session, .failure(.parentExited)); return }
                    let remaining = now().duration(to: deadline)
                    if remaining <= .zero { finish(session, .failure(.timeout)); return }
                    try? await Task.sleep(for: min(remaining, .milliseconds(100)))
                }
            }
            pending.append(Pending(id: session, name: name, identity: identity, recording: recording, upload: upload,
                                   answer: answer, watchdog: watchdog, connected: connected, deadline: deadline))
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
        if case .denied = blocked[session] { throw AgentFailure.userDenied }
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
        if case .timedOut(let until) = blocked[session] {
            guard now() >= until else { throw AgentFailure.timeout }
            blocked[session] = nil
        }
        let choice = try await ask(session, name: name, identity: identity, connected: connected).get()
        guard connected(), isCurrent() else { throw AgentFailure.parentExited }
        switch choice {
        case .deny: throw AgentFailure.userDenied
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
        try approvedName(session: session, identity: identity) != nil
    }

    func approvedName(session: UUID, identity: AgentIdentity) throws -> String? {
        if case .denied = blocked[session] { return nil }
        if let grant = sessions[session], grant.identity == identity { return grant.name }
        guard let signer = identity.persistentSigner,
              let saved = try store.load().first(where: { $0.signer == signer }) else { return nil }
        let name = Self.cleanLabel(saved.displayName)
        return name.isEmpty ? nil : name
    }
}
