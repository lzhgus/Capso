import AppKit
import CaptureKit
import ImageIO
import os
import SharedKit
import XCTest
@testable import Capso

@MainActor
final class ScreenshotClipboardContentTests: XCTestCase {
    func testTranslateShortcutStaysWithFocusedPreviewWhileAutoSaveIsBusy() throws {
        let settings = makeSettings()
        settings.quickAccessAutoClose = false
        let coordinator = CaptureCoordinator(settings: settings)
        let window = coordinator.showQuickAccess(
            for: try makeCaptureResult(), captureID: UUID(), autoUpload: false,
            pasteboard: makePasteboard(), isAutoSavePending: true
        )
        defer { coordinator.closeAllQuickAccess() }
        var translated = 0
        window.onTranslate = { translated += 1 }
        XCTAssertFalse(coordinator.handleQuickAccessTranslation(keyWindow: nil))
        XCTAssertTrue(coordinator.handleQuickAccessTranslation(keyWindow: window))
        XCTAssertEqual(translated, 0)
        window.finishAutoSave(url: nil, failureReason: "Unavailable")
        XCTAssertTrue(coordinator.handleQuickAccessTranslation(keyWindow: window))
        XCTAssertEqual(translated, 1)
        coordinator.closeAllQuickAccess()
        XCTAssertFalse(coordinator.handleQuickAccessTranslation(keyWindow: window))
    }

    func testQuickAccessSaveFailureKeepsPreviewAvailableForRetry() throws {
        let settings = makeSettings()
        settings.quickAccessAutoClose = false
        let exportRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("capso-save-retry-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: exportRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: exportRoot) }
        let blockedDirectory = exportRoot.appendingPathComponent("blocked")
        try Data([1]).write(to: blockedDirectory)
        settings.setExportLocation(blockedDirectory)
        let coordinator = CaptureCoordinator(settings: settings)
        let window = coordinator.showQuickAccess(
            for: try makeCaptureResult(), captureID: UUID(), autoUpload: false,
            pasteboard: makePasteboard()
        )
        defer { window.orderOut(nil) }
        RunLoop.current.run(until: Date().addingTimeInterval(0.6))

        window.onSave?()
        XCTAssertEqual(window.delivery.active, .save)
        window.onSave?()
        RunLoop.current.run(until: Date().addingTimeInterval(0.5))
        XCTAssertEqual(window.delivery.failed, .save)
        XCTAssertNotNil(window.delivery.failureReason)
        XCTAssertTrue(window.isVisible)
        XCTAssertFalse(window.ignoresMouseEvents)

        settings.setExportLocation(exportRoot)
        window.onSave?()
        window.onSave?()
        XCTAssertNil(window.delivery.failed)
        RunLoop.current.run(until: Date().addingTimeInterval(0.5))
        XCTAssertFalse(window.isVisible)
        let files = try FileManager.default.contentsOfDirectory(at: exportRoot, includingPropertiesForKeys: nil)
        XCTAssertEqual(files.filter { $0.pathExtension == "png" }.count, 1)
        XCTAssertEqual(window.delivery.succeeded, .save)
    }

    func testSaveAsRetryReopensTheFailedChoiceAndKeepsItOnCancel() async throws {
        let settings = makeSettings()
        settings.quickAccessAutoClose = false
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        settings.setExportLocation(root)
        let blocked = root.appendingPathComponent("blocked")
        try Data([1]).write(to: blocked)
        let destination = root.appendingPathComponent("selected.png")
        let coordinator = CaptureCoordinator(settings: settings)
        let window = coordinator.showQuickAccess(
            for: try makeCaptureResult(), captureID: UUID(), autoUpload: false, pasteboard: makePasteboard()
        )
        defer { window.orderOut(nil) }
        var choices = 0
        coordinator.previewSavePresentation = .init(schedule: { $0() }, chooseURL: { panel in
            choices += 1
            if choices == 1 { return blocked.appendingPathComponent("chosen.png") }
            XCTAssertEqual(panel.nameFieldStringValue, "chosen.png")
            return choices == 2 ? nil : destination
        })
        func waitForDelivery() async throws {
            for _ in 0..<200 where window.delivery.isBusy {
                try await Task.sleep(for: .milliseconds(10))
            }
            XCTAssertFalse(window.delivery.isBusy)
        }
        func retry() {
            window.delivery.retry(
                copy: { XCTFail("Unexpected copy") }, save: { XCTFail("Unexpected default save") },
                saveAs: window.onSaveAs
            )
        }

        window.onSaveAs?()
        try await waitForDelivery()
        XCTAssertEqual(window.delivery.failed, .save)
        let reason = try XCTUnwrap(window.delivery.failureReason)
        retry()
        XCTAssertEqual(choices, 2)
        XCTAssertEqual(window.delivery.failed, .save)
        XCTAssertEqual(window.delivery.failureReason, reason)
        XCTAssertFalse(window.isClosing)
        retry()
        try await waitForDelivery()
        XCTAssertEqual(choices, 3)
        XCTAssertEqual(window.delivery.succeeded, .save)
        XCTAssertFalse(try Data(contentsOf: destination).isEmpty)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path).sorted(), ["blocked", "selected.png"])
    }

    func testFilePathContentCopiesReadableManagedFileWithoutPreview() throws {
        let settings = makeSettings()
        settings.screenshotClipboardContent = .filePath
        settings.screenshotOutputFormat = .png
        let coordinator = CaptureCoordinator(settings: settings)
        let pasteboard = makePasteboard()

        XCTAssertTrue(coordinator.copyScreenshotToClipboard(
            try makeCaptureResult(),
            captureID: UUID(),
            pasteboard: pasteboard
        ))

        let path = try XCTUnwrap(pasteboard.string(forType: .string))
        defer { try? FileManager.default.removeItem(atPath: path) }
        XCTAssertTrue(path.hasPrefix("/"))
        XCTAssertEqual((path as NSString).pathExtension, "png")
        XCTAssertTrue(FileManager.default.isReadableFile(atPath: path))
    }

    func testFilePathContentPrefersSuccessfulAutoSaveOutput() throws {
        let settings = makeSettings()
        settings.screenshotClipboardContent = .filePath
        let coordinator = CaptureCoordinator(settings: settings)
        let pasteboard = makePasteboard()
        let savedURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("capso-autosave-\(UUID().uuidString)")
            .appendingPathExtension("png")
        try Data([0x89, 0x50, 0x4E, 0x47]).write(to: savedURL)
        defer { try? FileManager.default.removeItem(at: savedURL) }

        XCTAssertTrue(coordinator.copyScreenshotToClipboard(
            try makeCaptureResult(),
            captureID: UUID(),
            preferredFileURL: savedURL,
            pasteboard: pasteboard
        ))

        XCTAssertEqual(pasteboard.string(forType: .string), savedURL.path)
    }

    func testDefaultPostCaptureAlwaysCopiesImageByDefault() throws {
        let settings = makeSettings()
        settings.screenshotShowPreview = false
        settings.screenshotAutoSave = false
        let coordinator = CaptureCoordinator(settings: settings)
        let pasteboard = makePasteboard()

        let outcome = coordinator.applyDefaultPostCaptureActions(
            try makeCaptureResult(),
            captureID: UUID(),
            pasteboard: pasteboard
        )

        XCTAssertTrue(outcome.copied)
        XCTAssertNil(outcome.savedFileURL)
        XCTAssertNotNil(pasteboard.data(forType: .png))
    }

    func testDefaultPostCaptureCopiesFilePathWhenPreviewIsDisabled() throws {
        let settings = makeSettings()
        settings.screenshotShowPreview = false
        settings.screenshotAutoSave = false
        settings.screenshotClipboardContent = .filePath
        let coordinator = CaptureCoordinator(settings: settings)
        let pasteboard = makePasteboard()

        coordinator.applyDefaultPostCaptureActions(
            try makeCaptureResult(),
            captureID: UUID(),
            pasteboard: pasteboard
        )

        let path = try XCTUnwrap(pasteboard.string(forType: .string))
        defer { try? FileManager.default.removeItem(atPath: path) }
        XCTAssertTrue(FileManager.default.isReadableFile(atPath: path))
    }

    func testDefaultPostCaptureCopiesAutoSaveOutputPathWithoutDuplicateTemporaryFile() throws {
        let settings = makeSettings()
        let exportDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ScreenshotClipboardAutoSaveTests", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: exportDirectory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: exportDirectory) }
        settings.setExportLocation(exportDirectory)
        settings.screenshotShowPreview = false
        settings.screenshotAutoSave = true
        settings.screenshotClipboardContent = .filePath
        let coordinator = CaptureCoordinator(settings: settings)
        let pasteboard = makePasteboard()

        coordinator.applyDefaultPostCaptureActions(
            try makeCaptureResult(),
            captureID: UUID(),
            pasteboard: pasteboard
        )

        let copiedPath = try XCTUnwrap(pasteboard.string(forType: .string))
        defer {
            if !copiedPath.hasPrefix(exportDirectory.path) {
                try? FileManager.default.removeItem(atPath: copiedPath)
            }
        }
        let savedFiles = try FileManager.default.contentsOfDirectory(
            at: exportDirectory,
            includingPropertiesForKeys: nil
        )
        XCTAssertEqual(savedFiles.count, 1)
        XCTAssertEqual(
            URL(fileURLWithPath: copiedPath).resolvingSymlinksInPath(),
            savedFiles[0].resolvingSymlinksInPath()
        )
        XCTAssertTrue(FileManager.default.isReadableFile(atPath: copiedPath))
    }

    func testAutoSaveRecordsTheCapturesPixelScaleAsDPI() throws {
        let settings = makeSettings()
        let exportDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ScreenshotAutoSaveDPITests", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: exportDirectory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: exportDirectory) }
        settings.setExportLocation(exportDirectory)
        settings.screenshotAutoCopy = false
        settings.screenshotAutoSave = true
        let coordinator = CaptureCoordinator(settings: settings)

        // Both captures share a timestamp, so they save to the same name:
        // check each file before the next save replaces it.
        let retinaURL = try XCTUnwrap(coordinator.applyDefaultPostCaptureActions(
            try makeCaptureResult(pixelScale: 2),
            captureID: UUID(),
            pasteboard: makePasteboard()
        ).savedFileURL)
        XCTAssertEqual(ImagePixelScale.ofImageFile(at: retinaURL), 2)

        let standardURL = try XCTUnwrap(coordinator.applyDefaultPostCaptureActions(
            try makeCaptureResult(pixelScale: 1),
            captureID: UUID(),
            pasteboard: makePasteboard()
        ).savedFileURL)
        XCTAssertEqual(ImagePixelScale.ofImageFile(at: standardURL), 1)
    }

    func testQuickAccessCopyReusesAutoSaveOutputPath() throws {
        let settings = makeSettings()
        let exportDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ScreenshotClipboardQuickAccessTests", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: exportDirectory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: exportDirectory) }
        settings.setExportLocation(exportDirectory)
        settings.screenshotAutoSave = true
        settings.screenshotClipboardContent = .filePath
        let coordinator = CaptureCoordinator(settings: settings)
        let pasteboard = makePasteboard()
        let result = try makeCaptureResult()
        let captureID = UUID()

        let savedFileURL = try XCTUnwrap(coordinator.applyDefaultPostCaptureActions(
            result,
            captureID: captureID,
            pasteboard: pasteboard
        ).savedFileURL)
        let window = coordinator.showQuickAccess(
            for: result,
            captureID: captureID,
            autoUpload: false,
            preferredFileURL: savedFileURL,
            pasteboard: pasteboard
        )
        pasteboard.clearContents()
        window.onCopy?()

        XCTAssertEqual(
            URL(fileURLWithPath: try XCTUnwrap(pasteboard.string(forType: .string)))
                .resolvingSymlinksInPath(),
            savedFileURL.resolvingSymlinksInPath()
        )
    }

    func testQuickAccessSaveReplacesManagedTemporaryPathWithSavedPath() throws {
        let settings = makeSettings()
        let exportDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ScreenshotClipboardQuickAccessSaveTests", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: exportDirectory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: exportDirectory) }
        settings.setExportLocation(exportDirectory)
        settings.screenshotAutoSave = false
        settings.screenshotClipboardContent = .filePath
        let coordinator = CaptureCoordinator(settings: settings)
        let pasteboard = makePasteboard()
        let result = try makeCaptureResult()
        let captureID = UUID()

        coordinator.applyDefaultPostCaptureActions(
            result,
            captureID: captureID,
            pasteboard: pasteboard
        )
        let temporaryPath = try XCTUnwrap(pasteboard.string(forType: .string))
        defer { try? FileManager.default.removeItem(atPath: temporaryPath) }

        let window = coordinator.showQuickAccess(
            for: result,
            captureID: captureID,
            autoUpload: false,
            pasteboard: pasteboard
        )
        window.onSave?()

        let deadline = Date(timeIntervalSinceNow: 2)
        while Date() < deadline {
            if let currentPath = pasteboard.string(forType: .string),
               URL(fileURLWithPath: currentPath).resolvingSymlinksInPath()
                != URL(fileURLWithPath: temporaryPath).resolvingSymlinksInPath() {
                break
            }
            RunLoop.current.run(until: Date().addingTimeInterval(0.02))
        }

        let savedPath = try XCTUnwrap(pasteboard.string(forType: .string))
        let savedFiles = try FileManager.default.contentsOfDirectory(
            at: exportDirectory,
            includingPropertiesForKeys: nil
        )
        XCTAssertNotEqual(
            URL(fileURLWithPath: savedPath).resolvingSymlinksInPath(),
            URL(fileURLWithPath: temporaryPath).resolvingSymlinksInPath()
        )
        XCTAssertEqual(savedFiles.count, 1)
        XCTAssertEqual(
            URL(fileURLWithPath: savedPath).resolvingSymlinksInPath(),
            savedFiles[0].resolvingSymlinksInPath()
        )
        XCTAssertTrue(FileManager.default.isReadableFile(atPath: savedPath))
    }

    func testAutoSaveAndImageClipboardReuseSingleEncodeWhenFormatsMatch() throws {
        let cases: [(ScreenshotOutputFormat, ScreenshotClipboardFormat, NSPasteboard.PasteboardType)] = [
            (.png, .png, .png),
            (.jpeg, .jpeg, NSPasteboard.PasteboardType("public.jpeg")),
        ]

        for (outputFormat, clipboardFormat, expectedType) in cases {
            let exportDirectory = FileManager.default.temporaryDirectory
                .appendingPathComponent("SingleEncodeTests-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: exportDirectory, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: exportDirectory) }

            let config = CaptureCoordinator.ScreenshotDeliveryConfiguration(
                autoSave: true,
                clipboardContent: .image,
                clipboardFormat: clipboardFormat,
                outputOptions: ScreenshotOutputOptions(format: outputFormat, quality: 0.85),
                exportDirectory: exportDirectory,
                filenameTemplate: "SingleEncode"
            )

            var outputEncodeCount = 0
            var clipboardEncodeCount = 0
            let payload = CaptureCoordinator.prepareDeliveryPayload(
                for: try makeCaptureResult(),
                captureID: UUID(),
                config: config,
                encodeOutput: { image, format, quality in
                    outputEncodeCount += 1
                    return ImageEncoders.default.encode(image, format: format, quality: quality)
                },
                encodeClipboard: { _, _ in
                    clipboardEncodeCount += 1
                    return nil
                }
            )

            XCTAssertEqual(outputEncodeCount, 1)
            XCTAssertEqual(clipboardEncodeCount, 0, "Matching clipboard format must reuse the Auto-Save encoded bytes")
            let savedURL = try XCTUnwrap(payload.savedFileURL)
            let savedData = try Data(contentsOf: savedURL)
            guard case let .image(clipboardPayload)? = payload.clipboardPayload else {
                XCTFail("Expected image clipboard payload")
                return
            }
            XCTAssertEqual(clipboardPayload.pasteboardType, expectedType)
            XCTAssertEqual(clipboardPayload.data, savedData)
        }
    }

    func testAutoSaveAndImageClipboardEncodeSeparatelyWhenFormatsDiffer() throws {
        let exportDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("MismatchedEncodeTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: exportDirectory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: exportDirectory) }

        let config = CaptureCoordinator.ScreenshotDeliveryConfiguration(
            autoSave: true,
            clipboardContent: .image,
            clipboardFormat: .tiff,
            outputOptions: ScreenshotOutputOptions(format: .png, quality: 0.85),
            exportDirectory: exportDirectory,
            filenameTemplate: "MismatchEncode"
        )

        var outputEncodeCount = 0
        var clipboardEncodeCount = 0
        let payload = CaptureCoordinator.prepareDeliveryPayload(
            for: try makeCaptureResult(),
            captureID: UUID(),
            config: config,
            encodeOutput: { image, format, quality in
                outputEncodeCount += 1
                return ImageEncoders.default.encode(image, format: format, quality: quality)
            },
            encodeClipboard: { image, format in
                clipboardEncodeCount += 1
                return ScreenshotClipboard.prepareImagePayload(from: image, format: format)
            }
        )

        XCTAssertEqual(outputEncodeCount, 1)
        XCTAssertEqual(clipboardEncodeCount, 1)
        XCTAssertNotNil(payload.savedFileURL)
        guard case let .image(clipboardPayload)? = payload.clipboardPayload else {
            XCTFail("Expected image clipboard payload")
            return
        }
        XCTAssertEqual(clipboardPayload.pasteboardType, .tiff)
        XCTAssertFalse(clipboardPayload.data.isEmpty)
    }

    func testAsyncOpenedFileOverwriteDefersCloseUntilSuccessAndGuardsReentry() throws {
        let settings = makeSettings()
        settings.openedImageSaveBehavior = .overwrite
        let coordinator = CaptureCoordinator(settings: settings)
        let rendered = try makeCaptureResult().image

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("AsyncOverwrite-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        // 1. Failure path: returns false immediately so editor stays open, then reports failure and clears re-entry guard.
        let missingURL = tempDir.appendingPathComponent("missing-subdir").appendingPathComponent("shot.png")
        let state = CaptureCoordinator.OverwriteOperationState()
        let failDone = expectation(description: "overwrite failure")
        var failResult: Bool?
        let shouldCloseOnFail = coordinator.handleOpenedFileSaveAsync(
            rendered,
            originalURL: missingURL,
            sourceAppName: nil,
            sourceWindowTitle: nil,
            date: Date(),
            overwriteState: state
        ) { didOverwrite in
            failResult = didOverwrite
            failDone.fulfill()
        }
        XCTAssertFalse(shouldCloseOnFail, "Async overwrite must not close editor before write succeeds")
        XCTAssertTrue(state.isOverwriting)

        // Re-entrant trigger while in flight is ignored without starting a second write.
        var reentrantCompletionCount = 0
        let shouldCloseReentrant = coordinator.handleOpenedFileSaveAsync(
            rendered,
            originalURL: missingURL,
            sourceAppName: nil,
            sourceWindowTitle: nil,
            date: Date(),
            overwriteState: state
        ) { _ in
            reentrantCompletionCount += 1
        }
        XCTAssertFalse(shouldCloseReentrant)

        wait(for: [failDone], timeout: 2.0)
        XCTAssertEqual(failResult, false)
        XCTAssertFalse(state.isOverwriting)
        XCTAssertEqual(reentrantCompletionCount, 0)

        // 2. Success path: returns false immediately, overwrites file on disk, and reports true on @MainActor.
        let targetURL = tempDir.appendingPathComponent("original.png")
        try Data([0x00]).write(to: targetURL)
        let successDone = expectation(description: "overwrite success")
        var successResult: Bool?
        let shouldCloseOnSuccess = coordinator.handleOpenedFileSaveAsync(
            rendered,
            originalURL: targetURL,
            sourceAppName: nil,
            sourceWindowTitle: nil,
            date: Date(),
            overwriteState: state
        ) { didOverwrite in
            successResult = didOverwrite
            successDone.fulfill()
        }
        XCTAssertFalse(shouldCloseOnSuccess)
        wait(for: [successDone], timeout: 2.0)
        XCTAssertEqual(successResult, true)
        XCTAssertFalse(state.isOverwriting)
        let overwritten = try XCTUnwrap(ImageFileReader.image(at: targetURL))
        XCTAssertEqual(overwritten.width, 8)
        XCTAssertEqual(overwritten.height, 6)
    }

    func testStaleAsyncDeliveryDoesNotOverwriteNewerAsyncClipboardAndStillAutoSaves() async throws {
        let exportDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("StaleClipboardAsyncTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: exportDirectory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: exportDirectory) }

        let settings = makeSettings()
        settings.setExportLocation(exportDirectory)
        settings.screenshotShowPreview = false
        settings.screenshotAutoSave = true
        settings.screenshotClipboardContent = .image
        settings.screenshotClipboardFormat = .png
        settings.screenshotOutputFormat = .png
        settings.playShutterSound = false

        let pasteboard = makePasteboard()
        let coordinator = CaptureCoordinator(settings: settings, capturePasteboard: pasteboard)

        let enteredSlow = DispatchSemaphore(value: 0)
        let releaseSlow = DispatchSemaphore(value: 0)
        defer { releaseSlow.signal() }
        let waitForSlowStart: @Sendable () -> Bool = {
            enteredSlow.wait(timeout: .now() + 5) == .success
        }

        let slowResult = try makeCaptureResult(width: 24, height: 14, timestamp: Date(timeIntervalSince1970: 1_800))
        let fastResult = try makeCaptureResult(width: 10, height: 6, timestamp: Date(timeIntervalSince1970: 1_801))

        let slowTask = coordinator.deliverCaptureResultAsync(
            slowResult,
            action: .default,
            prepareDelivery: { result, captureID, config in
                enteredSlow.signal()
                _ = releaseSlow.wait(timeout: .now() + 5)
                return CaptureCoordinator.prepareDeliveryPayload(for: result, captureID: captureID, config: config)
            }
        )

        let slowStarted = await Task.detached {
            waitForSlowStart()
        }.value
        XCTAssertTrue(slowStarted)

        let fastTask = coordinator.deliverCaptureResultAsync(fastResult, action: .default)
        await fastTask.value

        let fastPasteboardImage = try XCTUnwrap(decodedImage(from: try XCTUnwrap(pasteboard.data(forType: .png))))
        XCTAssertEqual(fastPasteboardImage.width, 10)
        XCTAssertEqual(fastPasteboardImage.height, 6)

        releaseSlow.signal()
        await slowTask.value

        // Slow capture must NOT clobber the newer fast capture on the clipboard.
        let finalPasteboardImage = try XCTUnwrap(decodedImage(from: try XCTUnwrap(pasteboard.data(forType: .png))))
        XCTAssertEqual(finalPasteboardImage.width, 10)
        XCTAssertEqual(finalPasteboardImage.height, 6)

        // Auto-save for BOTH captures must still succeed on disk.
        let savedFiles = try FileManager.default.contentsOfDirectory(
            at: exportDirectory,
            includingPropertiesForKeys: nil
        )
        XCTAssertEqual(savedFiles.count, 2, "Stale clipboard suppression must not cancel auto-save disk writes")
        let savedDimensions = Set(savedFiles.compactMap { url -> String? in
            guard let img = ImageFileReader.image(at: url) else { return nil }
            return "\(img.width)x\(img.height)"
        })
        XCTAssertEqual(savedDimensions, ["24x14", "10x6"])
    }

    func testStaleAsyncDeliveryDoesNotOverwriteManualCopyOrExternalPasteboardWrite() async throws {
        let exportDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("StaleClipboardManualTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: exportDirectory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: exportDirectory) }

        let settings = makeSettings()
        settings.setExportLocation(exportDirectory)
        settings.screenshotShowPreview = false
        settings.screenshotAutoSave = true
        settings.screenshotClipboardContent = .image
        settings.screenshotClipboardFormat = .png
        settings.screenshotOutputFormat = .png
        settings.playShutterSound = false

        let pasteboard = makePasteboard()
        let coordinator = CaptureCoordinator(settings: settings, capturePasteboard: pasteboard)

        // 1. Slow async delivery superseded by explicit manual copyRenderedImageAsync
        let enteredSlow = DispatchSemaphore(value: 0)
        let releaseSlow = DispatchSemaphore(value: 0)
        defer { releaseSlow.signal() }
        let waitForSlowStart: @Sendable () -> Bool = {
            enteredSlow.wait(timeout: .now() + 5) == .success
        }

        let slowResult = try makeCaptureResult(width: 20, height: 12, timestamp: Date(timeIntervalSince1970: 1_900))
        let manualImage = try makeCaptureResult(width: 12, height: 8).image

        let slowTask = coordinator.deliverCaptureResultAsync(
            slowResult,
            action: .default,
            prepareDelivery: { result, captureID, config in
                enteredSlow.signal()
                _ = releaseSlow.wait(timeout: .now() + 5)
                return CaptureCoordinator.prepareDeliveryPayload(for: result, captureID: captureID, config: config)
            }
        )

        let slowStarted = await Task.detached {
            waitForSlowStart()
        }.value
        XCTAssertTrue(slowStarted)

        let manualCopyTask = coordinator.copyRenderedImageAsync(manualImage)
        await manualCopyTask.value

        releaseSlow.signal()
        await slowTask.value

        let afterManualImage = try XCTUnwrap(decodedImage(from: try XCTUnwrap(pasteboard.data(forType: .png))))
        XCTAssertEqual(afterManualImage.width, 12)
        XCTAssertEqual(afterManualImage.height, 8)
        let savedAfterManual = try FileManager.default.contentsOfDirectory(at: exportDirectory, includingPropertiesForKeys: nil)
        XCTAssertEqual(savedAfterManual.count, 1)

        // 2. Slow async delivery superseded by an external pasteboard write (changeCount bump)
        let enteredSlow2 = DispatchSemaphore(value: 0)
        let releaseSlow2 = DispatchSemaphore(value: 0)
        defer { releaseSlow2.signal() }
        let waitForSlow2Start: @Sendable () -> Bool = {
            enteredSlow2.wait(timeout: .now() + 5) == .success
        }

        let slowResult2 = try makeCaptureResult(width: 18, height: 10, timestamp: Date(timeIntervalSince1970: 1_901))
        let slowTask2 = coordinator.deliverCaptureResultAsync(
            slowResult2,
            action: .default,
            prepareDelivery: { result, captureID, config in
                enteredSlow2.signal()
                _ = releaseSlow2.wait(timeout: .now() + 5)
                return CaptureCoordinator.prepareDeliveryPayload(for: result, captureID: captureID, config: config)
            }
        )

        let slow2Started = await Task.detached {
            waitForSlow2Start()
        }.value
        XCTAssertTrue(slow2Started)

        pasteboard.clearContents()
        pasteboard.setString("external-user-copy", forType: .string)

        releaseSlow2.signal()
        await slowTask2.value

        XCTAssertEqual(pasteboard.string(forType: .string), "external-user-copy")
        XCTAssertNil(pasteboard.data(forType: .png))
        let savedAfterExternal = try FileManager.default.contentsOfDirectory(at: exportDirectory, includingPropertiesForKeys: nil)
        XCTAssertEqual(savedAfterExternal.count, 2)
    }

    func testResolvedBeautifyStyleResolvesDynamicColorsOnMainActorForBackgroundRendering() async throws {
        let settings = makeSettings()
        settings.autoBeautifyScreenshots = false
        let coordinator = CaptureCoordinator(settings: settings)
        XCTAssertNil(coordinator.resolvedBeautifyStyle(for: .default))

        settings.autoBeautifyScreenshots = true
        for excluded: CaptureCoordinator.PostCaptureAction in [.pin, .ocr, .translate, .annotate, .inlineAnnotate] {
            XCTAssertNil(coordinator.resolvedBeautifyStyle(for: excluded))
        }

        // Default BeautifySettings uses dynamic SwiftUI `.white`; resolvedBeautifyStyle must
        // convert it to a concrete sRGB color on @MainActor so background rendering is thread-safe.
        let resolved = try XCTUnwrap(coordinator.resolvedBeautifyStyle(for: .default))
        XCTAssertTrue(resolved.isEnabled)
        XCTAssertEqual(resolved.backgroundStyle, .solid)
        let nsColor = NSColor(resolved.backgroundColor)
        XCTAssertEqual(nsColor.colorSpace, .sRGB)

        let source = try makeCaptureResult(width: 32, height: 24).image
        let rendered = await Task.detached(priority: .userInitiated) {
            BeautifyRenderer.render(image: source, settings: resolved)
        }.value
        let output = try XCTUnwrap(rendered)
        XCTAssertGreaterThan(output.width, source.width)
        XCTAssertGreaterThan(output.height, source.height)
    }

    func testQuickAccessAutoSaveFailureClearsPendingShowsToastAndPreparesDragFile() async throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("QuickAccessAutoSaveFailureTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let blockedExportLocation = tempRoot.appendingPathComponent("blocked-file")
        try Data([1]).write(to: blockedExportLocation)

        let settings = makeSettings()
        settings.setExportLocation(blockedExportLocation)
        settings.screenshotShowPreview = true
        settings.screenshotAutoSave = true
        settings.quickAccessAutoClose = false
        settings.playShutterSound = false

        let dragEncodeCount = OSAllocatedUnfairLock(initialState: 0)
        let dragStore = QuickAccessDragFileStore(
            directory: tempRoot.appendingPathComponent("drag", isDirectory: true)
        ) { image in
            dragEncodeCount.withLock { $0 += 1 }
            return ImageUtilities.pngData(from: image)
        }

        let coordinator = CaptureCoordinator(settings: settings, capturePasteboard: makePasteboard())
        defer {
            coordinator.closeAllQuickAccess()
        }

        let result = try makeCaptureResult(width: 16, height: 12)
        let task = coordinator.deliverCaptureResultAsync(
            result,
            action: .default,
            dragFileStore: dragStore
        )
        await task.value

        XCTAssertTrue(coordinator.hasQuickAccess)
        XCTAssertNotNil(coordinator.toastWindow, "Auto-save failure with Quick Access preview must show failure toast")
        let preview = try XCTUnwrap(coordinator.previewStack.panels.first as? QuickAccessWindow)
        XCTAssertEqual(preview.delivery.failed, .save)
        XCTAssertNotNil(preview.delivery.failureReason)
        XCTAssertFalse(preview.delivery.isBusy)

        // Allow QuickAccessWindow entrance & QuickAccessView background drag preparation to complete.
        let deadline = Date(timeIntervalSinceNow: 3.0)
        while Date() < deadline, dragEncodeCount.withLock({ $0 }) == 0 {
            try? await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertEqual(
            dragEncodeCount.withLock { $0 },
            1,
            "QuickAccessView must trigger background drag-file preparation when background auto-save fails"
        )
    }

    func testAsyncOpenedFileOverwriteLocksEditorInteractionUntilCompletion() throws {
        let settings = makeSettings()
        settings.openedImageSaveBehavior = .overwrite
        let coordinator = CaptureCoordinator(settings: settings)
        let image = try makeCaptureResult(width: 20, height: 16).image
        let screen = try XCTUnwrap(NSScreen.main ?? NSScreen.screens.first)
        let editorWindow = AnnotationEditorWindow(
            image: image,
            anchorScreen: screen,
            screenshotOutput: settings.screenshotOutputOptions,
            screenshotFilenameTemplate: settings.screenshotFilenameTemplate,
            onSave: { _ in false },
            onCopy: { _ in },
            onPin: { _, _ in },
            onClose: {}
        )
        defer { editorWindow.close() }

        let overwriteState = CaptureCoordinator.OverwriteOperationState()
        overwriteState.editorWindow = editorWindow

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("OverwriteLockTest-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let targetURL = tempDir.appendingPathComponent("sample.png")
        try Data(ImageUtilities.pngData(from: image)!).write(to: targetURL)

        let completed = expectation(description: "Async overwrite completes and unlocks editor")
        var observedLockedDuringOverwrite = false
        let shouldCloseImmediately = coordinator.handleOpenedFileSaveAsync(
            image,
            originalURL: targetURL,
            sourceAppName: nil,
            sourceWindowTitle: nil,
            date: Date(),
            overwriteState: overwriteState
        ) { didOverwrite in
            XCTAssertTrue(didOverwrite)
            XCTAssertFalse(editorWindow.exportController.isInteractionLocked)
            completed.fulfill()
        }
        observedLockedDuringOverwrite = editorWindow.exportController.isInteractionLocked

        XCTAssertFalse(shouldCloseImmediately)
        XCTAssertTrue(observedLockedDuringOverwrite, "Editor editing must remain locked during async overwrite")
        wait(for: [completed], timeout: 3.0)
        XCTAssertFalse(editorWindow.exportController.isInteractionLocked)
    }

    func testFullscreenMetadataSnapshotDoesNotConsumeNewerPendingAction() throws {
        let settings = makeSettings()
        settings.screenshotAutoSave = false
        settings.screenshotShowPreview = false
        settings.playShutterSound = false
        let pasteboard = makePasteboard()
        let coordinator = CaptureCoordinator(settings: settings, capturePasteboard: pasteboard)

        // Simulate fullscreen capture taking its metadata snapshot before suspending.
        let fullscreenSnapshot = coordinator.takeCaptureMetadataSnapshot(sourceApplication: nil)
        XCTAssertEqual(fullscreenSnapshot.action, .default)

        // While fullscreen capture is suspended, a newer area-annotate shortcut sets pendingAction.
        coordinator.captureAreaAndAnnotate()
        XCTAssertEqual(coordinator.pendingAction, .annotate)

        // When fullscreen finishes, delivering with its snapshot must leave the newer pendingAction intact.
        let fullscreenResult = try makeCaptureResult(width: 14, height: 10)
        coordinator.handleCaptureResult(fullscreenResult, metadataSnapshot: fullscreenSnapshot)

        XCTAssertEqual(
            coordinator.pendingAction,
            .annotate,
            "Completing a snapshotted fullscreen capture must not consume a newer pendingAction"
        )
    }

    private func decodedImage(from data: Data) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        return CGImageSourceCreateImageAtIndex(source, 0, nil)
    }

    private func makeSettings() -> AppSettings {
        let suite = "ScreenshotClipboardContentTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        return AppSettings(defaults: defaults)
    }

    private func makePasteboard() -> NSPasteboard {
        let pasteboard = NSPasteboard(
            name: NSPasteboard.Name("ScreenshotClipboardContentTests.\(UUID().uuidString)")
        )
        pasteboard.clearContents()
        return pasteboard
    }

    private func makeCaptureResult(
        width: Int = 8,
        height: Int = 6,
        timestamp: Date = Date(timeIntervalSince1970: 1_800),
        pixelScale: CGFloat? = nil
    ) throws -> CaptureResult {
        let context = try XCTUnwrap(CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.setFillColor(CGColor(red: 0.1, green: 0.5, blue: 0.8, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return CaptureResult(
            image: try XCTUnwrap(context.makeImage()),
            mode: .area,
            captureRect: CGRect(x: 0, y: 0, width: width, height: height),
            windowName: "Terminal",
            appName: "Agent",
            timestamp: timestamp,
            displayID: 1,
            pixelScale: pixelScale
        )
    }
}
