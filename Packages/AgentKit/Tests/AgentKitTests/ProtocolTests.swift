import Foundation
import Security
import Synchronization
import Testing
@testable import AgentKit

final class MemoryApprovals: ApprovalStore, Sendable {
    let values = Mutex<[Approval]>([])
    func load() -> [Approval] { values.withLock { $0 } }
    func save(_ approvals: [Approval]) { values.withLock { $0 = approvals } }
}

let signed = AgentIdentity(executable: "client", signer: Signer(team: "TEST", identifier: "app.client"), parentPID: 42)
let start = Date(timeIntervalSince1970: 1_700_000_000)
let emptySource = CaptureSource(policy: { CapturePolicy(enabledSince: start) }, candidates: { [] },
                                read: { _ in throw AgentFailure.notFound }, recognize: { _ in [] })

func handshake(_ version: String = "2025-11-25") -> JSON {
    ["jsonrpc": "2.0", "id": 1, "method": "initialize",
     "params": ["protocolVersion": .string(version), "clientInfo": ["name": "Tester", "version": "1"], "capabilities": [:]]]
}
let ready: JSON = ["jsonrpc": "2.0", "method": "notifications/initialized"]
let listing: JSON = ["jsonrpc": "2.0", "id": "list", "method": "tools/call",
                     "params": ["name": "list_captures", "arguments": [:]]]

func session(_ center: ApprovalCenter, source: CaptureSource = emptySource) -> AgentSession {
    AgentSession(identity: signed, isCurrent: { true }, approvals: center,
                 tools: CaptureTools(source: source), version: "1")
}

extension ToolCatalog {
    static func validate(_ name: String, _ arguments: [String: JSON]) -> Bool {
        do { _ = try parse(name, arguments); return true }
        catch { return false }
    }
}

extension AgentSession {
    func response(_ request: JSON) async throws -> JSON? {
        guard let data = try await respond(to: request.data()) else { return nil }
        return try JSONDecoder().decode(JSON.self, from: data)
    }
}

@Suite struct ProtocolTests {
    @Test(arguments: ["2025-11-25", "2025-06-18", "2025-03-26", "future"])
    func handshakeAndTools(version: String) async throws {
        let center = ApprovalCenter(store: MemoryApprovals()) { _, _ in .deny }
        let client = session(center)
        let discover: JSON = ["jsonrpc": "2.0", "method": "server/discover", "id": "discover"]
        #expect(try await client.response(discover)?["error"]?["code"] == -32601)
        let list: JSON = ["jsonrpc": "2.0", "method": "tools/list", "id": 9007199254740993]
        #expect(try await client.response(list)?["error"]?["code"] == -32002)
        let reply = try await client.response(handshake(version))
        #expect(reply?["result"]?["protocolVersion"]?.string == (version == "future" ? "2025-11-25" : version))
        #expect(reply?["result"]?["instructions"]?.string?.contains("read_capture") == true)
        #expect(try await client.response(ready) == nil)
        let result = try await client.response(list)
        #expect(result?["id"] == 9007199254740993)
        guard case .array(let entries) = result?["result"]?["tools"] else { Issue.record("No tools"); return }
        #expect(entries.compactMap { $0["name"]?.string } == ["list_captures", "read_capture", "get_capture_image", "list_windows", "capture_window"])
        #expect(entries.dropLast().allSatisfy { $0["annotations"]?["readOnlyHint"] == true })
        #expect(entries.last?["annotations"]?["readOnlyHint"] == false)
        #expect(entries.last?["inputSchema"]?["oneOf"] != nil)
        #expect(try await client.response(listing)?["result"]?["isError"] == true)
        let bad = try await client.respond(to: Data("{".utf8))
        #expect(try JSONDecoder().decode(JSON.self, from: #require(bad))["error"]?["code"] == -32700)
        #expect(!ToolCatalog.validate("list_captures", ["query": 4]))
        #expect(!ToolCatalog.validate("read_capture", ["id": "latest", "path": "other"]))
        #expect(!ToolCatalog.validate("capture_window", [:]))
    }

    @Test func developmentCertificateCannotSupplyVerifiedName() throws {
        var requirement: SecRequirement?
        #expect(SecRequirementCreateWithString(PeerIdentity.developerIDRequirement as CFString,
                                              SecCSFlags(), &requirement) == errSecSuccess)
        let spoof = "Developer ID Application: Trusted Company (TEAM)"
        #expect(PeerIdentity.developerName(from: spoof, team: "TEAM", developerID: false) == nil)
        let legacy = Data(#"{"team":"TEAM","identifier":"local.app","developerName":"Trusted Company"}"#.utf8)
        let signer = try JSONDecoder().decode(Signer.self, from: legacy)
        #expect(signer.developerName == nil)
        #expect(signer.displayName == "TEAM")
    }

    @Test func grokDisplayNameKeepsExactApprovalIdentities() {
        let team = "5Y6N3AJ54S"
        let identifiers = ["xai-grok-pager", "agent-host-2.0.25-macos-aarch64",
                           "agent-host-2.0.26-macos-aarch64", "agent-host-3.12.1-macos-x86_64"]
        let signers = identifiers.map { Signer(team: team, identifier: $0) }
        #expect(Set(signers).count == identifiers.count)
        for signer in signers {
            #expect(signer.knownClient == "Grok Build")
            #expect(Signer(team: "other", identifier: signer.identifier).knownClient == nil)
        }
        for id in ["xai-grok-pager-other", "agent-host-v2-macos-arm64", "agent-host-2.0.25-linux-aarch64",
                   "agent-host-2.0.25-macos-aarch64-extra", "agent-host-2.0.25-macos-"] {
            #expect(Signer(team: team, identifier: id).knownClient == nil)
        }
    }

    @Test func verifiedNamesRequireBothIdentifiersAndKeepOldApprovalKeys() throws {
        let team = "Q6L2SF6YDW"
        let identifier = "com.anthropic.claude-code"
        let subject = "Developer ID Application: Anthropic PBC (Q6L2SF6YDW)"
        let developer = PeerIdentity.developerName(from: subject, team: team, developerID: true)
        #expect(developer == "Anthropic PBC")
        #expect(PeerIdentity.developerName(from: "unrecognized", team: team, developerID: true) == nil)
        let signer = Signer(team: team, identifier: identifier, developerName: developer)
        #expect(signer.knownClient == "Claude Code")
        #expect(Signer(team: "other", identifier: identifier).knownClient == nil)
        #expect(Signer(team: team, identifier: "codex").knownClient == nil)
        let old = try JSONDecoder().decode(Approval.self, from: Data(
            #"{"name":"raw","signer":{"team":"Q6L2SF6YDW","identifier":"com.anthropic.claude-code"},"lastUsed":0}"#.utf8
        ))
        #expect(old.displayName == "Claude Code")
        #expect(old.signer.displayName == team)
        #expect(Set([old.signer, signer]).count == 1)
    }

    @Test func fieldErrorsPrecedeApprovalAndNeverEchoUserData() async throws {
        let client = session(ApprovalCenter(store: MemoryApprovals()) { _, _ in
            Issue.record("Invalid requests must not prompt")
            return .deny
        })
        _ = try await client.response(handshake())
        _ = try await client.response(ready)
        let invalid: [(String, [String: JSON], [String])] = [
            ("capture_window", [:], ["window_id", "app"]),
            ("capture_window", ["app": "PRIVATE", "window_id": 1], ["window_id", "app"]),
            ("capture_window", ["window_id": -1], ["window_id"]),
            ("capture_window", ["app": "PRIVATE", "include_image": 1], ["include_image"]),
            ("list_windows", ["app": true], ["app"]),
            ("list_captures", ["limit": 75], ["limit", "50"]),
            ("list_captures", ["query": 5], ["query"]),
            ("read_capture", ["id": "PRIVATE"], ["id", "latest"]),
            ("get_capture_image", ["id": "latest", "max_edge": 0], ["max_edge"]),
            ("get_capture_image", ["id": "latest", "region": ["x": -1, "y": 0, "width": 1, "height": 1]],
             ["region", "0 to 1"]),
            ("get_capture_image", ["id": "latest", "region": ["x": 1, "y": 0, "width": 1, "height": 1]],
             ["region", "width"]),
            ("list_captures", ["PRIVATE": 12], ["limit", "query"]),
            ("PRIVATE", [:], ["name"])
        ]
        for (tool, args, fields) in invalid {
            let request: JSON = ["jsonrpc": "2.0", "method": "tools/call", "id": 2,
                                 "params": ["name": .string(tool), "arguments": .object(args)]]
            let response = try await client.response(request)
            #expect(response?["error"]?["code"] == -32602)
            let message = try #require(response?["error"]?["message"]?.string)
            #expect(fields.allSatisfy { message.contains($0) })
            #expect(!message.contains("PRIVATE"))
        }
    }

    @Test func signedApprovalRemovalAndParentExit() async throws {
        let store = MemoryApprovals()
        let changes = Mutex(0)
        let center = ApprovalCenter(store: store, didChange: { changes.withLock { $0 += 1 } }) { name, identity in
            #expect(name == "Tester")
            #expect(identity == signed)
            return .allow
        }
        let id = UUID()
        try await center.check(session: id, name: "Tester", identity: signed, isCurrent: { true })
        #expect(store.load().count == 1)
        let second = ApprovalCenter(store: store) { _, _ in .deny }
        try await second.check(session: UUID(), name: "Different label", identity: signed, isCurrent: { true })
        try await center.remove(try #require(signed.signer))
        #expect(changes.withLock { $0 } == 2)
        #expect(try await center.approvals().isEmpty)
        #expect(try await !center.stillApproved(session: id, identity: signed))
        await #expect(throws: AgentFailure.userDenied) {
            try await second.check(session: id, name: "Tester", identity: signed, isCurrent: { true })
        }
        await #expect(throws: AgentFailure.parentExited) {
            try await center.check(session: id, name: "Tester", identity: signed, isCurrent: { false })
        }
        let orphan = AgentIdentity(executable: "client", signer: signed.signer, parentPID: 1)
        await #expect(throws: AgentFailure.parentExited) {
            try await center.check(session: id, name: "Tester", identity: orphan, isCurrent: { true })
        }
    }

    @Test func interpretersAndUnsignedAreSessionOnly() async throws {
        let store = MemoryApprovals()
        let center = ApprovalCenter(store: store) { _, _ in .allow }
        for exe in ["node", "python3.13", "sh", "zsh", "unsigned"] {
            let identity = AgentIdentity(executable: exe, signer: exe == "unsigned" ? nil : signed.signer, parentPID: 42)
            let id = UUID()
            try await center.check(session: id, name: "Tester", identity: identity, isCurrent: { true })
            #expect(try await center.stillApproved(session: id, identity: identity))
            #expect(try await !center.stillApproved(session: UUID(), identity: identity))
            await center.end(id)
            #expect(try await !center.stillApproved(session: id, identity: identity))
        }
        #expect(store.load().isEmpty)
    }

    @Test func expiredPromptCannotGrantLater() async throws {
        let store = MemoryApprovals()
        let center = ApprovalCenter(store: store, timeout: .milliseconds(30)) { _, _ in
            try? await Task.sleep(for: .seconds(2))
            return .allow
        }
        await #expect(throws: AgentFailure.timeout) {
            try await center.check(session: UUID(), name: "Tester", identity: signed, isCurrent: { true })
        }
        #expect(store.load().isEmpty)
    }
}

extension ProtocolTests {
    @Test func rememberedGrantRequiresBothSignerFields() async throws {
        let store = MemoryApprovals()
        let grant = ApprovalCenter(store: store) { _, _ in .allow }
        try await grant.check(session: UUID(), name: "Tester", identity: signed, isCurrent: { true })
        let deny = ApprovalCenter(store: store) { _, _ in .deny }
        for signer in [Signer(team: "OTHER", identifier: "app.client"), Signer(team: "TEST", identifier: "other")] {
            let identity = AgentIdentity(executable: "client", signer: signer, parentPID: 42)
            await #expect(throws: AgentFailure.userDenied) {
                try await deny.check(session: UUID(), name: "Tester", identity: identity, isCurrent: { true })
            }
        }
    }

    @Test func revocationWhileReadingDiscardsResult() async throws {
        let store = MemoryApprovals()
        let center = ApprovalCenter(store: store) { _, _ in .allow }
        let signer = try #require(signed.signer)
        let source = CaptureSource(policy: { CapturePolicy(enabledSince: start) }, candidates: {
            do { try await center.remove(signer) } catch { Issue.record("Removal failed") }
            return []
        }, read: { _ in throw AgentFailure.notFound }, recognize: { _ in [] })
        let client = session(center, source: source)
        _ = try await client.response(handshake())
        _ = try await client.response(ready)
        let response = try await client.response(listing)
        #expect(response?["result"]?["isError"] == true)
        #expect(store.load().isEmpty)
    }
}

private func waitForState(_ predicate: () -> Bool) async throws {
    let limit = ContinuousClock.now.advanced(by: .seconds(2))
    while !predicate() {
        try #require(ContinuousClock.now < limit)
        try await Task.sleep(for: .milliseconds(5))
    }
}

extension ProtocolTests {
    @Test func selectionDelaysConsentAndPromptsAreSerial() async throws {
        let selecting = Mutex(true)
        let waiting = Mutex(false)
        let secondQueued = Mutex(false)
        let allowFirst = Mutex(false)
        let events = Mutex([String]())
        let center = ApprovalCenter(store: MemoryApprovals(), timeout: .seconds(4), shouldDefer: {
            waiting.withLock { $0 = true }
            return selecting.withLock { $0 }
        }) { name, _ in
            events.withLock { $0.append("open " + name) }
            defer { events.withLock { $0.append("close " + name) } }
            while name == "first" && !allowFirst.withLock({ $0 }) {
                do { try await Task.sleep(for: .milliseconds(5)) } catch { return .deny }
            }
            return .session
        }
        let first = Task {
            try await center.check(session: UUID(), name: "first", identity: signed, isCurrent: { true })
        }
        try await waitForState { waiting.withLock { $0 } }
        let second = Task {
            try await center.check(session: UUID(), name: "second", identity: signed, connected: {
                secondQueued.withLock { $0 = true }
                return true
            }, isCurrent: { true })
        }
        try await waitForState { secondQueued.withLock { $0 } }
        #expect(events.withLock { $0.isEmpty })
        selecting.withLock { $0 = false }
        try await waitForState { events.withLock { !$0.isEmpty } }
        #expect(events.withLock { $0 } == ["open first"])
        allowFirst.withLock { $0 = true }
        _ = try await first.value
        _ = try await second.value
        #expect(events.withLock { $0 } == ["open first", "close first", "open second", "close second"])
    }

    @Test func selectionAndQueueConsumeTheSameTimeout() async throws {
        let center = ApprovalCenter(store: MemoryApprovals(), timeout: .milliseconds(50), shouldDefer: { true }) { _, _ in
            Issue.record("A blocked prompt was shown")
            return .allow
        }
        try await withThrowingTaskGroup(of: Void.self) { group in
            for _ in 0..<2 {
                group.addTask {
                    await #expect(throws: AgentFailure.timeout) {
                        try await center.check(session: UUID(), name: "Tester", identity: signed, isCurrent: { true })
                    }
                }
            }
            try await group.waitForAll()
        }
    }

    @Test func queuedDisconnectIsRemovedBeforePresentation() async throws {
        let waiting = Mutex(false)
        let center = ApprovalCenter(store: MemoryApprovals(), timeout: .seconds(2), shouldDefer: {
            waiting.withLock { $0 = true }
            return true
        }) { _, _ in
            Issue.record("Disconnected client prompted")
            return .allow
        }
        let id = UUID()
        let first = Task { try await center.check(session: id, name: "first", identity: signed, isCurrent: { true }) }
        try await waitForState { waiting.withLock { $0 } }
        await #expect(throws: AgentFailure.parentExited) {
            try await center.check(session: UUID(), name: "second", identity: signed,
                                   connected: { false }, isCurrent: { true })
        }
        await center.end(id)
        await #expect(throws: AgentFailure.denied) { try await first.value }
    }
}
