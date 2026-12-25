import AppKit
import CoreGraphics
import SharedKit
import XCTest
@testable import Capso

@MainActor
final class CropAreaCreationRectTests: XCTestCase {
    private let bounds = CGSize(width: 1000, height: 800)

    func testDragDownRightProducesRectFromStart() {
        let rect = CropAreaNSView.creationRect(from: CGPoint(x: 10, y: 20), to: CGPoint(x: 110, y: 70), aspectRatio: nil, in: bounds)
        XCTAssertEqual(rect, CGRect(x: 10, y: 20, width: 100, height: 50))
    }

    func testDragUpLeftIsNormalised() {
        let rect = CropAreaNSView.creationRect(from: CGPoint(x: 110, y: 70), to: CGPoint(x: 10, y: 20), aspectRatio: nil, in: bounds)
        XCTAssertEqual(rect, CGRect(x: 10, y: 20, width: 100, height: 50))
    }

    func testAspectRatioDerivesHeightFromWidthAndKeepsDirection() {
        let down = CropAreaNSView.creationRect(from: CGPoint(x: 0, y: 0), to: CGPoint(x: 200, y: 5), aspectRatio: 2, in: bounds)
        XCTAssertEqual(down, CGRect(x: 0, y: 0, width: 200, height: 100))

        let up = CropAreaNSView.creationRect(from: CGPoint(x: 0, y: 300), to: CGPoint(x: 200, y: 295), aspectRatio: 2, in: bounds)
        XCTAssertEqual(up, CGRect(x: 0, y: 200, width: 200, height: 100))
    }

    func testAspectRatioSurvivesTheImageEdge() {
        let rect = CropAreaNSView.creationRect(from: CGPoint(x: 100, y: 700), to: CGPoint(x: 400, y: 750), aspectRatio: 1, in: bounds)
        XCTAssertEqual(rect, CGRect(x: 100, y: 700, width: 100, height: 100))
    }

    func testDragPastTheEdgeStopsAtTheImage() {
        let rect = CropAreaNSView.creationRect(from: CGPoint(x: 900, y: 700), to: CGPoint(x: 1200, y: 900), aspectRatio: nil, in: bounds)
        XCTAssertEqual(rect, CGRect(x: 900, y: 700, width: 100, height: 100))
    }

    func testKeyDownIgnoresRepeatEscapeAndReturnEvents() throws {
        let view = CropAreaNSView(frame: NSRect(x: 0, y: 0, width: 200, height: 200))
        var cancelCount = 0
        var commitCount = 0
        view.onCancelRequested = { cancelCount += 1 }
        view.onCommitRequested = { commitCount += 1 }

        let repeatEscape = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [],
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            characters: "\u{1B}",
            charactersIgnoringModifiers: "\u{1B}",
            isARepeat: true,
            keyCode: 53
        ))
        view.keyDown(with: repeatEscape)
        XCTAssertEqual(cancelCount, 0, "CropAreaNSView must ignore repeat Escape events")

        let freshEscape = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [],
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            characters: "\u{1B}",
            charactersIgnoringModifiers: "\u{1B}",
            isARepeat: false,
            keyCode: 53
        ))
        view.keyDown(with: freshEscape)
        XCTAssertEqual(cancelCount, 1)

        let repeatReturn = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [],
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            characters: "\r",
            charactersIgnoringModifiers: "\r",
            isARepeat: true,
            keyCode: 36
        ))
        let repeatKeypadEnter = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [],
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            characters: "\r",
            charactersIgnoringModifiers: "\r",
            isARepeat: true,
            keyCode: 76
        ))
        view.keyDown(with: repeatReturn)
        view.keyDown(with: repeatKeypadEnter)
        XCTAssertEqual(commitCount, 0, "CropAreaNSView must ignore repeat Return/Enter events")

        let freshReturn = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [],
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            characters: "\r",
            charactersIgnoringModifiers: "\r",
            isARepeat: false,
            keyCode: 36
        ))
        view.keyDown(with: freshReturn)
        XCTAssertEqual(commitCount, 1)
    }

    func testKeyDownDoesNotStealEscapeOrCommitWhileDiscardConfirmationIsActive() throws {
        let context = try XCTUnwrap(CGContext(
            data: nil,
            width: 8,
            height: 8,
            bitsPerComponent: 8,
            bytesPerRow: 32,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        let image = try XCTUnwrap(context.makeImage())
        let window = AnnotationEditorWindow(
            image: image,
            screenshotOutput: ScreenshotOutputOptions(format: .png, quality: 0.85),
            screenshotFilenameTemplate: "Screenshot",
            onSave: { _ in true },
            onCopy: { _ in },
            onPin: { _, _ in },
            onClose: {}
        )
        defer { window.close() }

        let cropView = CropAreaNSView(frame: NSRect(x: 0, y: 0, width: 100, height: 100))
        var cancelCount = 0
        var commitCount = 0
        cropView.onCancelRequested = { cancelCount += 1 }
        cropView.onCommitRequested = { commitCount += 1 }
        window.contentView?.addSubview(cropView)
        defer { cropView.removeFromSuperview() }

        window.closePromptState.isShowingDiscardConfirmation = true
        XCTAssertFalse(cropView.acceptsFirstResponder)

        let returnEvent = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [],
            timestamp: 0,
            windowNumber: window.windowNumber,
            context: nil,
            characters: "\r",
            charactersIgnoringModifiers: "\r",
            isARepeat: false,
            keyCode: 36
        ))
        cropView.keyDown(with: returnEvent)
        XCTAssertEqual(commitCount, 0)
        XCTAssertTrue(window.closePromptState.isShowingDiscardConfirmation)

        let escapeEvent = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [],
            timestamp: 0,
            windowNumber: window.windowNumber,
            context: nil,
            characters: "\u{1B}",
            charactersIgnoringModifiers: "\u{1B}",
            isARepeat: false,
            keyCode: 53
        ))
        cropView.keyDown(with: escapeEvent)
        XCTAssertEqual(cancelCount, 0, "CropAreaNSView must not exit Crop while discard confirmation is active")
        XCTAssertFalse(window.closePromptState.isShowingDiscardConfirmation)
    }
}
