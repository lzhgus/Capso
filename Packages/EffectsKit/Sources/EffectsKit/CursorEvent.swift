// Packages/EffectsKit/Sources/EffectsKit/CursorEvent.swift

import Foundation

/// The type of cursor interaction being recorded.
public enum CursorEventType: String, Codable, Sendable {
    case move
    case leftClick
    case rightClick
    /// A key press (no key identity is stored); the position is where the cursor was.
    case keyDown
    /// The left or right button was released.
    case mouseUp
}

/// What the cursor looks like.
public enum CursorShape: String, Codable, CaseIterable, Sendable {
    case arrow
    case iBeam
    case pointingHand
    case openHand
    case closedHand
    case crosshair
    case resizeLeftRight
    case resizeUpDown
    case operationNotAllowed
}

/// A single cursor event captured during a recording session.
/// Coordinates are normalized to [0, 1] relative to the recording area.
public struct CursorEvent: Codable, Sendable {
    /// Time in seconds since recording started, with paused time removed.
    public let timestamp: TimeInterval
    /// Normalized horizontal position (0 = left edge, 1 = right edge).
    public let x: Double
    /// Normalized vertical position (0 = top edge, 1 = bottom edge).
    public let y: Double
    /// The type of cursor interaction.
    public let type: CursorEventType
    /// The cursor's shape from this event on, or `nil` if it hasn't changed (or wasn't recorded).
    public let shape: CursorShape?

    public init(timestamp: TimeInterval, x: Double, y: Double, type: CursorEventType, shape: CursorShape? = nil) {
        self.timestamp = timestamp
        self.x = x
        self.y = y
        self.type = type
        self.shape = shape
    }
}

/// A key press captured while the user shows keystrokes in a recording.
public struct KeystrokeEvent: Codable, Sendable, Equatable {
    /// Time in seconds since recording started, with paused time removed.
    public let timestamp: TimeInterval
    /// What was pressed, such as `"⌘S"` or `"a"`.
    public let label: String
    /// Whether ⌘ or ⌃ was held.
    public let isCommand: Bool

    public init(timestamp: TimeInterval, label: String, isCommand: Bool) {
        self.timestamp = timestamp
        self.label = label
        self.isCommand = isCommand
    }
}

/// Container for all cursor telemetry captured during a recording session.
public struct CursorTelemetryData: Codable, Sendable {
    /// Width of the recording area in display points.
    public let recordingAreaWidth: Double
    /// Height of the recording area in display points.
    public let recordingAreaHeight: Double
    /// Ordered list of cursor events recorded during the session.
    public let events: [CursorEvent]
    /// Keys pressed during the session, or `nil` if none were recorded.
    public let keystrokes: [KeystrokeEvent]?
    /// Monotonic generation stamped on persisted base snapshots so stale `.journal`
    /// sidecars from earlier generations are ignored during crash-recovery replay.
    /// `nil` for legacy or in-memory snapshots.
    public let journalGeneration: UInt64?

    public init(
        recordingAreaWidth: Double,
        recordingAreaHeight: Double,
        events: [CursorEvent],
        keystrokes: [KeystrokeEvent]? = nil,
        journalGeneration: UInt64? = nil
    ) {
        self.recordingAreaWidth = recordingAreaWidth
        self.recordingAreaHeight = recordingAreaHeight
        self.events = events
        self.keystrokes = keystrokes
        self.journalGeneration = journalGeneration
    }
}
