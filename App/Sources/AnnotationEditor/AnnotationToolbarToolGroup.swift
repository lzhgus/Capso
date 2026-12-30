import SwiftUI
import AnnotationKit
import SharedKit

extension AnnotationTool {
    /// Order and visibility of the Annotate window toolbar tools, stored under
    /// `AppSettings.annotationToolOrderKey` and `annotationHiddenToolsKey`.
    static let toolbarLayout = ToolbarItemLayout(defaultOrder: AnnotationTool.allCases)
}

/// The tool buttons of the annotation toolbar. Tools the user hid (in Settings
/// or via the context menu) move into a popover behind a chevron button at the
/// end of the group. With nothing hidden, the group looks exactly as before.
struct AnnotationToolbarToolGroup: View {
    @Binding var currentTool: AnnotationTool
    let isEditingText: Bool

    @AppStorage(AppSettings.annotationHiddenToolsKey) private var hiddenToolsRaw = ""
    @AppStorage(AppSettings.annotationToolOrderKey) private var toolOrderRaw = ""
    @State private var numberHints = AnnotationToolNumberHints()
    @State private var showsOverflow = false

    private var orderedTools: [AnnotationTool] {
        AnnotationTool.toolbarLayout.order(from: toolOrderRaw)
    }

    private var hiddenTools: Set<AnnotationTool> {
        AnnotationTool.toolbarLayout.hidden(from: hiddenToolsRaw)
    }

    private var visibleTools: [AnnotationTool] {
        let hidden = hiddenTools
        return orderedTools.filter { !hidden.contains($0) }
    }

    private var overflowTools: [AnnotationTool] {
        orderedTools.filter { hiddenTools.contains($0) }
    }

    var body: some View {
        let tools = visibleTools
        HStack(spacing: 4) {
            ForEach(tools, id: \.self) { tool in
                AnnotationToolbarToolButton(
                    tool: tool,
                    isActive: currentTool == tool,
                    tools: tools,
                    numberHints: numberHints,
                    action: { currentTool = tool }
                )
                .contextMenu {
                    Button("Hide from Toolbar") { setHidden(tool, true) }
                }
            }

            if !overflowTools.isEmpty {
                overflowButton
            }
        }
        .annotationToolShortcuts(
            currentTool: $currentTool, tools: tools, numberHints: numberHints, isEnabled: !isEditingText
        )
    }

    /// Chevron button for the hidden tools. When the active tool is one of
    /// them, its glyph is shown highlighted so the current tool stays visible.
    private var overflowButton: some View {
        let activeToolIsHidden = overflowTools.contains(currentTool)
        return Button {
            showsOverflow.toggle()
        } label: {
            HStack(spacing: 3) {
                if activeToolIsHidden {
                    AnnotationToolGlyph(tool: currentTool)
                }
                Image(systemName: "chevron.down")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.75))
            }
            .foregroundStyle(.white)
            // Reserve the icon and chevron even when the active tool is visible.
            .frame(width: 44, height: 38)
            .background(
                activeToolIsHidden
                    ? Color.accentColor.opacity(0.45)
                    : Color.white.opacity(showsOverflow ? 0.14 : 0.001)
            )
            .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("More tools")
        .popover(isPresented: $showsOverflow, arrowEdge: .bottom) {
            HStack(spacing: 4) {
                ForEach(overflowTools, id: \.self) { tool in
                    AnnotationToolbarToolButton(
                        tool: tool,
                        isActive: currentTool == tool,
                        action: {
                            currentTool = tool
                            showsOverflow = false
                        }
                    )
                    .contextMenu {
                        Button("Show in Toolbar") { setHidden(tool, false) }
                    }
                }
            }
            .foregroundStyle(.white)
            .padding(8)
            // Match the dark toolbar in light mode too: the environment
            // value styles the content, the preferred scheme the popover.
            .environment(\.colorScheme, .dark)
            .preferredColorScheme(.dark)
        }
    }

    private func setHidden(_ tool: AnnotationTool, _ hidden: Bool) {
        hiddenToolsRaw = AnnotationTool.toolbarLayout.rawHidden(from: hiddenToolsRaw, setting: tool, hidden: hidden)
        if hiddenToolsRaw.isEmpty {
            showsOverflow = false
        }
    }
}
