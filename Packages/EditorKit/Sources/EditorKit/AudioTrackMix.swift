import Foundation

/// Volume and mute state for one audio track of a recording.
public struct AudioTrackMix: Codable, Sendable, Equatable, Identifiable {
    /// Zero-based position of the track among the source's audio tracks.
    public var id: Int
    public var label: String
    /// Linear gain in `0...1`.
    public var volume: Double
    public var isMuted: Bool

    public init(id: Int, label: String, volume: Double = 1.0, isMuted: Bool = false) {
        self.id = id
        self.label = label
        self.volume = volume
        self.isMuted = isMuted
    }

    public var effectiveVolume: Float {
        isMuted ? 0 : Float(max(0, min(1, volume)))
    }

    public var isDefault: Bool {
        !isMuted && abs(volume - 1.0) < 0.001
    }
}
