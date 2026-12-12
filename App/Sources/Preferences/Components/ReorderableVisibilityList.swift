import AppKit
import SwiftUI
import UniformTypeIdentifiers
import SharedKit

/// A settings card listing items in the user's order. Rows can be dragged or
/// moved with the arrow buttons, and each has a switch to show or hide the
/// item. Order and visibility are stored through a `ToolbarItemLayout` in two
/// raw strings, typically `@AppStorage` bindings.
struct ReorderableVisibilityList<Item: RawRepresentable & Hashable, Label: View>: View where Item.RawValue == String {
    let layout: ToolbarItemLayout<Item>
    @Binding var orderRaw: String
    @Binding var hiddenRaw: String
    let hint: LocalizedStringKey
    @ViewBuilder let label: (Item) -> Label

    /// The row being dragged. A reference, so the drag-end watcher below
    /// updates the same state the rows read, whichever view value it captured.
    @State private var drag = DragTracker<Item>()

    private var draggedItem: Item? {
        get { drag.item }
        nonmutating set { drag.item = newValue }
    }

    private var order: [Item] {
        layout.order(from: orderRaw)
    }

    var body: some View {
        SettingCard {
            HStack(alignment: .top, spacing: 12) {
                Text(hint)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Button("Reset") {
                    orderRaw = ""
                    hiddenRaw = ""
                }
                .controlSize(.small)
                .disabled(orderRaw.isEmpty && hiddenRaw.isEmpty)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)

            ForEach(Array(order.enumerated()), id: \.element) { index, item in
                VStack(spacing: 0) {
                    Divider()
                        .background(Color.white.opacity(0.06))
                    row(for: item, index: index)
                }
                .onDrag {
                    beginDrag(item)
                    return NSItemProvider(object: item.rawValue as NSString)
                }
                .onDrop(
                    of: [.plainText],
                    delegate: ReorderDropDelegate(target: item, draggedItem: $drag.item) { dragged, target in
                        orderRaw = layout.rawOrder(layout.moving(dragged, onto: target, in: order))
                    }
                )
            }
        }
    }

    private func row(for item: Item, index: Int) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "line.3.horizontal")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.tertiary)
            label(item)
            Spacer()
            Button { move(item, by: -1) } label: {
                Image(systemName: "chevron.up")
            }
            .buttonStyle(.borderless)
            .disabled(index == 0)
            .help("Move Up")
            Button { move(item, by: 1) } label: {
                Image(systemName: "chevron.down")
            }
            .buttonStyle(.borderless)
            .disabled(index == order.count - 1)
            .help("Move Down")
            Toggle("", isOn: visibilityBinding(for: item))
                .toggleStyle(.switch)
                .controlSize(.small)
                .labelsHidden()
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(draggedItem == item ? Color.accentColor.opacity(0.12) : Color.clear)
        .contentShape(Rectangle())
    }

    private func visibilityBinding(for item: Item) -> Binding<Bool> {
        Binding(
            get: { !layout.hidden(from: hiddenRaw).contains(item) },
            set: { hiddenRaw = layout.rawHidden(from: hiddenRaw, setting: item, hidden: !$0) }
        )
    }

    private func move(_ item: Item, by offset: Int) {
        orderRaw = layout.rawOrder(layout.moving(item, by: offset, in: order))
    }

    /// Highlights the dragged row until the mouse button is released.
    /// SwiftUI reports no drag end when a row is dropped outside the list or
    /// the drag is cancelled, so this watches the mouse buttons instead.
    private func beginDrag(_ item: Item) {
        draggedItem = item
        Task { @MainActor in
            while NSEvent.pressedMouseButtons & 1 != 0 {
                try? await Task.sleep(for: .milliseconds(100))
            }
            if draggedItem == item {
                draggedItem = nil
            }
        }
    }
}

@Observable
private final class DragTracker<Item: Hashable> {
    var item: Item?
}

/// Live reordering while a row is dragged over another row.
private struct ReorderDropDelegate<Item: Equatable>: DropDelegate {
    let target: Item
    @Binding var draggedItem: Item?
    let move: (Item, Item) -> Void

    func dropEntered(info: DropInfo) {
        guard let dragged = draggedItem, dragged != target else { return }
        withAnimation(.easeInOut(duration: 0.15)) {
            move(dragged, target)
        }
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        DropProposal(operation: .move)
    }

    func performDrop(info: DropInfo) -> Bool {
        draggedItem = nil
        return true
    }
}
