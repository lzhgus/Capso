import Foundation

public enum AgentClient: String, CaseIterable, Sendable {
    case claude, codex, cursor, grok
}

public enum ConnectionState: Equatable, Sendable {
    case unknown, absent, connected, custom
    case reconnect(previous: String, inherited: Bool = false)
}

public enum ConnectionError: Error {
    case failed, customConfiguration
}

public struct AgentConnections: Sendable {
    public let name: String
    public let installed: Bool
    private let executable: String
    private let home: URL
    private let temporaryDirectory: URL

    public init(bundle: Bundle) {
        self.init(bundleID: bundle.bundleIdentifier ?? "", executable: bundle.executableURL?.path ?? "",
                  home: FileManager.default.homeDirectoryForCurrentUser,
                  temporaryDirectory: FileManager.default.temporaryDirectory)
    }

    init(bundleID: String, executable: String, home: URL, temporaryDirectory: URL) {
        name = bundleID == "com.awesomemacapps.capso" ? "capso" : "capso-dev"
        self.executable = executable
        self.home = home
        self.temporaryDirectory = temporaryDirectory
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

    public func grokClient(canOpen: (URL) -> Bool) -> AgentClient {
        guard let cursorURL, canOpen(cursorURL) else { return .grok }
        return .cursor
    }

    private func arguments(_ client: AgentClient, _ action: String) -> [String] {
        ["mcp", action] + (client == .claude ? ["--scope", "user"] : []) + [name]
    }

    private func quote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    private func add(_ client: AgentClient, _ path: String) -> String {
        ([client.rawValue] + arguments(client, "add") + ["--", quote(path), "--mcp"]).joined(separator: " ")
    }

    public func copyCommand(_ client: AgentClient) -> String? {
        guard installed, client != .cursor else { return nil }
        return add(client, executable)
    }

    public func status(_ client: AgentClient) async -> ConnectionState {
        guard installed else { return .unknown }
        return await Task.detached(priority: .utility) {
            ConnectionFile.status(client, home: home, name: name, executable: executable)
        }.value
    }

    public func prepare(_ client: AgentClient, expected: ConnectionState) async throws -> URL {
        guard installed else { throw ConnectionError.failed }
        let current = await status(client)
        guard current != .custom else { throw ConnectionError.customConfiguration }
        guard current == expected, !Task.isCancelled else { throw ConnectionError.failed }
        let previous: String?
        switch current {
        case .absent, .unknown: previous = nil
        case .reconnect(let path, let inherited):
            // Adding a native entry shadows an inherited JSON entry. There is nothing to remove.
            previous = inherited ? nil : path
        default: throw ConnectionError.failed
        }
        if client == .cursor {
            guard let cursorURL else { throw ConnectionError.failed }
            return cursorURL
        }
        return try writeScript(client, previous: previous)
    }

    private func writeScript(_ client: AgentClient, previous: String?) throws -> URL {
        func printLine(_ text: String) -> String { "printf '%s\\n' " + quote(text) }
        let command = add(client, executable)
        let remove = ([client.rawValue] + arguments(client, "remove")).joined(separator: " ")
        var lines = [
            "#!/bin/sh",
            #"trap '/bin/rm -f "$0"; /bin/rmdir "$(/usr/bin/dirname "$0")"' EXIT"#,
            "pause_on_error() {",
            "  " + printLine(String(localized: "Press Return to close this window.")),
            "  read -r answer",
            "  exit 1",
            "}"
        ]
        if previous != nil { lines.append(printLine(remove)) }
        lines += [
            printLine(command),
            "if ! command -v \(client.rawValue) >/dev/null 2>&1; then",
            printLine(String(localized: "Command not found. Install the client, then copy and run the command below.")),
            printLine(command), "pause_on_error", "fi"
        ]
        if previous != nil { lines.append(remove + " || pause_on_error") }
        lines.append("if ! \(command); then")
        if let previous {
            lines.append(printLine(String(localized: "To restore the previous connection, run this command:")))
            lines.append(printLine(add(client, previous)))
        }
        lines += ["pause_on_error", "fi", ""]

        let files = FileManager.default
        let directory = temporaryDirectory.appendingPathComponent("capso-connect-" + UUID().uuidString)
        try files.createDirectory(at: directory, withIntermediateDirectories: false,
                                  attributes: [.posixPermissions: 0o700])
        let url = directory.appendingPathComponent("Capso.command")
        do {
            try Data(lines.joined(separator: "\n").utf8).write(to: url, options: .withoutOverwriting)
            try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
            return url
        } catch {
            try? files.removeItem(at: directory)
            throw ConnectionError.failed
        }
    }
}
