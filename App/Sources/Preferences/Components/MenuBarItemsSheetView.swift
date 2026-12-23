import SwiftUI

struct MenuBarItemsSheetView: View {
    @Binding var isPresented: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Menu Bar Items")
                .font(.system(size: 16, weight: .semibold))

            ScrollView {
                VStack(spacing: 14) {
                    ForEach(MenuBarGroup.allCases, id: \.self) { group in
                        MenuBarGroupList(group: group)
                    }
                }
                .padding(.vertical, 4)
            }
            .frame(height: 400)

            HStack {
                Button("Reset All") {
                    MenuBarGroup.resetAll(in: .standard)
                }
                Spacer()
                Button("Done") {
                    isPresented = false
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 520)
    }
}

private struct MenuBarGroupList: View {
    let group: MenuBarGroup
    @AppStorage private var orderRaw: String
    @AppStorage private var hiddenRaw: String

    init(group: MenuBarGroup) {
        self.group = group
        _orderRaw = AppStorage(wrappedValue: "", group.orderKey)
        _hiddenRaw = AppStorage(wrappedValue: "", group.hiddenKey)
    }

    private var title: LocalizedStringKey {
        switch group {
        case .allInOne: "All-in-One"
        case .screenshots: "Screenshots"
        case .tools: "Text & Translation"
        case .recording: "Recording"
        case .other: "More tools"
        }
    }

    var body: some View {
        ReorderableVisibilityList(
            layout: group.layout,
            orderRaw: Binding(
                get: { group.layout.rawOrder(group.order(from: orderRaw)) },
                set: { orderRaw = $0 }
            ),
            hiddenRaw: $hiddenRaw,
            hint: title
        ) { item in
            Text(item.localizedTitle)
                .font(.system(size: 13))
        }
    }
}
