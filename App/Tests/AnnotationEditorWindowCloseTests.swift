import AppKit
import XCTest
import AnnotationKit
import SharedKit
@testable import Capso

@MainActor
final class AnnotationEditorWindowCloseTests: XCTestCase {
    private func makeTestImage(width: Int = 2, height: Int = 2) throws -> CGImage {
        let context = try XCTUnwrap(CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.setFillColor(CGColor(red: 1, green: 0, blue: 0, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return try XCTUnwrap(context.makeImage())
    }

    private func makeWindow(
        initialDocument: AnnotationDocument? = nil,
        onClose: @escaping () -> Void
    ) throws -> AnnotationEditorWindow {
        AnnotationEditorWindow(
            image: try makeTestImage(),
            initialDocument: initialDocument,
            screenshotOutput: ScreenshotOutputOptions(format: .png, quality: 0.85),
            screenshotFilenameTemplate: "Screenshot",
            onSave: { _ in true },
            onCopy: { _ in },
            onPin: { _, _ in },
            onClose: onClose
        )
    }

    func testRequestCloseClosesCleanEditorWithoutPrompt() throws {
        var closeCount = 0
        var confirmCount = 0
        let window = try makeWindow(onClose: { closeCount += 1 })
        window.confirmDiscard = { confirmCount += 1; return true }

        window.requestClose()

        XCTAssertEqual(closeCount, 1)
        XCTAssertEqual(confirmCount, 0)
    }

    func testRequestCloseKeepsDirtyEditorWhenDeclined() throws {
        var closeCount = 0
        let window = try makeWindow(onClose: { closeCount += 1 })
        window.document.addObject(ArrowObject(start: .zero, end: CGPoint(x: 10, y: 10)))
        window.confirmDiscard = { false }

        window.requestClose()

        XCTAssertEqual(closeCount, 0)
        XCTAssertEqual(window.document.objects.count, 1)
    }

    func testRequestCloseDiscardsWhenConfirmed() throws {
        var closeCount = 0
        let window = try makeWindow(onClose: { closeCount += 1 })
        window.document.addObject(ArrowObject(start: .zero, end: CGPoint(x: 10, y: 10)))
        window.confirmDiscard = { true }

        window.requestClose()

        XCTAssertEqual(closeCount, 1)
    }

    func testDefaultDirtyCloseShowsNonModalInWindowBannerInsteadOfBlockingAlert() throws {
        var closeCount = 0
        let window = try makeWindow(onClose: { closeCount += 1 })
        window.document.addObject(ArrowObject(start: .zero, end: CGPoint(x: 10, y: 10)))

        window.requestClose()

        XCTAssertEqual(closeCount, 0)
        XCTAssertTrue(window.closePromptState.isShowingDiscardConfirmation)
        XCTAssertNil(NSApp.modalWindow)

        window.discardAndClose()

        XCTAssertEqual(closeCount, 1)
        XCTAssertFalse(window.closePromptState.isShowingDiscardConfirmation)
    }

    func testInitialDocumentPreservesLiveVectorAnnotationsAcrossStudioHandoff() throws {
        let doc = AnnotationDocument(imageSize: CGSize(width: 2, height: 2))
        let arrow = ArrowObject(start: .zero, end: CGPoint(x: 1, y: 1))
        doc.addObject(arrow)

        let window = try makeWindow(initialDocument: doc, onClose: {})
        defer { window.close() }

        XCTAssertTrue(window.document === doc)
        XCTAssertEqual(window.document.objects.count, 1)
        XCTAssertTrue(window.document.hasUnsavedChanges)
        XCTAssertTrue(window.document.canUndo)
    }

    func testWindowShouldCloseGuardsRedTitlebarButton() throws {
        var confirmCount = 0
        let window = try makeWindow(onClose: {})
        window.document.addObject(ArrowObject(start: .zero, end: CGPoint(x: 10, y: 10)))
        window.confirmDiscard = { confirmCount += 1; return false }

        XCTAssertFalse(window.windowShouldClose(window))
        XCTAssertEqual(confirmCount, 1)

        window.document.undo()
        confirmCount = 0
        XCTAssertTrue(window.windowShouldClose(window))
        XCTAssertEqual(confirmCount, 0)
    }

    func testDirectCloseBypassesConfirmationForSaveCopyPin() throws {
        var closeCount = 0
        var confirmCount = 0
        let window = try makeWindow(onClose: { closeCount += 1 })
        window.document.addObject(ArrowObject(start: .zero, end: CGPoint(x: 10, y: 10)))
        window.confirmDiscard = { confirmCount += 1; return false }

        window.close()

        XCTAssertEqual(confirmCount, 0)
        XCTAssertEqual(closeCount, 1)
    }
}
