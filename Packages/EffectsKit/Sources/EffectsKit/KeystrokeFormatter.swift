import AppKit
import Carbon.HIToolbox
import SharedKit

// Keystroke label mapping is adapted from KeyCastr
// (https://github.com/keycastr/keycastr), which is licensed under the
// BSD 3-Clause License. Portions of the special-key table and transform
// rules follow `KCEventTransformer` / `KCKeystroke`.
//
// Copyright (c) 2009 Stephen Deken.
// Copyright (c) 2017-2024 Andrew Kitchen.
// All rights reserved.
//
// Redistribution and use in source and binary forms, with or without
// modification, are permitted provided that the following conditions are met:
//
//  * Redistributions of source code must retain the above copyright notice,
//    this list of conditions and the following disclaimer.
//  * Redistributions in binary form must reproduce the above copyright notice,
//    this list of conditions and the following disclaimer in the documentation
//    and/or other materials provided with the distribution.
//  * Neither the name KeyCastr nor the names of its contributors may be used
//    to endorse or promote products derived from this software without specific
//    prior written permission.
//
// THIS SOFTWARE IS PROVIDED BY THE COPYRIGHT HOLDERS AND CONTRIBUTORS "AS IS"
// AND ANY EXPRESS OR IMPLIED WARRANTIES, INCLUDING, BUT NOT LIMITED TO, THE
// IMPLIED WARRANTIES OF MERCHANTABILITY AND FITNESS FOR A PARTICULAR PURPOSE
// ARE DISCLAIMED. IN NO EVENT SHALL THE COPYRIGHT OWNER OR CONTRIBUTORS BE
// LIABLE FOR ANY DIRECT, INDIRECT, INCIDENTAL, SPECIAL, EXEMPLARY, OR
// CONSEQUENTIAL DAMAGES (INCLUDING, BUT NOT LIMITED TO, PROCUREMENT OF
// SUBSTITUTE GOODS OR SERVICES; LOSS OF USE, DATA, OR PROFITS; OR BUSINESS
// INTERRUPTION) HOWEVER CAUSED AND ON ANY THEORY OF LIABILITY, WHETHER IN
// CONTRACT, STRICT LIABILITY, OR TORT (INCLUDING NEGLIGENCE OR OTHERWISE)
// ARISING IN ANY WAY OUT OF THE USE OF THIS SOFTWARE, EVEN IF ADVISED OF THE
// POSSIBILITY OF SUCH DAMAGE.
//
// Full third-party notices: see THIRD_PARTY_NOTICES.md at the repository root.

/// Maps key-down events into KeyCastr-style display labels.
///
/// Aligned with KeyCastr `KCEventTransformer` / `KCKeystroke`:
/// - Modifier order: ⌃ ⌥ ⇧ ⌘
/// - “Command-ish” = ⌘ or ⌃ (uppercase + break bezel line upstream)
/// - Body via `UCKeyTranslate` for the current keyboard layout
/// - Special keys use KeyCastr’s keyCode → glyph table
public enum KeystrokeFormatter {
    public struct Keystroke: Sendable, Equatable {
        public let keyCode: UInt16
        public let characters: String
        public let charactersIgnoringModifiers: String
        public let modifierFlags: NSEvent.ModifierFlags

        public init(
            keyCode: UInt16,
            characters: String,
            charactersIgnoringModifiers: String,
            modifierFlags: NSEvent.ModifierFlags
        ) {
            self.keyCode = keyCode
            self.characters = characters
            self.charactersIgnoringModifiers = charactersIgnoringModifiers
            self.modifierFlags = modifierFlags.intersection(.deviceIndependentFlagsMask)
        }

        public init(event: NSEvent) {
            self.init(
                keyCode: event.keyCode,
                characters: event.characters ?? "",
                charactersIgnoringModifiers: event.charactersIgnoringModifiers ?? "",
                modifierFlags: event.modifierFlags
            )
        }

        /// KeyCastr: Control OR Command.
        public var isCommand: Bool {
            modifierFlags.contains(.control) || modifierFlags.contains(.command)
        }
    }

    public static func displayString(for keystroke: Keystroke) -> String? {
        if isModifierKeyCode(Int(keystroke.keyCode)) { return nil }
        return transform(keystroke)
    }

    // MARK: - Transform (KeyCastr KCEventTransformer)

    /// Precomputed 16 modifier prefix strings indexed by 4-bit mask:
    /// bit 0 = control (⌃), bit 1 = option (⌥), bit 2 = shift (⇧), bit 3 = command (⌘).
    private static let modifierPrefixes: [String] = [
        "", "⌃", "⌥", "⌃⌥",
        "⇧", "⌃⇧", "⌥⇧", "⌃⌥⇧",
        "⌘", "⌃⌘", "⌥⌘", "⌃⌥⌘",
        "⇧⌘", "⌃⇧⌘", "⌥⇧⌘", "⌃⌥⇧⌘",
    ]

    /// Precomputed uppercase ASCII strings for single lowercase ASCII letters ('a'...'z').
    private static let asciiUppercaseLetters: [String] = (UInt8(0x41)...UInt8(0x5A)).map {
        String(UnicodeScalar($0))
    }

    private static func transform(_ keystroke: Keystroke) -> String {
        let flags = keystroke.modifierFlags
        let hasControl = flags.contains(.control)
        let hasOption = flags.contains(.option)
        let hasShift = flags.contains(.shift)
        let hasCommand = flags.contains(.command)
        let isCommand = hasControl || hasCommand
        let keyCode = Int(keystroke.keyCode)

        // Bare shift-tab → left tab (KeyCastr special case).
        if hasShift, !isCommand, !hasOption, keyCode == kVK_Tab {
            return "⇧⇤"
        }

        let mask = (hasControl ? 1 : 0)
            | (hasOption ? 2 : 0)
            | (hasShift ? 4 : 0)
            | (hasCommand ? 8 : 0)
        let prefix = modifierPrefixes[mask]

        if keyCode < specialKeysTable.count, let special = specialKeysTable[keyCode] {
            return prefix.isEmpty ? special : (prefix + special)
        }

        var body = translateKeyCode(keystroke.keyCode)
        if body.isEmpty {
            body = keystroke.charactersIgnoringModifiers
        }
        if body.isEmpty {
            body = keystroke.characters
        }
        if body.isEmpty {
            body = "?"
        }

        // Commands / shifted keystrokes uppercased (KeyCastr skips keyCode 27).
        if (isCommand || hasShift), keyCode != 27 {
            let utf8 = body.utf8
            if utf8.count == 1, let byte = utf8.first {
                if byte >= 0x61 && byte <= 0x7A {
                    body = asciiUppercaseLetters[Int(byte - 0x61)]
                }
                // Single non-lowercase ASCII byte needs no uppercasing.
            } else {
                body = body.uppercased()
            }
        }
        return prefix.isEmpty ? body : (prefix + body)
    }

    private static func translateKeyCode(_ keyCode: UInt16) -> String {
        SquareCenterLockShortcut.unshiftedCharacter(for: keyCode) ?? ""
    }

    private static func isModifierKeyCode(_ keyCode: Int) -> Bool {
        switch keyCode {
        case kVK_Shift, kVK_RightShift,
             kVK_Command, kVK_RightCommand,
             kVK_Option, kVK_RightOption,
             kVK_Control, kVK_RightControl,
             kVK_Function, kVK_CapsLock:
            return true
        default:
            return false
        }
    }

    /// KeyCastr `_specialKeys` flat lookup table (indices 0..<128, zero dictionary hashing).
    /// Space uses U+2423 OPEN BOX (␣), matching KeyCastr — never the word "Space",
    /// which glued into typing as `SpaceSpacezxcss`.
    private static let specialKeysTable: ContiguousArray<String?> = {
        var table = ContiguousArray<String?>(repeating: nil, count: 128)
        let entries: [(Int, String)] = [
            (126, "↑"), (125, "↓"), (124, "→"), (123, "←"),
            (48, "⇥"), (53, "⎋"), (71, "⌧"), (51, "⌫"), (117, "⌦"),
            (115, "↖"), (119, "↘"), (116, "⇞"), (121, "⇟"),
            (36, "↩"), (76, "↩"),
            (49, "␣"), // open box (KeyCastr space glyph)
            (122, "F1"), (120, "F2"), (99, "F3"), (118, "F4"),
            (96, "F5"), (97, "F6"), (98, "F7"), (100, "F8"),
            (101, "F9"), (109, "F10"), (103, "F11"), (111, "F12"),
            (105, "F13"), (107, "F14"), (113, "F15"), (106, "F16"),
            (64, "F17"), (79, "F18"), (80, "F19"), (90, "F20"),
            (0x66, "英数"), (0x68, "かな"),
        ]
        for (code, glyph) in entries {
            table[code] = glyph
        }
        return table
    }()
}
