// Packages/EditorKit/Sources/EditorKit/ScenePreset.swift

import Foundation

/// A curated or user-defined visual preset bundling background canvas styling,
/// decorative device/window chrome, and output canvas aspect ratio.
public struct ScenePreset: Codable, Sendable, Identifiable, Equatable, Hashable {
    public var id: String
    public var name: String
    public var subtitle: String
    public var backgroundStyle: BackgroundStyle
    public var deviceFrame: DeviceFrameStyle
    public var aspectRatio: CanvasAspectRatio
    public var isBuiltIn: Bool

    public init(
        id: String = UUID().uuidString,
        name: String,
        subtitle: String = "",
        backgroundStyle: BackgroundStyle,
        deviceFrame: DeviceFrameStyle = .none,
        aspectRatio: CanvasAspectRatio = .auto,
        isBuiltIn: Bool = false
    ) {
        self.id = id
        self.name = name
        self.subtitle = subtitle
        self.backgroundStyle = backgroundStyle
        self.deviceFrame = deviceFrame
        self.aspectRatio = aspectRatio
        self.isBuiltIn = isBuiltIn
    }

    // MARK: - Codable

    private enum CodingKeys: String, CodingKey {
        case id
        case name
        case subtitle
        case backgroundStyle
        case deviceFrame
        case aspectRatio
        case isBuiltIn
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        name = try container.decode(String.self, forKey: .name)
        subtitle = try container.decodeIfPresent(String.self, forKey: .subtitle) ?? ""
        backgroundStyle = try container.decode(BackgroundStyle.self, forKey: .backgroundStyle)
        deviceFrame = try container.decodeIfPresent(DeviceFrameStyle.self, forKey: .deviceFrame) ?? .none
        aspectRatio = try container.decodeIfPresent(CanvasAspectRatio.self, forKey: .aspectRatio) ?? .auto
        isBuiltIn = try container.decodeIfPresent(Bool.self, forKey: .isBuiltIn) ?? false
    }

    // MARK: - Project Helpers

    /// Applies this preset's visual configuration to a recording project.
    public func apply(to project: inout RecordingProject) {
        project.backgroundStyle = backgroundStyle
        project.deviceFrame = deviceFrame
        project.aspectRatio = aspectRatio
    }

    /// Returns `true` when the project's visual settings match this preset.
    public func matches(_ project: RecordingProject) -> Bool {
        project.backgroundStyle == backgroundStyle &&
            project.deviceFrame == deviceFrame &&
            project.aspectRatio == aspectRatio
    }

    // MARK: - Custom Preset Serialization Helpers

    /// Encodes an array of custom user presets into JSON `Data` blobs (matching `AppSettings.customScenePresets`).
    public static func encodeCustomPresets(_ presets: [ScenePreset]) -> [Data] {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return presets.compactMap { try? encoder.encode($0) }
    }

    /// Decodes persisted JSON `Data` blobs into custom user presets, skipping malformed entries.
    public static func decodeCustomPresets(_ data: [Data]) -> [ScenePreset] {
        let decoder = JSONDecoder()
        return data.compactMap { try? decoder.decode(ScenePreset.self, from: $0) }
    }

    // MARK: - Curated Built-in Presets

    /// Minimal warm off-white card with gentle shadow and natural auto aspect ratio.
    public static let cleanCard = ScenePreset(
        id: "builtin.clean-card",
        name: "Clean Card",
        subtitle: "Warm off-white canvas with soft card shadow",
        backgroundStyle: BackgroundStyle(
            enabled: true,
            colorType: .solid,
            solidColor: .mist,
            gradientFrom: .mist,
            gradientTo: .sand,
            gradientAngle: 135,
            padding: 48,
            cornerRadius: 20,
            shadowEnabled: true,
            shadowRadius: 22,
            shadowOpacity: 0.28
        ),
        deviceFrame: .none,
        aspectRatio: .auto,
        isBuiltIn: true
    )

    /// High-contrast warm dark studio backdrop with dark bezel framing in 16:9.
    public static let studioDark = ScenePreset(
        id: "builtin.studio-dark",
        name: "Studio Dark",
        subtitle: "Deep charcoal gradient with dark hardware bezel",
        backgroundStyle: BackgroundStyle(
            enabled: true,
            colorType: .gradient,
            solidColor: .ink,
            gradientFrom: .stone,
            gradientTo: .ink,
            gradientAngle: 135,
            padding: 52,
            cornerRadius: 18,
            shadowEnabled: true,
            shadowRadius: 26,
            shadowOpacity: 0.62
        ),
        deviceFrame: .bezelDark,
        aspectRatio: .ratio16x9,
        isBuiltIn: true
    )

    /// Dynamic blurred and saturation-boosted backdrop derived from the active video frame.
    public static let liquidGlass = ScenePreset(
        id: "builtin.liquid-glass",
        name: "Liquid Glass",
        subtitle: "Adaptive blurred video glass backdrop",
        backgroundStyle: BackgroundStyle(
            enabled: true,
            colorType: .liquidGlass,
            solidColor: .stone,
            gradientFrom: .dusk,
            gradientTo: .ink,
            gradientAngle: 135,
            padding: 52,
            cornerRadius: 24,
            shadowEnabled: true,
            shadowRadius: 24,
            shadowOpacity: 0.48
        ),
        deviceFrame: .none,
        aspectRatio: .auto,
        isBuiltIn: true
    )

    /// Vertical 9:16 social video framing with muted dusk gradient and rounded card depth.
    public static let verticalSocial = ScenePreset(
        id: "builtin.vertical-social",
        name: "Vertical Social",
        subtitle: "9:16 portrait canvas ready for Reels & Shorts",
        backgroundStyle: BackgroundStyle(
            enabled: true,
            colorType: .gradient,
            solidColor: .dusk,
            gradientFrom: .dusk,
            gradientTo: .ink,
            gradientAngle: 150,
            padding: 36,
            cornerRadius: 22,
            shadowEnabled: true,
            shadowRadius: 20,
            shadowOpacity: 0.52
        ),
        deviceFrame: .bezelDark,
        aspectRatio: .ratio9x16,
        isBuiltIn: true
    )

    /// Product demo framing with minimal browser chrome on a warm sand gradient in 16:9.
    public static let browserShowcase = ScenePreset(
        id: "builtin.browser-showcase",
        name: "Browser Showcase",
        subtitle: "Minimal browser chrome on warm studio gradient",
        backgroundStyle: BackgroundStyle(
            enabled: true,
            colorType: .gradient,
            solidColor: .sand,
            gradientFrom: .mist,
            gradientTo: .sand,
            gradientAngle: 135,
            padding: 54,
            cornerRadius: 14,
            shadowEnabled: true,
            shadowRadius: 24,
            shadowOpacity: 0.34
        ),
        deviceFrame: DeviceFrameStyle(
            kind: .minimalBrowser,
            appearance: .light,
            urlText: "capso.app"
        ),
        aspectRatio: .ratio16x9,
        isBuiltIn: true
    )

    /// The five curated built-in scene presets in display order.
    public static let builtInPresets: [ScenePreset] = [
        .cleanCard,
        .studioDark,
        .liquidGlass,
        .verticalSocial,
        .browserShowcase,
    ]
}
