import CoreGraphics
import Foundation

/// Single source of truth for persisted annotation tool & style defaults shared
/// across the standalone editor, inline capture editor, and All-in-One overlay.
public enum AnnotationStyleDefaults {
    public enum Key {
        public static let lastTool = "annotationLastTool"
        public static let lastColor = "annotationLastColor"
        public static let filled = "annotationFilled"
        public static let shapeWidth = "annotationShapeWidth"
        public static let blockSize = "annotationBlockSize"
        public static let counterSize = "annotationCounterSize"
        public static let highlighterWidth = "annotationHighlighterWidth"
        public static let textFontSize = "annotationTextFontSize"
        public static let redactionMode = "annotationRedactionMode"
        public static let loupeMagnification = "annotationLoupeMagnification"
        public static let strokePattern = "annotationStrokePattern"
        public static let arrowHead = "annotationArrowHead"
        public static let textFillEnabled = "annotationTextFillEnabled"
        public static let textOutlineEnabled = "annotationTextOutlineEnabled"
        public static let textStrokeEnabled = "annotationTextStrokeEnabled"
        public static let stylePresets = "annotationStylePresets"
    }

    public struct WidthFallbacks: Equatable, Sendable {
        public let shape: Double
        public let block: Double
        public let counter: Double
        public let highlighter: Double
        public let text: Double

        public init(shape: Double, block: Double, counter: Double, highlighter: Double, text: Double) {
            self.shape = shape
            self.block = block
            self.counter = counter
            self.highlighter = highlighter
            self.text = text
        }

        public static let standard = WidthFallbacks(shape: 3, block: 12, counter: 20, highlighter: 20, text: 48)
        public static let allInOne = WidthFallbacks(shape: 4, block: 14, counter: 22, highlighter: 24, text: 36)

        public func value(for tool: AnnotationTool) -> Double {
            switch tool {
            case .pixelate: block
            case .counter: counter
            case .highlighter: highlighter
            case .text: text
            default: shape
            }
        }
    }

    public static func widthKey(for tool: AnnotationTool) -> String {
        switch tool {
        case .pixelate: Key.blockSize
        case .counter: Key.counterSize
        case .highlighter: Key.highlighterWidth
        case .text: Key.textFontSize
        default: Key.shapeWidth
        }
    }

    public static func loadTool(defaults: UserDefaults = .standard) -> AnnotationTool {
        defaults.string(forKey: Key.lastTool).flatMap(AnnotationTool.init(rawValue:)) ?? .arrow
    }

    public static func saveTool(_ tool: AnnotationTool, defaults: UserDefaults = .standard) {
        defaults.set(tool.rawValue, forKey: Key.lastTool)
    }

    public static func loadColor(defaults: UserDefaults = .standard) -> AnnotationColor {
        defaults.string(forKey: Key.lastColor).flatMap(AnnotationColor.init(rawValue:)) ?? .red
    }

    public static func saveColor(_ color: AnnotationColor, defaults: UserDefaults = .standard) {
        defaults.set(color.rawValue, forKey: Key.lastColor)
    }

    public static func loadFilled(defaults: UserDefaults = .standard) -> Bool { defaults.bool(forKey: Key.filled) }
    public static func saveFilled(_ filled: Bool, defaults: UserDefaults = .standard) { defaults.set(filled, forKey: Key.filled) }

    public static func loadWidth(
        for tool: AnnotationTool,
        defaults: UserDefaults = .standard,
        fallbacks: WidthFallbacks = .standard
    ) -> CGFloat {
        let key = widthKey(for: tool)
        return defaults.object(forKey: key) != nil
            ? CGFloat(defaults.double(forKey: key))
            : CGFloat(fallbacks.value(for: tool))
    }

    public static func saveWidth(
        _ width: CGFloat,
        for tool: AnnotationTool,
        defaults: UserDefaults = .standard,
        ignoreSelect: Bool = false
    ) {
        if ignoreSelect && tool == .select { return }
        defaults.set(Double(width), forKey: widthKey(for: tool))
    }

    public static func loadRedactionMode(defaults: UserDefaults = .standard) -> RedactionMode {
        guard defaults.object(forKey: Key.redactionMode) != nil else { return .pixelate }
        return RedactionMode(rawValue: defaults.integer(forKey: Key.redactionMode)) ?? .pixelate
    }

    public static func saveRedactionMode(_ mode: RedactionMode, defaults: UserDefaults = .standard) {
        defaults.set(mode.rawValue, forKey: Key.redactionMode)
    }

    public static func loadLoupeMagnification(defaults: UserDefaults = .standard) -> CGFloat {
        (defaults.object(forKey: Key.loupeMagnification) as? Double).map { CGFloat($0) } ?? LoupeObject.defaultMagnification
    }

    public static func saveLoupeMagnification(_ value: CGFloat, defaults: UserDefaults = .standard) {
        defaults.set(Double(value), forKey: Key.loupeMagnification)
    }

    public static func loadStrokePattern(defaults: UserDefaults = .standard) -> StrokePattern {
        defaults.string(forKey: Key.strokePattern).flatMap(StrokePattern.init(rawValue:)) ?? .solid
    }

    public static func saveStrokePattern(_ pattern: StrokePattern, defaults: UserDefaults = .standard) {
        defaults.set(pattern.rawValue, forKey: Key.strokePattern)
    }

    public static func loadArrowHead(defaults: UserDefaults = .standard) -> ArrowHeadStyle {
        defaults.string(forKey: Key.arrowHead).flatMap(ArrowHeadStyle.init(rawValue:)) ?? .standard
    }

    public static func saveArrowHead(_ style: ArrowHeadStyle, defaults: UserDefaults = .standard) {
        defaults.set(style.rawValue, forKey: Key.arrowHead)
    }

    public static func loadTextFillEnabled(defaults: UserDefaults = .standard) -> Bool { defaults.bool(forKey: Key.textFillEnabled) }
    public static func saveTextFillEnabled(_ enabled: Bool, defaults: UserDefaults = .standard) { defaults.set(enabled, forKey: Key.textFillEnabled) }

    public static func loadTextOutlineEnabled(defaults: UserDefaults = .standard) -> Bool { defaults.bool(forKey: Key.textOutlineEnabled) }
    public static func saveTextOutlineEnabled(_ enabled: Bool, defaults: UserDefaults = .standard) { defaults.set(enabled, forKey: Key.textOutlineEnabled) }

    public static func loadTextStrokeEnabled(defaults: UserDefaults = .standard) -> Bool {
        defaults.object(forKey: Key.textStrokeEnabled) as? Bool ?? true
    }

    public static func saveTextStrokeEnabled(_ enabled: Bool, defaults: UserDefaults = .standard) {
        defaults.set(enabled, forKey: Key.textStrokeEnabled)
    }

    public static func loadPresetsData(defaults: UserDefaults = .standard) -> Data {
        defaults.data(forKey: Key.stylePresets) ?? Data()
    }

    public static func savePresetsData(_ data: Data, defaults: UserDefaults = .standard) {
        defaults.set(data, forKey: Key.stylePresets)
    }

    /// Persists only the non-width style attributes that changed between `old` and `new`.
    public static func saveStyleChanges(
        from old: AnnotationStyleState,
        to new: AnnotationStyleState,
        defaults: UserDefaults = .standard
    ) {
        if new.color != old.color { saveColor(new.color, defaults: defaults) }
        if new.filled != old.filled { saveFilled(new.filled, defaults: defaults) }
        if new.strokePattern != old.strokePattern { saveStrokePattern(new.strokePattern, defaults: defaults) }
        if new.arrowHead != old.arrowHead { saveArrowHead(new.arrowHead, defaults: defaults) }
        if new.redactionMode != old.redactionMode { saveRedactionMode(new.redactionMode, defaults: defaults) }
        if new.loupeMagnification != old.loupeMagnification { saveLoupeMagnification(new.loupeMagnification, defaults: defaults) }
        if new.textFillEnabled != old.textFillEnabled { saveTextFillEnabled(new.textFillEnabled, defaults: defaults) }
        if new.textOutlineEnabled != old.textOutlineEnabled { saveTextOutlineEnabled(new.textOutlineEnabled, defaults: defaults) }
        if new.textStrokeEnabled != old.textStrokeEnabled { saveTextStrokeEnabled(new.textStrokeEnabled, defaults: defaults) }
    }
}

/// Shared value-type annotation style state and object styling helpers.
public struct AnnotationStyleState: Equatable, Sendable {
    public var color: AnnotationColor
    public var filled: Bool
    public var lineWidth: CGFloat
    public var textFontSize: CGFloat
    public var strokePattern: StrokePattern
    public var arrowHead: ArrowHeadStyle
    public var redactionMode: RedactionMode
    public var loupeMagnification: CGFloat
    public var textFillEnabled: Bool
    public var textOutlineEnabled: Bool
    public var textStrokeEnabled: Bool

    public init(
        color: AnnotationColor = .red,
        filled: Bool = false,
        lineWidth: CGFloat = 3,
        textFontSize: CGFloat = 48,
        strokePattern: StrokePattern = .solid,
        arrowHead: ArrowHeadStyle = .standard,
        redactionMode: RedactionMode = .pixelate,
        loupeMagnification: CGFloat = LoupeObject.defaultMagnification,
        textFillEnabled: Bool = false,
        textOutlineEnabled: Bool = false,
        textStrokeEnabled: Bool = true
    ) {
        self.color = color
        self.filled = filled
        self.lineWidth = lineWidth
        self.textFontSize = textFontSize
        self.strokePattern = strokePattern
        self.arrowHead = arrowHead
        self.redactionMode = redactionMode
        self.loupeMagnification = loupeMagnification
        self.textFillEnabled = textFillEnabled
        self.textOutlineEnabled = textOutlineEnabled
        self.textStrokeEnabled = textStrokeEnabled
    }

    public static func load(
        for tool: AnnotationTool,
        defaults: UserDefaults = .standard,
        widthFallbacks: AnnotationStyleDefaults.WidthFallbacks = .standard
    ) -> AnnotationStyleState {
        AnnotationStyleState(
            color: AnnotationStyleDefaults.loadColor(defaults: defaults),
            filled: AnnotationStyleDefaults.loadFilled(defaults: defaults),
            lineWidth: AnnotationStyleDefaults.loadWidth(for: tool, defaults: defaults, fallbacks: widthFallbacks),
            textFontSize: AnnotationStyleDefaults.loadWidth(for: .text, defaults: defaults, fallbacks: widthFallbacks),
            strokePattern: AnnotationStyleDefaults.loadStrokePattern(defaults: defaults),
            arrowHead: AnnotationStyleDefaults.loadArrowHead(defaults: defaults),
            redactionMode: AnnotationStyleDefaults.loadRedactionMode(defaults: defaults),
            loupeMagnification: AnnotationStyleDefaults.loadLoupeMagnification(defaults: defaults),
            textFillEnabled: AnnotationStyleDefaults.loadTextFillEnabled(defaults: defaults),
            textOutlineEnabled: AnnotationStyleDefaults.loadTextOutlineEnabled(defaults: defaults),
            textStrokeEnabled: AnnotationStyleDefaults.loadTextStrokeEnabled(defaults: defaults)
        )
    }

    public var textFillColor: AnnotationColor? { textFillEnabled ? .black : nil }
    public var textOutlineColor: AnnotationColor? { textOutlineEnabled ? .white : nil }
    public var textGlyphStrokeColor: AnnotationColor? { textStrokeEnabled ? .white : nil }

    public func strokeStyle(for tool: AnnotationTool) -> StrokeStyle {
        StrokeStyle(
            color: color,
            lineWidth: lineWidth,
            opacity: tool == .highlighter ? 0.35 : 1.0,
            filled: filled,
            pattern: strokePattern,
            arrowHead: arrowHead
        )
    }

    public func apply(
        to object: any AnnotationObject,
        for tool: AnnotationTool,
        applyTextFontSize: Bool = false
    ) {
        let style = strokeStyle(for: tool)
        if let pixelate = object as? PixelateObject {
            pixelate.blockSize = lineWidth
            pixelate.mode = redactionMode
            pixelate.style = style
        } else if let counter = object as? CounterObject {
            counter.radius = lineWidth
            counter.style = StrokeStyle(color: color, lineWidth: lineWidth, filled: filled)
        } else if let text = object as? TextObject {
            if applyTextFontSize { text.fontSize = textFontSize }
            text.fillColor = textFillColor
            text.outlineColor = textOutlineColor
            text.glyphStrokeColor = textGlyphStrokeColor
            text.style = style
        } else {
            object.style = style
        }
    }

    public mutating func sync(from object: any AnnotationObject) {
        color = object.style.color
        filled = object.style.filled
        strokePattern = object.style.pattern
        arrowHead = object.style.arrowHead

        if let pixelate = object as? PixelateObject {
            redactionMode = pixelate.mode
            lineWidth = pixelate.blockSize
        } else if let counter = object as? CounterObject {
            lineWidth = counter.radius
        } else if let text = object as? TextObject {
            textFontSize = text.fontSize
            textFillEnabled = text.fillColor != nil
            textOutlineEnabled = text.outlineColor != nil
            textStrokeEnabled = text.glyphStrokeColor != nil
        } else {
            lineWidth = object.style.lineWidth
        }
    }

    public static func tool(for object: any AnnotationObject) -> AnnotationTool {
        switch object {
        case is RectangleObject: .rectangle
        case is EllipseObject: .ellipse
        case is ArrowObject: .arrow
        case is LineObject: .line
        case is TextObject: .text
        case is PixelateObject: .pixelate
        case is CounterObject: .counter
        case is SpotlightObject: .spotlight
        case is LoupeObject: .loupe
        case let freehand as FreehandObject:
            freehand.style.opacity < 0.9 ? .highlighter : .freehand
        default:
            .rectangle
        }
    }
}
