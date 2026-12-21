import AppKit
import AnnotationKit

/// A saved combination of tool and style the user can switch back to in one click.
struct AnnotationStylePreset: Codable, Hashable, Identifiable {
    var id = UUID()
    var tool: String
    var color: AnnotationColor
    var lineWidth: Double
    var filled: Bool
    var pattern: StrokePattern
    var arrowHead: ArrowHeadStyle
    var textFill: Bool
    var textOutline: Bool
    var textStroke: Bool

    var annotationTool: AnnotationTool { AnnotationTool(rawValue: tool) ?? .arrow }

    var title: String {
        "\(annotationTool.localizedToolName) · \(Int(lineWidth.rounded())) pt"
    }

    @MainActor
    private static var swatchCache: [AnnotationColor: NSImage] = [:]
    private static let maxSwatchCacheEntries = 64

    @MainActor
    var swatch: NSImage {
        Self.cachedSwatch(for: color)
    }

    @MainActor
    private static func cachedSwatch(for color: AnnotationColor) -> NSImage {
        if let cached = swatchCache[color] {
            return cached
        }
        let image = NSImage(size: NSSize(width: 12, height: 12), flipped: false) { rect in
            NSColor(cgColor: color.cgColor)?.setFill()
            NSBezierPath(ovalIn: rect.insetBy(dx: 0.5, dy: 0.5)).fill()
            NSColor.black.withAlphaComponent(0.25).setStroke()
            NSBezierPath(ovalIn: rect.insetBy(dx: 0.5, dy: 0.5)).stroke()
            return true
        }
        if swatchCache.count >= maxSwatchCacheEntries {
            swatchCache.removeAll(keepingCapacity: true)
        }
        swatchCache[color] = image
        return image
    }

    static func decodeList(_ data: Data) -> [AnnotationStylePreset] {
        (try? JSONDecoder().decode([AnnotationStylePreset].self, from: data)) ?? []
    }

    static func encodeList(_ presets: [AnnotationStylePreset]) -> Data {
        (try? JSONEncoder().encode(presets)) ?? Data()
    }
}
