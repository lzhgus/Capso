import Foundation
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
        #expect(entries.compactMap { $0["name"]?.string } == ["list_captures", "read_capture", "get_capture_image"])
        #expect(entries.allSatisfy { $0["annotations"]?["readOnlyHint"] == true })
        #expect(try await client.response(listing)?["result"]?["isError"] == true)
        let bad = try await client.respond(to: Data("{".utf8))
        #expect(try JSONDecoder().decode(JSON.self, from: #require(bad))["error"]?["code"] == -32700)
        #expect(!ToolCatalog.validate("list_captures", ["query": 4]))
        #expect(!ToolCatalog.validate("read_capture", ["id": "latest", "path": "other"]))
        #expect(!ToolCatalog.validate("capture_window", [:]))
    }

    @Test func signedApprovalRemovalAndParentExit() async throws {
        let store = MemoryApprovals()
        let center = ApprovalCenter(store: store) { name, identity in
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
        #expect(try await !center.stillApproved(session: id, identity: signed))
        await #expect(throws: AgentFailure.denied) {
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
            await #expect(throws: AgentFailure.denied) {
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
