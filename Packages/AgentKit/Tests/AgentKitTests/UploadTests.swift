import Foundation
import Synchronization
import Testing
@testable import AgentKit

private final class Folder: AgentUploadStaging {
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    init() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    }
    deinit { try? FileManager.default.removeItem(at: directory) }
}

@MainActor
final class UploadSpy {
    let owner = UUID()
    var enabled = true
    var failure: AgentUploadFailure?
    var prepares = 0
    var prompts: [UploadConsent] = []
    var sent: [Data] = []
    var preview: Data?
    var answer: ApprovalChoice = .session
    var onPrompt: (() -> Void)?
    var waiting = false
    var transferring = false
    var closed = false
    var saved = false
    var transferError: (any Error)?
    var cancel: (@Sendable () -> Void)?

    func ask(_ consent: UploadConsent) async -> ApprovalChoice {
        prompts.append(consent)
        preview = try? Data(contentsOf: consent.file)
        onPrompt?()
        defer { closed = true }
        while waiting && !Task.isCancelled { try? await Task.sleep(for: .milliseconds(5)) }
        return answer
    }

    var host: AgentUploadHost {
        AgentUploadHost(stage: { try Folder() }, enabled: { self.enabled }, prepare: {
            self.prepares += 1
            if let failure = self.failure { throw failure }
            return self.owner
        }, upload: { account, _, url, agent, cancel, progress in
            #expect(agent == self.prompts.last?.agent)
            self.cancel = cancel
            #expect(account == self.owner)
            #expect(url == self.prompts.last?.file)
            self.sent.append(try Data(contentsOf: url))
            progress(1, 2)
            while self.transferring { try await Task.sleep(for: .milliseconds(5)) }
            if let error = self.transferError { throw error }
            self.saved = true
            return URL(string: "https://127.0.0.1/s/example")!
        })
    }

    func wait(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        while !condition() {
            guard ContinuousClock.now < deadline else { throw URLError(.timedOut) }
            try await Task.sleep(for: .milliseconds(5))
        }
    }
}

extension AgentSession {
    func pollUpload(_ id: UUID, until status: String? = nil) async throws -> JSON {
        let deadline = ContinuousClock.now + .seconds(4)
        let request: JSON = ["jsonrpc": "2.0", "id": 10, "method": "tools/call",
            "params": ["name": "upload_capture", "arguments": ["id": .string(id.uuidString)]]]
        repeat {
            let reply = try await response(request)
            guard let result = reply?["result"] else { return reply?["error"] ?? .null }
            let state = try body(result)
            if status == nil || state["status"]?.string == status { return state }
            try await Task.sleep(for: .milliseconds(5))
        } while ContinuousClock.now < deadline
        throw URLError(.timedOut)
    }
}

@MainActor
@Test func concurrentConnectionsWaitForThePreviousUploadPanelToClose() async throws {
    let spy = UploadSpy()
    spy.waiting = true
    let approvals = ApprovalCenter(store: MemoryApprovals(), uploadPrompt: { consent in
        if !spy.prompts.isEmpty { #expect(spy.closed) }
        return await spy.ask(consent)
    }) { _, _ in .deny }
    let consent = UploadConsent(agent: "Tester", file: URL(filePath: "/dev/null"), duration: nil, expires: nil)
    let first = Task {
        try await approvals.approveUpload(consent, session: UUID(), identity: signed, connected: { true })
    }
    defer { spy.waiting = false }
    try await spy.wait { spy.prompts.count == 1 }
    let queued = Mutex(false)
    let second = Task {
        try await approvals.approveUpload(consent, session: UUID(), identity: signed, connected: {
            queued.withLock { $0 = true }
            return true
        })
    }
    try await spy.wait { queued.withLock { $0 } }
    #expect(spy.prompts.count == 1)
    spy.waiting = false
    try await first.value
    try await second.value
    #expect(spy.prompts.count == 2)
}
