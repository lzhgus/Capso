import SwiftUI
import AnnotationKit
import CaptureKit

enum AnnotationToolbarChrome {
    static func buttonBackground(
        isActive: Bool = false,
        isPrimary: Bool = false,
        isEnabled: Bool = true
    ) -> Color {
        if !isEnabled { return Color.white.opacity(0.06) }
        if isPrimary { return Color.accentColor.opacity(0.82) }
        if isActive { return Color.accentColor.opacity(0.45) }
        return Color.white.opacity(0.10)
    }

    static func sizeRange(for tool: AnnotationTool, isFontSizeMode: Bool) -> ClosedRange<CGFloat> {
        if isFontSizeMode { return 12...120 }
        switch tool {
        case .pixelate: return 4...48
        case .counter: return 12...40
        case .highlighter: return 10...100
        default: return 1...40
        }
    }

    static func sizeStep(for tool: AnnotationTool, isFontSizeMode: Bool) -> CGFloat {
        if isFontSizeMode { return 1 }
        switch tool {
        case .pixelate, .highlighter: return 2
        default: return 1
        }
    }

    static func sizeHelp(for tool: AnnotationTool, isFontSizeMode: Bool, value: CGFloat) -> String {
        let title: String
        if isFontSizeMode {
            title = String(localized: "Font Size")
        } else {
            switch tool {
            case .pixelate: title = String(localized: "Block Size")
            case .counter: title = String(localized: "Counter Size")
            case .highlighter: title = String(localized: "Highlighter Width")
            default: title = String(localized: "Line Width")
            }
        }
        return "\(title): \(Int(value))"
    }

    static func showsFillToggle(for tool: AnnotationTool, isFontSizeMode: Bool) -> Bool {
        switch tool {
        case .counter, .arrow, .line, .highlighter, .pixelate, .loupe:
            return false
        default:
            return !isFontSizeMode
        }
    }

    /// Also offered for a loupe picked with the Select tool.
    static func showsLoupeMagnification(for tool: AnnotationTool, selectedObject: (any AnnotationObject)?) -> Bool {
        tool == .loupe || (tool == .select && selectedObject is LoupeObject)
    }
}

extension AnnotationTool {
    var toolbarIconName: String {
        switch self {
        case .select: return "cursorarrow"
        case .arrow: return "arrow.up.right"
        case .line: return "line.diagonal"
        case .rectangle: return "rectangle"
        case .ellipse: return "circle"
        case .text: return "textformat"
        case .freehand: return "pencil.tip"
        case .pixelate: return "eye.slash.fill"
        case .counter: return "number.circle.fill"
        case .highlighter: return "highlighter"
        case .spotlight: return "flashlight.on.fill"
        case .loupe: return "plus.magnifyingglass"
        }
    }
}

extension View {
    func annotationToolbarSurface() -> some View {
        self
            .background(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(.thinMaterial)
            )
            .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .stroke(Color.white.opacity(0.16), lineWidth: 0.5)
                    // On macOS 26 the stroke otherwise takes clicks along the bar's center line.
                    .allowsHitTesting(false)
            )
            .environment(\.colorScheme, .dark)
    }
}

/// A mouse drag must leave keyboard focus on the canvas or its text editor.
struct SteppedSlider: View {
    @Binding var value: CGFloat
    let range: ClosedRange<CGFloat>
    let step: CGFloat

    @Environment(\.isEnabled) private var isEnabled
    private let diameter: CGFloat = 18

    private func snapped(_ proposed: CGFloat) -> CGFloat {
        let steps = ((proposed - range.lowerBound) / step).rounded()
        return min(max(range.lowerBound + steps * step, range.lowerBound), range.upperBound)
    }

    var steppedValue: Binding<CGFloat> {
        Binding(
            get: { snapped(value) },
            set: { proposed in
                let next = snapped(proposed)
                // A write can restyle the selection and persist the new size.
                if next != value { value = next }
            }
        )
    }

    var body: some View {
        GeometryReader { geometry in
            let travel = max(geometry.size.width - diameter, 0)
            let span = range.upperBound - range.lowerBound
            let offset = travel * (snapped(value) - range.lowerBound) / span
            ZStack(alignment: .leading) {
                Capsule().fill(.white.opacity(0.14))
                    .frame(height: 4)
                Capsule().fill(.white.opacity(0.55))
                    .frame(width: offset + diameter / 2, height: 4)
                Circle().fill(.white)
                    .frame(width: diameter, height: diameter)
                    .offset(x: offset)
            }
            .frame(maxHeight: .infinity)
            .overlay {
                MouseInput { x in
                    guard travel > 0 else { return }
                    let fraction = (x - diameter / 2) / travel
                    steppedValue.wrappedValue = range.lowerBound + fraction * span
                }
            }
        }
        .frame(height: 22)
        .compositingGroup()
        .opacity(isEnabled ? 1 : 0.4)
        .accessibilityRepresentation {
            Slider(value: steppedValue, in: range, step: step)
                .accessibilityValue(Text(snapped(value), format: .number))
        }
    }

    /// Receive the initial press even in a non-key panel, and keep tracking
    /// outside the track without making the slider first responder.
    private struct MouseInput: NSViewRepresentable {
        let onMove: (CGFloat) -> Void

        func makeNSView(context: Context) -> InputView { InputView() }

        func updateNSView(_ view: InputView, context: Context) {
            view.onMove = context.environment.isEnabled ? onMove : nil
        }

        final class InputView: NSView {
            var onMove: ((CGFloat) -> Void)?

            override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
            override func mouseDown(with event: NSEvent) { updatePosition(event) }
            override func mouseDragged(with event: NSEvent) { updatePosition(event) }

            private func updatePosition(_ event: NSEvent) {
                onMove?(convert(event.locationInWindow, from: nil).x)
            }
        }
    }
}

/// Both panels use the same starting point for every tool. Only the standalone
/// editor takes its ideal window width from this row; the capture panel is sized
/// by its main bar.
struct AnnotationToolbarOptionsRow<Options: View>: View {
    let tool: AnnotationTool
    let isFontSizeMode: Bool
    @Binding var color: AnnotationColor
    @Binding var size: CGFloat
    let isSizeEnabled: Bool
    var colorPanelLevel: NSWindow.Level = .floating
    var reservesIdealWidth = true
    @ViewBuilder let options: (AnnotationTool, Bool) -> Options

    private let sliderWidth: CGFloat = 92
    private let spacing: CGFloat = 8

    var body: some View {
        OptionsLayout(reservesIdealWidth: reservesIdealWidth, spacing: spacing) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: spacing) {
                    colors
                    SteppedSlider(
                        value: $size,
                        range: AnnotationToolbarChrome.sizeRange(for: tool, isFontSizeMode: isFontSizeMode),
                        step: AnnotationToolbarChrome.sizeStep(for: tool, isFontSizeMode: isFontSizeMode)
                    )
                    .frame(width: sliderWidth)
                    .disabled(!isSizeEnabled)
                    .floatingHelp(verbatim: AnnotationToolbarChrome.sizeHelp(
                        for: tool, isFontSizeMode: isFontSizeMode, value: size
                    ))
                    options(tool, isFontSizeMode)
                }
                .frame(height: CaptureChromeLayout.optionsRowHeight)
            }

            // Measure the common prefix once, then the normal arrow controls
            // and the two potentially wider states, including localized text.
            HStack(spacing: spacing) {
                colors
                Color.clear.frame(width: sliderWidth)
            }.hidden()
            HStack(spacing: spacing) { options(.arrow, false) }.hidden()
            ZStack {
                HStack(spacing: spacing) { options(.arrow, true) }
                HStack(spacing: spacing) { options(.pixelate, false) }
            }.hidden()
        }
    }

    @ViewBuilder
    private var colors: some View {
        AnnotationColorControls(
            currentColor: $color, swatchSize: 17, selectedRingColor: .white, colorPanelLevel: colorPanelLevel
        )
        AnnotationToolbarDivider()
    }

    private struct OptionsLayout: Layout {
        let reservesIdealWidth: Bool
        let spacing: CGFloat

        struct Widths {
            let arrow: CGFloat
            let widest: CGFloat
        }

        func makeCache(subviews: Subviews) -> Widths {
            let prefix = subviews[1].sizeThatFits(.unspecified).width + spacing
            let arrow = prefix + subviews[2].sizeThatFits(.unspecified).width
            return Widths(arrow: arrow, widest: max(arrow, prefix + subviews[3].sizeThatFits(.unspecified).width))
        }

        func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout Widths) -> CGSize {
            CGSize(width: proposal.width ?? (reservesIdealWidth ? cache.widest : 0),
                   height: CaptureChromeLayout.optionsRowHeight)
        }

        func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout Widths) {
            let inset = max(0, min((bounds.width - cache.arrow) / 2, bounds.width - cache.widest))
            let start = CGPoint(x: bounds.minX + inset, y: bounds.minY)
            subviews[0].place(at: start, proposal: ProposedViewSize(width: bounds.width - inset, height: bounds.height))
            for measure in subviews.dropFirst() {
                measure.place(at: start, proposal: .unspecified)
            }
        }
    }
}

struct AnnotationToolbarRowSeparator: View {
    var body: some View {
        Color.white.opacity(0.10)
            .frame(height: 1)
            // Draw the separator without adding to the two row heights.
            .padding(.bottom, -1)
    }
}

struct AnnotationToolbarDivider: View {
    var body: some View {
        Rectangle()
            .fill(Color.white.opacity(0.16))
            .frame(width: 1, height: 30)
    }
}

/// "Aa" stands in for the text tool: the `textformat` symbol is localized per language.
struct AnnotationToolGlyph: View {
    let tool: AnnotationTool

    var body: some View {
        if tool == .text {
            Text(verbatim: "Aa")
                .font(.system(size: 13, weight: .semibold))
        } else {
            Image(systemName: tool.toolbarIconName)
                .font(.system(size: 14, weight: .medium))
        }
    }
}

/// Only the overlay observes visibility, so holding Command never invalidates the canvas.
struct AnnotationToolNumberHint: View {
    let tool: AnnotationTool
    let tools: [AnnotationTool]
    let hints: AnnotationToolNumberHints

    var body: some View {
        if let number = AnnotationToolShortcut.number(for: tool, in: tools), hints.isVisible {
            Text(verbatim: String(number))
                .font(.system(size: 9, weight: .bold, design: .rounded))
                .foregroundStyle(.black)
                .frame(width: 12, height: 11)
                .background(.white, in: RoundedRectangle(cornerRadius: 3))
                .overlay(RoundedRectangle(cornerRadius: 3).strokeBorder(.black.opacity(0.45), lineWidth: 0.5))
                .accessibilityHidden(true)
                .allowsHitTesting(false)
        }
    }
}

struct AnnotationToolbarToolButton: View {
    let tool: AnnotationTool
    let isActive: Bool
    var tools: [AnnotationTool] = []
    var numberHints: AnnotationToolNumberHints?
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            AnnotationToolGlyph(tool: tool)
                .foregroundStyle(.white)
                .frame(width: 29, height: 38)
                .background(isActive ? Color.accentColor.opacity(0.45) : Color.white.opacity(0.001))
                .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                .overlay(alignment: .bottom) {
                    if let numberHints {
                        AnnotationToolNumberHint(tool: tool, tools: tools, hints: numberHints)
                    }
                }
        }
        .buttonStyle(.plain)
        .floatingHelp(verbatim: AnnotationToolShortcut.helpTitle(tool.localizedToolName, for: tool, in: tools))
    }
}

struct AnnotationToolbarIconFace: View {
    let systemName: String
    var isActive = false
    var isPrimary = false
    var isEnabled = true
    var isGlyphHidden = false

    var body: some View {
        Image(systemName: systemName)
            .font(.system(size: 14, weight: .semibold))
            .foregroundStyle(isGlyphHidden ? .clear : .white)
            .frame(width: 30, height: 28)
            .background(AnnotationToolbarChrome.buttonBackground(
                isActive: isActive,
                isPrimary: isPrimary,
                isEnabled: isEnabled
            ))
            .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
            .opacity(isEnabled ? 1 : 0.35)
    }
}

struct AnnotationToolbarIconButton: View {
    let systemName: String
    let help: LocalizedStringResource
    var isActive = false
    var isPrimary = false
    var isEnabled = true
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            AnnotationToolbarIconFace(
                systemName: systemName,
                isActive: isActive,
                isPrimary: isPrimary,
                isEnabled: isEnabled
            )
        }
        .buttonStyle(.plain)
        .disabled(!isEnabled)
        .floatingHelp(help)
    }
}

/// Takes the upload button's place, so the shortcut is off while an upload runs.
struct AnnotationToolbarUploadProgress: View {
    var body: some View {
        ProgressView()
            .controlSize(.small)
            .frame(width: 30, height: 28)
            .accessibilityLabel("Upload to Cloud")
    }
}

struct AnnotationToolbarSegmentedControl<Option: Hashable, Label: View>: View {
    let options: [Option]
    @Binding var selection: Option
    let itemWidth: CGFloat
    let help: LocalizedStringResource
    let itemHelp: (Option) -> String
    @ViewBuilder let label: (Option) -> Label

    var body: some View {
        HStack(spacing: 2) {
            ForEach(options, id: \.self) { option in
                Button {
                    selection = option
                } label: {
                    label(option)
                        .foregroundStyle(.white)
                        .frame(width: itemWidth, height: 26)
                        .background(selection == option ? Color.accentColor.opacity(0.48) : Color.white.opacity(0.001))
                        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text(verbatim: itemHelp(option)))
                .floatingHelp(verbatim: itemHelp(option))
            }
        }
        .padding(2)
        .background(Color.white.opacity(0.09))
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text(help))
    }
}

struct AnnotationToolbarRedactionModeControl: View {
    @Binding var selection: RedactionMode

    var body: some View {
        AnnotationToolbarSegmentedControl(
            options: RedactionMode.allCases,
            selection: $selection,
            itemWidth: 48,
            help: "Redaction Mode",
            itemHelp: { $0.label }
        ) { mode in
            Text(mode.label)
                .font(.system(size: 11, weight: .semibold))
                .lineLimit(1)
                .minimumScaleFactor(0.75)
        }
    }
}

struct AnnotationToolbarLoupeMagnificationControl: View {
    static let storageKey = "annotationLoupeMagnification"

    @Binding var selection: CGFloat

    var body: some View {
        AnnotationToolbarSegmentedControl(
            options: LoupeObject.magnifications,
            selection: $selection,
            itemWidth: 38,
            help: "Magnification",
            itemHelp: Self.title
        ) { magnification in
            Text(verbatim: Self.title(magnification))
                .font(.system(size: 11, weight: .semibold))
                .monospacedDigit()
        }
    }

    private static func title(_ magnification: CGFloat) -> String {
        "\(Double(magnification).formatted())×"
    }
}

struct AnnotationToolbarAutoRedactButton: View {
    let isRunning: Bool
    /// Without the label it is as compact as the other toolbar icon buttons, in every language.
    var showsLabel = true
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            if showsLabel {
                labeledFace
            } else {
                AnnotationToolbarIconFace(systemName: "wand.and.stars", isEnabled: !isRunning, isGlyphHidden: isRunning)
                    .overlay { progress }
            }
        }
        .buttonStyle(.plain)
        .fixedSize()
        .disabled(isRunning)
        .accessibilityIdentifier("auto-redact-button")
    }

    private var labeledFace: some View {
        HStack(spacing: 4) {
            Image(systemName: "wand.and.stars")
                .font(.system(size: 12, weight: .semibold))
                .opacity(isRunning ? 0 : 1)
                .frame(width: 16)
                .overlay { progress }
            Text("Auto-Redact")
                .font(.system(size: 11, weight: .semibold))
                .lineLimit(1)
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 8)
        .frame(height: 28)
        .background(AnnotationToolbarChrome.buttonBackground(isEnabled: !isRunning))
        .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
    }

    @ViewBuilder
    private var progress: some View {
        if isRunning {
            ProgressView()
                .controlSize(.mini)
        }
    }
}

struct AnnotationToolbarStrokePatternControl: View {
    @Binding var selection: StrokePattern

    var body: some View {
        AnnotationToolbarSegmentedControl(
            options: StrokePattern.allCases,
            selection: $selection,
            itemWidth: 30,
            help: "Stroke Pattern",
            itemHelp: { $0.rawValue.capitalized }
        ) { pattern in
            StrokePatternGlyph(pattern: pattern)
        }
    }
}

struct AnnotationToolbarTextEffects: View {
    @Binding var fill: Bool
    @Binding var outline: Bool
    @Binding var trace: Bool

    var body: some View {
        HStack(spacing: 4) {
            TextEffectButton(help: "Text Fill", isOn: $fill) {
                Image(systemName: "square.fill")
                    .font(.system(size: 13, weight: .semibold))
            }
            TextEffectButton(help: "Text Box Outline", isOn: $outline) {
                Image(systemName: "square")
                    .font(.system(size: 13, weight: .semibold))
            }
            TextEffectButton(help: "Text Trace", isOn: $trace) {
                Text(verbatim: "Aa")
                    .font(.system(size: 12, weight: .semibold))
            }
        }
    }

    private struct TextEffectButton<Icon: View>: View {
        let help: LocalizedStringResource
        @Binding var isOn: Bool
        @ViewBuilder let icon: () -> Icon

        var body: some View {
            Button {
                isOn.toggle()
            } label: {
                icon()
                    .foregroundStyle(.white)
                    .frame(width: 32, height: 38)
                    .background(AnnotationToolbarChrome.buttonBackground(isActive: isOn))
                    .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
            }
            .buttonStyle(.plain)
            .floatingHelp(help)
        }
    }
}
