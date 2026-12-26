import Foundation

public enum AgentClient: String, CaseIterable, Sendable {
    case claude, codex, cursor = "cursor-agent"
}

public enum ConnectionState: Equatable, Sendable {
    case missingCommand, unknown, absent, connected, reconnect(previous: String?)
}

public enum ConnectionError: Error {
    case failed, customConfiguration, recoveryFailed
}

public struct AgentConnections: Sendable {
    public let name: String
    public let installed: Bool
    private let executable: String
    private let locate: @Sendable (String) -> URL?
    private let run: ClientCommand.Run

    public init(bundle: Bundle) {
        self.init(bundleID: bundle.bundleIdentifier ?? "", executable: bundle.executableURL?.path ?? "")
    }

    init(bundleID: String, executable: String, home: URL = FileManager.default.homeDirectoryForCurrentUser,
         locate: @escaping @Sendable (String) -> URL? = ClientCommand.locate,
         run: @escaping ClientCommand.Run = ClientCommand.run) {
        name = bundleID == "com.awesomemacapps.capso" ? "capso" : "capso-dev"
        self.executable = executable
        self.locate = locate
        self.run = run
        let path = URL(fileURLWithPath: executable).standardizedFileURL.resolvingSymlinksInPath().path
        let userApps = home.appendingPathComponent("Applications").resolvingSymlinksInPath().path
        installed = (path.hasPrefix("/Applications/") || path.hasPrefix(userApps + "/"))
            && path.contains(".app/Contents/MacOS/") && !path.contains("/AppTranslocation/")
            && executable == path && executable.rangeOfCharacter(from: .controlCharacters) == nil
    }

    private var server: JSON { ["command": .string(executable), "args": ["--mcp"]] }

    public var configuration: String? {
        let config: JSON = ["mcpServers": .object([name: server])]
        guard installed, let data = try? config.data() else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    public var cursorURL: URL? {
        guard installed, let data = try? server.data(),
              let encoded = data.base64EncodedString().addingPercentEncoding(withAllowedCharacters: .alphanumerics)
        else { return nil }
        return URL(string: "cursor://anysphere.cursor-deeplink/mcp/install?name=\(name)&config=\(encoded)")
    }

    private func arguments(_ client: AgentClient, _ action: String) -> [String] {
        ["mcp", action] + (client == .claude ? ["--scope", "user"] : []) + [name]
    }

    private func add(_ client: AgentClient, _ path: String) -> [String] {
        arguments(client, "add") + ["--", path, "--mcp"]
    }

    public func copyCommand(_ client: AgentClient) -> String? {
        guard installed, client != .cursor else { return nil }
        // Quoting is only for pasting into a terminal. Process always receives separate arguments.
        let quoted = "'" + executable.replacingOccurrences(of: "'", with: "'\\''") + "'"
        return ([client.rawValue] + add(client, quoted)).joined(separator: " ")
    }

    public func status(_ client: AgentClient) async -> ConnectionState {
        guard installed else { return .unknown }
        guard let url = locate(client.rawValue) else { return client == .cursor ? .unknown : .missingCommand }
        return await inspect(client, url)
    }

    private func inspect(_ client: AgentClient, _ url: URL) async -> ConnectionState {
        let query: [String] = switch client {
        case .claude: ["mcp", "get", name]
        case .codex: ["mcp", "get", name, "--json"]
        case .cursor: ["mcp", "list"]
        }
        guard let result = try? await run(url, query, .seconds(6)) else { return .unknown }
        let text = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
        if result.status == 1 {
            switch client {
            case .claude:
                let absent = "No MCP server named \"\(name)\"."
                if text == absent || text.hasPrefix(absent + " Configured servers:")
                    || text == absent + " Run `claude mcp add` to add one." { return .absent }
            case .codex:
                if text == "Error: No MCP server named '\(name)' found." { return .absent }
            case .cursor: break
            }
        }
        guard result.status == 0 else { return .unknown }
        switch client {
        case .claude: return claudeStatus(text)
        case .codex: return codexStatus(text)
        case .cursor:
            // Name and approval status alone cannot confirm the executable path.
            return text == "No MCP servers configured (expected in .cursor/mcp.json or ~/.cursor/mcp.json)"
                ? .absent : .unknown
        }
    }

    private func claudeStatus(_ text: String) -> ConnectionState {
        let lines = text.split(whereSeparator: \.isNewline).map(String.init)
        func value(_ field: String) -> String? {
            let prefix = "  \(field): "
            let matches = lines.filter { $0.hasPrefix(prefix) }
            return matches.count == 1 ? String(matches[0].dropFirst(prefix.count)) : nil
        }
        guard lines.first == name + ":", value("Scope")?.hasPrefix("User config") == true,
              value("Type") == "stdio", let path = value("Command"), !path.isEmpty,
              let args = value("Args") else { return .unknown }
        guard args == "--mcp" else { return .reconnect(previous: nil) }
        if path == executable {
            guard let status = value("Status"), !status.isEmpty,
                  !status.contains("Failed"), !status.contains("Disabled") else { return .unknown }
            return .connected
        }
        let plain = lines.dropFirst().allSatisfy { line in
            ["  Scope: ", "  Type: ", "  Command: ", "  Args: ", "  Status: ", "  Issue: ",
             "To remove this server, run: "].contains { line.hasPrefix($0) }
        }
        return .reconnect(previous: plain && path.hasPrefix("/") ? path : nil)
    }

    private func codexStatus(_ text: String) -> ConnectionState {
        guard let json = try? JSONDecoder().decode(JSON.self, from: Data(text.utf8)),
              case let .object(fields) = json, json["name"]?.string == name, json["enabled"] == true,
              let transport = json["transport"], case let .object(values) = transport,
              transport["type"] == "stdio", let path = transport["command"]?.string, !path.isEmpty,
              case .array = transport["args"] else { return .unknown }
        guard transport["args"] == ["--mcp"] else { return .reconnect(previous: nil) }
        if path == executable { return .connected }
        let plain = fields.allSatisfy { ["name", "enabled", "transport"].contains($0.key) || $0.value == .null }
            && values.allSatisfy { ["type", "command", "args"].contains($0.key) || $0.value == .null
                || ($0.key == "env_vars" && $0.value == []) }
        return .reconnect(previous: plain && path.hasPrefix("/") ? path : nil)
    }

    public func connect(_ client: AgentClient, expected: ConnectionState) async throws {
        guard installed, client != .cursor, let url = locate(client.rawValue),
              await inspect(client, url) == expected, !Task.isCancelled else { throw ConnectionError.failed }
        let previous: String?
        switch expected {
        case .absent: previous = nil
        case .reconnect(let path):
            guard let path else { throw ConnectionError.customConfiguration }
            previous = path
        default: throw ConnectionError.failed
        }

        func apply(_ arguments: [String]) async -> Bool {
            (try? await run(url, arguments, .seconds(12)))?.status == 0
        }
        // Only the user-scoped CLI requires remove before add. Once removed, finish
        // the transaction even if the preferences view has gone away.
        var ready = true
        if previous != nil && client == .claude { ready = await apply(arguments(client, "remove")) }
        if ready, await apply(add(client, executable)) { return }
        guard let previous else { throw ConnectionError.failed }
        let current = await inspect(client, url)
        if current == .connected { return }
        // A duplicate add is rejected by the user-scoped CLI. If its probe timed
        // out after removal, still try to put the original entry back.
        if current == .absent || (client == .claude && current == .unknown) {
            guard await apply(add(client, previous)) else { throw ConnectionError.recoveryFailed }
        } else if current != expected {
            throw ConnectionError.recoveryFailed
        }
        throw ConnectionError.failed
    }
}
