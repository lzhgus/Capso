import Foundation

/// The user's order and visibility of a fixed set of toolbar items, stored as
/// two comma-separated lists of raw values so they can be bound with
/// `@AppStorage` and update every toolbar live.
///
/// Reading is forgiving: unknown and duplicate values are ignored, and items
/// missing from the stored order (for example, ones added in a later version)
/// are appended after the stored ones in their default order, so every item
/// always appears exactly once. Writing an order that equals the default, or
/// an empty hidden set, stores an empty string.
public struct ToolbarItemLayout<Item: RawRepresentable & Hashable> where Item.RawValue == String {
    /// Every item in its default order.
    public let defaultOrder: [Item]

    public init(defaultOrder: [Item]) {
        self.defaultOrder = defaultOrder
    }

    // MARK: Order

    /// The items in the stored order, then any items missing from it.
    public func order(from raw: String) -> [Item] {
        var seen = Set<Item>()
        var result: [Item] = []
        for item in items(in: raw) where seen.insert(item).inserted {
            result.append(item)
        }
        return result + defaultOrder.filter { !seen.contains($0) }
    }

    /// The stored form of `order`; empty when it is the default order.
    public func rawOrder(_ order: [Item]) -> String {
        order == defaultOrder ? "" : order.map(\.rawValue).joined(separator: ",")
    }

    /// `order` with `item` moved by `offset` positions, clamped to the ends.
    public func moving(_ item: Item, by offset: Int, in order: [Item]) -> [Item] {
        guard let from = order.firstIndex(of: item) else { return order }
        let to = min(max(from + offset, 0), order.count - 1)
        return moving(from: from, to: to, in: order)
    }

    /// `order` with `item` moved to the position of `target`.
    public func moving(_ item: Item, onto target: Item, in order: [Item]) -> [Item] {
        guard let from = order.firstIndex(of: item),
              let to = order.firstIndex(of: target) else { return order }
        return moving(from: from, to: to, in: order)
    }

    // MARK: Visibility

    /// The hidden items stored in `raw`.
    public func hidden(from raw: String) -> Set<Item> {
        Set(items(in: raw))
    }

    /// The stored form of `hidden`, in default order; empty when nothing is hidden.
    public func rawHidden(_ hidden: Set<Item>) -> String {
        defaultOrder.filter { hidden.contains($0) }.map(\.rawValue).joined(separator: ",")
    }

    /// The stored hidden list with `item` hidden or shown.
    public func rawHidden(from raw: String, setting item: Item, hidden isHidden: Bool) -> String {
        var hidden = hidden(from: raw)
        if isHidden {
            hidden.insert(item)
        } else {
            hidden.remove(item)
        }
        return rawHidden(hidden)
    }

    // MARK: Private

    private func items(in raw: String) -> [Item] {
        raw.split(separator: ",").compactMap {
            Item(rawValue: $0.trimmingCharacters(in: .whitespaces))
        }
    }

    private func moving(from: Int, to: Int, in order: [Item]) -> [Item] {
        guard from != to else { return order }
        var result = order
        let item = result.remove(at: from)
        result.insert(item, at: to)
        return result
    }
}

extension ToolbarItemLayout: Sendable where Item: Sendable {}
