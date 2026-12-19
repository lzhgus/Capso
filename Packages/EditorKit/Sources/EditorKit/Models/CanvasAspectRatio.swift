// Packages/EditorKit/Sources/EditorKit/Models/CanvasAspectRatio.swift

import CoreGraphics
import Foundation

/// Target output canvas aspect ratio for composited video preview and export.
public enum CanvasAspectRatio: Codable, Sendable, Equatable, Hashable {
    case auto
    case ratio16x9
    case ratio9x16
    case ratio1x1
    case ratio4x3
    case custom(width: Double, height: Double)

    public static let presets: [CanvasAspectRatio] = [
        .auto,
        .ratio16x9,
        .ratio9x16,
        .ratio1x1,
        .ratio4x3,
    ]

    public var displayName: String {
        switch self {
        case .auto: "Auto"
        case .ratio16x9: "16:9"
        case .ratio9x16: "9:16"
        case .ratio1x1: "1:1"
        case .ratio4x3: "4:3"
        case .custom(let width, let height):
            "\(Int(width.rounded())):\(Int(height.rounded()))"
        }
    }

    /// Width / height ratio, or `nil` for `.auto` (or invalid custom dimensions).
    public var aspectValue: Double? {
        switch self {
        case .auto:
            return nil
        case .ratio16x9:
            return 16.0 / 9.0
        case .ratio9x16:
            return 9.0 / 16.0
        case .ratio1x1:
            return 1.0
        case .ratio4x3:
            return 4.0 / 3.0
        case .custom(let width, let height):
            guard width > 0, height > 0 else { return nil }
            return width / height
        }
    }
}
