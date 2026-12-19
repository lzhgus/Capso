// Packages/EditorKit/Sources/EditorKit/Models/DeviceFrameStyle.swift

import Foundation

/// Color scheme for decorative device/window frames.
public enum DeviceFrameAppearance: String, Codable, Sendable, CaseIterable, Equatable, Hashable {
    case dark
    case light
}

/// Decorative chrome rendered around the video frame in preview and export.
public enum DeviceFrameKind: String, Codable, Sendable, CaseIterable, Equatable, Hashable {
    case none
    case macOSWindow
    case minimalBrowser
    case bezel

    public var displayName: String {
        switch self {
        case .none: "None"
        case .macOSWindow: "macOS Window"
        case .minimalBrowser: "Minimal Browser"
        case .bezel: "Bezel"
        }
    }
}

/// Configuration for vector-rendered device or window frames around the video content.
public struct DeviceFrameStyle: Codable, Sendable, Equatable, Hashable {
    public var kind: DeviceFrameKind
    public var appearance: DeviceFrameAppearance
    public var title: String
    public var urlText: String

    public init(
        kind: DeviceFrameKind = .none,
        appearance: DeviceFrameAppearance = .dark,
        title: String = "",
        urlText: String = ""
    ) {
        self.kind = kind
        self.appearance = appearance
        self.title = title
        self.urlText = urlText
    }

    public static let none = DeviceFrameStyle(kind: .none)
}
