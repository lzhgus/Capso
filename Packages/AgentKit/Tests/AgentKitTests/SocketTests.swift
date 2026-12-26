import Darwin
import Foundation
import Synchronization
import Testing
@testable import AgentKit

private func withEndpoint(_ body: (AgentEndpoint) throws -> Void) throws {
    let root = URL(fileURLWithPath: "/private/tmp").appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    try body(AgentEndpoint(bundleID: "test.app", support: root))
}

private func transact(_ stream: LineChannel, _ message: JSON) throws -> JSON {
    try stream.send(message.data())
    return try JSONDecoder().decode(JSON.self, from: #require(try stream.next()))
}

// Keep child process launches out of the immediate close-and-rebind test.
@Suite(.serialized) struct SocketTests {
    @MainActor @Test func toggleDisconnectsAndRestartsAfterFailure() throws {
        try withEndpoint { endpoint in
            var starts = 0
            let runtime = AgentRuntime {
                starts += 1
                return try AgentListener(endpoint: endpoint) { stream in
                    try? stream.send(Data("ok".utf8))
                    _ = try? stream.next()
                }
            }
            runtime.update(enabled: false)
            #expect(starts == 0)
            #expect(!FileManager.default.fileExists(atPath: endpoint.path))
            let blocker = try AgentListener(endpoint: endpoint) { _ in }
            runtime.update(enabled: true)
            #expect((runtime.failure as? POSIXError)?.code == .EAGAIN)
            blocker.stop()
            runtime.retry()
            for iteration in 1...3 {
                runtime.update(enabled: true)
                #expect(starts == iteration + 1)
                #expect(runtime.failure == nil)
                let client = try endpoint.connect()
                #expect(try client.next() == Data("ok".utf8))
                runtime.update(enabled: false)
                #expect(try client.next() == nil)
                #expect(throws: (any Error).self) { try endpoint.connect() }
            }
        }
    }

    @Test func twoClientsAndSeparateBundles() throws {
        try withEndpoint { endpoint in
            let count = Mutex(0)
            let center = ApprovalCenter(store: MemoryApprovals()) { _, _ in
                count.withLock { $0 += 1 }
                return .session
            }
            let server = try AgentListener(endpoint: endpoint) { stream in await stream.serve(session(center)) }
            defer { server.stop() }
            let other = try AgentEndpoint(bundleID: "test.app.dev",
                                          support: endpoint.directory.deletingLastPathComponent().deletingLastPathComponent())
            let dev = try AgentListener(endpoint: other) { stream in await stream.serve(session(center)) }
            defer { dev.stop() }
            #expect(endpoint.path != other.path)
            for (path, mode) in [(endpoint.directory.path, 0o700), (endpoint.path, 0o600)] {
                let attributes = try FileManager.default.attributesOfItem(atPath: path)
                #expect(attributes[.posixPermissions] as? Int == mode)
            }
            #expect(throws: (any Error).self) { try AgentListener(endpoint: endpoint) { _ in } }
            let first = try endpoint.connect()
            let second = try endpoint.connect()
            for stream in [first, second] {
                #expect(try transact(stream, handshake())["id"] == 1)
                try stream.send(ready.data())
            }
            try first.send(listing.data())
            try second.send(listing.data())
            for stream in [second, first] {
                let data = try #require(try stream.next())
                #expect(try JSONDecoder().decode(JSON.self, from: data)["result"]?["isError"] == false)
            }
            #expect(count.withLock { $0 } == 2)
            server.stop()
            #expect(!FileManager.default.fileExists(atPath: endpoint.path))
            #expect(try transact(other.connect(), handshake())["id"] == 1)
        }
    }

    @Test func disabledBridgeExplainsSettingWithoutLaunching() throws {
        try withEndpoint { endpoint in
            let bridge = AgentBridge(endpoint: endpoint, enabled: { false }, launch: {
                Issue.record("A disabled bridge must not launch the app")
            })
            let data = try #require(try bridge.forward(handshake().data()))
            let error = try JSONDecoder().decode(JSON.self, from: data)
            #expect(error["id"] == 1)
            #expect(error["error"]?["code"] == -32000)
            #expect(error["error"]?["message"] == .string(AgentFailure.disabled.message))
        }
    }

    @Test func launchRestartAndNoReplayOfInterruptedRequest() throws {
        try withEndpoint { endpoint in
            let servers = Mutex<[AgentListener]>([])
            defer { servers.withLock { $0.forEach { $0.stop() } } }
            let calls = Mutex<[String]>([])
            let bridge = AgentBridge(endpoint: endpoint, launch: {
                let first = servers.withLock { $0.isEmpty }
                let server = try! AgentListener(endpoint: endpoint) { stream in
                    do {
                        while let line = try stream.next() {
                            let request = try JSONDecoder().decode(JSON.self, from: line)
                            let method = request["method"]?.string ?? ""
                            calls.withLock { $0.append(method) }
                            if method == "tools/call" && first { stream.stop(); return }
                            if let id = request["id"] {
                                let reply: JSON = ["jsonrpc": "2.0", "id": id, "result": [:]]
                                try stream.send(reply.data())
                            }
                        }
                    } catch { stream.stop() }
                }
                servers.withLock { $0.append(server) }
            }, verify: { _ in })
            _ = try bridge.forward(handshake().data())
            #expect(try bridge.forward(ready.data()) == nil)
            let failure = try #require(try bridge.forward(listing.data()))
            let response = try JSONDecoder().decode(JSON.self, from: failure)
            #expect(response["error"]?["code"] == -32000)
            #expect(response["id"] == "list")
            #expect(response["error"]?["message"]?.string?.contains("AI Agents") == true)
            servers.withLock { $0.first?.stop() }
            let ping: JSON = ["jsonrpc": "2.0", "method": "ping", "id": "new"]
            let reply = try #require(try bridge.forward(ping.data()))
            #expect(try JSONDecoder().decode(JSON.self, from: reply)["id"] == "new")
            #expect(calls.withLock { $0 } == ["initialize", "notifications/initialized", "tools/call",
                                              "initialize", "notifications/initialized", "ping"])
            #expect(servers.withLock { $0.count } == 2)
            servers.withLock { $0.last?.stop() }
            let next = try #require(try bridge.forward(ping.data()))
            #expect(try JSONDecoder().decode(JSON.self, from: next)["id"] == "new")
            #expect(servers.withLock { $0.count } == 3)
            #expect(calls.withLock { Array($0.suffix(3)) } == ["initialize", "notifications/initialized", "ping"])
        }
    }
}

extension SocketTests {
    @Test func foreignProcessFailsPeerVerification() throws {
        try withEndpoint { endpoint in
            let checked = DispatchSemaphore(value: 0)
            let peerPID = Mutex<pid_t>(0)
            let server = try AgentListener(endpoint: endpoint) { stream in
                defer { checked.signal() }
                var pid: pid_t = 0
                var length = socklen_t(MemoryLayout.size(ofValue: pid))
                #expect(getsockopt(stream.fd, SOL_LOCAL, LOCAL_PEERPID, &pid, &length) == 0)
                peerPID.withLock { $0 = pid }
                #expect(throws: AgentFailure.denied) { try PeerIdentity.verify(stream.fd) }
                #expect(stream.connected)
            }
            defer { server.stop() }
            let pid = try connectForeignProcess(to: endpoint)
            try #require(checked.wait(timeout: .now() + 3) == .success)
            #expect(peerPID.withLock { $0 } == pid)
        }
    }

    @Test func foreignProcessGetsNoInitializeResponse() throws {
        try withEndpoint { endpoint in
            let center = ApprovalCenter(store: MemoryApprovals()) { _, _ in
                Issue.record("Unexpected consent request")
                return .deny
            }
            let server = try AgentListener(endpoint: endpoint, approvals: center,
                                           tools: CaptureTools(source: emptySource), version: "1")
            defer { server.stop() }
            _ = try connectForeignProcess(to: endpoint, request: handshake())
        }
    }

    private func connectForeignProcess(to endpoint: AgentEndpoint, request: JSON? = nil) throws -> pid_t {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/nc")
        process.arguments = ["-U", endpoint.path]
        let input = Pipe()
        let output = Pipe()
        process.standardInput = input
        process.standardOutput = output
        let exited = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in exited.signal() }
        // Keep stdin open so only the listener can end the connection.
        defer { try? input.fileHandleForWriting.close() }
        if let request {
            try input.fileHandleForWriting.write(contentsOf: request.data() + Data([10]))
        }
        try process.run()
        defer { if process.isRunning { process.terminate() } }
        try #require(exited.wait(timeout: .now() + 5) == .success)
        #expect(process.terminationStatus == 0)
        #expect(output.fileHandleForReading.readDataToEndOfFile().isEmpty)
        return process.processIdentifier
    }

    @Test func rejectedServerReceivesNoHandshake() throws {
        try withEndpoint { endpoint in
            let closed = DispatchSemaphore(value: 0)
            let server = try AgentListener(endpoint: endpoint) { stream in
                defer { closed.signal() }
                let line = try? stream.next()
                #expect(line == nil)
            }
            defer { server.stop() }
            let bridge = AgentBridge(endpoint: endpoint, launch: { Issue.record("Unexpected launch") },
                                     verify: { _ in throw AgentFailure.denied })
            let reply = try #require(try bridge.forward(handshake().data()))
            #expect(try JSONDecoder().decode(JSON.self, from: reply)["error"]?["code"] == -32000)
            #expect(closed.wait(timeout: .now() + 2) == .success)
        }
    }
}

extension SocketTests {
    @Test func disconnectDuringConsentDismissesPrompt() throws {
        try withEndpoint { endpoint in
            let displayed = DispatchSemaphore(value: 0)
            let dismissed = DispatchSemaphore(value: 0)
            let store = MemoryApprovals()
            let center = ApprovalCenter(store: store, timeout: .seconds(5)) { _, _ in
                displayed.signal()
                defer { dismissed.signal() }
                try? await Task.sleep(for: .seconds(6))
                return .allow
            }
            let server = try AgentListener(endpoint: endpoint) { stream in
                let client = AgentSession(identity: signed, connected: { stream.connected }, isCurrent: { true },
                                          approvals: center, tools: CaptureTools(source: emptySource), version: "1")
                await stream.serve(client)
            }
            defer { server.stop() }
            let client = try endpoint.connect()
            _ = try transact(client, handshake())
            try client.send(ready.data())
            try client.send(listing.data())
            try #require(displayed.wait(timeout: .now() + 2) == .success)
            client.stop()
            #expect(dismissed.wait(timeout: .now() + 2) == .success)
            #expect(store.load().isEmpty)
        }
    }
}
