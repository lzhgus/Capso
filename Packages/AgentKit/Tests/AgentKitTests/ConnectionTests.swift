import Foundation
import Synchronization
import Testing
@testable import AgentKit

private let current = "/Applications/Capso Dev's.app/Contents/MacOS/Capso"
private let previous = "/Applications/Old Capso.app/Contents/MacOS/Capso"
private let missingClaude = ClientOutput(status: 1, text: #"No MCP server named "capso-dev". Configured servers: other"#)
private let missingCodex = ClientOutput(status: 1, text: "Error: No MCP server named 'capso-dev' found.")
private let success = ClientOutput(status: 0, text: "")
private let failed = ClientOutput(status: 1, text: "failed")

private func claude(_ path: String) -> ClientOutput {
    ClientOutput(status: 0, text: """
    capso-dev:
      Scope: User config (available in all your projects)
      Status: Not checked
      Type: stdio
      Command: \(path)
      Args: --mcp

    To remove this server, run: claude mcp remove capso-dev -s user
    """)
}

private func codex(_ path: String) -> ClientOutput {
    ClientOutput(status: 0, text: """
    {"name":"capso-dev","enabled":true,"disabled_reason":null,"transport":{"type":"stdio",
    "command":"\(path)","args":["--mcp"],"env":null,"env_vars":[],"cwd":null},"enabled_tools":null}
    """)
}

private final class Commands: Sendable {
    let results: Mutex<[ClientOutput?]>
    let calls = Mutex<[[String]]>([])
    var arguments: [[String]] { calls.withLock { $0 } }

    init(_ values: ClientOutput?...) { results = Mutex(values) }

    func client(path: String = current, found: Bool = true, production: Bool = false) -> AgentConnections {
        AgentConnections(bundleID: production ? "com.awesomemacapps.capso" : "com.awesomemacapps.capso.dev",
                         executable: path, locate: { found ? URL(fileURLWithPath: "/mock/" + $0) : nil }) {
            [self] url, arguments, timeout in
            #expect(timeout > .zero && timeout <= .seconds(12))
            calls.withLock { $0.append([url.lastPathComponent] + arguments) }
            let output = results.withLock { values -> ClientOutput? in
                guard !values.isEmpty else {
                    Issue.record("Unexpected command")
                    return nil
                }
                return values.removeFirst()
            }
            guard let output else { throw URLError(.timedOut) }
            return output
        }
    }
}

@Suite struct ConnectionTests {
    @Test func argumentBoundariesAndDevName() async throws {
        let commands = Commands(missingClaude, success, missingCodex, success)
        let target = commands.client()
        try await target.connect(.claude, expected: .absent)
        try await target.connect(.codex, expected: .absent)
        #expect(commands.arguments == [
            ["claude", "mcp", "get", "capso-dev"],
            ["claude", "mcp", "add", "--scope", "user", "capso-dev", "--", current, "--mcp"],
            ["codex", "mcp", "get", "capso-dev", "--json"],
            ["codex", "mcp", "add", "capso-dev", "--", current, "--mcp"]
        ])
        #expect(commands.client(production: true).name == "capso")
        #expect(target.copyCommand(.codex) == #"codex mcp add capso-dev -- '/Applications/Capso Dev'\''s.app/Contents/MacOS/Capso' --mcp"#)
        let config = try JSONDecoder().decode(JSON.self, from: Data(try #require(target.configuration).utf8))
        let link = try #require(target.cursorURL)
        #expect(link.absoluteString.hasPrefix("cursor://anysphere.cursor-deeplink/mcp/install?name=capso-dev&config="))
        let items = URLComponents(url: link, resolvingAgainstBaseURL: false)?.queryItems
        let base64 = try #require(items?.first { $0.name == "config" }?.value)
        let server = try JSONDecoder().decode(JSON.self, from: #require(Data(base64Encoded: base64)))
        #expect(server == ["command": .string(current), "args": ["--mcp"]])
        #expect(config["mcpServers"]?["capso-dev"] == server)
    }

    @Test func readOnlyProbes() async {
        for client in [AgentClient.claude, .codex] {
            let isClaude = client == .claude
            let commands = Commands(isClaude ? claude(current) : codex(current),
                                    isClaude ? claude(previous) : codex(previous),
                                    isClaude ? missingClaude : missingCodex,
                                    nil, ClientOutput(status: 0, text: "format changed"), failed)
            let target = commands.client()
            for expected: ConnectionState in [.connected, .reconnect(previous: previous), .absent, .unknown, .unknown, .unknown] {
                #expect(await target.status(client) == expected)
            }
            #expect(commands.arguments.allSatisfy { $0[2] == "get" })
        }
        let cursor = Commands(ClientOutput(status: 0, text: "capso-dev: not loaded (needs approval)"))
        #expect(await cursor.client().status(.cursor) == .unknown)
        #expect(cursor.arguments == [["cursor-agent", "mcp", "list"]])
    }

    @Test func emptyClientsAndFailedHealthCheck() async {
        let empty = ClientOutput(status: 1, text: #"No MCP server named "capso-dev". Run `claude mcp add` to add one."#)
        let cursor = ClientOutput(status: 0, text: "No MCP servers configured (expected in .cursor/mcp.json or ~/.cursor/mcp.json)")
        let health = claude(current).text.replacingOccurrences(of: "Not checked", with: "✘ Failed to connect")
        let commands = Commands(empty, cursor, ClientOutput(status: 0, text: health))
        let target = commands.client()
        #expect(await target.status(.claude) == .absent)
        #expect(await target.status(.cursor) == .absent)
        #expect(await target.status(.claude) == .unknown)
    }

    @Test func missingCLIOrUnstableLocation() async {
        let commands = Commands()
        let target = commands.client(found: false)
        #expect(await target.status(.claude) == .missingCommand)
        #expect(await target.status(.codex) == .missingCommand)
        #expect(await target.status(.cursor) == .unknown)
        #expect(target.copyCommand(.claude) != nil)
        for prefix in ["/private/tmp", "/Volumes/Disk", "/private/var/folders/AppTranslocation", "/Applications/../tmp"] {
            let app = commands.client(path: prefix + "/Capso.app/Contents/MacOS/Capso")
            #expect(!app.installed)
            #expect(app.configuration == nil && app.cursorURL == nil && app.copyCommand(.codex) == nil)
            await #expect(throws: ConnectionError.failed) { try await app.connect(.claude, expected: .absent) }
        }
        #expect(commands.arguments.isEmpty)
    }

    @Test func recheckAndPreserveCustomSettings() async {
        let customized = ClientOutput(status: 0, text: claude(previous).text + "\n  Environment:\n    SAMPLE=value")
        let commands = Commands(claude(previous), customized, nil)
        let target = commands.client()
        await #expect(throws: ConnectionError.failed) { try await target.connect(.claude, expected: .absent) }
        await #expect(throws: ConnectionError.customConfiguration) {
            try await target.connect(.claude, expected: .reconnect(previous: nil))
        }
        await #expect(throws: ConnectionError.failed) {
            try await target.connect(.codex, expected: .reconnect(previous: previous))
        }
        #expect(commands.arguments.allSatisfy { $0[2] == "get" })
    }

    @Test func reconnectOnlyAfterExplicitRequest() async throws {
        let commands = Commands(claude(previous), claude(previous), success, success, codex(previous), success)
        let target = commands.client()
        let state = await target.status(.claude)
        #expect(commands.arguments.map { $0[2] } == ["get"])
        try await target.connect(.claude, expected: state)
        try await target.connect(.codex, expected: .reconnect(previous: previous))
        #expect(commands.arguments.map { $0[2] } == ["get", "get", "remove", "add", "get", "add"])
        #expect(commands.arguments.filter { $0[2] == "add" }.allSatisfy { $0.suffix(2) == [current, "--mcp"] })
    }

    @Test func replaceFailureRestoresExactCommand() async {
        for failure in [failed, nil] {
            let commands = Commands(claude(previous), success, failure, missingClaude, success)
            await #expect(throws: ConnectionError.failed) {
                try await commands.client().connect(.claude, expected: .reconnect(previous: previous))
            }
            #expect(commands.arguments.map { $0[2] } == ["get", "remove", "add", "get", "add"])
            #expect(commands.arguments[1] == ["claude", "mcp", "remove", "--scope", "user", "capso-dev"])
            #expect(commands.arguments.last == ["claude", "mcp", "add", "--scope", "user", "capso-dev", "--", previous, "--mcp"])
        }
        let commands = Commands(codex(previous), failed, codex(previous))
        await #expect(throws: ConnectionError.failed) {
            try await commands.client().connect(.codex, expected: .reconnect(previous: previous))
        }
        #expect(commands.arguments.map { $0[2] } == ["get", "add", "get"])
        let inconclusive = Commands(claude(previous), success, failed, nil, success)
        await #expect(throws: ConnectionError.failed) {
            try await inconclusive.client().connect(.claude, expected: .reconnect(previous: previous))
        }
        #expect(inconclusive.arguments.last?.suffix(2) == [previous, "--mcp"])
        let broken = Commands(claude(previous), success, failed, missingClaude, failed)
        await #expect(throws: ConnectionError.recoveryFailed) {
            try await broken.client().connect(.claude, expected: .reconnect(previous: previous))
        }
    }
}
