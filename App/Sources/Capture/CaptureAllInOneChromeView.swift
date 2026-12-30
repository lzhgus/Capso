import AnnotationKit
import AppKit
import CaptureKit
import Observation
import SharedKit
import SwiftUI

enum CaptureAllInOneAction {
    case area, fullscreen, window, scrolling, timer, recording
    case ocr, pin, upload, save, copy, cancel
}

@MainActor
@Observable
final class CaptureAllInOneChromeState {
    let presets: [CapturePreset]
    var activePreset: CapturePreset
    var optionsRowAboveMainBar = false
    let visibleToolCount: Int

    init(presets: [CapturePreset], activePreset: CapturePreset, visibleToolCount: Int) {
        self.presets = presets
        self.activePreset = activePreset
        self.visibleToolCount = visibleToolCount
    }
}

/// The single All-in-One tool panel: the main bar, plus a fixed-height options
/// row for the current tool when a frozen capture can be annotated.
struct CaptureAllInOneChromeView: View {
    let state: CaptureAllInOneChromeState
    /// `nil` for a live selection, which cannot be annotated.
    let session: AllInOneAnnotationSession?
    let onAction: (CaptureAllInOneAction) -> Void
    let onPresetSelected: (CapturePreset) -> Void

    var body: some View {
        Group {
            if let session {
                AllInOneAnnotationChrome(
                    state: state,
                    session: session,
                    onAction: onAction,
                    onPresetSelected: onPresetSelected
                )
            } else {
                HStack(spacing: 6) {
                    AllInOneCaptureMenu(state: state, onAction: onAction, onPresetSelected: onPresetSelected)
                    AllInOneActionButton(action: .scrolling, onAction: onAction)
                    AnnotationToolbarDivider()
                    HStack(spacing: 4) {
                        AllInOneActionButton(action: .ocr, onAction: onAction)
                        AllInOneActionButton(action: .pin, onAction: onAction)
                        AllInOneActionButton(action: .save, onAction: onAction)
                        AllInOneActionButton(action: .copy, onAction: onAction)
                    }
                    AnnotationToolbarDivider()
                    AllInOneActionButton(action: .cancel, onAction: onAction)
                }
                .frame(height: CaptureChromeLayout.mainBarHeight)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .annotationToolbarSurface()
        // The panel never becomes key, so controls would otherwise look disabled.
        .environment(\.appearsActive, true)
        // Icon-only controls in a transient overlay: explain them quickly.
        .floatingHelpDelay(.milliseconds(150))
    }
}

// MARK: - Frozen capture

/// The canvas and tool panel share the full order, including tools in More.
struct AllInOneToolOrder: DynamicProperty {
    @AppStorage(AppSettings.annotationToolOrderKey) private var toolOrderRaw = ""

    var tools: [AnnotationTool] {
        AnnotationTool.toolbarLayout.order(from: toolOrderRaw)
    }
}

private struct AllInOneAnnotationChrome: View {
    let state: CaptureAllInOneChromeState
    @ObservedObject var session: AllInOneAnnotationSession
    let onAction: (CaptureAllInOneAction) -> Void
    let onPresetSelected: (CapturePreset) -> Void

    fileprivate var toolOrder = AllInOneToolOrder()

    var body: some View {
        VStack(spacing: 0) {
            if state.optionsRowAboveMainBar {
                optionsRow
                AnnotationToolbarRowSeparator()
                mainBar
            } else {
                mainBar
                AnnotationToolbarRowSeparator()
                optionsRow
            }
        }
    }

    private var mainBar: some View {
        HStack(spacing: 6) {
            AllInOneCaptureMenu(state: state, onAction: onAction, onPresetSelected: onPresetSelected)
            AllInOneActionButton(
                action: .scrolling,
                onAction: onAction,
                isEnabled: session.document.objects.isEmpty && !session.isEditingText
            )
            AnnotationToolbarDivider()
            toolGroup
            AnnotationToolbarDivider()
            editGroup
            AnnotationToolbarDivider()
            actionGroup
            AnnotationToolbarDivider()
            AllInOneActionButton(action: .cancel, onAction: onAction)
        }
        .frame(maxWidth: .infinity)
        .frame(height: CaptureChromeLayout.mainBarHeight)
    }

    private var toolGroup: some View {
        let tools = toolOrder.tools
        return HStack(spacing: 4) {
            ForEach(tools.prefix(state.visibleToolCount), id: \.self) { tool in
                AnnotationToolbarToolButton(
                    tool: tool,
                    isActive: session.currentTool == tool,
                    tools: tools,
                    numberHints: session.numberHints,
                    action: { session.switchTool(tool) }
                )
            }
            if tools.count > state.visibleToolCount {
                moreToolsMenu(tools)
            }
        }
    }

    private func moreToolsMenu(_ tools: [AnnotationTool]) -> some View {
        let overflowTools = tools.dropFirst(state.visibleToolCount)
        let showsActiveTool = overflowTools.contains(session.currentTool)
        return Menu {
            ForEach(overflowTools, id: \.self) { tool in
                Button { session.switchTool(tool) } label: {
                    Label(
                        AnnotationToolShortcut.helpTitle(tool.localizedToolName, for: tool, in: tools),
                        systemImage: tool.toolbarIconName
                    )
                }
            }
        } label: {
            Group {
                if showsActiveTool {
                    AnnotationToolGlyph(tool: session.currentTool)
                } else {
                    Image(systemName: "ellipsis")
                        .font(.system(size: 14, weight: .semibold))
                }
            }
            .foregroundStyle(.white)
            .frame(width: 29, height: 38)
            .background(showsActiveTool ? Color.accentColor.opacity(0.45) : Color.white.opacity(0.001))
            .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        .floatingHelp("More tools")
    }

    private var editGroup: some View {
        HStack(spacing: 4) {
            Circle()
                .fill(Color(cgColor: session.currentColor.cgColor))
                .frame(width: 16, height: 16)
                .overlay(Circle().stroke(Color.white.opacity(0.62), lineWidth: 1.5))
                .padding(.trailing, 3)
                .floatingHelp("Color")

            AnnotationToolbarIconButton(
                systemName: "arrow.uturn.backward",
                help: "Undo",
                isEnabled: session.document.canUndo,
                action: {
                    session.document.undo()
                    session.markChanged()
                }
            )
            AnnotationToolbarIconButton(
                systemName: "arrow.uturn.forward",
                help: "Redo",
                isEnabled: session.document.canRedo,
                action: {
                    session.document.redo()
                    session.markChanged()
                }
            )
        }
    }

    private var actionGroup: some View {
        HStack(spacing: 4) {
            AllInOneActionButton(action: .ocr, onAction: onAction)
            AnnotationToolbarIconButton(
                systemName: "sparkles",
                help: "Beautify copied and saved images",
                isActive: session.beautifyEnabled,
                action: { session.beautifyEnabled.toggle() }
            )
            .accessibilityLabel(Text("Beautify"))
            .accessibilityValue(Text(session.beautifyEnabled ? "On" : "Off"))
            AllInOneActionButton(action: .pin, onAction: onAction)
            if let activity = session.uploadHandle.activity {
                UploadProgressButton(activity: activity, size: CGSize(width: 30, height: 28))
            } else if session.isUploading {
                AnnotationToolbarUploadProgress()
            } else {
                AllInOneActionButton(action: .upload) { action in
                    handleUploadClick { onAction(action) }
                }
            }
            AllInOneActionButton(action: .save, onAction: onAction)
            AllInOneActionButton(action: .copy, onAction: onAction)
        }
    }

    // MARK: Options row

    private var optionsRow: some View {
        AnnotationToolbarOptionsRow(
            tool: session.currentTool,
            isFontSizeMode: session.isFontSizeMode,
            color: persisted(\.currentColor, key: "annotationLastColor", raw: \.rawValue),
            size: Binding(get: { session.sliderValue }, set: { session.setSliderValue($0) }),
            isSizeEnabled: session.isSizeSliderEnabled,
            colorPanelLevel: CaptureAllInOneToolbarWindow.colorPanelLevel,
            reservesIdealWidth: false,
            options: toolOptions
        )
        .padding(.horizontal, 12)
    }

    @ViewBuilder
    private func toolOptions(for tool: AnnotationTool, isFontSizeMode: Bool) -> some View {
        if isFontSizeMode {
            AnnotationToolbarTextEffects(
                fill: persisted(\.textFillEnabled, key: "annotationTextFillEnabled", raw: \.self),
                outline: persisted(\.textOutlineEnabled, key: "annotationTextOutlineEnabled", raw: \.self),
                trace: persisted(\.textStrokeEnabled, key: "annotationTextStrokeEnabled", raw: \.self)
            )
        } else {
            switch tool {
            case .arrow:
                strokePatternControl
                AnnotationToolbarSegmentedControl(
                    options: ArrowHeadStyle.allCases,
                    selection: Binding(
                        get: { session.arrowHead },
                        set: { session.setArrowHead($0) }
                    ),
                    itemWidth: 34,
                    help: "Arrow Style",
                    itemHelp: { $0.localizedName }
                ) { style in
                    ArrowHeadGlyph(style: style)
                }
            case .line:
                strokePatternControl
            case .pixelate:
                AnnotationToolbarRedactionModeControl(
                    selection: persisted(\.redactionMode, key: "annotationRedactionMode", raw: \.rawValue)
                )
                AnnotationToolbarAutoRedactButton(
                    isRunning: session.autoRedactor.isRunning,
                    action: { session.autoRedact() }
                )
                .accessibilityLabel(Text("Auto-Redact"))
                .floatingHelp("Find and redact emails, phone numbers, card numbers, and keys")
            default:
                if AnnotationToolbarChrome.showsLoupeMagnification(
                    for: tool, selectedObject: session.document.selectedObject
                ) {
                    AnnotationToolbarLoupeMagnificationControl(selection: Binding(
                        get: { session.loupeMagnification },
                        set: { session.setLoupeMagnification($0) }
                    ))
                } else if session.showsFillToggle {
                    let filled = persisted(\.filled, key: "annotationFilled", raw: \.self)
                    AnnotationToolbarIconButton(
                        systemName: session.filled ? "square.fill" : "square",
                        help: "Fill Shape",
                        isActive: session.filled,
                        action: { filled.wrappedValue.toggle() }
                    )
                }
            }
        }
    }

    private var strokePatternControl: some View {
        AnnotationToolbarStrokePatternControl(
            selection: persisted(\.strokePattern, key: "annotationStrokePattern", raw: \.rawValue)
        )
    }

    /// Remembers a style choice and applies it to the selected object.
    private func persisted<Value, Raw>(
        _ keyPath: ReferenceWritableKeyPath<AllInOneAnnotationSession, Value>,
        key: String,
        raw: KeyPath<Value, Raw>
    ) -> Binding<Value> {
        Binding(
            get: { session[keyPath: keyPath] },
            set: {
                session[keyPath: keyPath] = $0
                UserDefaults.standard.set($0[keyPath: raw], forKey: key)
                session.updateSelectedStyle()
            }
        )
    }
}

// MARK: - Shared pieces

private struct AllInOneActionButton: View {
    let action: CaptureAllInOneAction
    let onAction: (CaptureAllInOneAction) -> Void
    var isEnabled = true

    var body: some View {
        switch action {
        case .scrolling:
            button(
                "rectangle.expand.vertical",
                help: isEnabled
                    ? "Capture scrolling content in this selection"
                    : "Remove annotations to use Scrolling Capture",
                label: "Scrolling Capture"
            )
        case .ocr:
            button("text.viewfinder", help: "OCR")
        case .pin:
            button("pin", help: "Pin selected area (\("⌘P"))")
        case .upload:
            button("icloud.and.arrow.up", help: "\(String(localized: "Upload to Cloud")) (\("⌘U"))")
        case .save:
            button("square.and.arrow.down", help: "Save selected area (\("⌘S"))")
        case .copy:
            button("doc.on.doc", help: "Copy selected area (\("⌘C · ⏎ · ⌘⇧C"))", isPrimary: true)
        case .cancel:
            button("xmark", help: "Cancel (\("Esc"))")
        case .area, .fullscreen, .window, .timer, .recording:
            EmptyView()
        }
    }

    private func button(
        _ systemName: String,
        help: LocalizedStringResource,
        label: LocalizedStringResource? = nil,
        isPrimary: Bool = false
    ) -> some View {
        AnnotationToolbarIconButton(
            systemName: systemName,
            help: help,
            isPrimary: isPrimary,
            isEnabled: isEnabled,
            action: { onAction(action) }
        )
        .accessibilityLabel(Text(label ?? help))
    }
}

/// Capture modes and aspect-ratio presets in one native menu.
private struct AllInOneCaptureMenu: View {
    let state: CaptureAllInOneChromeState
    let onAction: (CaptureAllInOneAction) -> Void
    let onPresetSelected: (CapturePreset) -> Void

    var body: some View {
        Menu {
            modeButton("Area", icon: "viewfinder", action: .area)
            modeButton("Fullscreen", icon: "display", action: .fullscreen)
            modeButton("Window", icon: "macwindow", action: .window)
            modeButton("Scrolling", icon: "rectangle.expand.vertical", action: .scrolling)
            modeButton("Timer", icon: "timer", action: .timer)
            modeButton("Recording", icon: "video", action: .recording)

            Divider()

            ForEach(state.presets) { preset in
                Toggle(isOn: Binding(
                    get: { preset == state.activePreset },
                    set: { _ in onPresetSelected(preset) }
                )) {
                    Text(verbatim: title(for: preset))
                }
            }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: "viewfinder")
                    .font(.system(size: 13, weight: .semibold))
                Text(verbatim: shortTitle)
                    .font(.system(size: 11, weight: .semibold))
                    .lineLimit(1)
                    .minimumScaleFactor(0.65)
                    .frame(maxWidth: .infinity)
                Image(systemName: "chevron.down")
                    .font(.system(size: 8, weight: .bold))
                    .foregroundStyle(.white.opacity(0.72))
            }
            .foregroundStyle(.white)
            .padding(.horizontal, 7)
            .frame(width: 72, height: 28)
            .background(AnnotationToolbarChrome.buttonBackground())
            .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        .floatingHelp("Capture mode and presets")
        .accessibilityLabel(Text("Capture mode and presets"))
        .accessibilityValue(Text(verbatim: title(for: state.activePreset)))
    }

    private func modeButton(
        _ title: LocalizedStringKey,
        icon: String,
        action: CaptureAllInOneAction
    ) -> some View {
        Button { onAction(action) } label: {
            Label(title, systemImage: icon)
        }
    }

    private var shortTitle: String {
        switch state.activePreset {
        case .freeform:
            return String(localized: "Free")
        case .aspectRatio(let width, let height, _):
            return "\(width):\(height)"
        case .fixedSize(let width, let height, let name):
            if let name, name.count <= 6 {
                return localizedName(name)
            }
            return "\(width)x\(height)"
        }
    }

    private func title(for preset: CapturePreset) -> String {
        switch preset {
        case .freeform:
            return String(localized: "Free")
        case .aspectRatio(let width, let height, let name):
            let ratio = "\(width):\(height)"
            return name.map { "\(ratio) (\(localizedName($0)))" } ?? ratio
        case .fixedSize(let width, let height, let name):
            let size = "\(width) x \(height)"
            return name.map { "\(size) (\(localizedName($0)))" } ?? size
        }
    }

    private func localizedName(_ name: String) -> String {
        name == "Square" ? String(localized: "Square") : name
    }
}
