import XCTest
@testable import Capso

final class OpenEditorAfterCaptureTests: XCTestCase {
    private typealias Action = CaptureCoordinator.PostCaptureAction

    func testRegularCaptureOpensEditorWhenEnabled() {
        XCTAssertEqual(Action.resolved(.default, opensEditorAfterCapture: true, isAutomated: false), .annotate)
    }

    func testRegularCaptureKeepsUsualFlowWhenDisabled() {
        XCTAssertEqual(Action.resolved(.default, opensEditorAfterCapture: false, isAutomated: false), .default)
    }

    func testAutomatedCaptureNeverOpensEditor() {
        XCTAssertEqual(Action.resolved(.default, opensEditorAfterCapture: true, isAutomated: true), .default)
    }

    func testExplicitActionsAreKept() {
        let actions: [Action] = [.clipboard, .annotate, .inlineAnnotate, .ocr, .pin, .save, .share]
        for action in actions {
            XCTAssertEqual(Action.resolved(action, opensEditorAfterCapture: true, isAutomated: false), action)
        }
    }

    func testEditorFlowSkipsRawImageSideEffects() {
        // The editor flow is the Capture Area & Annotate one: no Quick Access,
        // auto-copy, auto-save or auto-upload, and no history entry for the
        // raw capture.
        let action = Action.resolved(.default, opensEditorAfterCapture: true, isAutomated: false)
        XCTAssertFalse(action.savesOriginalCaptureToHistory)
    }
}
