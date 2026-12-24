import AnnotationKit
import AppKit
import CaptureKit
import OCRKit
import SharedKit
import class SwiftUI.NSHostingView
import Synchronization
import XCTest
@testable import Capso

@MainActor
final class OCRSessionTests: XCTestCase {
    func testStartOCRProceedsImmediatelyWithoutBlockingPreFlightGuide() async throws {
        let context = try Context()
        defer { context.cleanUp() }
        context.settings.ocrOnboardingShown = false
        let coordinator = context.coordinator
        var recognitions = 0
        coordinator.recognize = { _, _ in
            recognitions += 1
            return []
        }

        coordinator.startOCR(image: context.image)

        let window = try XCTUnwrap(coordinator.window)
        XCTAssertTrue(window.isVisible)
        try await waitUntil { coordinator.window?.session.state == .empty }
        XCTAssertEqual(recognitions, 1)
        XCTAssertTrue(context.copies.isEmpty)
    }

    func testOCRTranslateButtonAndCommandTPassEditedTextToTranslationCoordinator() async throws {
        let context = try Context()
        defer { context.cleanUp() }
        let coordinator = context.coordinator
        let translator = TranslationCoordinator(settings: context.settings)
        defer { translator.resultWindow?.close() }
        coordinator.translationCoordinator = translator
        coordinator.recognize = { _, _ in
            [TextRegion(text: "Hello OCR", boundingBox: .zero, confidence: 1)]
        }

        coordinator.startOCR(image: context.image)
        let window = try XCTUnwrap(coordinator.window)
        let editor = try await focusedEditor(in: window)
        editor.insertText(" edited", replacementRange: editor.selectedRange())
        XCTAssertEqual(window.session.text, "Hello OCR edited")
        XCTAssertTrue(window.session.canTranslate)

        NSApp.sendEvent(try key("t", code: 17, modifiers: .command, window: window))

        let translationPanel = try XCTUnwrap(translator.resultWindow)
        XCTAssertTrue(translationPanel.isVisible)
        XCTAssertEqual(translationPanel.panelState.mode, .translating)
        XCTAssertEqual(translationPanel.panelState.composedSourceText, "Hello OCR edited")
        XCTAssertTrue(window.isVisible, "Translate handoff should keep OCR edits open")
    }

    func testOCRCommandTMatchesCharacterAcrossNonANSIKeyboardLayouts() async throws {
        let context = try Context()
        defer { context.cleanUp() }
        let coordinator = context.coordinator
        let translator = TranslationCoordinator(settings: context.settings)
        defer { translator.resultWindow?.close() }
        coordinator.translationCoordinator = translator
        coordinator.recognize = { _, _ in
            [TextRegion(text: "Layout test", boundingBox: .zero, confidence: 1)]
        }

        coordinator.startOCR(image: context.image)
        let window = try XCTUnwrap(coordinator.window)
        _ = try await focusedEditor(in: window)

        // Physical ANSI keyCode 17 with non-'t' character (e.g. Dvorak 'y') must NOT trigger Translate.
        NSApp.sendEvent(try key("y", code: 17, modifiers: .command, window: window))
        XCTAssertNil(translator.resultWindow)

        // Non-ANSI keyCode (e.g. Dvorak 't' at keyCode 40) MUST trigger Translate.
        NSApp.sendEvent(try key("t", code: 40, modifiers: .command, window: window))
        let translationPanel = try XCTUnwrap(translator.resultWindow)
        XCTAssertTrue(translationPanel.isVisible)
        XCTAssertEqual(translationPanel.panelState.composedSourceText, "Layout test")
    }

    func testImageOpensImmediatelyThenFocusesEditableTextWithoutCopying() async throws {
        let context = try Context()
        defer { context.cleanUp() }
        let coordinator = context.coordinator
        context.settings.ocrKeepLineBreaks = false
        context.settings.ocrDetectLinks = true
        let (results, response) = AsyncStream<[TextRegion]>.makeStream()
        defer { response.finish() }
        coordinator.recognize = { [expected = context.image] image, detectLinks in
            XCTAssertTrue(image === expected)
            XCTAssertTrue(detectLinks)
            var iterator = results.makeAsyncIterator()
            return await iterator.next() ?? []
        }

        let receive = coordinator.beginImageOCR(anchorScreen: context.screen)
        context.settings.ocrKeepLineBreaks = true
        context.settings.ocrDetectLinks = false
        receive(context.image)
        let window = try XCTUnwrap(coordinator.window)
        XCTAssertTrue(window.isVisible)
        XCTAssertFalse(window.firstResponder is NSTextView)
        XCTAssertTrue(context.copies.isEmpty)
        XCTAssertTrue(window.canBecomeKey)
        XCTAssertFalse(window.styleMask.contains(.nonactivatingPanel))
        let frame = window.frame
        response.yield([
            TextRegion(text: "Hello", boundingBox: .zero, confidence: 1),
            TextRegion(text: "世界 🌏", boundingBox: .zero, confidence: 1)
        ])

        let editor = try await focusedEditor(in: window)
        XCTAssertTrue(coordinator.window === window)
        XCTAssertEqual(window.frame, frame)
        XCTAssertTrue(editor.isEditable)
        XCTAssertEqual(editor.string, "Hello 世界 🌏")
        XCTAssertEqual(editor.selectedRange(), NSRange(location: 11, length: 0))
        XCTAssertTrue(context.copies.isEmpty)
    }

    func testNarrowWindowKeepsEditorSelectionAndCompositionWhenInsetsChange() async throws {
        let context = try Context()
        defer { context.cleanUp() }
        let window = OCRWindow(image: context.image, anchorScreen: context.screen)
        defer { window.close() }
        window.show()
        window.session.display([TextRegion(text: "Original", boundingBox: .zero, confidence: 1)],
                               separator: "\n", detectLinks: false)
        let editor = try await focusedEditor(in: window)
        let padding = try XCTUnwrap(editor.textContainer).lineFragmentPadding
        XCTAssertEqual(editor.textContainerInset.width + padding, 18)
        editor.setMarkedText("ni", selectedRange: NSRange(location: 2, length: 0),
                             replacementRange: editor.selectedRange())
        let marked = editor.markedRange()
        let selection = editor.selectedRange()
        window.setFrame(NSRect(origin: window.frame.origin, size: window.minSize), display: true)
        try await waitUntil { editor.textContainerInset.width + padding == 15 }
        XCTAssertTrue(window.firstResponder === editor)
        XCTAssertTrue(editor.hasMarkedText())
        XCTAssertEqual(editor.markedRange(), marked)
        XCTAssertEqual(editor.selectedRange(), selection)
        editor.insertText("你", replacementRange: editor.markedRange())
        XCTAssertEqual(window.session.text, "Original你")
    }

    func testCommandReturnCopiesEditsAndClosesOnTheWindowScreen() async throws {
        let context = try Context()
        defer { context.cleanUp() }
        let coordinator = context.coordinator
        coordinator.recognize = { _, _ in
            [TextRegion(text: "Original text", boundingBox: .zero, confidence: 1)]
        }
        coordinator.startOCR(image: context.image)
        let window = try XCTUnwrap(coordinator.window)
        let editor = try await focusedEditor(in: window)
        editor.insertText("Edited", replacementRange: NSRange(location: 0, length: 8))
        editor.setSelectedRange(NSRange(location: 0, length: 6))
        let screen = window.screen
        XCTAssertTrue(context.copies.isEmpty)

        NSApp.sendEvent(try key("\r", code: 36, modifiers: .command, window: window))

        XCTAssertEqual(context.copies, ["Edited text"])
        XCTAssertFalse(window.isVisible)
        XCTAssertNil(coordinator.window)
        let toast = try XCTUnwrap(coordinator.toastWindow)
        XCTAssertTrue(toast.isVisible)
        XCTAssertEqual(toast.screen, screen)
    }

    func testCopyKeepsEditsOnFailureAndClosesOnlyAfterWriting() async throws {
        let context = try Context()
        defer { context.cleanUp() }
        let coordinator = context.coordinator
        coordinator.recognize = { _, _ in [TextRegion(text: "First", boundingBox: .zero, confidence: 1)] }
        var writes: [String] = []
        coordinator.writeClipboard = { text in
            writes.append(text)
            return writes.count == 2
        }
        coordinator.startOCR(image: context.image)
        let window = try XCTUnwrap(coordinator.window)
        let editor = try await focusedEditor(in: window)
        editor.insertText("\nSecond", replacementRange: editor.selectedRange())
        window.session.copy()
        try await waitUntil { coordinator.toastWindow?.isVisible == true }
        XCTAssertTrue(window.isVisible)
        XCTAssertEqual(editor.string, "First\nSecond")

        window.session.copy()
        try await waitUntil { !window.isVisible }
        XCTAssertEqual(writes, ["First\nSecond", "First\nSecond"])
    }

    func testEscapeDuringRecognitionCancelsTheTaskAndDoesNotCopy() async throws {
        let context = try Context()
        defer { context.cleanUp() }
        let coordinator = context.coordinator
        let (results, stream) = AsyncStream<[TextRegion]>.makeStream()
        defer { stream.finish() }
        var started = false
        var cancelled = false
        coordinator.recognize = { _, _ in
            started = true
            var iterator = results.makeAsyncIterator()
            let regions = await iterator.next()
            cancelled = Task.isCancelled
            return regions ?? []
        }
        coordinator.startOCR(image: context.image)
        let window = try XCTUnwrap(coordinator.window)
        try await waitUntil { started }
        NSApp.sendEvent(try key("\u{1b}", code: 53, window: window))
        try await waitUntil { cancelled }
        XCTAssertFalse(window.isVisible)
        XCTAssertNil(coordinator.window)
        XCTAssertNil(coordinator.toastWindow)
        XCTAssertTrue(context.copies.isEmpty)
    }

    func testRetryKeepsTheCapturedImageAndOriginalPreferences() async throws {
        let context = try Context()
        defer { context.cleanUp() }
        let coordinator = context.coordinator
        context.settings.ocrDetectLinks = false
        context.settings.ocrKeepLineBreaks = true
        let screen = context.screen
        let image = context.image
        var captures = 0
        coordinator.captureArea = { rect, display, _ in
            XCTAssertEqual(rect, CGRect(x: 10, y: screen.frame.height - 60, width: 80, height: 40))
            XCTAssertEqual(display, screen.displayID)
            captures += 1
            return image
        }
        let reason = "Vision 100% %@\nPlease retry"
        var attempts = 0
        coordinator.recognize = { source, detectLinks in
            XCTAssertTrue(source === image)
            XCTAssertFalse(detectLinks)
            attempts += 1
            if attempts == 1 {
                throw NSError(domain: "OCRSessionTests", code: 1, userInfo: [NSLocalizedDescriptionKey: reason])
            }
            return [
                TextRegion(text: "Visit", boundingBox: .zero, confidence: 1),
                TextRegion(text: "https://example.org", boundingBox: .zero, confidence: 1, isURL: true, isQRCode: true)
            ]
        }

        try await selectArea(in: context)
        context.settings.ocrDetectLinks = true
        context.settings.ocrKeepLineBreaks = false
        try await waitUntil {
            if case .failed(let message) = coordinator.window?.session.state { return message.contains(reason) }
            return false
        }
        let window = try XCTUnwrap(coordinator.window)
        XCTAssertTrue(window.isVisible)
        XCTAssertNil(coordinator.toastWindow)
        window.session.retry()
        XCTAssertEqual(window.session.state, .recognizing)
        let editor = try await focusedEditor(in: window)
        XCTAssertTrue(coordinator.window === window)
        XCTAssertEqual(captures, 1)
        XCTAssertEqual(editor.string, "Visit\nhttps://example.org")
        XCTAssertTrue(window.session.links.isEmpty)
        XCTAssertTrue(context.copies.isEmpty)
    }

    func testClosingDuringRetryCancelsRecognitionAndSuppressesLateFeedback() async throws {
        let context = try Context()
        defer { context.cleanUp() }
        let coordinator = context.coordinator
        coordinator.recognize = { _, _ in throw CocoaError(.fileReadUnknown) }
        coordinator.startOCR(image: context.image)
        let window = try XCTUnwrap(coordinator.window)
        try await waitUntil {
            if case .failed = window.session.state { return true }
            return false
        }
        let (results, response) = AsyncStream<[TextRegion]>.makeStream()
        defer { response.finish() }
        var retrying = false
        var cancelled = false
        coordinator.recognize = { _, _ in
            retrying = true
            var iterator = results.makeAsyncIterator()
            _ = await iterator.next()
            cancelled = Task.isCancelled
            throw CocoaError(.fileReadUnknown)
        }
        window.session.retry()
        try await waitUntil { retrying }
        window.close()
        try await waitUntil { cancelled }
        XCTAssertNil(coordinator.window)
        XCTAssertNil(coordinator.toastWindow)
        XCTAssertTrue(context.copies.isEmpty)
    }

    func testLinkActionsOpenOnlyOnRequestAndLeaveTheEditedTextAlone() async throws {
        let context = try Context()
        defer { context.cleanUp() }
        let coordinator = context.coordinator
        let address = "https://example.org/guide"
        coordinator.recognize = { _, _ in
            [
                TextRegion(text: "See \(address)", boundingBox: .zero, confidence: 1, isURL: true),
                TextRegion(text: address, boundingBox: .zero, confidence: 1, isURL: true, isQRCode: true),
            ]
        }
        var opened: [URL] = []
        coordinator.openURL = { opened.append($0) }
        coordinator.startOCR(image: context.image)
        let window = try XCTUnwrap(coordinator.window)
        let editor = try await focusedEditor(in: window)
        XCTAssertEqual(editor.string, "See \(address)")
        editor.insertText(" now", replacementRange: editor.selectedRange())
        XCTAssertTrue(opened.isEmpty)
        window.session.open(try XCTUnwrap(window.session.links.first))
        XCTAssertEqual(opened.map(\.absoluteString), [address])
        XCTAssertTrue(window.isVisible)
        XCTAssertEqual(editor.string, "See \(address) now")
        XCTAssertTrue(context.copies.isEmpty)
    }

    func testEmptyRecognitionKeepsImageWindowAndCaptureFailureOnlyShowsToast() async throws {
        let context = try Context()
        defer { context.cleanUp() }
        let coordinator = context.coordinator
        coordinator.recognize = { _, _ in [] }
        coordinator.startOCR(image: context.image)
        let window = try XCTUnwrap(coordinator.window)
        try await waitUntil { window.session.state == .empty }
        XCTAssertTrue(window.isVisible)
        XCTAssertNil(coordinator.toastWindow)
        NSApp.sendEvent(try key("\r", code: 36, modifiers: .command, window: window))
        XCTAssertTrue(window.isVisible)

        coordinator.captureArea = { _, _, _ in throw CocoaError(.fileReadNoPermission) }
        try await selectArea(in: context)
        try await waitUntil { coordinator.toastWindow?.isVisible == true }
        XCTAssertFalse(window.isVisible)
        XCTAssertNil(coordinator.window)
        XCTAssertEqual(coordinator.toastWindow?.screen, context.screen)
        XCTAssertTrue(context.copies.isEmpty)
    }

    func testNewImageCancelsRecognitionAndIgnoresItsLateResult() async throws {
        let context = try Context()
        defer { context.cleanUp() }
        let coordinator = context.coordinator
        var first: CheckedContinuation<Void, Never>?
        var cancelled = false
        coordinator.recognize = { _, _ in
            await withCheckedContinuation { first = $0 }
            cancelled = Task.isCancelled
            return [TextRegion(text: "Old", boundingBox: .zero, confidence: 1)]
        }
        coordinator.startOCR(image: context.image)
        let oldWindow = try XCTUnwrap(coordinator.window)
        try await waitUntil { first != nil }
        coordinator.recognize = { _, _ in
            [TextRegion(text: "New", boundingBox: .zero, confidence: 1)]
        }
        coordinator.startOCR(image: context.image)
        first?.resume()
        let current = try XCTUnwrap(coordinator.window)
        try await waitUntil { cancelled && current.firstResponder is NSTextView }
        XCTAssertFalse(oldWindow.isVisible)
        XCTAssertTrue(current.isVisible)
        XCTAssertTrue(coordinator.window === current)
        XCTAssertEqual((current.firstResponder as? NSTextView)?.string, "New")
        XCTAssertTrue(context.copies.isEmpty)
    }

    func testLiveToolbarCaptureFailureDoesNotChangeTheNextScreenshotMetadata() async throws {
        let context = try Context()
        defer { context.cleanUp() }
        let coordinator = context.coordinator
        let capture = CaptureCoordinator(settings: context.settings)
        capture.ocrCoordinator = coordinator
        defer { capture.dismissAllInOneForTesting() }
        let selection = CGRect(x: 50, y: 100, width: 400, height: 250)
        let source = CaptureCoordinator.SourceApplication(name: "Live OCR", bundleIdentifier: "test.ocr.live")
        capture.markNextCaptureAsAutomated()
        let toolbar = try XCTUnwrap(capture.showAllInOneToolbarForTesting(
            selectionRect: selection, screen: context.screen, frozenImage: nil, sourceApplication: source
        ))
        let screen = context.screen
        context.settings.screenshotShowsCursor = true
        coordinator.captureArea = { rect, displayID, showsCursor in
            XCTAssertEqual(rect.minY, screen.frame.height - 350)
            XCTAssertEqual(displayID, screen.displayID)
            XCTAssertTrue(showsCursor)
            throw CocoaError(.fileReadNoPermission)
        }
        toolbar.onOCR?(selection)
        let concurrent = capture.takeCaptureMetadataSnapshot()
        XCTAssertEqual(concurrent.action, .default)
        XCTAssertNotEqual(concurrent.sourceApplication, source)
        XCTAssertNotNil(concurrent.automatedCaptureDeadline)
        try await waitUntil { coordinator.toastWindow?.isVisible == true }
        XCTAssertEqual(coordinator.toastWindow?.screen, screen)
        XCTAssertNil(coordinator.window)
        let next = capture.takeCaptureMetadataSnapshot()
        XCTAssertEqual(next.action, .default)
        XCTAssertNotEqual(next.sourceApplication, source)
        XCTAssertNil(next.automatedCaptureDeadline)
        XCTAssertTrue(context.copies.isEmpty)
    }

    func testPendingAnnotationRenderCannotOverrideANewerOCRRequest() async throws {
        let context = try Context()
        defer { context.cleanUp() }
        let coordinator = context.coordinator
        let capture = CaptureCoordinator(settings: context.settings)
        capture.ocrCoordinator = coordinator
        defer { capture.dismissAllInOneForTesting() }
        let selection = CGRect(x: 50, y: 100, width: 400, height: 250)
        let source = CaptureCoordinator.SourceApplication(name: "Annotated OCR", bundleIdentifier: "test.ocr.render")
        let toolbar = try XCTUnwrap(capture.showAllInOneToolbarForTesting(
            selectionRect: selection, screen: context.screen, frozenImage: context.image, sourceApplication: source
        ))
        let canvas = try XCTUnwrap(toolbar.annotationOverlay?.canvasWindow)
        var recognitions = 0
        coordinator.recognize = { [expected = context.image] image, _ in
            XCTAssertTrue(image === expected)
            recognitions += 1
            return [TextRegion(text: "Newer", boundingBox: .zero, confidence: 1)]
        }
        toolbar.onOCR?(selection)
        let concurrent = capture.takeCaptureMetadataSnapshot()
        XCTAssertEqual(concurrent.action, .default)
        XCTAssertNotEqual(concurrent.sourceApplication, source)
        coordinator.startOCR(image: context.image)
        let current = try XCTUnwrap(coordinator.window)
        let editor = try await focusedEditor(in: current)
        try await waitUntil { !canvas.isVisible }
        let next = capture.takeCaptureMetadataSnapshot()
        XCTAssertEqual(next.action, .default)
        XCTAssertNotEqual(next.sourceApplication, source)
        XCTAssertTrue(coordinator.window === current)
        XCTAssertEqual(editor.string, "Newer")
        XCTAssertEqual(recognitions, 1)
        XCTAssertTrue(context.copies.isEmpty)
    }

    func testRepeatedOCRDuringAnnotationExportKeepsTheOriginalRequest() async throws {
        let context = try Context()
        defer { context.cleanUp() }
        let capture = CaptureCoordinator(settings: context.settings)
        capture.ocrCoordinator = context.coordinator
        defer { capture.dismissAllInOneForTesting() }
        let selection = CGRect(x: 50, y: 100, width: 400, height: 250)
        let source = CaptureCoordinator.SourceApplication(name: "First export", bundleIdentifier: "test.ocr.export")
        let toolbar = try XCTUnwrap(capture.showAllInOneToolbarForTesting(
            selectionRect: selection, screen: context.screen, frozenImage: context.image, sourceApplication: source
        ))
        let canvas = try XCTUnwrap(toolbar.annotationOverlay?.canvasWindow)
        var recognitions = 0
        context.coordinator.recognize = { _, _ in
            recognitions += 1
            return []
        }

        toolbar.onOCR?(selection)
        toolbar.onOCR?(selection)
        try await waitUntil { !canvas.isVisible }
        try await waitUntil { context.coordinator.window?.session.state == .empty }
        XCTAssertEqual(recognitions, 1)
        XCTAssertNotEqual(capture.takeCaptureMetadataSnapshot().sourceApplication, source)
        XCTAssertTrue(context.copies.isEmpty)
    }

    func testUploadCompletionDoesNotDismissTheToolbarDuringAnOCRRender() async throws {
        let context = try Context()
        defer { context.cleanUp() }
        let capture = CaptureCoordinator(settings: context.settings)
        capture.ocrCoordinator = context.coordinator
        context.coordinator.recognize = { _, _ in [] }
        defer { capture.dismissAllInOneForTesting() }
        let toolbar = try XCTUnwrap(capture.showAllInOneToolbarForTesting(
            selectionRect: CGRect(x: 50, y: 100, width: 400, height: 250),
            screen: context.screen, frozenImage: context.image
        ))
        let session = try XCTUnwrap(toolbar.annotationOverlay?.session)
        let actions = try XCTUnwrap(session.actions)
        var upload: CheckedContinuation<Bool, Never>?
        toolbar.onUploadRendered = { _, _ in
            await withCheckedContinuation { upload = $0 }
        }
        defer { upload?.resume(returning: false) }
        actions.onUpload()
        try await waitUntil { upload != nil }

        let gate = PausedAnnotation()
        defer { gate.resume.signal() }
        session.document.addObject(gate)
        actions.onOCR()
        try await waitUntil { gate.started.withLock { $0 } }
        upload?.resume(returning: true)
        upload = nil
        try await waitUntil { !session.isUploading }
        XCTAssertTrue(session.isExporting)
        gate.resume.signal()
        try await waitUntil { context.coordinator.window?.session.state == .empty }
        XCTAssertTrue(context.copies.isEmpty)
    }

    func testMovingTheSelectionDuringOCRKeepsTheSourceOnlyForTheToolbarSave() async throws {
        let context = try Context()
        defer { context.cleanUp() }
        let capture = CaptureCoordinator(settings: context.settings)
        capture.ocrCoordinator = context.coordinator
        defer { capture.dismissAllInOneForTesting() }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        context.settings.setExportLocation(folder)
        context.settings.screenshotMonthlyFolders = false
        context.settings.screenshotFilenameTemplate = "Capture{source}"
        let source = CaptureCoordinator.SourceApplication(name: "Atlas", bundleIdentifier: "test.ocr.atlas")
        let selection = CGRect(x: 50, y: 100, width: 400, height: 250)
        let toolbar = try XCTUnwrap(capture.showAllInOneToolbarForTesting(
            selectionRect: selection, screen: context.screen, frozenImage: context.image, sourceApplication: source
        ))
        let overlay = try XCTUnwrap(toolbar.annotationOverlay)
        let session = try XCTUnwrap(overlay.session)
        let gate = PausedAnnotation()
        defer { gate.resume.signal() }
        session.document.addObject(gate)
        toolbar.onOCR?(selection)
        try await waitUntil { gate.started.withLock { $0 } }
        overlay.update(sourceImage: context.image, selectionRect: selection.offsetBy(dx: 10, dy: 0))
        gate.resume.signal()
        try await waitUntil { !session.isExporting }

        XCTAssertNil(context.coordinator.window)
        XCTAssertNotEqual(capture.takeCaptureMetadataSnapshot().sourceApplication, source)
        try XCTUnwrap(session.actions).onSave()
        func savedFiles() -> [URL] {
            (try? FileManager.default.contentsOfDirectory(
                at: folder, includingPropertiesForKeys: nil, options: .skipsHiddenFiles
            )) ?? []
        }
        try await waitUntil { !savedFiles().isEmpty }
        XCTAssertEqual(savedFiles().map { $0.deletingPathExtension().lastPathComponent }, ["Capture - Atlas"])
        XCTAssertTrue(context.copies.isEmpty)
    }

    func testUnavailableOCRRendererDoesNotReturnTheToolbarSourceToOrdinaryCaptures() throws {
        let context = try Context()
        defer { context.cleanUp() }
        let capture = CaptureCoordinator(settings: context.settings)
        capture.ocrCoordinator = context.coordinator
        defer { capture.dismissAllInOneForTesting() }
        let selection = CGRect(x: 50, y: 100, width: 400, height: 250)
        let source = CaptureCoordinator.SourceApplication(name: "Unavailable", bundleIdentifier: "test.ocr.nil")
        let toolbar = try XCTUnwrap(capture.showAllInOneToolbarForTesting(
            selectionRect: selection, screen: context.screen, frozenImage: context.image, sourceApplication: source
        ))
        try XCTUnwrap(toolbar.annotationOverlay).close()
        toolbar.onOCR?(selection)
        XCTAssertNil(context.coordinator.window)
        XCTAssertTrue(capture.isCaptureSelectionActive)
        XCTAssertNotEqual(capture.takeCaptureMetadataSnapshot().sourceApplication, source)
    }

    func testDelayedToolbarImageCannotReplaceMoreRecentEdits() async throws {
        let context = try Context()
        defer { context.cleanUp() }
        let coordinator = context.coordinator
        let capture = CaptureCoordinator(settings: context.settings)
        capture.ocrCoordinator = coordinator
        let result = CaptureResult(
            image: context.image, mode: .area, captureRect: CGRect(x: 0, y: 0, width: 48, height: 24),
            displayID: context.screen.displayID
        )
        var recognitions = 0
        coordinator.recognize = { _, _ in
            recognitions += 1
            return [TextRegion(text: "New", boundingBox: .zero, confidence: 1)]
        }
        let preparing = Mutex(false)
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let delivery = capture.deliverCaptureResultAsync(result, action: .ocr, imagePreparation: { image in
            preparing.withLock { $0 = true }
            _ = release.wait(timeout: .now() + 5)
            return image
        })
        try await waitUntil { preparing.withLock { $0 } }
        coordinator.startOCR(image: context.image)
        let current = try XCTUnwrap(coordinator.window)
        let editor = try await focusedEditor(in: current)
        editor.insertText(" edits", replacementRange: editor.selectedRange())
        release.signal()
        await delivery.value

        XCTAssertTrue(coordinator.window === current)
        XCTAssertTrue(current.isVisible)
        XCTAssertEqual(editor.string, "New edits")
        XCTAssertEqual(recognitions, 1)
        XCTAssertTrue(context.copies.isEmpty)
    }

    func testLateAreaCaptureCannotReplaceANewerImageSession() async throws {
        let context = try Context()
        defer { context.cleanUp() }
        let coordinator = context.coordinator
        var capture: CheckedContinuation<CGImage, Never>?
        var cancelled = false
        coordinator.captureArea = { _, _, _ in
            let image = await withCheckedContinuation { capture = $0 }
            cancelled = Task.isCancelled
            return image
        }
        var recognitions = 0
        coordinator.recognize = { _, _ in
            recognitions += 1
            return []
        }
        try await selectArea(in: context)
        try await waitUntil { capture != nil }
        coordinator.startOCR(image: context.image)
        capture?.resume(returning: context.image)
        let current = try XCTUnwrap(coordinator.window)
        try await waitUntil { cancelled && current.session.state == .empty }
        XCTAssertTrue(coordinator.window === current)
        XCTAssertEqual(recognitions, 1)
        XCTAssertNil(coordinator.toastWindow)
        XCTAssertTrue(context.copies.isEmpty)
    }

    func testSelectionCopyAndEscapeLeaveFullTextAndClipboardAlone() async throws {
        let context = try Context()
        defer { context.cleanUp() }
        let coordinator = context.coordinator
        coordinator.recognize = { _, _ in
            [TextRegion(text: "Selected words", boundingBox: .zero, confidence: 1)]
        }
        coordinator.startOCR(image: context.image)
        let window = try XCTUnwrap(coordinator.window)
        let editor = try await focusedEditor(in: window)
        editor.setSelectedRange(NSRange(location: 9, length: 5))
        // Exercise AppKit's native selection copy without touching the user's pasteboard.
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        XCTAssertFalse(window.performKeyEquivalent(with: try key("c", code: 8, modifiers: .command, window: window)))
        XCTAssertTrue(editor.writeSelection(to: pasteboard, types: editor.writablePasteboardTypes))
        XCTAssertEqual(pasteboard.string(forType: .string), "words")
        XCTAssertTrue(window.isVisible)
        NSApp.sendEvent(try key("\u{1b}", code: 53, window: window))
        XCTAssertFalse(window.isVisible)
        XCTAssertTrue(context.copies.isEmpty)
    }

    func testMarkedTextGetsEscapeBeforeTheOCRWindowCloses() async throws {
        let context = try Context()
        defer { context.cleanUp() }
        let coordinator = context.coordinator
        coordinator.recognize = { _, _ in [TextRegion(text: "Hello", boundingBox: .zero, confidence: 1)] }
        coordinator.startOCR(image: context.image)
        let window = try XCTUnwrap(coordinator.window)
        let editor = try await focusedEditor(in: window)
        editor.setMarkedText("ni", selectedRange: NSRange(location: 2, length: 0),
                             replacementRange: editor.selectedRange())
        XCTAssertTrue(editor.hasMarkedText())
        let escape = try key("\u{1b}", code: 53, window: window)
        XCTAssertFalse(window.performKeyEquivalent(with: escape))
        window.sendEvent(escape)
        XCTAssertTrue(window.isVisible)
        XCTAssertTrue(context.copies.isEmpty)
        XCTAssertFalse(editor.hasMarkedText())
        window.sendEvent(try key("\u{1b}", code: 53, window: window))
        XCTAssertFalse(window.isVisible)
        XCTAssertTrue(context.copies.isEmpty)
    }

    func testCommandReturnDoesNotConsumeKeyUpWhenTheWindowStaysOpen() async throws {
        let context = try Context()
        defer { context.cleanUp() }
        let coordinator = context.coordinator
        coordinator.recognize = { _, _ in [TextRegion(text: "Text", boundingBox: .zero, confidence: 1)] }
        coordinator.writeClipboard = { _ in false }
        coordinator.startOCR(image: context.image)
        let window = try XCTUnwrap(coordinator.window)
        let editor = try await focusedEditor(in: window)
        for text in ["Text", ""] {
            editor.insertText(text, replacementRange: NSRange(location: 0, length: editor.string.utf16.count))
            NSApp.sendEvent(try key("\r", code: 36, modifiers: .command, window: window))
            XCTAssertTrue(window.isVisible)
            let up = try key("\r", code: 36, modifiers: .command, window: window, type: .keyUp)
            XCTAssertNotNil(EscapeKeyPressSwallower.shared.handle(up))
        }
    }

    func testActivatesWhileRecognizingAndSupportsNativeSelectAllAndUndo() async throws {
        let context = try Context()
        defer { context.cleanUp() }
        let coordinator = context.coordinator
        let (results, response) = AsyncStream<[TextRegion]>.makeStream()
        defer { response.finish() }
        coordinator.recognize = { _, _ in
            var iterator = results.makeAsyncIterator()
            return await iterator.next() ?? []
        }
        coordinator.startOCR(image: context.image)
        let window = try XCTUnwrap(coordinator.window)
        try await requireKeyWindow(window)
        response.yield([TextRegion(text: "Original", boundingBox: .zero, confidence: 1)])
        let editor = try await focusedEditor(in: window)
        XCTAssertTrue(window.isKeyWindow)
        NSApp.sendEvent(try key("a", code: 0, modifiers: .command, window: window))
        XCTAssertEqual(editor.selectedRange(), NSRange(location: 0, length: 8))
        editor.insertText("Revised", replacementRange: editor.selectedRange())
        XCTAssertEqual(editor.string, "Revised")
        NSApp.sendEvent(try key("z", code: 6, modifiers: .command, window: window))
        XCTAssertEqual(editor.string, "Original")
        XCTAssertTrue(window.isVisible)
        XCTAssertTrue(context.copies.isEmpty)
    }

    func testRetryLinkAndCopyButtonsDispatchTheirVisibleActions() async throws {
        let context = try Context()
        defer { context.cleanUp() }
        let coordinator = context.coordinator
        let address = "https://example.org"
        coordinator.recognize = { _, _ in throw CocoaError(.fileReadUnknown) }
        var opened: URL?
        coordinator.openURL = { opened = $0 }
        coordinator.startOCR(image: context.image)
        let window = try XCTUnwrap(coordinator.window)
        try await requireKeyWindow(window)
        coordinator.recognize = { _, _ in
            [TextRegion(text: address, boundingBox: .zero, confidence: 1, isURL: true, isQRCode: true)]
        }
        try await press(String(localized: "Retry"), in: window)
        let editor = try await focusedEditor(in: window)
        try await press(String(localized: "QR Code"), in: window)
        try await waitUntil { opened != nil }
        XCTAssertEqual(opened?.absoluteString, address)
        editor.insertText("!", replacementRange: editor.selectedRange())
        try await press(String(localized: "Copy & Close"), in: window)
        try await waitUntil { !window.isVisible }
        XCTAssertEqual(context.copies, [address + "!"])
    }

    func testQuickAccessUsesTheSourceDisplayEvenWhenThePreviewFollowsThePointer() async throws {
        let context = try Context()
        defer { context.cleanUp() }
        let source = context.screen
        let preview = NSScreen.screens.first { $0 != source } ?? source
        context.settings.quickAccessFollowsPointer = true
        let capture = CaptureCoordinator(settings: context.settings, pointerLocation: {
            CGPoint(x: preview.frame.midX, y: preview.frame.midY)
        })
        defer { capture.closeAllQuickAccess() }
        capture.ocrCoordinator = context.coordinator
        context.coordinator.recognize = { _, _ in
            [TextRegion(text: "Quick Access", boundingBox: .zero, confidence: 1)]
        }
        let result = CaptureResult(
            image: context.image, mode: .area, captureRect: CGRect(x: 0, y: 0, width: 48, height: 24),
            displayID: source.displayID
        )
        let card = capture.showQuickAccess(for: result, captureID: UUID(), autoUpload: false)
        XCTAssertEqual(card.targetScreen, preview)
        card.onOCR?()
        let window = try XCTUnwrap(context.coordinator.window)
        let editor = try await focusedEditor(in: window)
        XCTAssertEqual(editor.string, "Quick Access")
        XCTAssertEqual(window.screen, source)
        XCTAssertTrue(context.copies.isEmpty)
    }

    func testPinnedScreenshotMenuOpensOCRWithoutClosingThePin() async throws {
        let context = try Context()
        defer { context.cleanUp() }
        let capture = CaptureCoordinator(settings: context.settings)
        capture.ocrCoordinator = context.coordinator
        context.coordinator.recognize = { image, _ in
            XCTAssertEqual(image.width, 48)
            XCTAssertEqual(image.height, 24)
            return [TextRegion(text: "From pin", boundingBox: .zero, confidence: 1)]
        }
        let pasteboard = try context.imagePasteboard()
        defer { pasteboard.releaseGlobally() }
        let existing = Set(NSApp.windows.map(ObjectIdentifier.init))
        capture.pinFromClipboard(pasteboard: pasteboard)
        await capture.waitForClipboardTasksForTesting()
        let pin = try XCTUnwrap(NSApp.windows.first {
            $0 is PinnedScreenshotWindow && !existing.contains(ObjectIdentifier($0))
        })
        defer { pin.close() }
        let menu = try XCTUnwrap(pin.contentView?.menu)
        let item = try XCTUnwrap(menu.item(withTitle: String(localized: "Extract Text")))
        menu.performActionForItem(at: menu.index(of: item))

        let window = try XCTUnwrap(context.coordinator.window)
        let editor = try await focusedEditor(in: window)
        XCTAssertEqual(window.screen, pin.screen)
        XCTAssertTrue(pin.isVisible)
        XCTAssertEqual(editor.string, "From pin")
        XCTAssertTrue(context.copies.isEmpty)
    }

    func testEditorExtractsTextFromTheRenderedImageWithoutLosingEdits() async throws {
        let context = try Context()
        defer { context.cleanUp() }
        let capture = CaptureCoordinator(settings: context.settings)
        capture.ocrCoordinator = context.coordinator
        context.coordinator.recognize = { image, _ in
            let pixels = NSBitmapImageRep(cgImage: image)
            let center = try XCTUnwrap(pixels.colorAt(x: image.width / 2, y: image.height / 2)?.usingColorSpace(.sRGB))
            XCTAssertGreaterThan(center.redComponent, center.greenComponent)
            XCTAssertEqual(center.alphaComponent, 1)
            return [TextRegion(text: "From editor", boundingBox: .zero, confidence: 1)]
        }
        let pasteboard = try context.imagePasteboard()
        defer { pasteboard.releaseGlobally() }
        capture.editClipboardImage(pasteboard: pasteboard)
        await capture.waitForClipboardTasksForTesting()
        let editor = try XCTUnwrap(capture.annotationWindow)
        defer { editor.close() }
        editor.document.addObject(RectangleObject(
            rect: CGRect(x: 2, y: 2, width: 44, height: 20),
            style: StrokeStyle(color: .red, filled: true)
        ))
        let gate = PausedAnnotation()
        defer { gate.resume.signal() }
        editor.document.addObject(gate)

        try await requireKeyWindow(editor)
        try await press(String(localized: "Extract Text"), in: editor)
        try await waitUntil { gate.started.withLock { $0 } }
        // A previous upload can finish while the editor is still rendering for OCR.
        let host = try XCTUnwrap(editor.contentView as? NSHostingView<AnnotationEditorView>)
        host.rootView.onUploadFinished()
        XCTAssertTrue(editor.isVisible)
        gate.resume.signal()
        try await waitUntil { context.coordinator.window?.firstResponder is NSTextView }

        let window = try XCTUnwrap(context.coordinator.window)
        XCTAssertEqual(window.screen, editor.screen)
        XCTAssertTrue(editor.isVisible)
        XCTAssertTrue(editor.document.hasUnsavedChanges)
        XCTAssertEqual((window.firstResponder as? NSTextView)?.string, "From editor")
        XCTAssertTrue(context.copies.isEmpty)
    }

    private func selectArea(in context: Context) async throws {
        let existing = Set(NSApp.windows.map(ObjectIdentifier.init))
        context.coordinator.startAreaOCR()
        func overlay() -> CaptureOverlayWindow? {
            NSApp.windows.compactMap { $0 as? CaptureOverlayWindow }.first {
                !existing.contains(ObjectIdentifier($0)) && $0.isVisible && $0.screen == context.screen
            }
        }
        try await waitUntil { overlay() != nil }
        let selection = try XCTUnwrap(overlay())
        selection.onAreaSelected?(CGRect(x: 10, y: 20, width: 80, height: 40), context.screen)
        XCTAssertFalse(selection.isVisible)
    }

    private func focusedEditor(
        in window: OCRWindow, file: StaticString = #filePath, line: UInt = #line
    ) async throws -> NSTextView {
        try await waitUntil({ window.firstResponder is NSTextView }, file: file, line: line)
        return try XCTUnwrap(window.firstResponder as? NSTextView, file: file, line: line)
    }

    private func requireKeyWindow(_ window: NSWindow) async throws {
        let deadline = ContinuousClock.now + .seconds(2)
        while !window.isKeyWindow && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        try XCTSkipUnless(NSApp.isActive, "AppKit needs an active desktop for menu events and accessibility buttons.")
        XCTAssertTrue(window.isKeyWindow)
    }

    private func press(_ label: String, in window: NSWindow) async throws {
        func findButton(_ element: AnyObject) -> AnyObject? {
            if element.accessibilityRole?() == .button, element.accessibilityLabel?() == label { return element }
            for child in element.accessibilityChildren?() ?? [] {
                if let match = findButton(child as AnyObject) { return match }
            }
            return nil
        }
        try await waitUntil { findButton(window) != nil }
        let button = try XCTUnwrap(findButton(window), "Missing button \(label)")
        XCTAssertTrue(button.accessibilityPerformPress?() == true)
    }

    private func key(
        _ characters: String, code: UInt16, modifiers: NSEvent.ModifierFlags = [], window: NSWindow,
        type: NSEvent.EventType = .keyDown
    ) throws -> NSEvent {
        try XCTUnwrap(NSEvent.keyEvent(
            with: type, location: .zero, modifierFlags: modifiers, timestamp: 0,
            windowNumber: window.windowNumber, context: nil, characters: characters,
            charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code
        ))
    }

    private final class PausedAnnotation: AnnotationObject {
        let id = ObjectID()
        let bounds = CGRect(x: 0, y: 0, width: 2, height: 2)
        let started = Mutex(false)
        let resume = DispatchSemaphore(value: 0)
        var style: StrokeStyle {
            get { StrokeStyle() }
            set {}
        }
        func hitTest(point: CGPoint, threshold: CGFloat) -> Bool { false }
        func move(by delta: CGSize) {}
        func copy() -> any AnnotationObject { self }

        func render(in context: CGContext) {
            // Pause only the first detached export. Canvas drawing and the subsequent Save stay live.
            guard !Thread.isMainThread, started.withLock({ first in
                defer { first = true }
                return !first
            }) else { return }
            _ = resume.wait(timeout: .now() + 5)
        }
    }

    @MainActor
    private final class Context {
        let suite = "OCRSessionTests.\(UUID().uuidString)"
        let settings: AppSettings
        let coordinator: OCRCoordinator
        let screen: NSScreen
        let image: CGImage
        var copies: [String] = []

        init() throws {
            screen = try XCTUnwrap(NSScreen.main ?? NSScreen.screens.first)
            let bitmap = try XCTUnwrap(CGContext(
                data: nil, width: 48, height: 24, bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ))
            image = try XCTUnwrap(bitmap.makeImage())
            settings = AppSettings(defaults: try XCTUnwrap(UserDefaults(suiteName: suite)))
            settings.ocrOnboardingShown = true
            coordinator = OCRCoordinator(settings: settings)
            coordinator.writeClipboard = { [weak self] text in
                self?.copies.append(text)
                return true
            }
        }

        func imagePasteboard() throws -> NSPasteboard {
            let png = try XCTUnwrap(NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]))
            let pasteboard = NSPasteboard.withUniqueName()
            pasteboard.setData(png, forType: .png)
            return pasteboard
        }

        func cleanUp() {
            coordinator.window?.close()
            coordinator.toastWindow?.orderOut(nil)
            UserDefaults.standard.removePersistentDomain(forName: suite)
        }
    }

    private func waitUntil(_ condition: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        while !condition() {
            guard ContinuousClock.now < deadline else {
                XCTFail("Timed out waiting for the OCR window", file: file, line: line)
                return
            }
            try await Task.sleep(for: .milliseconds(10))
        }
    }
}
