import CoreGraphics
import XCTest
@testable import Capso

final class SelectedTextReaderTests: XCTestCase {
    func testCopyShortcutReleasesOnlyItsOwnCommandModifier() throws {
        var events: [CGEvent] = []
        SelectedTextReader.postCopyShortcut { events.append($0) }

        XCTAssertEqual(events.map(\.type), [.keyDown, .keyUp])
        XCTAssertEqual(events.map { $0.getIntegerValueField(.keyboardEventKeycode) }, [8, 8])
        XCTAssertEqual(events.map(\.flags), [.maskCommand, []])
        let source = try XCTUnwrap(events.first).getIntegerValueField(.eventSourceStateID)
        XCTAssertEqual(events.last?.getIntegerValueField(.eventSourceStateID), source)
        XCTAssertNotEqual(source, Int64(CGEventSourceStateID.hidSystemState.rawValue))
        XCTAssertNotEqual(source, Int64(CGEventSourceStateID.combinedSessionState.rawValue))
    }
}
