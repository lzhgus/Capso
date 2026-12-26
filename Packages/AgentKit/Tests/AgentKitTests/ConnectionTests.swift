import Foundation
import Testing
@testable import AgentKit

private let current = "/Applications/Capso Dev's $HOME.app/Contents/MacOS/Capso"
private let previous = "/Applications/Old Capso's $(echo old).app/Contents/MacOS/Capso"

private final class Fixture {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)

    init() throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    }

    deinit { try? FileManager.default.removeItem(at: root) }

    func target(path: String = current, production: Bool = false) -> AgentConnections {
        AgentConnections(bundleID: production ? "com.awesomemacapps.capso" : "test.dev", executable: path,
                         home: root, temporaryDirectory: root)
    }

    func url(_ client: AgentClient) -> URL {
        switch client {
        case .claude: root.appendingPathComponent(".claude.json")
        case .codex: root.appendingPathComponent(".codex/config.toml")
        case .grok: root.appendingPathComponent(".grok/config.toml")
        case .cursor: root.appendingPathComponent(".cursor/mcp.json")
        }
    }

    func write(_ client: AgentClient, _ text: String) throws {
        let file = url(client)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: file)
    }

    func configure(_ client: AgentClient, path: String, args: String = #"["--mcp"]"#, custom: Bool = false) throws {
        if client == .codex || client == .grok {
            try write(client, """
            [mcp_servers.other]
            command = "unrelated"
            [mcp_servers.capso-dev]
            command = "\(path)" # test
            args = \(args)
            \(custom ? "env = { KEY = 'value' }" : "")
            [projects."/tmp/other"]
            trust_level = "trusted"
            """)
        } else {
            try write(client, """
            {"mcpServers":{"other":{"command":"unrelated"},"capso-dev":{
            "type":"stdio","command":"\(path)","args":\(args),"env":\(custom ? #"{"KEY":"value"}"# : "{}")}}}
            """)
        }
    }
}

@Suite struct ConnectionTests {
    @Test func settingsAndAgentKitHaveNoChildProcessLauncher() throws {
        let package = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let app = package.deletingLastPathComponent().deletingLastPathComponent()
        let sources = try FileManager.default.contentsOfDirectory(
            at: package.appendingPathComponent("Sources/AgentKit"), includingPropertiesForKeys: nil
        ) + [app.appendingPathComponent("App/Sources/Preferences/Tabs/AgentSettingsView.swift")]
        for url in sources where url.pathExtension == "swift" {
            let code = try String(contentsOf: url, encoding: .utf8)
            #expect(code.firstMatch(of: #/\b(Process|NSTask|posix_spawnp?|popen|execv[ep]?|fork)\s*[.(]/#) == nil,
                    "Unexpected process launcher in \(url.lastPathComponent)")
        }
    }

    @Test func readsOnlyNamedEntryAndPreservesCustomizations() async throws {
        for client in AgentClient.allCases {
            let f = try Fixture()
            let target = f.target()
            #expect(await target.status(client) == .absent)
            try f.write(client, client == .codex || client == .grok ? "[mcp_servers.capso]\ncommand = 'other'" : #"{"mcpServers":{"capso":{}}}"#)
            #expect(await target.status(client) == .absent)
            try f.configure(client, path: current)
            #expect(await target.status(client) == .connected)
            try f.configure(client, path: previous)
            #expect(await target.status(client) == .reconnect(previous: previous))
            for path in ["/bin/tool", "/Applications/Tool.app/Contents/MacOS/Tool"] {
                try f.configure(client, path: path)
                #expect(await target.status(client) == .custom)
            }
            try f.configure(client, path: current, args: #"["--mcp","extra"]"#)
            #expect(await target.status(client) == .custom)
            try f.configure(client, path: previous, custom: true)
            let data = try Data(contentsOf: f.url(client))
            #expect(await target.status(client) == .custom)
            await #expect(throws: ConnectionError.customConfiguration) {
                try await target.prepare(client, expected: .reconnect(previous: previous))
            }
            #expect(try Data(contentsOf: f.url(client)) == data)
        }
    }

    @Test func invalidOrUnsupportedFilesNeverReportConnected() async throws {
        for client in AgentClient.allCases {
            let f = try Fixture()
            let target = f.target()
            try f.write(client, "not a configuration")
            #expect(await target.status(client) == .unknown)
            let url = try await target.prepare(client, expected: .unknown)
            if client != .cursor {
                #expect(try !String(contentsOf: url, encoding: .utf8).contains("mcp remove"))
            }
            try f.configure(client, path: current)
            let real = f.url(client).appendingPathExtension("other")
            try FileManager.default.moveItem(at: f.url(client), to: real)
            try FileManager.default.createSymbolicLink(at: f.url(client), withDestinationURL: real)
            #expect(await target.status(client) == .unknown)
            try FileManager.default.removeItem(at: f.url(client))
            try FileManager.default.createDirectory(at: f.url(client), withIntermediateDirectories: false)
            #expect(await target.status(client) == .unknown)
        }
        let f2 = try Fixture()
        try f2.configure(.claude, path: current)
        var data = try Data(contentsOf: f2.url(.claude))
        data.append(Data(repeating: 32, count: ConnectionFile.maximumSize))
        try data.write(to: f2.url(.claude))
        #expect(await f2.target().status(.claude) == .unknown)
    }

    @Test func codexTableQuotesCommentsAndNestedOptions() async throws {
        let f = try Fixture()
        let target = f.target(path: current + "#1")
        let table = """
        [mcp_servers.other]
        args = [
            "other",
        ]
        [mcp_servers."capso-dev"]
        args = [
            '--mcp', # comment
        ]
        command = "\(current)#1"
        """
        try f.write(.codex, table)
        #expect(await target.status(.codex) == .connected)
        try f.write(.codex, "[mcp_servers]\ncapso-dev = { command = 'custom' }")
        #expect(await target.status(.codex) == .custom)
        try f.write(.codex, table + "\n[mcp_servers.capso-dev.env]\nKEY = 'value'")
        #expect(await target.status(.codex) == .custom)
        try f.write(.codex, table + "\n[mcp_servers.capso-dev]\ncommand = 'other'")
        #expect(await target.status(.codex) != .connected)
    }

    @Test func codexIgnoresUnrelatedQuotedTables() async throws {
        let f = try Fixture()
        let target = f.target()
        let fields = "command = \"\(current)\"\nargs = ['--mcp']"
        for header in [#"[projects."/tmp/area[1]"]"#, #"[projects."/tmp/a..b"]"#,
                       #"[projects."/tmp/end."]"#, #"["mcp_servers.capso-dev"]"#,
                       #"[projects."mcp_servers.capso-dev"]"#, #"[mcp_servers."'capso-dev'"]"#] {
            try f.write(.codex, "\(header)\n\(fields)")
            #expect(await target.status(.codex) == .absent)
            try f.write(.codex, "[mcp_servers.capso-dev]\n\(fields)\n\(header)\ntrust_level = 'trusted'")
            #expect(await target.status(.codex) == .connected)
        }
        for invalid in ["[mcp_servers..capso-dev]", "[mcp_servers.capso-dev]]"] {
            try f.write(.codex, "\(invalid)\n\(fields)")
            #expect(await target.status(.codex) == .unknown)
        }
    }

    @Test func grokDisabledNamesOverrideNativeAndInheritedServers() async throws {
        let f = try Fixture()
        let target = f.target()
        try f.configure(.cursor, path: current)
        let native = "[mcp_servers.capso-dev]\ncommand = \"\(current)\"\nargs = ['--mcp']"
        for list in [#"["other", "capso-dev"]"#, "[\n  'capso-dev', # disabled\n  \"other\",\n]"] {
            for section in ["", native] {
                try f.write(.grok, "disabled_mcp_servers = \(list)\n\(section)")
                #expect(await target.status(.grok) == .custom)
                await #expect(throws: ConnectionError.customConfiguration) {
                    try await target.prepare(.grok, expected: .absent)
                }
            }
        }
        #expect(await target.status(.cursor) == .connected)
        try f.write(.codex, "disabled_mcp_servers = ['capso-dev']\n\(native)")
        #expect(await target.status(.codex) == .connected)
    }

    @Test func grokDisabledNamesAreExactAndTopLevelOnly() async throws {
        let f = try Fixture()
        let dev = f.target()
        let release = f.target(production: true)
        try f.configure(.cursor, path: current)
        try f.write(.grok, "disabled_mcp_servers = ['capso', 'capso-dev-extra', 'other,capso-dev']")
        #expect(await dev.status(.grok) == .connected)
        #expect(await release.status(.grok) == .custom)
        try f.write(.grok, "disabled_mcp_servers = ['capso-dev']")
        #expect(await release.status(.grok) == .absent)
        try f.write(.grok, "[other]\ndisabled_mcp_servers = ['capso-dev']")
        #expect(await dev.status(.grok) == .connected)
        try f.write(.grok, "disabled_mcp_servers = [\n 'capso-dev',")
        #expect(await dev.status(.grok) == .unknown)
    }

    @Test func grokDesktopOnlyUsesInstallerAndJSON() async throws {
        let f = try Fixture()
        let target = f.target()
        let desktop = target.grokClient { $0.scheme == "cursor" }
        #expect(desktop == .cursor)
        #expect(target.copyCommand(desktop) == nil)
        try f.configure(.grok, path: current)
        #expect(await target.status(desktop) == .absent)
        #expect(try await target.prepare(desktop, expected: .absent) == target.cursorURL)
        try f.configure(.cursor, path: previous)
        #expect(await target.status(desktop) == .reconnect(previous: previous))
        #expect(try await target.prepare(desktop, expected: .reconnect(previous: previous)) == target.cursorURL)
        #expect(await target.status(.grok) == .connected)
    }

    @Test func grokInheritsJSONUntilANativeEntryExists() async throws {
        let f = try Fixture()
        let target = f.target()
        let cli = target.grokClient { _ in false }
        #expect(cli == .grok)
        #expect(target.copyCommand(cli) == #"grok mcp add capso-dev -- '/Applications/Capso Dev'\''s $HOME.app/Contents/MacOS/Capso' --mcp"#)
        try f.write(cli, "[[plugins]]\nname = 'demo'\n[[plugins]]\nname = 'another'")
        try f.configure(.cursor, path: current)
        #expect(await target.status(cli) == .connected)
        try f.configure(.cursor, path: previous)
        let inherited = ConnectionState.reconnect(previous: previous, inherited: true)
        #expect(await target.status(cli) == inherited)
        let url = try await target.prepare(cli, expected: inherited)
        let script = try String(contentsOf: url, encoding: .utf8)
        #expect(script.contains("if ! \(try #require(target.copyCommand(cli))); then"))
        #expect(!script.contains("remove") && !script.contains(".cursor") && !script.contains("echo old"))
        try f.configure(cli, path: previous)
        await #expect(throws: ConnectionError.failed) { try await target.prepare(cli, expected: inherited) }
        try f.configure(.cursor, path: current)
        #expect(await target.status(cli) == .reconnect(previous: previous))
        try f.configure(cli, path: current, custom: true)
        #expect(await target.status(cli) == .custom)
    }

    @Test func grokTableArraysAndUnreadableFiles() async throws {
        let f = try Fixture()
        let target = f.target()
        let section = """
        [[tools.sources]]
        name = 'demo'
        [mcp_servers.capso-dev]
        command = "\(current)"
        args = ["--mcp"]
        [[tools.sources]] # another
        name = 'two'
        """
        try f.write(.grok, section)
        #expect(await target.status(.grok) == .connected)
        try f.configure(.cursor, path: current)
        for invalid in ["[[broken]", "[[mcp_servers.capso-dev]]", "[[", "[[]]", "invalid", section + "\n[[broken"] {
            try f.write(.grok, invalid)
            #expect(await target.status(.grok) == .unknown)
        }
        try f.write(.grok, #"mcp_servers = { capso-dev = { command = "custom" } }"#)
        #expect(await target.status(.grok) == .unknown)
        try f.write(.grok, "")
        try f.write(.cursor, "{")
        #expect(await target.status(.grok) == .unknown)
    }

    @Test func commandBoundariesAndDevName() throws {
        let f = try Fixture()
        let target = f.target()
        #expect(f.target(production: true).name == "capso")
        #expect(target.copyCommand(.codex) == #"codex mcp add capso-dev -- '/Applications/Capso Dev'\''s $HOME.app/Contents/MacOS/Capso' --mcp"#)
        #expect(target.copyCommand(.claude) == #"claude mcp add --scope user capso-dev -- '/Applications/Capso Dev'\''s $HOME.app/Contents/MacOS/Capso' --mcp"#)
        let config = try JSONDecoder().decode(JSON.self, from: Data(try #require(target.configuration).utf8))
        let link = try #require(target.cursorURL)
        #expect(link.absoluteString.hasPrefix("cursor://anysphere.cursor-deeplink/mcp/install?name=capso-dev&config="))
        let items = URLComponents(url: link, resolvingAgainstBaseURL: false)?.queryItems
        let base64 = try #require(items?.first { $0.name == "config" }?.value)
        let server = try JSONDecoder().decode(JSON.self, from: #require(Data(base64Encoded: base64)))
        #expect(server == ["command": .string(current), "args": ["--mcp"]])
        #expect(config["mcpServers"]?["capso-dev"] == server)
    }

    @Test func scriptsArePrivatePrintBeforeRunningAndPauseOnFailure() async throws {
        let f = try Fixture()
        let target = f.target()
        for client in [AgentClient.claude, .codex, .grok] {
            let url = try await target.prepare(client, expected: .absent)
            let another = try await target.prepare(client, expected: .absent)
            #expect(url.pathExtension == "command")
            #expect(url.deletingLastPathComponent() != another.deletingLastPathComponent())
            for item in [url, url.deletingLastPathComponent()] {
                let attrs = try FileManager.default.attributesOfItem(atPath: item.path)
                #expect(attrs[.posixPermissions] as? Int == 0o700)
            }
            let text = try String(contentsOf: url, encoding: .utf8)
            let command = try #require(target.copyCommand(client))
            let printed = try #require(text.range(of: "printf '%s\\n' '\(client.rawValue) mcp add"))
            let check = try #require(text.range(of: "command -v \(client.rawValue)"))
            let run = try #require(text.range(of: "if ! \(command); then"))
            #expect(printed.lowerBound < check.lowerBound && check.lowerBound < run.lowerBound)
            #expect(text.contains("read -r answer") && text.contains("trap ") && text.contains("/bin/rmdir"))
            #expect(!text.contains("mcp remove"))
        }
    }

    @Test func reconnectRechecksThenPrintsRecoveryWithoutRunningIt() async throws {
        let f = try Fixture()
        let target = f.target()
        for client in [AgentClient.claude, .codex, .grok] {
            try f.configure(client, path: previous)
            await #expect(throws: ConnectionError.failed) { try await target.prepare(client, expected: .absent) }
            let url = try await target.prepare(client, expected: .reconnect(previous: previous))
            let text = try String(contentsOf: url, encoding: .utf8)
            let remove = client == .claude ? "claude mcp remove --scope user capso-dev" : "\(client.rawValue) mcp remove capso-dev"
            let removeAt = try #require(text.range(of: "\n\(remove) || pause_on_error"))
            let command = try #require(target.copyCommand(client))
            let addAt = try #require(text.range(of: "\nif ! \(command); then"))
            #expect(removeAt.lowerBound < addAt.lowerBound)
            let old = try #require(f.target(path: previous).copyCommand(client))
            let printed = old.replacingOccurrences(of: "'", with: "'\\''")
            #expect(text[addAt.upperBound...].contains("printf '%s\\n' '\(printed)'"))
            #expect(!text.contains("unrelated"))
            #expect(await target.status(client) == .reconnect(previous: previous))
        }
    }

    @Test func unstableLocationCannotConnect() async throws {
        let f = try Fixture()
        for prefix in ["/private/tmp", "/Volumes/Disk", "/private/var/folders/AppTranslocation", "/Applications/../tmp"] {
            let app = f.target(path: prefix + "/Capso.app/Contents/MacOS/Capso")
            #expect(!app.installed)
            #expect(app.configuration == nil && app.cursorURL == nil && app.copyCommand(.codex) == nil)
            await #expect(throws: ConnectionError.failed) { try await app.prepare(.claude, expected: .absent) }
        }
    }
}
