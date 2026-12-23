import Testing
@testable import SharedKit

@Suite("ToolbarItemLayout")
struct ToolbarItemLayoutTests {
    enum Item: String, CaseIterable {
        case a, b, c, d
    }

    let layout = ToolbarItemLayout(defaultOrder: Item.allCases)

    @Test("An empty order is the default order")
    func emptyOrder() {
        #expect(layout.order(from: "") == [.a, .b, .c, .d])
    }

    @Test("Unknown and duplicate values are ignored")
    func unknownAndDuplicates() {
        #expect(layout.order(from: "c,zzz,a,c,,a") == [.c, .a, .b, .d])
        #expect(layout.hidden(from: "b,zzz,b") == [.b])
    }

    @Test("Items missing from the stored order are appended in default order")
    func newItemsAreAppended() {
        // Stored by a version that only knew a, b and c, in a custom order.
        #expect(layout.order(from: "c,a,b") == [.c, .a, .b, .d])
        #expect(layout.order(from: "d") == [.d, .a, .b, .c])
    }

    @Test("External items in raw never drop missing defaultOrder items")
    func externalItemsDoNotDropDefaultItems() {
        let subsetLayout = ToolbarItemLayout<Item>(defaultOrder: [.a, .b])
        #expect(subsetLayout.order(from: "c,d") == [.c, .d, .a, .b])
        #expect(subsetLayout.order(from: "c,a,d") == [.c, .a, .d, .b])
    }

    @Test("Order round-trips, and the default order is stored as empty")
    func orderRoundTrip() {
        let custom: [Item] = [.d, .b, .a, .c]
        #expect(layout.order(from: layout.rawOrder(custom)) == custom)
        #expect(layout.rawOrder(Item.allCases) == "")
    }

    @Test("Hidden items round-trip in default order")
    func hiddenRoundTrip() {
        let raw = layout.rawHidden([.d, .a])
        #expect(raw == "a,d")
        #expect(layout.hidden(from: raw) == [.a, .d])
        #expect(layout.rawHidden([]) == "")
    }

    @Test("Hiding and showing an item updates the stored list")
    func toggleHidden() {
        #expect(layout.rawHidden(from: "", setting: .c, hidden: true) == "c")
        #expect(layout.rawHidden(from: "a,c", setting: .a, hidden: false) == "c")
        #expect(layout.rawHidden(from: "zzz", setting: .b, hidden: true) == "b")
    }

    @Test("Moving by an offset clamps to the ends")
    func moveByOffset() {
        let order = Item.allCases
        #expect(layout.moving(.b, by: -1, in: order) == [.b, .a, .c, .d])
        #expect(layout.moving(.a, by: -1, in: order) == order)
        #expect(layout.moving(.c, by: 5, in: order) == [.a, .b, .d, .c])
    }

    @Test("Moving onto another item takes its position")
    func moveOnto() {
        let order = Item.allCases
        #expect(layout.moving(.a, onto: .c, in: order) == [.b, .c, .a, .d])
        #expect(layout.moving(.d, onto: .b, in: order) == [.a, .d, .b, .c])
        #expect(layout.moving(.b, onto: .b, in: order) == order)
    }
}
