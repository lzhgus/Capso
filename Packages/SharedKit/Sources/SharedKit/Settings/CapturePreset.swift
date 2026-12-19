import CoreGraphics
import Foundation

/// A capture size constraint: freeform, locked aspect ratio, or fixed dimensions in screen points.
public enum CapturePreset: Codable, Hashable, Sendable {
    case freeform
    case aspectRatio(width: Int, height: Int, name: String?)
    case fixedSize(width: Int, height: Int, name: String?)
}

extension CapturePreset {
    /// A custom preset may have the same dimensions and name as a built-in.
    public struct Choice: Hashable, Identifiable, Sendable {
        public let preset: CapturePreset
        let customIndex: Int?

        public var id: Self { self }
        public var isBuiltIn: Bool { customIndex == nil }
        public static let freeform = Self(preset: .freeform, customIndex: nil)
    }
}

// MARK: - Identifiable

extension CapturePreset: Identifiable {
    public var id: String {
        switch self {
        case .freeform:
            return "freeform"
        case .aspectRatio(let w, let h, _):
            return "ratio-\(w)-\(h)"
        case .fixedSize(let w, let h, _):
            return "fixed-\(w)-\(h)"
        }
    }
}

// MARK: - Display

extension CapturePreset {
    /// Human-readable label for menus and badges.
    public var displayName: String {
        switch self {
        case .freeform:
            return "Freeform"
        case .aspectRatio(let w, let h, let name):
            let ratio = "\(w):\(h)"
            if let name { return "\(ratio) (\(name))" }
            return ratio
        case .fixedSize(let w, let h, let name):
            let size = "\(w) × \(h)"
            if let name { return "\(size) (\(name))" }
            return size
        }
    }

    /// Short badge text shown next to the dimension label during capture.
    public var badgeText: String? {
        switch self {
        case .freeform:
            return nil
        case .aspectRatio(let w, let h, _):
            return "\(w):\(h)"
        case .fixedSize:
            return "Fixed"
        }
    }

    /// True when the preset defines the selection size without a drag.
    public var isFixedSize: Bool {
        if case .fixedSize = self { return true }
        return false
    }

    /// The aspect ratio as a CGFloat (width / height), or nil for freeform.
    public var ratio: CGFloat? {
        switch self {
        case .freeform:
            return nil
        case .aspectRatio(let w, let h, _):
            return CGFloat(w) / CGFloat(h)
        case .fixedSize(let w, let h, _):
            return CGFloat(w) / CGFloat(h)
        }
    }

    /// The selection size in screen points, before applying the display scale.
    public var fixedPointSize: (width: Int, height: Int)? {
        if case .fixedSize(let w, let h, _) = self {
            return (w, h)
        }
        return nil
    }

    @available(*, deprecated, renamed: "fixedPointSize")
    public var fixedPixelSize: (width: Int, height: Int)? { fixedPointSize }
}

// MARK: - Built-in Presets

extension CapturePreset {
    public static let builtinAspectRatios: [CapturePreset] = [
        .freeform,
        .aspectRatio(width: 1, height: 1, name: "Square"),
        .aspectRatio(width: 4, height: 3, name: nil),
        .aspectRatio(width: 16, height: 9, name: nil),
        .aspectRatio(width: 3, height: 2, name: nil),
    ]

    public static let builtinFixedSizes: [CapturePreset] = [
        .fixedSize(width: 512, height: 512, name: nil),
        .fixedSize(width: 1280, height: 720, name: "720p"),
        .fixedSize(width: 1920, height: 1080, name: "1080p"),
    ]

    public static let allBuiltins: [CapturePreset] = builtinAspectRatios + builtinFixedSizes
}
