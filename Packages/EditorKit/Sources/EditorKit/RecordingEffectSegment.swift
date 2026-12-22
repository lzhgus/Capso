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
    case spotlight
    case motion3d
    case sticker
    case htmlOverlay
    case speed

    public var displayName: String {
        switch self {
        case .zoom: "Zoom"
        case .blur: "Blur"
        case .spotlight: "Spotlight"
        case .motion3d: "3D Motion"
        case .sticker: "Sticker"
        case .htmlOverlay: "HTML Motion"
        case .speed: "Speed"
        }
    }
}

public enum RecordingEffectPayload: Codable, Sendable, Equatable {
    case zoom(ZoomEffectPayload)
    case blur(BlurEffectPayload)
    case spotlight(SpotlightEffectPayload)
    case motion3d(Motion3DEffectPayload)
    case sticker(StickerEffectPayload)
    case htmlOverlay(HTMLOverlayPayload)
    case speed(SpeedEffectPayload)

    public var kind: RecordingEffectKind {
        switch self {
        case .zoom: .zoom
        case .blur: .blur
        case .spotlight: .spotlight
        case .motion3d: .motion3d
        case .sticker: .sticker
        case .htmlOverlay: .htmlOverlay
        case .speed: .speed
        }
    }

    /// Normalized region rectangle for region-based effects (`blur`, `spotlight`, `sticker`,
    /// `htmlOverlay`), or `nil` for non-region effects (`zoom`, `motion3d`, `speed`).
    public var regionRect: NormalizedRect? {
        get {
            switch self {
            case .blur(let payload): payload.rect
            case .spotlight(let payload): payload.rect
            case .sticker(let payload): payload.rect
            case .htmlOverlay(let payload): payload.rect
            case .zoom, .motion3d, .speed: nil
            }
        }
        set {
            guard let rect = newValue else { return }
            switch self {
            case .blur(var payload):
                payload.rect = rect
                self = .blur(payload)
            case .spotlight(var payload):
                payload.rect = rect
                self = .spotlight(payload)
            case .sticker(var payload):
                payload.rect = rect
                self = .sticker(payload)
            case .htmlOverlay(var payload):
                payload.rect = rect
                self = .htmlOverlay(payload)
            case .zoom, .motion3d, .speed:
                break
            }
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
        case .spotlight:
            self = .spotlight(try container.decode(SpotlightEffectPayload.self, forKey: .payload))
        case .motion3d:
            self = .motion3d(try container.decode(Motion3DEffectPayload.self, forKey: .payload))
        case .sticker:
            self = .sticker(try container.decode(StickerEffectPayload.self, forKey: .payload))
        case .htmlOverlay:
            self = .htmlOverlay(try container.decode(HTMLOverlayPayload.self, forKey: .payload))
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
        case .spotlight(let payload):
            try container.encode(payload, forKey: .payload)
        case .motion3d(let payload):
            try container.encode(payload, forKey: .payload)
        case .sticker(let payload):
            try container.encode(payload, forKey: .payload)
        case .htmlOverlay(let payload):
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
    public static let fullFrame = NormalizedRect(x: 0.0, y: 0.0, width: 1.0, height: 1.0)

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
    public var rect: NormalizedRect
    public var radius: Double

    public init(rect: NormalizedRect = .centeredRedaction, radius: Double = 18) {
        self.rect = rect
        self.radius = radius
    }
}

public struct SpotlightEffectPayload: Codable, Sendable, Equatable {
    public var rect: NormalizedRect
    public var dimOpacity: Double
    public var cornerRadius: Double
    public var feather: Double

    public init(
        rect: NormalizedRect = .centeredRedaction,
        dimOpacity: Double = 0.65,
        cornerRadius: Double = 16,
        feather: Double = 12
    ) {
        self.rect = rect
        self.dimOpacity = dimOpacity
        self.cornerRadius = cornerRadius
        self.feather = feather
    }
}

public struct Motion3DEffectPayload: Codable, Sendable, Equatable {
    public var tiltX: Double
    public var tiltY: Double
    public var pushScale: Double
    public var easeIn: TimeInterval
    public var easeOut: TimeInterval

    public init(
        tiltX: Double = 0,
        tiltY: Double = 8,
        pushScale: Double = 1.05,
        easeIn: TimeInterval = 0.35,
        easeOut: TimeInterval = 0.35
    ) {
        self.tiltX = tiltX
        self.tiltY = tiltY
        self.pushScale = pushScale
        self.easeIn = easeIn
        self.easeOut = easeOut
    }
}

public struct StickerEffectPayload: Codable, Sendable, Equatable {
    public var assetIdentifier: String
    public var customImagePath: String?
    public var rect: NormalizedRect
    public var opacity: Double
    public var fadeDuration: TimeInterval

    public init(
        assetIdentifier: String = "",
        customImagePath: String? = nil,
        rect: NormalizedRect = NormalizedRect(x: 0.72, y: 0.08, width: 0.2, height: 0.2),
        opacity: Double = 1.0,
        fadeDuration: TimeInterval = 0.2
    ) {
        self.assetIdentifier = assetIdentifier
        self.customImagePath = customImagePath
        self.rect = rect
        self.opacity = opacity
        self.fadeDuration = fadeDuration
    }
}

public struct SpeedEffectPayload: Codable, Sendable, Equatable {
    public static let ratePresets: [Double] = [0.5, 1.25, 1.5, 2.0, 4.0]
    public static let rateRange: ClosedRange<Double> = 0.25...8.0

    /// 2 plays twice as fast.
    public var rate: Double
    public var muteAudio: Bool

    public init(rate: Double = 2.0, muteAudio: Bool = false) {
        self.rate = rate
        self.muteAudio = muteAudio
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        rate = try c.decode(Double.self, forKey: .rate)
        muteAudio = try c.decodeIfPresent(Bool.self, forKey: .muteAudio) ?? false
    }

    public var clampedRate: Double {
        min(max(Self.rateRange.lowerBound, rate), Self.rateRange.upperBound)
    }

    public var formattedRate: String {
        String(format: "%g×", clampedRate)
    }
}
public extension Array where Element == RecordingEffectSegment {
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
