import XCTest

@testable import Capso

final class AnnotationToolbarActionLayoutTests: XCTestCase {
    func testEmptyOrderGivesDefaultOrder() {
        XCTAssertEqual(
            AnnotationToolbarActionLayout.orderedActions(from: ""),
            [.close, .drag, .copy, .pin, .save]
        )
    }

    func testSavedOrderIsKeptAndMissingActionsAreAppended() {
        XCTAssertEqual(
            AnnotationToolbarActionLayout.orderedActions(from: "save,copy"),
            [.save, .copy, .close, .drag, .pin]
        )
    }

    func testUnknownAndDuplicateValuesAreIgnored() {
        XCTAssertEqual(
            AnnotationToolbarActionLayout.orderedActions(from: "pin,share,pin,close"),
            [.pin, .close, .drag, .copy, .save]
        )
        XCTAssertEqual(AnnotationToolbarActionLayout.hiddenActions(from: "share,drag"), [.drag])
    }

    func testVisibleActionsFollowOrderWithoutHiddenOnes() {
        XCTAssertEqual(
            AnnotationToolbarActionLayout.visibleActions(orderRaw: "save,pin,copy,drag,close", hiddenRaw: "drag,close"),
            [.save, .pin, .copy]
        )
    }

    func testRawValuesRoundTrip() {
        let order: [AnnotationToolbarAction] = [.pin, .save, .close, .copy, .drag]
        XCTAssertEqual(
            AnnotationToolbarActionLayout.orderedActions(
                from: AnnotationToolbarActionLayout.rawValue(forOrder: order)
            ),
            order
        )
        XCTAssertEqual(AnnotationToolbarActionLayout.rawValue(for: [.save, .close]), "close,save")
    }
}
