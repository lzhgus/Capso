import AppKit
import Testing
import SharedKit
@testable import AnnotationKit

@Suite("AnnotationToolShortcut")
struct AnnotationToolShortcutTests {
    @Test("maps requested annotation tool shortcuts")
    func mapsRequestedToolShortcuts() {
        #expect(AnnotationToolShortcut.tool(for: "s") == .select)
        #expect(AnnotationToolShortcut.tool(for: "a") == .arrow)
        #expect(AnnotationToolShortcut.tool(for: "t") == .text)
        #expect(AnnotationToolShortcut.tool(for: "l") == .line)
    }

    @Test("maps every annotation tool to at least one shortcut")
    func mapsEveryTool() {
        let shortcuts: [String: AnnotationTool] = [
            "s": .select,
            "a": .arrow,
            "l": .line,
            "r": .rectangle,
            "e": .ellipse,
            "t": .text,
            "d": .freehand,
            "p": .pixelate,
            "c": .counter,
            "h": .highlighter,
            "g": .spotlight,
            "m": .loupe,
        ]

        for (key, tool) in shortcuts {
            #expect(AnnotationToolShortcut.tool(for: key) == tool)
            #expect(AnnotationToolShortcut.displayKey(for: tool) != nil)
        }
    }

    @Test("supports intuitive aliases")
    func supportsAliases() {
        #expect(AnnotationToolShortcut.tool(for: "o") == .ellipse)
        #expect(AnnotationToolShortcut.tool(for: "f") == .freehand)
        #expect(AnnotationToolShortcut.tool(for: "b") == .pixelate)
        #expect(AnnotationToolShortcut.tool(for: "n") == .counter)
    }

    @Test("formats discoverable help titles with shortcut keys")
    func formatsHelpTitlesWithShortcutKeys() {
        #expect(AnnotationToolShortcut.helpTitle("Arrow", for: .arrow) == "Arrow (A)")
        #expect(AnnotationToolShortcut.helpTitle("Pixelate / Blur", for: .pixelate) == "Pixelate / Blur (P)")
    }

    private func resolve(
        _ code: UInt16, _ flags: NSEvent.ModifierFlags = [], key: String? = nil,
        tools: [AnnotationTool] = AnnotationTool.allCases
    ) -> AnnotationTool? {
        AnnotationToolShortcut.tool(
            for: key, keyCode: code, modifiers: flags, tools: tools, centerLockShortcut: .default
        )
    }

    @Test("number row and keypad both select the first nine tools")
    func numberKeys() {
        let row: [UInt16] = [18, 19, 20, 21, 23, 22, 26, 28, 25]
        let pad: [UInt16] = [83, 84, 85, 86, 87, 88, 89, 91, 92]
        let tools = AnnotationTool.allCases
        for index in row.indices {
            #expect(resolve(row[index]) == tools[index])
            #expect(resolve(row[index], [.command, .capsLock]) == tools[index])
            #expect(resolve(pad[index], .numericPad) == tools[index])
            #expect(resolve(pad[index], [.command, .numericPad]) == tools[index])
            #expect(AnnotationToolShortcut.number(for: tools[index], in: tools) == index + 1)
        }
        #expect(resolve(18, key: "&") == .select)
        #expect(resolve(19, .command, key: "é") == .arrow)
        #expect(resolve(29, .command, key: "0") == nil)
        #expect(resolve(82, .numericPad, key: "0") == nil)
        #expect(resolve(0, key: "1") == nil)
    }

    @Test("tool numbers and help follow the supplied order and stop at nine")
    func toolbarOrder() {
        let tools: [AnnotationTool] = [.loupe, .text]
        #expect(resolve(18, tools: tools) == .loupe)
        #expect(resolve(19, .command, tools: tools) == .text)
        #expect(resolve(20, tools: tools) == nil)
        #expect(resolve(85, .command, tools: tools) == nil)
        #expect(resolve(18, tools: []) == nil)
        #expect(resolve(0, key: "a", tools: tools) == .arrow)
        #expect(AnnotationToolShortcut.number(for: .arrow, in: tools) == nil)
        #expect(AnnotationToolShortcut.helpTitle("Text", for: .text, in: tools) == "Text (2 / T)")
        let all = AnnotationTool.allCases
        #expect(AnnotationToolShortcut.helpTitle("Arrow", for: .arrow, in: all) == "Arrow (2 / A)")
        #expect(AnnotationToolShortcut.helpTitle("Highlighter", for: .highlighter, in: all) == "Highlighter (H)")
    }

    @Test("number keys reject extra modifiers without changing letter shortcuts")
    func modifiers() {
        for flag: NSEvent.ModifierFlags in [.shift, .option, .control, .function] {
            #expect(resolve(18, flag, key: "1") == nil)
            #expect(resolve(83, [flag, .command, .numericPad], key: "1") == nil)
        }
        #expect(resolve(0, .shift, key: "A") == .arrow)
        #expect(resolve(8, .shift, key: "C") == nil)
        #expect(resolve(0, .command, key: "a") == nil)
    }

    @Test("is case insensitive and ignores unknown keys")
    func handlesCaseAndUnknownKeys() {
        #expect(AnnotationToolShortcut.tool(for: "A") == .arrow)
        #expect(AnnotationToolShortcut.tool(for: " ") == nil)
        #expect(AnnotationToolShortcut.tool(for: "save") == nil)
    }

    @Test("Shift plus the center-lock key does not select a tool")
    func shiftPlusCenterLockKeyDoesNotSelectTool() {
        #expect(
            AnnotationToolShortcut.tool(
                for: "c",
                keyCode: 8,
                shiftHeld: true,
                centerLockShortcut: .default
            ) == nil
        )
    }

    @Test("C without Shift still selects the counter")
    func cWithoutShiftSelectsCounter() {
        #expect(
            AnnotationToolShortcut.tool(
                for: "c",
                keyCode: 8,
                shiftHeld: false,
                centerLockShortcut: .default
            ) == .counter
        )
    }
}
