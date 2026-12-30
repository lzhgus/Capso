import AppKit
import Carbon.HIToolbox
import SharedKit

public enum AnnotationToolShortcut {
    private static let shortcuts: [String: AnnotationTool] = [
        "s": .select,
        "a": .arrow,
        "l": .line,
        "r": .rectangle,
        "e": .ellipse,
        "o": .ellipse,
        "t": .text,
        "d": .freehand,
        "f": .freehand,
        "p": .pixelate,
        "b": .pixelate,
        "c": .counter,
        "n": .counter,
        "h": .highlighter,
        "g": .spotlight,
        "m": .loupe,
    ]

    private static let displayKeys: [AnnotationTool: String] = [
        .select: "S",
        .arrow: "A",
        .line: "L",
        .rectangle: "R",
        .ellipse: "E",
        .text: "T",
        .freehand: "D",
        .pixelate: "P",
        .counter: "C",
        .highlighter: "H",
        .spotlight: "G",
        .loupe: "M",
    ]

    public static func tool(for key: String) -> AnnotationTool? {
        guard key.count == 1 else { return nil }
        return shortcuts[key.lowercased()]
    }

    /// Resolves a key press to a tool, except when Shift plus the center-lock
    /// extra key is held — that chord recenters a constrained drag instead.
    public static func tool(
        for key: String,
        keyCode: UInt16,
        shiftHeld: Bool,
        centerLockShortcut: SquareCenterLockShortcut
    ) -> AnnotationTool? {
        if centerLockShortcut.blocksToolShortcut(keyCode: keyCode, shiftHeld: shiftHeld) {
            return nil
        }
        return tool(for: key)
    }

    // Physical positions work even when the unshifted number row types symbols.
    private static let numberKeys = [
        (kVK_ANSI_1, kVK_ANSI_Keypad1), (kVK_ANSI_2, kVK_ANSI_Keypad2),
        (kVK_ANSI_3, kVK_ANSI_Keypad3), (kVK_ANSI_4, kVK_ANSI_Keypad4),
        (kVK_ANSI_5, kVK_ANSI_Keypad5), (kVK_ANSI_6, kVK_ANSI_Keypad6),
        (kVK_ANSI_7, kVK_ANSI_Keypad7), (kVK_ANSI_8, kVK_ANSI_Keypad8),
        (kVK_ANSI_9, kVK_ANSI_Keypad9),
    ]

    /// Pass the toolbar order after user hiding, before any width-based overflow.
    public static func number(for tool: AnnotationTool, in tools: [AnnotationTool]) -> Int? {
        guard let index = tools.prefix(numberKeys.count).firstIndex(of: tool) else { return nil }
        return index + 1
    }

    public static func tool(
        for key: String?,
        keyCode: UInt16,
        modifiers: NSEvent.ModifierFlags,
        tools: [AnnotationTool],
        centerLockShortcut: @autoclosure () -> SquareCenterLockShortcut
    ) -> AnnotationTool? {
        let flags = modifiers.intersection(.deviceIndependentFlagsMask).subtracting([.capsLock, .numericPad])
        if let index = numberKeys.firstIndex(where: { $0.0 == Int(keyCode) || $0.1 == Int(keyCode) }) {
            guard flags.isEmpty || flags == .command, tools.indices.contains(index) else { return nil }
            return tools[index]
        }

        guard let key, flags.intersection([.command, .option, .control, .function]).isEmpty else { return nil }
        return tool(for: key, keyCode: keyCode, shiftHeld: flags.contains(.shift), centerLockShortcut: centerLockShortcut())
    }

    public static func displayKey(for tool: AnnotationTool) -> String? {
        displayKeys[tool]
    }

    public static func helpTitle(_ title: String, for tool: AnnotationTool, in tools: [AnnotationTool] = []) -> String {
        guard let key = displayKey(for: tool) else { return title }
        if let number = number(for: tool, in: tools) {
            return "\(title) (\(number) / \(key))"
        }
        return "\(title) (\(key))"
    }
}
