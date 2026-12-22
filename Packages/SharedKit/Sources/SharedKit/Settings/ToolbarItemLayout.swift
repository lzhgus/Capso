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
        guard !raw.isEmpty else { return defaultOrder }
        var seen = Set<Item>(minimumCapacity: defaultOrder.count)
        var result: [Item] = []
        result.reserveCapacity(defaultOrder.count)
        forEachItem(in: raw) { item in
            if seen.insert(item).inserted {
                result.append(item)
            }
        }
        if result.count < defaultOrder.count {
            for item in defaultOrder where !seen.contains(item) {
                result.append(item)
            }
        }
        return result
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
        guard !raw.isEmpty else { return [] }
        var result = Set<Item>()
        forEachItem(in: raw) { item in
            result.insert(item)
        }
        return result
    }

    /// The stored form of `hidden`, in default order; empty when nothing is hidden.
    public func rawHidden(_ hidden: Set<Item>) -> String {
        guard !hidden.isEmpty else { return "" }
        return defaultOrder.filter { hidden.contains($0) }.map(\.rawValue).joined(separator: ",")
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

    private func forEachItem(in raw: String, body: (Item) -> Void) {
        let utf8 = raw.utf8
        var start = utf8.startIndex
        let end = utf8.endIndex
        while start < end {
            var comma = start
            while comma < end && utf8[comma] != 0x2C { // ','
                utf8.formIndex(after: &comma)
            }
            var tokenStart = start
            var tokenEnd = comma
            while tokenStart < tokenEnd && (utf8[tokenStart] == 0x20 || utf8[tokenStart] == 0x09) {
                utf8.formIndex(after: &tokenStart)
            }
            while tokenEnd > tokenStart {
                let prev = utf8.index(before: tokenEnd)
                let b = utf8[prev]
                if b == 0x20 || b == 0x09 {
                    tokenEnd = prev
                } else {
                    break
                }
            }
            if tokenStart < tokenEnd,
               let item = Item(rawValue: String(raw[tokenStart..<tokenEnd])) {
                body(item)
            }
            start = comma < end ? utf8.index(after: comma) : end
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
