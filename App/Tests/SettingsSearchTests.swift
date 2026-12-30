import AppKit
import KeyboardShortcuts
import SwiftUI
import XCTest
@testable import Capso

final class SettingsSearchTests: XCTestCase {
    private func labels(_ query: String) -> [String] {
        SettingsSearch.matches(query, includeUpdates: true, localize: { $0 }).map(\.label)
    }

    func testAgentUploadsFollowCloudVisibility() {
        let label = "Allow Upload Requests"
        XCTAssertTrue(labels(label).isEmpty)
        let matches = SettingsSearch.matches(label, includeUpdates: true, includeCloud: true)
        XCTAssertEqual(matches.map(\.tab), [.agents])
        XCTAssertEqual(matches.first?.label, label)
    }

    func testDeviceSearchFollowsCloudVisibility() {
        for query in ["device", "Mac", "sign out", "rename Mac", "sign out device"] {
            let matches = SettingsSearch.matches(query, includeUpdates: true, includeCloud: true)
            XCTAssertEqual(matches.filter { $0.tab == .cloud }.map(\.label), ["Account"], query)
            let hidden = SettingsSearch.matches(query, includeUpdates: true, includeCloud: false)
            XCTAssertFalse(hidden.contains { $0.tab == .cloud }, query)
        }
    }

    @MainActor
    func testDeviceSearchInEveryInterfaceLanguage() throws {
        for language in InterfaceLanguage.options {
            let path = try XCTUnwrap(Bundle.main.path(forResource: language.code, ofType: "lproj"))
            let bundle = try XCTUnwrap(Bundle(path: path))
            func localize(_ key: String) -> String {
                bundle.localizedString(forKey: key, value: nil, table: nil)
            }
            for key in ["Devices", "This Mac", "Rename Mac", "Sign Out…", "Choose a Mac to sign out"] {
                let query = localize(key)
                let context = "\(language.code): \(key)"
                if language.code != "en" { XCTAssertNotEqual(query, key, context) }
                let matches = SettingsSearch.matches(query, includeUpdates: true, includeCloud: true, localize: localize)
                XCTAssertTrue(matches.contains { $0.tab == .cloud && $0.label == "Account" }, context)
                let hidden = SettingsSearch.matches(query, includeUpdates: true, includeCloud: false, localize: localize)
                XCTAssertFalse(hidden.contains { $0.tab == .cloud }, context)
            }
        }
    }

    func testTransientAccountRowsAreNotSearchable() {
        for query in [#"\(recipient)"#, "Couldn’t load devices."] {
            let matches = SettingsSearch.matches(query, includeUpdates: true, includeCloud: true)
            XCTAssertFalse(matches.contains { $0.tab == .cloud }, query)
        }
    }

    func testInterfaceLanguageInEnglishAndChinese() {
        for query in ["language", "语言", "語言"] {
            XCTAssertEqual(labels(query).first, "Interface Language", query)
        }
    }

    func testScrollingCaptureInChineseAndEnglish() throws {
        let path = try XCTUnwrap(Bundle.main.path(forResource: "zh-Hans", ofType: "lproj"))
        let chinese = try XCTUnwrap(Bundle(path: path))
        for query in ["滚动", "  ScRoLL  ", "滚动  shortcuts", "快捷键\tSCROLL"] {
            let results = SettingsSearch.matches(query, includeUpdates: true) {
                chinese.localizedString(forKey: $0, value: nil, table: nil)
            }
            XCTAssertEqual(results.first?.tab, .shortcuts, query)
            XCTAssertEqual(results.first?.label, "Scrolling Capture", query)
        }
    }

    func testScrollingCaptureAliasesInEnglish() {
        for query in ["滚动", "滚动截图", "长截图", "长图", "長截圖", "長圖", "gundong", "scroll", "long screenshot", "full page"] {
            XCTAssertEqual(labels(query).first, "Scrolling Capture", query)
        }
    }

    func testTermsCanSpanFieldsAndIgnoreDiacritics() {
        XCTAssertEqual(labels("  sCrÓll\nCUSTOMIZABLE "), ["Scrolling Capture"])
        XCTAssertEqual(labels("startup general log in"), ["Launch at Login"])
        XCTAssertEqual(labels("timestamp font size"), ["Add Timestamp"])
        XCTAssertEqual(labels("jpeg quality export"), ["Screenshot Format"])
        XCTAssertEqual(labels("translation api key"), ["Provider"])
        XCTAssertEqual(labels("upload bucket"), ["Cloud Share"])
        XCTAssertTrue(labels("scroll microphone").isEmpty)
    }

    func testLabelPrefixThenSubstringThenOtherFieldsInIndexOrder() throws {
        XCTAssertEqual(labels("capture   area").first, "Capture Area")
        let matches = labels("capture")
        XCTAssertEqual(Array(matches.prefix(3)), ["Capture Window Shadow", "Capture Presets", "Capture Area"])
        let substring = try XCTUnwrap(matches.firstIndex(of: "Scrolling Capture"))
        let other = try XCTUnwrap(matches.firstIndex(of: "Show Preview"))
        XCTAssertLessThan(substring, other)
        XCTAssertLessThan(try XCTUnwrap(matches.firstIndex(of: "Capture Previous Area")), substring)
    }

    func testEmptyAndUnmatchedQueries() {
        for query in ["", " \t\n ", "xyznonexistent"] {
            XCTAssertTrue(labels(query).isEmpty)
        }
    }

    @MainActor
    func testSidebarReselectsCloudShareFromAccountOnlyOnce() throws {
        guard #available(macOS 26, *) else { throw XCTSkip("Earlier systems use sidebar buttons.") }
        final class SidebarWindow: NSWindow {
            override var isKeyWindow: Bool { true }
            var point = NSPoint.zero
            override var mouseLocationOutsideOfEventStream: NSPoint { point }
        }
        let window = SidebarWindow(contentRect: NSRect(x: -10000, y: -10000, width: 244, height: 480),
                                   styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        var visits: [PreferencesTab] = []
        func sidebar(_ current: PreferencesTab?) -> some View {
            PreferencesSidebarList(current: current) { visits.append($0) }.listStyle(.sidebar)
        }
        let host = NSHostingView(rootView: sidebar(.cloud))
        window.contentView = host
        window.alphaValue = 0
        window.orderBack(nil)
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.5))

        func findTable(in view: NSView) -> NSTableView? {
            if let table = view as? NSTableView { return table }
            for child in view.subviews {
                if let table = findTable(in: child) { return table }
            }
            return nil
        }
        let table = try XCTUnwrap(findTable(in: host))
        let row = try XCTUnwrap(PreferencesTab.visibleTabs.firstIndex(of: .cloudShare))
        XCTAssertEqual(table.selectedRow, row)
        let rect = table.rect(ofRow: row)
        window.point = table.convert(NSPoint(x: rect.midX, y: rect.midY), to: nil)
        func click() throws {
            let events = try [NSEvent.EventType.leftMouseDown, .leftMouseUp].map { type in
                try XCTUnwrap(NSEvent.mouseEvent(
                    with: type, location: window.point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                    windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1
                ))
            }
            func next(_ type: NSEvent.EventType) -> NSEvent? {
                NSApp.nextEvent(matching: NSEvent.EventTypeMask(rawValue: 1 << type.rawValue),
                                until: .distantPast, inMode: .default, dequeue: true)
            }
            // Dispatch through AppKit so the list sees the current event. On macOS 26 the
            // list waits for mouse up inside mouse down, so queue it before sending down.
            NSApp.postEvent(events[0], atStart: true)
            let down = try XCTUnwrap(next(.leftMouseDown))
            XCTAssertEqual(down.windowNumber, window.windowNumber)
            NSApp.postEvent(events[1], atStart: true)
            NSApp.sendEvent(down)
            if let up = next(.leftMouseUp) {
                XCTAssertEqual(up.windowNumber, window.windowNumber)
                NSApp.sendEvent(up)
            }
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.2))
        }
        try click()
        XCTAssertEqual(visits, [.cloudShare])

        visits.removeAll()
        XCTAssertTrue(window.makeFirstResponder(table))
        let down = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [.numericPad, .function], timestamp: 0,
            windowNumber: window.windowNumber, context: nil, characters: "\u{F701}",
            charactersIgnoringModifiers: "\u{F701}", isARepeat: false, keyCode: 125
        ))
        window.sendEvent(down)
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.1))
        XCTAssertEqual(visits, [.agents])

        visits.removeAll()
        host.rootView = sidebar(nil)
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.1))
        XCTAssertEqual(table.selectedRow, -1)
        try click()
        XCTAssertEqual(visits, [.cloudShare])
    }

    @MainActor
    func testCommandKFocusAndRecorderPriority() throws {
        // The test host may be inactive. Exercise both key states without activating it.
        final class TestWindow: NSWindow {
            var simulatedKey = false
            override var isKeyWindow: Bool { simulatedKey }
        }
        let window = TestWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 100),
                                styleMask: .titled, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }

        var focused = false
        let host = NSHostingView(rootView: SettingsSearchField(
            query: "scroll", isFocused: Binding(get: { focused }, set: { focused = $0 }),
            search: { _ in }, move: { _ in }, submit: {}
        ))
        host.frame = NSRect(x: 0, y: 65, width: 280, height: 24)
        let other = NSTextField(frame: NSRect(x: 0, y: 35, width: 280, height: 24))
        let recorder = KeyboardShortcuts.RecorderCocoa(shortcut: nil)
        recorder.conflictPolicy = .allowAll
        window.contentView?.addSubview(host)
        window.contentView?.addSubview(other)
        window.contentView?.addSubview(recorder)
        window.contentView?.layoutSubtreeIfNeeded()

        func key(_ flags: NSEvent.ModifierFlags, ignoringModifiers: String = "k") throws -> NSEvent {
            try XCTUnwrap(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0,
                windowNumber: window.windowNumber, context: nil, characters: flags.contains(.capsLock) ? "K" : "k",
                charactersIgnoringModifiers: ignoringModifiers, isARepeat: false, keyCode: 40
            ))
        }

        XCTAssertFalse(host.performKeyEquivalent(with: try key(.command)))
        window.simulatedKey = true
        XCTAssertTrue(window.makeFirstResponder(other))
        XCTAssertFalse(window.performKeyEquivalent(with: try key([])))
        XCTAssertFalse(window.performKeyEquivalent(with: try key([.shift, .command])))
        XCTAssertFalse(focused)
        for event in try [key(.command, ignoringModifiers: "л"), key([.command, .capsLock]), key(.command)] {
            XCTAssertTrue(window.makeFirstResponder(other))
            XCTAssertFalse(focused)
            XCTAssertTrue(window.performKeyEquivalent(with: event))
            let editor = try XCTUnwrap(window.firstResponder as? NSTextView)
            XCTAssertTrue(focused)
            XCTAssertEqual(editor.string, "scroll")
            XCTAssertEqual(editor.selectedRange(), NSRange(location: 0, length: 6))
        }
        let editor = try XCTUnwrap(window.firstResponder as? NSTextView)
        editor.setSelectedRange(NSRange(location: 2, length: 0))
        XCTAssertTrue(window.performKeyEquivalent(with: try key(.command)))
        XCTAssertEqual(editor.selectedRange(), NSRange(location: 0, length: 6))

        XCTAssertTrue(window.makeFirstResponder(recorder))
        XCTAssertFalse(focused)
        NSApp.sendEvent(try key(.command))
        XCTAssertEqual(recorder.shortcut, KeyboardShortcuts.Shortcut(.k, modifiers: .command))
        XCTAssertFalse(focused)
    }

    @MainActor
    func testEmptyReturnKeepsFocusUntilEditingActuallyEnds() throws {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 180, height: 30),
                              styleMask: .titled, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        var focused = false
        let host = NSHostingView(rootView: SettingsSearchField(
            query: "", isFocused: Binding(get: { focused }, set: { focused = $0 }),
            search: { _ in }, move: { _ in }, submit: { XCTFail("Empty query submitted") }
        ))
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        func searchField(in view: NSView) -> NSTextField? {
            if let field = view as? NSTextField { return field }
            return view.subviews.compactMap { searchField(in: $0) }.first
        }
        let field = try XCTUnwrap(searchField(in: host))
        XCTAssertTrue(window.makeFirstResponder(field))
        let editor = try XCTUnwrap(field.currentEditor() as? NSTextView)
        XCTAssertTrue(focused)
        editor.insertNewline(nil)
        XCTAssertNotNil(field.currentEditor())
        XCTAssertTrue(focused)
        XCTAssertTrue(window.makeFirstResponder(nil))
        XCTAssertNil(field.currentEditor())
        XCTAssertFalse(focused)
    }

    @MainActor
    func testMarkedTextKeepsNavigationCommandsInInputMethod() {
        var actions: [String] = []
        let field = SettingsSearchField(
            query: "gun", isFocused: .constant(false), search: { actions.append($0) },
            move: { actions.append(String($0)) }, submit: { actions.append("submit") }
        )
        let coordinator = field.makeCoordinator()
        let control = NSTextField()
        let editor = NSTextView()
        let commands = [
            #selector(NSResponder.moveUp(_:)), #selector(NSResponder.moveDown(_:)),
            #selector(NSResponder.insertNewline(_:)), #selector(NSResponder.cancelOperation(_:)),
        ]
        editor.setMarkedText("gun", selectedRange: NSRange(location: 3, length: 0),
                             replacementRange: NSRange(location: NSNotFound, length: 0))
        XCTAssertTrue(editor.hasMarkedText())
        for command in commands {
            XCTAssertFalse(coordinator.control(control, textView: editor, doCommandBy: command))
        }
        XCTAssertTrue(actions.isEmpty)
        editor.unmarkText()
        for command in commands {
            XCTAssertTrue(coordinator.control(control, textView: editor, doCommandBy: command))
        }
        XCTAssertEqual(actions, ["-1", "1", "submit", ""])
    }

    func testAgentSearch() {
        XCTAssertEqual(labels("MCP Codex"), ["Codex"])
        XCTAssertEqual(labels("MCP Cursor"), ["Grok Build (Cursor)"])
        XCTAssertEqual(labels("Grok"), ["Grok Build (Cursor)"])
        XCTAssertEqual(labels("AI Agents credentials"), ["Hide Credentials"])
        XCTAssertEqual(labels("agent signer"), ["Approved Agents"])
        XCTAssertTrue(labels("copy configuration").contains("Other Clients"))
    }

    func testUpdatesRequireManager() {
        XCTAssertEqual(labels("check frequency"), ["Check Frequency"])
        XCTAssertTrue(SettingsSearch.matches("check frequency", includeUpdates: false).isEmpty)
        XCTAssertFalse(SettingsSearch.matches("updates", includeUpdates: false).contains { $0.group == "Updates" })
    }

    func testAnnotationToolsTargetTheReadOnlyGroup() throws {
        let path = try XCTUnwrap(Bundle.main.path(forResource: "zh-Hans", ofType: "lproj"))
        let chinese = try XCTUnwrap(Bundle(path: path))
        for query in ["Annotation Tools", "number keys", "⌘1–⌘9", "shortcuts magnifier", "数字键", "标注 箭头"] {
            let result = SettingsSearch.matches(query, includeUpdates: true) {
                chinese.localizedString(forKey: $0, value: nil, table: nil)
            }.first
            XCTAssertEqual(result?.tab, .shortcuts, query)
            XCTAssertEqual(result?.group, "Annotation Tools", query)
            XCTAssertEqual(result?.targetsGroup, true, query)
        }
    }

    func testUniqueDestinations() {
        let keys = SettingsSearch.index.map { [$0.tab.rawValue, $0.group, $0.label] }
        XCTAssertEqual(keys.count, Set(keys).count)
        XCTAssertEqual(SettingsSearch.index.filter { $0.group == "Customizable Shortcuts" }.count, 22)
    }

    func testLocalizedDestinationsAreUnique() throws {
        for language in Bundle.main.localizations {
            let path = try XCTUnwrap(Bundle.main.path(forResource: language, ofType: "lproj"))
            let bundle = try XCTUnwrap(Bundle(path: path))
            var seen = Set<[String]>()
            for entry in SettingsSearch.index {
                let group = bundle.localizedString(forKey: entry.group, value: nil, table: nil)
                let label = bundle.localizedString(forKey: entry.label, value: nil, table: nil)
                let key = [entry.tab.rawValue, group, label]
                XCTAssertTrue(seen.insert(key).inserted, "\(language): \(key)")
            }
        }
    }

    func testIndexMatchesPreferencesSources() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/Preferences")
        let tabs: [String: PreferencesTab] = [
            "GeneralSettingsView": .general, "UpdatesSettingsSection": .general, "MoreAppsSection": .general,
            "PermissionSettingsView": .permissions, "ScreenshotSettingsView": .screenshots,
            "RecordingSettingsView": .recording, "QuickAccessSettingsView": .quickAccess,
            "CloudSettingsView": .cloud,
            "CloudShareSettingsView": .cloudShare, "AgentSettingsView": .agents,
            "ExportSettingsView": .export,
            "OCRSettingsView": .ocr, "ShortcutSettingsView": .shortcuts,
        ]
        // Conditional rows and fixed shortcut groups use their parent's destination.
        let excluded: [PreferencesTab: Set<String>] = [
            .screenshots: ["Clipboard Format", "Position", "Format", "Color", "Font Size"],
            .export: ["Screenshot Quality"],
            .ocr: ["API Key", "Endpoint", "Model", "Connection"],
            .cloud: ["Changed your mind?", "Not happy with it?", "Problem with a payment?",
                "Monthly", "One year", "Sign in to use Capso Cloud",
                "Sign out of Capso Cloud on this Mac?", "Still confirming. This can take a minute."],
            .cloudShare: [
                "Provider", "Public URL Prefix", "Bucket", "Region / Endpoint", "Path Prefix",
                "Automatically Upload New Captures", "Copy Link When Upload Starts",
                "Change Provider", "Test Connection", "Reset Configuration",
            ],
            .shortcuts: [
                "Center 1:1 from click",
                "Press 1–9 or ⌘1–⌘9 to select the first nine tools in the toolbar. Letter shortcuts stay the same.",
            ],
        ]
        let files = try XCTUnwrap(FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil))
        var found = Set<SettingsSearch.Entry>()
        let pattern = #/SettingGroup\(\s*title:\s*"([^"]+)"|(?:SettingRow\(\s*label:\s*|shortcutRow\(\s*|permissionRow\(\s*kind:[^,]+,\s*title:\s*)"([^"]+)"/#
        for case let url as URL in files where url.pathExtension == "swift" {
            let source = try String(contentsOf: url, encoding: .utf8)
                .replacing(#/(?s)/\*.*?\*//#, with: "")
                .replacing(#/(?m)(?:^|\h)//.*$/#, with: "")
            let tab = tabs[url.deletingPathExtension().lastPathComponent]
            let entries = SettingsSearch.index.filter { $0.tab == tab }
            var group = ""
            for match in source.matches(of: pattern) {
                if let title = match.output.1 {
                    group = String(title)
                    continue
                }
                let label = String(try XCTUnwrap(match.output.2))
                let page = try XCTUnwrap(tab, "Map \(url.lastPathComponent) to a tab")
                // The device-load error is status text, not a setting.
                if page == .cloud, url.lastPathComponent == "CloudSettingsView.swift" {
                    switch (group, label) {
                    case ("Devices", "Couldn’t load devices."):
                        continue
                    default: break
                    }
                }
                if excluded[page, default: []].contains(label) {
                    XCTAssertTrue(entries.contains { $0.keywords.contains(label) }, "Missing keyword: \(label)")
                    continue
                }
                let entry = entries.first { !$0.targetsGroup && $0.group == group && $0.label == label }
                found.insert(try XCTUnwrap(entry, "Missing from index: \(page) / \(group) / \(label)"))
            }
            for entry in entries where entry.targetsGroup {
                let prefix = entry.tab == .cloudShare ? "Text(" : "SettingGroup(title: "
                if source.contains("\(prefix)\"\(entry.group)\")"),
                   entry.label == entry.group || source.contains("Text(\"\(entry.label)\")") {
                    found.insert(entry)
                }
            }
        }
        for entry in SettingsSearch.index {
            XCTAssertTrue(found.contains(entry), "Stale destination: \(entry)")
        }
    }
}
