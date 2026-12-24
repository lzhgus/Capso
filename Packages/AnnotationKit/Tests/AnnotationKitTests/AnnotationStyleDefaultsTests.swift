import CoreGraphics
import Foundation
import Testing
@testable import AnnotationKit

@Suite("AnnotationStyleDefaults")
struct AnnotationStyleDefaultsTests {
    private func makeDefaults() -> (UserDefaults, String) {
        let suite = "AnnotationStyleDefaultsTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        return (defaults, suite)
    }

    @Test("Fallback defaults match standard and allInOne profiles when unset")
    func unsetFallbacks() {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        #expect(AnnotationStyleDefaults.loadTool(defaults: defaults) == .arrow)
        #expect(AnnotationStyleDefaults.loadColor(defaults: defaults) == .red)
        #expect(AnnotationStyleDefaults.loadFilled(defaults: defaults) == false)
        #expect(AnnotationStyleDefaults.loadRedactionMode(defaults: defaults) == .pixelate)
        #expect(AnnotationStyleDefaults.loadLoupeMagnification(defaults: defaults) == LoupeObject.defaultMagnification)
        #expect(AnnotationStyleDefaults.loadStrokePattern(defaults: defaults) == .solid)
        #expect(AnnotationStyleDefaults.loadArrowHead(defaults: defaults) == .standard)
        #expect(AnnotationStyleDefaults.loadTextFillEnabled(defaults: defaults) == false)
        #expect(AnnotationStyleDefaults.loadTextOutlineEnabled(defaults: defaults) == false)
        #expect(AnnotationStyleDefaults.loadTextStrokeEnabled(defaults: defaults) == true)

        #expect(AnnotationStyleDefaults.loadWidth(for: .arrow, defaults: defaults, fallbacks: .standard) == 3)
        #expect(AnnotationStyleDefaults.loadWidth(for: .pixelate, defaults: defaults, fallbacks: .standard) == 12)
        #expect(AnnotationStyleDefaults.loadWidth(for: .counter, defaults: defaults, fallbacks: .standard) == 20)
        #expect(AnnotationStyleDefaults.loadWidth(for: .highlighter, defaults: defaults, fallbacks: .standard) == 20)
        #expect(AnnotationStyleDefaults.loadWidth(for: .text, defaults: defaults, fallbacks: .standard) == 48)

        #expect(AnnotationStyleDefaults.loadWidth(for: .arrow, defaults: defaults, fallbacks: .allInOne) == 4)
        #expect(AnnotationStyleDefaults.loadWidth(for: .pixelate, defaults: defaults, fallbacks: .allInOne) == 14)
        #expect(AnnotationStyleDefaults.loadWidth(for: .counter, defaults: defaults, fallbacks: .allInOne) == 22)
        #expect(AnnotationStyleDefaults.loadWidth(for: .highlighter, defaults: defaults, fallbacks: .allInOne) == 24)
        #expect(AnnotationStyleDefaults.loadWidth(for: .text, defaults: defaults, fallbacks: .allInOne) == 36)
    }

    @Test("Round-trips all persisted keys and respects ignoreSelect on width save")
    func roundTripPersistence() {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        AnnotationStyleDefaults.saveTool(.highlighter, defaults: defaults)
        AnnotationStyleDefaults.saveColor(.blue, defaults: defaults)
        AnnotationStyleDefaults.saveFilled(true, defaults: defaults)
        AnnotationStyleDefaults.saveWidth(9, for: .rectangle, defaults: defaults)
        AnnotationStyleDefaults.saveWidth(99, for: .select, defaults: defaults, ignoreSelect: true)
        AnnotationStyleDefaults.saveWidth(28, for: .pixelate, defaults: defaults)
        AnnotationStyleDefaults.saveWidth(34, for: .counter, defaults: defaults)
        AnnotationStyleDefaults.saveWidth(50, for: .highlighter, defaults: defaults)
        AnnotationStyleDefaults.saveWidth(72, for: .text, defaults: defaults)
        AnnotationStyleDefaults.saveRedactionMode(.blur, defaults: defaults)
        AnnotationStyleDefaults.saveLoupeMagnification(3.0, defaults: defaults)
        AnnotationStyleDefaults.saveStrokePattern(.dashed, defaults: defaults)
        AnnotationStyleDefaults.saveArrowHead(.tapered, defaults: defaults)
        AnnotationStyleDefaults.saveTextFillEnabled(true, defaults: defaults)
        AnnotationStyleDefaults.saveTextOutlineEnabled(true, defaults: defaults)
        AnnotationStyleDefaults.saveTextStrokeEnabled(false, defaults: defaults)

        #expect(AnnotationStyleDefaults.loadTool(defaults: defaults) == .highlighter)
        #expect(AnnotationStyleDefaults.loadWidth(for: .rectangle, defaults: defaults) == 9)

        let loaded = AnnotationStyleState.load(for: .pixelate, defaults: defaults)
        #expect(loaded.color == .blue)
        #expect(loaded.filled == true)
        #expect(loaded.lineWidth == 28)
        #expect(loaded.textFontSize == 72)
        #expect(loaded.redactionMode == .blur)
        #expect(loaded.loupeMagnification == 3.0)
        #expect(loaded.strokePattern == .dashed)
        #expect(loaded.arrowHead == .tapered)
        #expect(loaded.textFillEnabled == true)
        #expect(loaded.textOutlineEnabled == true)
        #expect(loaded.textStrokeEnabled == false)
    }

    @Test("AnnotationStyleState applies to and syncs from all annotation object types")
    func applyAndSyncObjects() {
        let state = AnnotationStyleState(
            color: .green,
            filled: true,
            lineWidth: 18,
            textFontSize: 64,
            strokePattern: .dotted,
            arrowHead: .double,
            redactionMode: .solid,
            textFillEnabled: true,
            textOutlineEnabled: false,
            textStrokeEnabled: false
        )

        let pixelate = PixelateObject(rect: CGRect(x: 0, y: 0, width: 40, height: 40))
        state.apply(to: pixelate, for: .pixelate)
        #expect(pixelate.blockSize == 18)
        #expect(pixelate.mode == .solid)
        #expect(AnnotationStyleState.tool(for: pixelate) == .pixelate)

        let counter = CounterObject(center: .zero, number: 1)
        state.apply(to: counter, for: .counter)
        #expect(counter.radius == 18)
        #expect(counter.style.color == .green)
        #expect(AnnotationStyleState.tool(for: counter) == .counter)

        let text = TextObject(text: "Hi", origin: .zero, fontSize: 24)
        state.apply(to: text, for: .text, applyTextFontSize: false)
        #expect(text.fontSize == 24)
        #expect(text.fillColor == .black)
        #expect(text.outlineColor == nil)
        #expect(text.glyphStrokeColor == nil)

        state.apply(to: text, for: .text, applyTextFontSize: true)
        #expect(text.fontSize == 64)

        var synced = AnnotationStyleState()
        synced.sync(from: text)
        #expect(synced.color == .green)
        #expect(synced.textFontSize == 64)
        #expect(synced.textFillEnabled == true)
        #expect(synced.textOutlineEnabled == false)
        #expect(synced.textStrokeEnabled == false)

        let highlighterStroke = FreehandObject(points: [.zero, CGPoint(x: 10, y: 10)], style: state.strokeStyle(for: .highlighter))
        #expect(highlighterStroke.style.opacity == 0.35)
        #expect(AnnotationStyleState.tool(for: highlighterStroke) == .highlighter)

        let freehandStroke = FreehandObject(points: [.zero, CGPoint(x: 10, y: 10)], style: state.strokeStyle(for: .freehand))
        #expect(freehandStroke.style.opacity == 1.0)
        #expect(AnnotationStyleState.tool(for: freehandStroke) == .freehand)
    }
}
