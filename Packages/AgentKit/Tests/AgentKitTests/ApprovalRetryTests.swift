import Foundation
import Synchronization
import Testing
@testable import AgentKit

@Suite struct ApprovalRetryTests {
    @Test func denialLastsForTheConnectionOnly() async throws {
        let prompts = Mutex(0)
        let store = MemoryApprovals()
        let center = ApprovalCenter(store: store) { _, _ in
            prompts.withLock { $0 += 1 }
            return .deny
        }
        for connection in 1...2 {
            let client = session(center)
            _ = try await client.response(handshake())
            _ = try await client.response(ready)
            for _ in 0..<3 {
                let result = try await client.response(listing)?["result"]
                #expect(result?["isError"] == true)
                guard case .array(let content) = result?["content"] else {
                    Issue.record("Missing refusal")
                    return
                }
                let message = try #require(content.first?["text"]?.string).lowercased()
                #expect(message.contains("user denied") && message.contains("reconnect"))
            }
            #expect(prompts.withLock { $0 } == connection)
            await client.close()
        }
        #expect(store.load().isEmpty)
    }

    @Test func timeoutLimitsRepeatedPrompts() async throws {
        let prompts = Mutex(0)
        let clock = Mutex(ContinuousClock.now)
        let center = ApprovalCenter(store: MemoryApprovals(), now: { clock.withLock { $0 } }) { _, _ in
            let first = prompts.withLock { count in
                count += 1
                return count == 1
            }
            if first {
                clock.withLock { $0 = $0.advanced(by: .seconds(45)) }
                return .deny
            }
            return .session
        }
        let id = UUID()
        for advance in [0, 0, 59] {
            clock.withLock { $0 = $0.advanced(by: .seconds(advance)) }
            await #expect(throws: AgentFailure.timeout) {
                try await center.check(session: id, name: "Tester", identity: signed, isCurrent: { true })
            }
        }
        #expect(prompts.withLock { $0 } == 1)
        clock.withLock { $0 = $0.advanced(by: .seconds(1)) }
        try await center.check(session: id, name: "Tester", identity: signed, isCurrent: { true })
        #expect(prompts.withLock { $0 } == 2)
    }

    @Test func denialSurvivesAnotherGrantButEndsOnDisconnect() async throws {
        let center = ApprovalCenter(store: MemoryApprovals()) { name, _ in
            name == "First" ? .deny : .allow
        }
        let id = UUID()
        await #expect(throws: AgentFailure.userDenied) {
            try await center.check(session: id, name: "First", identity: signed, isCurrent: { true })
        }
        try await center.check(session: UUID(), name: "Second", identity: signed, isCurrent: { true })
        #expect(try await !center.stillApproved(session: id, identity: signed))
        await #expect(throws: AgentFailure.userDenied) {
            try await center.check(session: id, name: "First", identity: signed, isCurrent: { true })
        }
        await center.end(id)
        try await center.check(session: id, name: "First", identity: signed, isCurrent: { true })
    }

    @Test func removingApprovalAllowsANewPromptOnTheSameConnection() async throws {
        let prompts = Mutex(0)
        let center = ApprovalCenter(store: MemoryApprovals()) { _, _ in
            prompts.withLock { $0 += 1 }
            return .allow
        }
        let id = UUID()
        try await center.check(session: id, name: "Tester", identity: signed, isCurrent: { true })
        try await center.remove(try #require(signed.signer))
        #expect(try await !center.stillApproved(session: id, identity: signed))
        try await center.check(session: id, name: "Tester", identity: signed, isCurrent: { true })
        #expect(prompts.withLock { $0 } == 2)
    }
}
