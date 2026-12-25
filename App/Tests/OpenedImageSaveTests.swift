import AppKit
import XCTest
import SharedKit
@testable import Capso

@MainActor
final class OpenedImageSaveTests: XCTestCase {
    func testHandleOpenedFileSaveWithCopyBehaviorSavesNewFileAndLeavesOriginalUntouched() async throws {
        let (coordinator, settings, exportDir) = try makeCoordinatorWithTempExport()
        defer { try? FileManager.default.removeItem(at: exportDir) }
        settings.openedImageSaveBehavior = .copy

        let originalURL = try writePNG(width: 5, height: 5, in: exportDir)
        let originalData = try Data(contentsOf: originalURL)
        let rendered = try makeTestImage(width: 9, height: 3)

        let before = try FileManager.default.contentsOfDirectory(
            at: exportDir,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        )
        let shouldCloseImmediately = coordinator.handleOpenedFileSaveAsync(
            rendered, originalURL: originalURL, sourceAppName: nil, sourceWindowTitle: nil, date: Date()
        )
        let after = try await waitForDirectoryCount(before.count + 1, in: exportDir)

        XCTAssertTrue(shouldCloseImmediately)
        XCTAssertEqual(after.count, before.count + 1)
        XCTAssertEqual(try Data(contentsOf: originalURL), originalData)
        let newFiles = after.filter { $0.lastPathComponent != originalURL.lastPathComponent }
        XCTAssertEqual(newFiles.count, 1)
        let copiedURL = try XCTUnwrap(newFiles.first)
        let copiedImage = try XCTUnwrap(ImageFileReader.image(at: copiedURL))
        XCTAssertEqual(copiedImage.width, 9)
        XCTAssertEqual(copiedImage.height, 3)
    }

    func testHandleOpenedFileSaveWithOverwriteBehaviorRewritesOriginalFileInPlace() async throws {
        let (coordinator, settings, exportDir) = try makeCoordinatorWithTempExport()
        defer { try? FileManager.default.removeItem(at: exportDir) }
        settings.openedImageSaveBehavior = .overwrite

        let originalURL = try writePNG(width: 5, height: 5, in: exportDir)
        let rendered = try makeTestImage(width: 9, height: 3)

        let (shouldCloseImmediately, didOverwrite) = try await performAsyncOverwrite(
            coordinator: coordinator,
            rendered: rendered,
            originalURL: originalURL
        )

        XCTAssertFalse(shouldCloseImmediately)
        XCTAssertTrue(didOverwrite)
        let overwritten = try XCTUnwrap(ImageFileReader.image(at: originalURL))
        XCTAssertEqual(overwritten.width, 9)
        XCTAssertEqual(overwritten.height, 3)
    }

    func testHandleOpenedFileSaveWithAskBehaviorUsesInjectedPromptOverwrite() async throws {
        let (coordinator, settings, exportDir) = try makeCoordinatorWithTempExport()
        defer { try? FileManager.default.removeItem(at: exportDir) }
        settings.openedImageSaveBehavior = .ask
        coordinator.saveChoicePrompt = { _ in .overwrite }

        let originalURL = try writePNG(width: 5, height: 5, in: exportDir)
        let rendered = try makeTestImage(width: 7, height: 2)

        let (shouldCloseImmediately, didOverwrite) = try await performAsyncOverwrite(
            coordinator: coordinator,
            rendered: rendered,
            originalURL: originalURL
        )

        XCTAssertFalse(shouldCloseImmediately)
        XCTAssertTrue(didOverwrite)
        let overwritten = try XCTUnwrap(ImageFileReader.image(at: originalURL))
        XCTAssertEqual(overwritten.width, 7)
        XCTAssertEqual(overwritten.height, 2)
    }

    func testHandleOpenedFileSaveWithAskBehaviorUsesInjectedPromptSaveAsCopy() async throws {
        let (coordinator, settings, exportDir) = try makeCoordinatorWithTempExport()
        defer { try? FileManager.default.removeItem(at: exportDir) }
        settings.openedImageSaveBehavior = .ask
        coordinator.saveChoicePrompt = { _ in .saveAsCopy }

        let originalURL = try writePNG(width: 5, height: 5, in: exportDir)
        let originalData = try Data(contentsOf: originalURL)
        let rendered = try makeTestImage(width: 6, height: 6)

        let before = try FileManager.default.contentsOfDirectory(
            at: exportDir,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        )
        let shouldCloseImmediately = coordinator.handleOpenedFileSaveAsync(
            rendered, originalURL: originalURL, sourceAppName: nil, sourceWindowTitle: nil, date: Date()
        )
        let after = try await waitForDirectoryCount(before.count + 1, in: exportDir)

        XCTAssertTrue(shouldCloseImmediately)
        XCTAssertEqual(after.count, before.count + 1)
        XCTAssertEqual(try Data(contentsOf: originalURL), originalData)
        let newFiles = after.filter { $0.lastPathComponent != originalURL.lastPathComponent }
        XCTAssertEqual(newFiles.count, 1)
        let copiedURL = try XCTUnwrap(newFiles.first)
        let copiedImage = try XCTUnwrap(ImageFileReader.image(at: copiedURL))
        XCTAssertEqual(copiedImage.width, 6)
        XCTAssertEqual(copiedImage.height, 6)
    }

    func testHandleOpenedFileSaveWithAskBehaviorCancelLeavesEverythingUntouched() throws {
        let (coordinator, settings, exportDir) = try makeCoordinatorWithTempExport()
        defer { try? FileManager.default.removeItem(at: exportDir) }
        settings.openedImageSaveBehavior = .ask
        coordinator.saveChoicePrompt = { _ in .cancel }

        let originalURL = try writePNG(width: 5, height: 5, in: exportDir)
        let originalData = try Data(contentsOf: originalURL)
        let rendered = try makeTestImage(width: 6, height: 6)

        let before = try FileManager.default.contentsOfDirectory(at: exportDir, includingPropertiesForKeys: nil)
        var overwriteCallbackInvoked = false
        let shouldCloseImmediately = coordinator.handleOpenedFileSaveAsync(
            rendered, originalURL: originalURL, sourceAppName: nil, sourceWindowTitle: nil, date: Date()
        ) { _ in
            overwriteCallbackInvoked = true
        }
        let after = try FileManager.default.contentsOfDirectory(at: exportDir, includingPropertiesForKeys: nil)

        XCTAssertFalse(shouldCloseImmediately)
        XCTAssertFalse(overwriteCallbackInvoked)
        XCTAssertEqual(after.count, before.count)
        XCTAssertEqual(try Data(contentsOf: originalURL), originalData)
    }

    func testHandleOpenedFileSaveWithOverwriteBehaviorReturnsFalseWhenWriteFails() async throws {
        let (coordinator, settings, exportDir) = try makeCoordinatorWithTempExport()
        defer { try? FileManager.default.removeItem(at: exportDir) }
        settings.openedImageSaveBehavior = .overwrite

        let originalURL = exportDir
            .appendingPathComponent("missing-subdir")
            .appendingPathComponent("original.png")
        let rendered = try makeTestImage(width: 9, height: 3)

        let (shouldCloseImmediately, didOverwrite) = try await performAsyncOverwrite(
            coordinator: coordinator,
            rendered: rendered,
            originalURL: originalURL
        )

        XCTAssertFalse(shouldCloseImmediately)
        XCTAssertFalse(didOverwrite)
    }

    func testHandleOpenedFileSaveWithAskBehaviorOverwriteReturnsFalseWhenWriteFails() async throws {
        let (coordinator, settings, exportDir) = try makeCoordinatorWithTempExport()
        defer { try? FileManager.default.removeItem(at: exportDir) }
        settings.openedImageSaveBehavior = .ask
        coordinator.saveChoicePrompt = { _ in .overwrite }

        let originalURL = exportDir
            .appendingPathComponent("missing-subdir")
            .appendingPathComponent("original.png")
        let rendered = try makeTestImage(width: 7, height: 2)

        let (shouldCloseImmediately, didOverwrite) = try await performAsyncOverwrite(
            coordinator: coordinator,
            rendered: rendered,
            originalURL: originalURL
        )

        XCTAssertFalse(shouldCloseImmediately)
        XCTAssertFalse(didOverwrite)
    }

    func testHandleOpenedFileSaveWithAskBehaviorPresentsSheetOnOwningWindowForSaveAsCopy() async throws {
        let (coordinator, settings, exportDir) = try makeCoordinatorWithTempExport()
        defer { try? FileManager.default.removeItem(at: exportDir) }
        settings.openedImageSaveBehavior = .ask

        let originalURL = try writePNG(width: 5, height: 5, in: exportDir)
        let originalData = try Data(contentsOf: originalURL)
        let rendered = try makeTestImage(width: 8, height: 4)
        let editorWindow = makeTestEditorWindow(image: rendered, settings: settings)
        defer { editorWindow.close() }

        let overwriteState = CaptureCoordinator.OverwriteOperationState()
        overwriteState.editorWindow = editorWindow

        var presentedCount = 0
        var capturedAlert: NSAlert?
        var capturedHostWindow: NSWindow?
        var capturedHandler: (@MainActor (NSApplication.ModalResponse) -> Void)?
        coordinator.presentSaveChoiceSheet = { alert, hostWindow, completion in
            presentedCount += 1
            capturedAlert = alert
            capturedHostWindow = hostWindow
            capturedHandler = completion
        }

        let before = try FileManager.default.contentsOfDirectory(
            at: exportDir,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        )

        var completionResults: [Bool] = []
        let shouldCloseImmediately = coordinator.handleOpenedFileSaveAsync(
            rendered,
            originalURL: originalURL,
            sourceAppName: nil,
            sourceWindowTitle: nil,
            date: Date(),
            overwriteState: overwriteState
        ) { didFinish in
            completionResults.append(didFinish)
        }

        XCTAssertFalse(shouldCloseImmediately, "Sheet presentation must keep editor open until user responds")
        XCTAssertEqual(presentedCount, 1)
        XCTAssertTrue(capturedHostWindow === editorWindow)
        XCTAssertTrue(overwriteState.isPromptingSaveChoice)
        XCTAssertTrue(editorWindow.exportController.isInteractionLocked)
        XCTAssertEqual(capturedAlert?.buttons.count, 3)
        XCTAssertEqual(capturedAlert?.buttons.last?.keyEquivalent, "\u{1b}")

        // Re-entrant trigger while sheet is active must be ignored.
        let reentrantResult = coordinator.handleOpenedFileSaveAsync(
            rendered,
            originalURL: originalURL,
            sourceAppName: nil,
            sourceWindowTitle: nil,
            date: Date(),
            overwriteState: overwriteState
        )
        XCTAssertFalse(reentrantResult)
        XCTAssertEqual(presentedCount, 1)

        // Choosing "Save as New Copy" unlocks editor, writes new file, and notifies completion.
        let respond = try XCTUnwrap(capturedHandler)
        respond(.alertFirstButtonReturn)

        XCTAssertFalse(overwriteState.isPromptingSaveChoice)
        XCTAssertFalse(editorWindow.exportController.isInteractionLocked)
        XCTAssertEqual(completionResults, [true])

        let after = try await waitForDirectoryCount(before.count + 1, in: exportDir)
        XCTAssertEqual(after.count, before.count + 1)
        XCTAssertEqual(try Data(contentsOf: originalURL), originalData)
    }

    func testHandleOpenedFileSaveWithAskBehaviorSheetHandlesOverwriteAndCancel() async throws {
        let (coordinator, settings, exportDir) = try makeCoordinatorWithTempExport()
        defer { try? FileManager.default.removeItem(at: exportDir) }
        settings.openedImageSaveBehavior = .ask

        let originalURL = try writePNG(width: 5, height: 5, in: exportDir)
        let originalData = try Data(contentsOf: originalURL)
        let rendered = try makeTestImage(width: 10, height: 6)
        let editorWindow = makeTestEditorWindow(image: rendered, settings: settings)
        defer { editorWindow.close() }

        let overwriteState = CaptureCoordinator.OverwriteOperationState()
        overwriteState.editorWindow = editorWindow

        var capturedHandler: (@MainActor (NSApplication.ModalResponse) -> Void)?
        coordinator.presentSaveChoiceSheet = { _, _, completion in
            capturedHandler = completion
        }

        // 1. Cancel via sheet unlocks editor, does not invoke completion, leaves file untouched.
        var cancelCallbackInvoked = false
        let shouldCloseOnCancel = coordinator.handleOpenedFileSaveAsync(
            rendered,
            originalURL: originalURL,
            sourceAppName: nil,
            sourceWindowTitle: nil,
            date: Date(),
            overwriteState: overwriteState
        ) { _ in
            cancelCallbackInvoked = true
        }
        XCTAssertFalse(shouldCloseOnCancel)
        XCTAssertTrue(editorWindow.exportController.isInteractionLocked)
        try XCTUnwrap(capturedHandler)(.alertThirdButtonReturn)
        XCTAssertFalse(overwriteState.isPromptingSaveChoice)
        XCTAssertFalse(editorWindow.exportController.isInteractionLocked)
        XCTAssertFalse(cancelCallbackInvoked)
        XCTAssertEqual(try Data(contentsOf: originalURL), originalData)

        // 2. Overwrite Original via sheet keeps editor locked during disk write, then unlocks and completes.
        let overwriteDone = expectation(description: "sheet overwrite completed")
        var didOverwriteResult: Bool?
        let shouldCloseOnOverwrite = coordinator.handleOpenedFileSaveAsync(
            rendered,
            originalURL: originalURL,
            sourceAppName: nil,
            sourceWindowTitle: nil,
            date: Date(),
            overwriteState: overwriteState
        ) { didOverwrite in
            didOverwriteResult = didOverwrite
            overwriteDone.fulfill()
        }
        XCTAssertFalse(shouldCloseOnOverwrite)
        try XCTUnwrap(capturedHandler)(.alertSecondButtonReturn)
        XCTAssertFalse(overwriteState.isPromptingSaveChoice)
        XCTAssertTrue(overwriteState.isOverwriting)
        XCTAssertTrue(editorWindow.exportController.isInteractionLocked)

        await fulfillment(of: [overwriteDone], timeout: 5.0)
        XCTAssertEqual(didOverwriteResult, true)
        XCTAssertFalse(overwriteState.isOverwriting)
        XCTAssertFalse(editorWindow.exportController.isInteractionLocked)
        let overwritten = try XCTUnwrap(ImageFileReader.image(at: originalURL))
        XCTAssertEqual(overwritten.width, 10)
        XCTAssertEqual(overwritten.height, 6)
    }

    // MARK: - Helpers

    private func makeTestEditorWindow(image: CGImage, settings: AppSettings) -> AnnotationEditorWindow {
        AnnotationEditorWindow(
            image: image,
            screenshotOutput: settings.screenshotOutputOptions,
            screenshotFilenameTemplate: settings.screenshotFilenameTemplate,
            onSave: { _ in false },
            onCopy: { _ in },
            onPin: { _, _ in },
            onClose: {}
        )
    }

    private func performAsyncOverwrite(
        coordinator: CaptureCoordinator,
        rendered: CGImage,
        originalURL: URL,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws -> (shouldCloseImmediately: Bool, didOverwrite: Bool) {
        let completed = expectation(description: "onOverwriteCompleted")
        var didOverwrite: Bool?
        let shouldCloseImmediately = coordinator.handleOpenedFileSaveAsync(
            rendered,
            originalURL: originalURL,
            sourceAppName: nil,
            sourceWindowTitle: nil,
            date: Date()
        ) { result in
            didOverwrite = result
            completed.fulfill()
        }
        await fulfillment(of: [completed], timeout: 5.0)
        let resolvedResult = try XCTUnwrap(
            didOverwrite,
            "onOverwriteCompleted did not fire before timeout",
            file: file,
            line: line
        )
        return (shouldCloseImmediately, resolvedResult)
    }

    private func waitForDirectoryCount(_ expectedCount: Int, in directory: URL) async throws -> [URL] {
        let deadline = Date().addingTimeInterval(3.0)
        while Date() < deadline {
            let contents = try FileManager.default.contentsOfDirectory(
                at: directory,
                includingPropertiesForKeys: nil,
                options: [.skipsHiddenFiles]
            )
            if contents.count >= expectedCount {
                return contents
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        return try FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        )
    }

    private func makeCoordinatorWithTempExport() throws -> (CaptureCoordinator, AppSettings, URL) {
        let suiteName = "OpenedImageSaveTests.\(UUID().uuidString)"
        let settings = AppSettings(defaults: UserDefaults(suiteName: suiteName)!)
        let exportDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("capso-openedimagesave-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: exportDir, withIntermediateDirectories: true)
        settings.setExportLocation(exportDir)
        let coordinator = CaptureCoordinator(settings: settings)
        return (coordinator, settings, exportDir)
    }

    private func makeTestImage(width: Int, height: Int) throws -> CGImage {
        let context = try XCTUnwrap(CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.setFillColor(CGColor(red: 0, green: 1, blue: 0, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return try XCTUnwrap(context.makeImage())
    }

    private func writePNG(width: Int, height: Int, in directory: URL) throws -> URL {
        let image = try makeTestImage(width: width, height: height)
        let url = directory.appendingPathComponent("original-\(UUID().uuidString)").appendingPathExtension("png")
        let data = try XCTUnwrap(ImageUtilities.pngData(from: image))
        try data.write(to: url)
        return url
    }
}
