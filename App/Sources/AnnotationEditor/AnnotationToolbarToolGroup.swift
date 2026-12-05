import SwiftUI
import AnnotationKit
import SharedKit

/// Which annotation tools the user has hidden from the toolbar. Stored as a
/// comma-separated list of `AnnotationTool` raw values so it can be bound with
/// `@AppStorage` and updates every toolbar live.
enum AnnotationToolVisibility {
    static func hiddenTools(from raw: String) -> Set<AnnotationTool> {
        Set(raw.split(separator: ",").compactMap { AnnotationTool(rawValue: String($0)) })
    }

    static func rawValue(for hidden: Set<AnnotationTool>) -> String {
        AnnotationTool.allCases
            .filter { hidden.contains($0) }
            .map(\.rawValue)
            .joined(separator: ",")
    }

    /// The user's tool order. Unknown values are ignored and tools missing
    /// from the saved order (for example, tools added in a later version) are
    /// appended in their default order, so every tool always appears once.
    static func orderedTools(from raw: String) -> [AnnotationTool] {
        var seen = Set<AnnotationTool>()
        var result: [AnnotationTool] = []
        for part in raw.split(separator: ",") {
            if let tool = AnnotationTool(rawValue: String(part)), seen.insert(tool).inserted {
                result.append(tool)
            }
        }
        return result + AnnotationTool.allCases.filter { !seen.contains($0) }
    }

    static func rawValue(forOrder tools: [AnnotationTool]) -> String {
        tools.map(\.rawValue).joined(separator: ",")
    }
}

/// The tool buttons of the annotation toolbar. Tools the user hid (in Settings
/// or via the context menu) move into a popover behind a chevron button at the
/// end of the group. With nothing hidden, the group looks exactly as before.
struct AnnotationToolbarToolGroup: View {
    let currentTool: AnnotationTool
    let onSelect: (AnnotationTool) -> Void

    @AppStorage(AppSettings.annotationHiddenToolsKey) private var hiddenToolsRaw = ""
    @AppStorage(AppSettings.annotationToolOrderKey) private var toolOrderRaw = ""
    @State private var showsOverflow = false

    private var orderedTools: [AnnotationTool] {
        AnnotationToolVisibility.orderedTools(from: toolOrderRaw)
    }

    private var hiddenTools: Set<AnnotationTool> {
        AnnotationToolVisibility.hiddenTools(from: hiddenToolsRaw)
    }

    private var visibleTools: [AnnotationTool] {
        orderedTools.filter { !hiddenTools.contains($0) }
    }

    private var overflowTools: [AnnotationTool] {
        orderedTools.filter { hiddenTools.contains($0) }
    }

    var body: some View {
        HStack(spacing: 4) {
            ForEach(visibleTools, id: \.self) { tool in
                AnnotationToolbarToolButton(
                    tool: tool,
                    isActive: currentTool == tool,
                    action: { onSelect(tool) }
                )
                .contextMenu {
                    Button("Hide from Toolbar") { setHidden(tool, true) }
                }
            }

            if !overflowTools.isEmpty {
                overflowButton
            }
        }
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
            .padding(.horizontal, activeToolIsHidden ? 6 : 4)
            .frame(minWidth: 22, minHeight: 38)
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
                            onSelect(tool)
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
            .environment(\.colorScheme, .dark)
        }
    }

    private func setHidden(_ tool: AnnotationTool, _ hidden: Bool) {
        var tools = hiddenTools
        if hidden {
            tools.insert(tool)
        } else {
            tools.remove(tool)
        }
        hiddenToolsRaw = AnnotationToolVisibility.rawValue(for: tools)
        if tools.isEmpty {
            showsOverflow = false
        }
    }
}
