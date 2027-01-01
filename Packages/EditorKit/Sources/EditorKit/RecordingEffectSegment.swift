import CoreGraphics
import Foundation

public struct RecordingEffectSegment: Codable, Sendable, Identifiable, Equatable {
    public var id: UUID
    public var startTime: TimeInterval
    public var endTime: TimeInterval
    public var source: SegmentSource
    public var payload: RecordingEffectPayload

    public init(
        id: UUID = UUID(),
        startTime: TimeInterval,
        endTime: TimeInterval,
        source: SegmentSource = .manual,
        payload: RecordingEffectPayload
    ) {
        self.id = id
        self.startTime = startTime
        self.endTime = endTime
        self.source = source
        self.payload = payload
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(startTime, forKey: .startTime)
        try c.encode(endTime, forKey: .endTime)
        try c.encode(source, forKey: .source)
        // Older readers discard the track. Include any newly exposed, unanalyzed time.
        if case .blur(var blur) = payload, let track = blur.follow,
           startTime < track.start || endTime > track.end {
            blur.includeUnanalyzedTime()
            try c.encode(RecordingEffectPayload.blur(blur), forKey: .payload)
        } else {
            try c.encode(payload, forKey: .payload)
        }
    }

    public init(zoom: ZoomSegment) {
        self.init(
            id: zoom.id,
            startTime: zoom.startTime,
            endTime: zoom.endTime,
            source: zoom.source,
            payload: .zoom(
                ZoomEffectPayload(
                    zoomLevel: zoom.zoomLevel,
                    focusMode: zoom.focusMode
                )
            )
        )
    }

    public var duration: TimeInterval {
        endTime - startTime
    }

    public var kind: RecordingEffectKind {
        payload.kind
    }

    public var zoomSegment: ZoomSegment? {
        guard case .zoom(let zoom) = payload else { return nil }
        return ZoomSegment(
            id: id,
            startTime: startTime,
            endTime: endTime,
            zoomLevel: zoom.zoomLevel,
            focusMode: zoom.focusMode,
            source: source
        )
    }

    public func contains(_ time: TimeInterval) -> Bool {
        time >= startTime && time <= endTime
    }
}

public enum RecordingEffectKind: String, Codable, Sendable, CaseIterable {
    case zoom
    case blur
    case speed

    public var displayName: String {
        switch self {
        case .zoom: "Zoom"
        case .blur: "Blur"
        case .speed: "Speed"
        }
    }
}

public enum RecordingEffectPayload: Codable, Sendable, Equatable {
    case zoom(ZoomEffectPayload)
    case blur(BlurEffectPayload)
    case speed(SpeedEffectPayload)

    public var kind: RecordingEffectKind {
        switch self {
        case .zoom: .zoom
        case .blur: .blur
        case .speed: .speed
        }
    }

    private enum CodingKeys: String, CodingKey {
        case type
        case payload
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let type = try container.decode(RecordingEffectKind.self, forKey: .type)

        switch type {
        case .zoom:
            self = .zoom(try container.decode(ZoomEffectPayload.self, forKey: .payload))
        case .blur:
            self = .blur(try container.decode(BlurEffectPayload.self, forKey: .payload))
        case .speed:
            self = .speed(try container.decode(SpeedEffectPayload.self, forKey: .payload))
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(kind, forKey: .type)

        switch self {
        case .zoom(let payload):
            try container.encode(payload, forKey: .payload)
        case .blur(let payload):
            try container.encode(payload, forKey: .payload)
        case .speed(let payload):
            try container.encode(payload, forKey: .payload)
        }
    }
}

public struct ZoomEffectPayload: Codable, Sendable, Equatable {
    public var zoomLevel: Double
    public var focusMode: ZoomFocusMode

    public init(zoomLevel: Double = 1.5, focusMode: ZoomFocusMode = .followCursor) {
        self.zoomLevel = zoomLevel
        self.focusMode = focusMode
    }
}

public struct NormalizedRect: Codable, Sendable, Equatable {
    public var x: Double
    public var y: Double
    public var width: Double
    public var height: Double

    public init(x: Double, y: Double, width: Double, height: Double) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }

    public static let centeredRedaction = NormalizedRect(x: 0.2, y: 0.35, width: 0.6, height: 0.3)

    public func clamped(minSize: Double = 0.04) -> NormalizedRect {
        let minimum = max(0, min(1, minSize))
        let clampedWidth = max(minimum, min(1, width))
        let clampedHeight = max(minimum, min(1, height))
        let clampedX = max(0, min(1 - clampedWidth, x))
        let clampedY = max(0, min(1 - clampedHeight, y))
        return NormalizedRect(
            x: clampedX,
            y: clampedY,
            width: clampedWidth,
            height: clampedHeight
        )
    }

    public func cgRect(in size: CGSize) -> CGRect {
        let rectWidth = max(0, min(1, width)) * size.width
        let rectHeight = max(0, min(1, height)) * size.height
        let originX = max(0, min(1, x)) * size.width
        let originYFromTop = max(0, min(1, y)) * size.height
        let originY = size.height - originYFromTop - rectHeight
        return CGRect(x: originX, y: originY, width: rectWidth, height: rectHeight)
    }
}

public struct BlurEffectPayload: Codable, Sendable, Equatable {
    public var rect: NormalizedRect {
        didSet {
            follow = nil
            boxTime = nil
        }
    }
    public var radius: Double
    /// Source playhead time when the user last placed or resized this box.
    public private(set) var boxTime: Double?
    public private(set) var follow: BlurFollowTrack?

    public init(follow: BlurFollowTrack, radius: Double = 18, boxTime: Double? = nil) {
        self.boxTime = boxTime
        self.rect = follow.envelope
        self.radius = radius
        self.follow = follow
    }

    fileprivate mutating func includeUnanalyzedTime() {
        guard let track = follow else { return }
        self = BlurEffectPayload(rect: track.strip, radius: radius, boxTime: boxTime)
        follow = track
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        rect = try c.decode(NormalizedRect.self, forKey: .rect)
        radius = try c.decode(Double.self, forKey: .radius)
        boxTime = try? c.decode(Double.self, forKey: .boxTime)
        // A damaged or future track must never discard the legacy mask.
        follow = try? c.decode(BlurFollowTrack.self, forKey: .follow)
    }

    public init(rect: NormalizedRect = .centeredRedaction, radius: Double = 18, boxTime: Double? = nil) {
        self.boxTime = boxTime
        self.rect = rect
        self.radius = radius
    }
}

public struct SpeedEffectPayload: Codable, Sendable, Equatable {
    public static let ratePresets: [Double] = [0.5, 1.25, 1.5, 2.0, 4.0, 8.0]
    public static let rateRange: ClosedRange<Double> = 0.25...8.0

    /// 2 plays twice as fast.
    public var rate: Double
    public var muteAudio: Bool

    public var showLabel: Bool

    public init(rate: Double = 2.0, muteAudio: Bool = false, showLabel: Bool? = nil) {
        self.showLabel = showLabel ?? (rate >= 2)
        self.rate = rate
        self.muteAudio = muteAudio
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        rate = try c.decode(Double.self, forKey: .rate)
        muteAudio = try c.decodeIfPresent(Bool.self, forKey: .muteAudio) ?? false
        showLabel = (try? c.decode(Bool.self, forKey: .showLabel)) ?? false
    }

    private enum CodingKeys: CodingKey { case rate, muteAudio, showLabel }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(rate, forKey: .rate)
        try c.encode(muteAudio, forKey: .muteAudio)
        if showLabel { try c.encode(true, forKey: .showLabel) }
    }

    public var clampedRate: Double {
        min(max(Self.rateRange.lowerBound, rate), Self.rateRange.upperBound)
    }

    public var formattedRate: String {
        String(format: "%g×", clampedRate)
    }
}

public extension Array where Element == RecordingEffectSegment {
    /// Compare membership, not just the number of masks. One may replace another.
    func blurChanges(from previous: TimeInterval, to current: TimeInterval) -> Bool {
        contains { segment in
            guard case .blur(let blur) = segment.payload else { return false }
            if segment.contains(previous) != segment.contains(current) { return true }
            guard segment.contains(current), let track = blur.follow else { return false }
            return track.rect(at: previous, sampleTime: previous) != track.rect(at: current, sampleTime: current)
        }
    }

    var speedSegments: [RecordingEffectSegment] {
        filter { $0.kind == .speed }
            .sorted { ($0.startTime, $0.endTime) < ($1.startTime, $1.endTime) }
    }

    var zoomSegments: [ZoomSegment] {
        compactMap(\.zoomSegment)
            .sorted { lhs, rhs in
                if lhs.startTime == rhs.startTime {
                    lhs.endTime < rhs.endTime
                } else {
                    lhs.startTime < rhs.startTime
                }
            }
    }

    mutating func replaceZoomSegments(with zoomSegments: [ZoomSegment]) {
        removeAll { $0.kind == .zoom }
        append(contentsOf: zoomSegments.map(RecordingEffectSegment.init(zoom:)))
        sort { lhs, rhs in
            if lhs.startTime == rhs.startTime {
                lhs.endTime < rhs.endTime
            } else {
                lhs.startTime < rhs.startTime
            }
        }
    }
}
