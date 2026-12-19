// Packages/EditorKit/Sources/EditorKit/Models/RecordingMarker.swift

import Foundation

/// A point-in-time editorial marker dropped during recording or in the editor timeline.
public struct RecordingMarker: Codable, Sendable, Identifiable, Equatable, Hashable {
    public var id: UUID
    /// Timestamp in seconds in source video time.
    public var time: TimeInterval
    public var label: String
    public var colorHex: String?

    public init(
        id: UUID = UUID(),
        time: TimeInterval,
        label: String = "",
        colorHex: String? = nil
    ) {
        self.id = id
        self.time = time
        self.label = label
        self.colorHex = colorHex
    }
}
