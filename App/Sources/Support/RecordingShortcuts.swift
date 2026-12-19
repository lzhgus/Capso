// App/Sources/Support/RecordingShortcuts.swift
import KeyboardShortcuts

extension KeyboardShortcuts.Name {
    /// Global shortcut to drop an editorial marker during an active recording (default: ⌃⌥M).
    static let addRecordingMarker = Self(
        "addRecordingMarker",
        initial: .init(.m, modifiers: [.control, .option])
    )
}
