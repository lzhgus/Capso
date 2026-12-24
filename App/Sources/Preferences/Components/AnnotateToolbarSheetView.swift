// App/Sources/Preferences/Components/AnnotateToolbarSheetView.swift
import AnnotationKit
import SharedKit
import SwiftUI

struct AnnotateToolbarSheetView: View {
    @Binding var isPresented: Bool
    @AppStorage(AppSettings.annotationHiddenToolsKey) private var hiddenToolsRaw = ""
    @AppStorage(AppSettings.annotationToolOrderKey) private var toolOrderRaw = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Annotate Window Toolbar")
                .font(.system(size: 16, weight: .semibold))

            ScrollView {
                ReorderableVisibilityList(
                    layout: AnnotationTool.toolbarLayout,
                    orderRaw: $toolOrderRaw,
                    hiddenRaw: $hiddenToolsRaw,
                    hint: "Drag tools or use the arrows to reorder them. Hidden tools move under the chevron at the end of the tool group. You can also right-click a tool in the editor to hide or show it."
                ) { tool in
                    AnnotationToolGlyph(tool: tool)
                        .frame(width: 22)
                    Text(tool.localizedToolName)
                        .font(.system(size: 13))
                }
                .padding(.vertical, 4)
            }
            .frame(height: 400)

            HStack {
                Button("Reset All") {
                    toolOrderRaw = ""
                    hiddenToolsRaw = ""
                }
                Spacer()
                Button("Done", systemImage: "checkmark") {
                    isPresented = false
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 520)
    }
}
