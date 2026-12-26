import Darwin
import Foundation

enum ConnectionFile {
    static let maximumSize = 4 * 1024 * 1024

    static func status(_ client: AgentClient, home: URL, name: String, executable: String) -> ConnectionState {
        let file = switch client {
        case .claude: ".claude.json"
        case .codex: ".codex/config.toml"
        case .cursor: ".cursor/mcp.json"
        case .grok: ".grok/config.toml"
        }
        let state = read(home.appendingPathComponent(file).path, client: client, name: name, executable: executable)
        guard client == .grok, state == .absent else { return state }
        let fallback = status(.cursor, home: home, name: name, executable: executable)
        if case .reconnect(let previous, _) = fallback {
            return .reconnect(previous: previous, inherited: true)
        }
        return fallback
    }

    private static func read(_ path: String, client: AgentClient, name: String, executable: String) -> ConnectionState {
        let toml = client == .codex || client == .grok
        var info = stat()
        guard lstat(path, &info) == 0 else { return errno == ENOENT ? .absent : .unknown }
        guard regular(info) else { return .unknown }
        if info.st_size == 0 { return toml ? .absent : .unknown }
        let fd = open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return .unknown }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        guard fstat(fd, &info) == 0, regular(info),
              let data = try? handle.read(upToCount: maximumSize + 1),
              data.count == info.st_size else { return .unknown }

        do {
            let fields: [String: JSON]?
            if toml {
                fields = try readTOML(data, name: name, checkDisabled: client == .grok)
            } else {
                let decoder = JSONDecoder()
                decoder.userInfo[Server.key] = name
                fields = try decoder.decode(Server.self, from: data).fields
            }
            guard let fields else { return .absent }
            guard let command = fields["command"]?.string, fields["args"] == ["--mcp"],
                  fields.allSatisfy({ key, value in
                      switch key {
                      case "command", "args": true
                      case "type": value == "stdio"
                      case "env": value == [:]
                      case "enabled": value == true
                      default: false
                      }
                  }) else { return .custom }
            if command == executable { return .connected }
            guard command.hasPrefix("/"), command.hasSuffix(".app/Contents/MacOS/Capso"),
                  command.rangeOfCharacter(from: .controlCharacters) == nil,
                  !command.unicodeScalars.contains(where: { $0.properties.isBidiControl }) else { return .custom }
            return .reconnect(previous: command)
        } catch ConnectionError.customConfiguration {
            return .custom
        } catch {
            return .unknown
        }
    }

    private static func regular(_ info: stat) -> Bool {
        (info.st_mode & S_IFMT) == S_IFREG && info.st_size <= maximumSize
    }

    // Decode only the requested server. Never retain the surrounding configuration.
    private struct Server: Decodable {
        static let key = CodingUserInfoKey(rawValue: "server")!
        enum Key: String, CodingKey { case mcpServers, capso, dev = "capso-dev" }
        let fields: [String: JSON]?

        init(from decoder: Decoder) throws {
            let root = try decoder.container(keyedBy: Key.self)
            guard root.contains(.mcpServers) else { fields = nil; return }
            let servers = try root.nestedContainer(keyedBy: Key.self, forKey: .mcpServers)
            let key: Key = decoder.userInfo[Self.key] as? String == "capso" ? .capso : .dev
            guard servers.contains(key) else { fields = nil; return }
            guard let entry = try? servers.decode([String: JSON].self, forKey: key) else {
                throw ConnectionError.customConfiguration
            }
            fields = entry
        }
    }

    // Read the table form written by the CLI. Only a plain stdio table can be replaced.
    private static func readTOML(_ data: Data, name: String, checkDisabled: Bool) throws -> [String: JSON]? {
        guard let text = String(data: data, encoding: .utf8) else { throw ConnectionError.failed }
        var fields: [String: JSON]?
        var table: [String] = []
        let target = ["mcp_servers", name]
        var skippingArray = false
        var pendingArgs = false
        var args = ""
        var lines = text.split(whereSeparator: \.isNewline).makeIterator()
        while let raw = lines.next() {
            let line = try uncomment(raw)
            if line.isEmpty { continue }
            if skippingArray {
                skippingArray = !line.hasSuffix("]")
                continue
            }
            if pendingArgs {
                args += line
            } else if line.hasPrefix("[") {
                let array = line.hasPrefix("[[")
                let brackets = array ? 2 : 1
                guard line.hasSuffix(array ? "]]" : "]") else { throw ConnectionError.failed }
                let header = line.dropFirst(brackets).dropLast(brackets)
                guard !header.trimmingCharacters(in: .whitespaces).isEmpty else { throw ConnectionError.failed }
                table = try keys(header)
                guard table.first == "mcp_servers" else { continue }
                guard !header.contains("["), !header.contains("]"), !table.contains("") else {
                    throw ConnectionError.failed
                }
                if array && (table.starts(with: target) || table == ["mcp_servers"]) {
                    throw ConnectionError.failed
                }
                if table.starts(with: target) {
                    guard table == target, fields == nil else { throw ConnectionError.customConfiguration }
                    fields = [:]
                }
                continue
            } else {
                guard let split = try firstUnquoted("=", in: line[...]) else { throw ConnectionError.failed }
                let key = line[..<split].trimmingCharacters(in: .whitespaces)
                let value = line[line.index(after: split)...].trimmingCharacters(in: .whitespaces)
                guard !key.isEmpty, !value.isEmpty else { throw ConnectionError.failed }
                if table != target {
                    let path = try table + keys(key[...])
                    if checkDisabled && path == ["disabled_mcp_servers"] {
                        guard value.hasPrefix("[") else { throw ConnectionError.failed }
                        var list = value
                        while !list.hasSuffix("]") {
                            guard let next = lines.next() else { throw ConnectionError.failed }
                            list += try uncomment(next)
                        }
                        if try stringArray(list).contains(name) { throw ConnectionError.customConfiguration }
                        continue
                    }
                    // An inline server map can shadow JSON. Never treat it as a missing table.
                    guard path != ["mcp_servers"] else { throw ConnectionError.failed }
                    if path.starts(with: target) { throw ConnectionError.customConfiguration }
                    skippingArray = value.hasPrefix("[") && !value.hasSuffix("]")
                    continue
                }
                guard fields?[key] == nil else { throw ConnectionError.failed }
                switch key {
                case "command": fields?[key] = .string(try string(value)); continue
                case "enabled":
                    guard value == "true" || value == "false" else { throw ConnectionError.failed }
                    fields?[key] = .bool(value == "true")
                    continue
                case "args": args = value
                default: throw ConnectionError.customConfiguration
                }
            }
            guard args.hasPrefix("[") else { throw ConnectionError.failed }
            pendingArgs = !args.hasSuffix("]")
            if !pendingArgs {
                var value = args.dropFirst().dropLast().trimmingCharacters(in: .whitespaces)
                if value.last == "," { value.removeLast() }
                fields?["args"] = [.string(try string(value.trimmingCharacters(in: .whitespaces)))]
            }
        }
        guard !pendingArgs, !skippingArray else { throw ConnectionError.failed }
        return fields
    }

    private static func stringArray(_ list: String) throws -> [String] {
        var items = try splitUnquoted(list.dropFirst().dropLast(), on: ",")
        if items.last == "" { items.removeLast() }
        return try items.map {
            guard let name = try? string($0) else { throw ConnectionError.failed }
            return name
        }
    }

    private static func keys(_ key: Substring) throws -> [String] {
        try splitUnquoted(key, on: ".").map {
            guard $0.first == "\"" || $0.first == "'" else { return $0 }
            return String($0.dropFirst().dropLast())
        }
    }

    private static func splitUnquoted(_ input: Substring, on separator: Character) throws -> [String] {
        var rest = input
        var parts: [String] = []
        while let index = try firstUnquoted(separator, in: rest) {
            parts.append(rest[..<index].trimmingCharacters(in: .whitespaces))
            rest = rest[rest.index(after: index)...]
        }
        parts.append(rest.trimmingCharacters(in: .whitespaces))
        return parts
    }

    private static func string(_ value: String) throws -> String {
        if value.count >= 2, value.first == "'", value.last == "'" {
            return String(value.dropFirst().dropLast())
        }
        guard let decoded = try? JSONDecoder().decode(String.self, from: Data(value.utf8)) else {
            throw ConnectionError.customConfiguration
        }
        return decoded
    }

    private static func uncomment(_ input: Substring) throws -> String {
        let end = try firstUnquoted("#", in: input) ?? input.endIndex
        return input[..<end].trimmingCharacters(in: .whitespaces)
    }

    private static func firstUnquoted(_ separator: Character, in input: Substring) throws -> String.Index? {
        var quote: Character?
        var escaped = false
        for i in input.indices {
            let c = input[i]
            if escaped { escaped = false; continue }
            if let delimiter = quote {
                if c == delimiter { quote = nil }
                else if delimiter == "\"" && c == "\\" { escaped = true }
            } else if c == separator {
                return i
            } else if c == "\"" || c == "'" {
                quote = c
            }
        }
        guard quote == nil else { throw ConnectionError.failed }
        return nil
    }
}
