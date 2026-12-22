// Packages/AnnotationKit/Sources/AnnotationKit/AnnotationObject.swift
import Foundation
import CoreGraphics
import AppKit

public enum AnnotationTool: String, CaseIterable, Sendable {
    case select, arrow, line, rectangle, ellipse, text, freehand, pixelate, counter, highlighter, spotlight, loupe
}

public enum RedactionMode: Int, Codable, CaseIterable, Sendable {
    case pixelate
    case blur
    case solid

    public var label: String {
        switch self {
        case .pixelate: "Pixelate"
        case .blur: "Blur"
        case .solid: "Solid"
        }
    }
}

public struct ObjectID: Hashable, Sendable {
    public let value: UUID
    public init() { self.value = UUID() }
}

public enum StrokePattern: String, Codable, CaseIterable, Sendable {
    case solid
    case dashed
    case dotted

    public func apply(to context: CGContext, lineWidth: CGFloat) {
        switch self {
        case .solid:
            context.setLineDash(phase: 0, lengths: [])
        case .dashed:
            context.setLineDash(phase: 0, lengths: [lineWidth * 3, lineWidth * 2])
        case .dotted:
            context.setLineDash(phase: 0, lengths: [0, max(lineWidth * 2, 6)])
        }
    }
}

public enum ArrowHeadStyle: String, Codable, CaseIterable, Sendable {
    /// Open "V" head.
    case standard
    /// Solid triangle head.
    case filled
    /// Solid heads at both ends.
    case double
    /// Shaft widens from tail to a solid head.
    case tapered
}

public struct StrokeStyle: Sendable, Equatable {
    public var color: AnnotationColor
    public var lineWidth: CGFloat
    public var opacity: CGFloat
    public var filled: Bool
    public var pattern: StrokePattern
    /// Only arrows use this.
    public var arrowHead: ArrowHeadStyle

    public init(
        color: AnnotationColor = .red,
        lineWidth: CGFloat = 3,
        opacity: CGFloat = 1,
        filled: Bool = false,
        pattern: StrokePattern = .solid,
        arrowHead: ArrowHeadStyle = .standard
    ) {
        self.color = color
        self.lineWidth = lineWidth
        self.opacity = opacity
        self.filled = filled
        self.pattern = pattern
        self.arrowHead = arrowHead
    }
}

public struct AnnotationColor: RawRepresentable, Codable, CaseIterable, Hashable, Sendable {
    public let rawValue: String

    public init?(rawValue: String) {
        let trimmed = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let lowercase = trimmed.lowercased()
        if Self.presetColors.keys.contains(lowercase) {
            self.rawValue = lowercase
            return
        }

        let hex = trimmed.hasPrefix("#") ? String(trimmed.dropFirst()) : trimmed
        guard hex.count == 6, UInt32(hex, radix: 16) != nil else { return nil }
        self.rawValue = "#\(hex.uppercased())"
    }

    public init(nsColor: NSColor) {
        guard let rgb = nsColor.usingColorSpace(.deviceRGB) else {
            self.rawValue = Self.black.rawValue
            return
        }

        self.rawValue = String(
            format: "#%02X%02X%02X",
            Int(round(rgb.redComponent * 255)),
            Int(round(rgb.greenComponent * 255)),
            Int(round(rgb.blueComponent * 255))
        )
    }

    public static let red = AnnotationColor(rawValue: "red")!
    public static let orange = AnnotationColor(rawValue: "orange")!
    public static let yellow = AnnotationColor(rawValue: "yellow")!
    public static let green = AnnotationColor(rawValue: "green")!
    public static let blue = AnnotationColor(rawValue: "blue")!
    public static let purple = AnnotationColor(rawValue: "purple")!
    public static let white = AnnotationColor(rawValue: "white")!
    public static let black = AnnotationColor(rawValue: "black")!

    public static let allCases: [AnnotationColor] = [
        .red, .orange, .yellow, .green, .blue, .purple, .white, .black,
    ]

    public var cgColor: CGColor {
        switch rawValue {
        case "red": return Self.presetRed
        case "orange": return Self.presetOrange
        case "yellow": return Self.presetYellow
        case "green": return Self.presetGreen
        case "blue": return Self.presetBlue
        case "purple": return Self.presetPurple
        case "white": return Self.presetWhite
        case "black": return Self.presetBlack
        default: break
        }

        guard let value = Self.parseHexRGB(rawValue) else {
            return Self.presetBlack
        }

        return CGColor(
            red: CGFloat((value >> 16) & 0xFF) / 255,
            green: CGFloat((value >> 8) & 0xFF) / 255,
            blue: CGFloat(value & 0xFF) / 255,
            alpha: 1
        )
    }

    public var hexRGB: String {
        if rawValue.hasPrefix("#") {
            return rawValue
        }

        guard let components = cgColor.components, components.count >= 3 else { return "#000000" }
        return String(
            format: "#%02X%02X%02X",
            Int(round(components[0] * 255)),
            Int(round(components[1] * 255)),
            Int(round(components[2] * 255))
        )
    }

    public var nsColor: NSColor {
        switch rawValue {
        case "red": return Self.presetNSRed
        case "orange": return Self.presetNSOrange
        case "yellow": return Self.presetNSYellow
        case "green": return Self.presetNSGreen
        case "blue": return Self.presetNSBlue
        case "purple": return Self.presetNSPurple
        case "white": return Self.presetNSWhite
        case "black": return Self.presetNSBlack
        default: return NSColor(cgColor: cgColor)!
        }
    }

    public var displayName: String {
        rawValue.hasPrefix("#") ? rawValue : rawValue.capitalized
    }

    @inline(__always)
    private static func parseHexRGB(_ raw: String) -> UInt32? {
        let utf8 = raw.utf8
        guard utf8.count == 7, utf8.first == 0x23 /* '#' */ else { return nil }
        var acc: UInt32 = 0
        var idx = utf8.index(after: utf8.startIndex)
        while idx < utf8.endIndex {
            let byte = utf8[idx]
            let nibble: UInt32
            if byte >= 0x30 && byte <= 0x39 {
                nibble = UInt32(byte - 0x30)
            } else if byte >= 0x41 && byte <= 0x46 {
                nibble = UInt32(byte - 0x41 + 10)
            } else if byte >= 0x61 && byte <= 0x66 {
                nibble = UInt32(byte - 0x61 + 10)
            } else {
                return nil
            }
            acc = (acc << 4) | nibble
            idx = utf8.index(after: idx)
        }
        return acc
    }

    private static let presetRed = CGColor(red: 1, green: 0.23, blue: 0.19, alpha: 1)
    private static let presetOrange = CGColor(red: 1, green: 0.58, blue: 0, alpha: 1)
    private static let presetYellow = CGColor(red: 1, green: 0.8, blue: 0, alpha: 1)
    private static let presetGreen = CGColor(red: 0.2, green: 0.78, blue: 0.35, alpha: 1)
    private static let presetBlue = CGColor(red: 0, green: 0.48, blue: 1, alpha: 1)
    private static let presetPurple = CGColor(red: 0.69, green: 0.32, blue: 0.87, alpha: 1)
    private static let presetWhite = CGColor(red: 1, green: 1, blue: 1, alpha: 1)
    private static let presetBlack = CGColor(red: 0, green: 0, blue: 0, alpha: 1)

    private static let presetNSRed = NSColor(cgColor: presetRed)!
    private static let presetNSOrange = NSColor(cgColor: presetOrange)!
    private static let presetNSYellow = NSColor(cgColor: presetYellow)!
    private static let presetNSGreen = NSColor(cgColor: presetGreen)!
    private static let presetNSBlue = NSColor(cgColor: presetBlue)!
    private static let presetNSPurple = NSColor(cgColor: presetPurple)!
    private static let presetNSWhite = NSColor(cgColor: presetWhite)!
    private static let presetNSBlack = NSColor(cgColor: presetBlack)!

    private static let presetColors: [String: CGColor] = [
        "red": presetRed,
        "orange": presetOrange,
        "yellow": presetYellow,
        "green": presetGreen,
        "blue": presetBlue,
        "purple": presetPurple,
        "white": presetWhite,
        "black": presetBlack,
    ]
}

public protocol AnnotationObject: AnyObject, Sendable {
    var id: ObjectID { get }
    var style: StrokeStyle { get set }
    var bounds: CGRect { get }
    func hitTest(point: CGPoint, threshold: CGFloat) -> Bool
    func render(in context: CGContext)
    func move(by delta: CGSize)
    func copy() -> any AnnotationObject
    /// Creates a snapshot copy intended for background export/drag rendering.
    /// Unlike `copy()` (which stays bitmap-free so undo stacks stay small),
    /// conforming objects may carry forward verified exact render caches.
    func copyForRendering() -> any AnnotationObject
}

public extension AnnotationObject {
    func copyForRendering() -> any AnnotationObject {
        copy()
    }
}
