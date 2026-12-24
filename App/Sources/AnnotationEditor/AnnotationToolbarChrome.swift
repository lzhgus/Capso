import SwiftUI
import AnnotationKit

enum AnnotationToolbarChrome {
    /// Compact fixed width accommodating every tool control row (`.pixelate`:
    /// 68pt slider + 6pt + 138pt redaction mode + 6pt + 30pt auto-redact = 248pt;
    /// `.arrow`: 68pt slider + 6pt + 86pt stroke pattern + 6pt + 38pt compact arrow
    /// menu = 204pt), shrinking the toolbar so it fits laptop displays without
    /// horizontal scrolling while preventing layout shifts across tool switches.
    static let strokeGroupWidth: CGFloat = 248
    static let sliderWidth: CGFloat = 68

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

    static func showsFillToggle(
        for tool: AnnotationTool,
        isFontSizeMode: Bool,
        selectedObject: (any AnnotationObject)? = nil
    ) -> Bool {
        guard !isFontSizeMode else { return false }
        switch tool {
        case .rectangle, .ellipse:
            return true
        case .select:
            return selectedObject is RectangleObject || selectedObject is EllipseObject
        default:
            return false
        }
    }

    /// Spotlight ignores stroke width; solid redaction has no block size.
    static func showsSizeControl(
        for tool: AnnotationTool,
        isFontSizeMode: Bool,
        redactionMode: RedactionMode,
        selectedObject: (any AnnotationObject)? = nil
    ) -> Bool {
        if isFontSizeMode { return true }
        let effectiveTool = (tool == .select ? selectedObject.map(AnnotationStyleState.tool(for:)) : tool) ?? tool
        if effectiveTool == .spotlight { return false }
        if effectiveTool == .pixelate && redactionMode == .solid { return false }
        return true
    }

    /// Spotlight ignores color completely.
    static func showsColorControl(
        for tool: AnnotationTool,
        isFontSizeMode: Bool,
        selectedObject: (any AnnotationObject)? = nil
    ) -> Bool {
        if isFontSizeMode { return true }
        let effectiveTool = (tool == .select ? selectedObject.map(AnnotationStyleState.tool(for:)) : tool) ?? tool
        return effectiveTool != .spotlight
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
            )
            .environment(\.colorScheme, .dark)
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

struct AnnotationToolbarToolButton: View {
    let tool: AnnotationTool
    let isActive: Bool
    let action: () -> Void
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        Button(action: action) {
            AnnotationToolGlyph(tool: tool)
                .foregroundStyle(.white)
                .frame(width: 29, height: 38)
                .background(isActive ? Color.accentColor.opacity(0.45) : Color.white.opacity(0.001))
                .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                .contentShape(Rectangle())
                .opacity(isEnabled ? 1 : 0.4)
        }
        .buttonStyle(.plain)
        .floatingHelp(verbatim: tool.localizedShortcutHelpTitle)
    }
}

struct AnnotationToolbarIconFace: View {
    let systemName: String
    var isActive = false
    var isPrimary = false
    var isEnabled = true
    var isGlyphHidden = false
    @Environment(\.isEnabled) private var environmentIsEnabled

    private var effectiveEnabled: Bool { isEnabled && environmentIsEnabled }

    var body: some View {
        Image(systemName: systemName)
            .font(.system(size: 14, weight: .semibold))
            .foregroundStyle(isGlyphHidden ? .clear : .white)
            .frame(width: 30, height: 28)
            .background(AnnotationToolbarChrome.buttonBackground(
                isActive: isActive,
                isPrimary: isPrimary,
                isEnabled: effectiveEnabled
            ))
            .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
            .contentShape(Rectangle())
            .opacity(effectiveEnabled ? 1 : 0.38)
    }
}

struct AnnotationToolbarIconButton: View {
    let systemName: String
    let help: LocalizedStringResource
    var isActive = false
    var isPrimary = false
    var isEnabled = true
    let action: () -> Void
    @Environment(\.isEnabled) private var environmentIsEnabled

    var body: some View {
        Button(action: action) {
            AnnotationToolbarIconFace(
                systemName: systemName,
                isActive: isActive,
                isPrimary: isPrimary,
                isEnabled: isEnabled && environmentIsEnabled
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
    @Environment(\.isEnabled) private var isEnabled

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
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text(verbatim: itemHelp(option)))
                .floatingHelp(verbatim: itemHelp(option))
            }
        }
        .padding(2)
        .background(Color.white.opacity(0.09))
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .opacity(isEnabled ? 1 : 0.4)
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
            itemWidth: 44,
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
    static let storageKey = AnnotationStyleDefaults.Key.loupeMagnification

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
    @Environment(\.isEnabled) private var environmentIsEnabled

    private var effectiveEnabled: Bool { !isRunning && environmentIsEnabled }

    var body: some View {
        Button(action: action) {
            if showsLabel {
                labeledFace
            } else {
                AnnotationToolbarIconFace(systemName: "wand.and.stars", isEnabled: effectiveEnabled, isGlyphHidden: isRunning)
                    .overlay { progress }
            }
        }
        .buttonStyle(.plain)
        .fixedSize()
        .disabled(isRunning)
        .accessibilityLabel(Text(showsLabel ? "Auto-Redact" : "Auto-Redact Sensitive Data"))
        .accessibilityIdentifier("auto-redact-button")
        .floatingHelp(showsLabel
            ? "Find and redact emails, phone numbers, card numbers, and keys"
            : "Auto-Redact Sensitive Data")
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
        .background(AnnotationToolbarChrome.buttonBackground(isEnabled: effectiveEnabled))
        .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
        .contentShape(Rectangle())
        .opacity(effectiveEnabled ? 1 : 0.4)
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
    var itemWidth: CGFloat = 30

    var body: some View {
        AnnotationToolbarSegmentedControl(
            options: StrokePattern.allCases,
            selection: $selection,
            itemWidth: itemWidth,
            help: "Stroke Pattern",
            itemHelp: { $0.rawValue.capitalized }
        ) { pattern in
            StrokePatternGlyph(pattern: pattern)
        }
    }
}

struct AnnotationToolbarUndoRedoGroup: View {
    let canUndo: Bool
    let canRedo: Bool
    let onUndo: () -> Void
    let onRedo: () -> Void

    var body: some View {
        HStack(spacing: 4) {
            AnnotationToolbarIconButton(
                systemName: "arrow.uturn.backward",
                help: "Undo",
                isEnabled: canUndo,
                action: onUndo
            )
            .keyboardShortcut("z", modifiers: .command)

            AnnotationToolbarIconButton(
                systemName: "arrow.uturn.forward",
                help: "Redo",
                isEnabled: canRedo,
                action: onRedo
            )
            .keyboardShortcut("z", modifiers: [.command, .shift])
        }
    }
}

struct AnnotationToolbarCopyActionButton: View {
    let isEditingText: Bool
    var isPrimary = false
    var areShortcutsEnabled = true
    let action: () -> Void

    var body: some View {
        let baseButton = AnnotationToolbarIconButton(
            systemName: "doc.on.doc",
            help: "Copy Image and Close (⌘C · ⏎ · ⌘⇧C)",
            isPrimary: isPrimary,
            action: action
        )

        if !areShortcutsEnabled {
            // Suppress Return / ⌘C / ⌘⇧C completely while a confirmation banner or export lock is active.
            baseButton
        } else if isEditingText {
            // Leave ⌘C and Return to the text field being edited.
            baseButton
                .keyboardShortcut("c", modifiers: [.command, .shift])
        } else {
            baseButton
                .keyboardShortcut("c", modifiers: [.command, .shift])
                .background {
                    ZStack {
                        hiddenShortcut(.return, modifiers: [])
                        // Plain ⌘C only reaches here when the canvas declined it,
                        // i.e. no annotation object is selected (issue #236/#237).
                        hiddenShortcut(KeyEquivalent("c"), modifiers: .command)
                    }
                }
        }
    }

    private func hiddenShortcut(
        _ key: KeyEquivalent,
        modifiers: EventModifiers
    ) -> some View {
        Button(action: action) { EmptyView() }
            .keyboardShortcut(key, modifiers: modifiers)
            .buttonStyle(.plain)
            .frame(width: 0, height: 0)
            .opacity(0)
            .accessibilityHidden(true)
    }
}

/// Zero-size key-equivalent button so Esc keeps working without focus without
/// closing the editor — see `AnnotationEscapePolicy` for precedence.
struct AnnotationEscapeKeyHandler: View {
    let action: () -> Void

    var body: some View {
        Button(action: action) { EmptyView() }
            .buttonStyle(.plain)
            .frame(width: 0, height: 0)
            .opacity(0)
            .accessibilityHidden(true)
            .keyboardShortcut(.escape, modifiers: [])
    }
}

struct AnnotationToolbarTextEffects: View {
    @Binding var fill: Bool
    @Binding var outline: Bool
    @Binding var trace: Bool

    var body: some View {
        HStack(spacing: 2) {
            TextEffectPill(title: String(localized: "Fill"), help: "Text Fill", isOn: $fill)
            TextEffectPill(title: String(localized: "Outline"), help: "Text Box Outline", isOn: $outline)
            TextEffectPill(title: String(localized: "Trace"), help: "Text Trace", isOn: $trace)
        }
        .padding(2)
        .background(Color.white.opacity(0.09))
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    private struct TextEffectPill: View {
        let title: String
        let help: LocalizedStringResource
        @Binding var isOn: Bool
        @Environment(\.isEnabled) private var isEnabled

        var body: some View {
            Button {
                isOn.toggle()
            } label: {
                Text(title)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(isOn ? .white : Color.white.opacity(0.72))
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                    .padding(.horizontal, 7)
                    .frame(height: 26)
                    .background(isOn ? Color.accentColor.opacity(0.48) : Color.white.opacity(0.001))
                    .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                    .contentShape(Rectangle())
                    .opacity(isEnabled ? 1 : 0.4)
            }
            .buttonStyle(.plain)
            .floatingHelp(help)
        }
    }
}
