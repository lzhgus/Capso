import AppKit
import CaptureKit
import HistoryKit
import SharedKit
import XCTest
@testable import Capso

@MainActor
final class ScreenshotClipboardContentTests: XCTestCase {
    func testSixthMixedCaptureEvictsOldestRecordingButKeepsItInHistory() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appending(path: "capso-overflow-\(UUID())", directoryHint: .isDirectory)
        let store = try HistoryStore(directory: directory)
        defer { try? FileManager.default.removeItem(at: directory) }
        let settings = makeSettings()
        settings.historyEnabled = true
        settings.quickAccessAutoClose = false
        settings.quickAccessCloseAfterDrag = false
        settings.screenshotClipboardContent = .image
        let history = HistoryCoordinator(settings: settings, store: store)
        let capture = CaptureCoordinator(settings: settings)
        let pasteboard = makePasteboard()
        var recordings: [RecordingPreviewWindow] = []
        defer {
            capture.closeAllQuickAccess()
            recordings.forEach { $0.close() }
        }
        var oldestID: UUID?
        var oldestURL: URL?
        for index in 0..<6 {
            if index == 5 {
                let pending = RecordingPreviewWindow(
                    thumbnail: nil, duration: "0:01", state: RecordingPreviewState(), settings: settings
                )
                CaptureCardStack.shared.add(pending)
                let whileExporting = try XCTUnwrap(pasteboard.readObjects(forClasses: [NSURL.self]) as? [URL])
                XCTAssertEqual(whileExporting.map(\.pathExtension), ["png", "mp4", "png", "mp4"])
                XCTAssertFalse(whileExporting.contains(try XCTUnwrap(oldestURL)))
                pending.close()
            }
            if index.isMultiple(of: 2) {
                let file = directory.appending(path: "clip-\(index).mp4")
                try Data([UInt8(index)]).write(to: file)
                let id = history.saveRecording(url: file, mode: .recording)
                if index == 0 {
                    oldestID = id
                    oldestURL = file
                }
                let window = RecordingPreviewWindow(
                    thumbnail: nil, duration: "0:01", state: RecordingPreviewState(), settings: settings
                )
                recordings.append(window)
                XCTAssertTrue(RecordingClipboard.copy(fileURL: file, pasteboard: pasteboard))
                window.clipboardItem = CaptureCardClipboardItem(
                    pasteboard: pasteboard, fileURL: { file },
                    shouldCloseAfterPaste: { false }, onConfirmedPaste: {}
                )
                CaptureCardStack.shared.add(window)
                CaptureCardStack.shared.publishClipboard(pasteboard)
            } else {
                let result = try makeCaptureResult()
                let id = history.saveCapture(result: result)
                XCTAssertTrue(capture.copyScreenshotToClipboard(result, entryID: id, pasteboard: pasteboard))
                capture.showQuickAccess(
                    for: result, entryID: id, autoUpload: false, pasteboard: pasteboard, includeInClipboard: true
                )
            }
        }

        XCTAssertFalse(CaptureCardStack.shared.contains(try XCTUnwrap(recordings.first)))
        XCTAssertTrue(recordings.dropFirst().allSatisfy { CaptureCardStack.shared.contains($0) })
        let files = try XCTUnwrap(pasteboard.readObjects(forClasses: [NSURL.self]) as? [URL])
        XCTAssertEqual(files.map(\.pathExtension), ["png", "mp4", "png", "mp4", "png"])
        XCTAssertFalse(files.contains(try XCTUnwrap(oldestURL)))
        XCTAssertTrue(files.allSatisfy { FileManager.default.isReadableFile(atPath: $0.path) })
        for file in files where file.pathExtension == "png" {
            try? FileManager.default.removeItem(at: file)
        }

        let deadline = ContinuousClock.now + .seconds(3)
        while try store.fetchAll().count < 6, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        let entries = try store.fetchAll()
        XCTAssertEqual(entries.count, 6)
        let evicted = try XCTUnwrap(entries.first { $0.id == oldestID })
        XCTAssertNotNil(history.fullImageURL(for: evicted))
    }

    func testDelayedAutoCopyKeepsClipboardAfterEvictionButWorksAfterDismissal() throws {
        let settings = makeSettings()
        settings.quickAccessAutoClose = false
        let stack = CaptureCardStack.shared
        let pending = RecordingPreviewWindow(
            thumbnail: nil, duration: "0:01", state: RecordingPreviewState(), settings: settings
        )
        let dismissed = RecordingPreviewWindow(
            thumbnail: nil, duration: "0:01", state: RecordingPreviewState(), settings: settings
        )
        stack.add(dismissed)
        dismissed.close()
        XCTAssertFalse(dismissed.state.wasEvicted)

        stack.add(pending)
        let newer = (0..<5).map { _ in
            let recording = RecordingPreviewWindow(
                thumbnail: nil, duration: "0:01", state: RecordingPreviewState(), settings: settings
            )
            stack.add(recording)
            return recording
        }
        defer { newer.forEach { $0.close() } }

        XCTAssertFalse(stack.contains(pending))
        XCTAssertTrue(pending.state.wasEvicted)

        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let pasteboard = makePasteboard()
        let newest = directory.appending(path: "newest.mp4")
        let delayed = directory.appending(path: "delayed.mp4")
        try Data([1]).write(to: newest)
        try Data([2]).write(to: delayed)
        XCTAssertTrue(RecordingClipboard.copy(fileURL: newest, pasteboard: pasteboard))

        XCTAssertFalse(RecordingCoordinator.copyExportedRecordingToClipboard(
            delayed, previewState: pending.state, pasteboard: pasteboard
        ))
        XCTAssertEqual(pasteboard.readObjects(forClasses: [NSURL.self]) as? [URL], [newest])

        try Data([2]).write(to: delayed)
        XCTAssertTrue(RecordingCoordinator.copyExportedRecordingToClipboard(
            delayed, previewState: dismissed.state, pasteboard: pasteboard
        ))
        XCTAssertEqual(pasteboard.readObjects(forClasses: [NSURL.self]) as? [URL], [delayed])
    }

    func testQuickAccessCopiesBothQueuedScreenshotsAsFiles() throws {
        let settings = makeSettings()
        settings.quickAccessAutoClose = false
        settings.quickAccessCloseAfterDrag = false
        settings.screenshotClipboardContent = .image
        let coordinator = CaptureCoordinator(settings: settings)
        let pasteboard = makePasteboard()
        let result = try makeCaptureResult()
        defer { coordinator.closeAllQuickAccess() }

        for _ in 0..<2 {
            let id = UUID()
            XCTAssertTrue(coordinator.copyScreenshotToClipboard(result, entryID: id, pasteboard: pasteboard))
            coordinator.showQuickAccess(
                for: result, entryID: id, autoUpload: false,
                pasteboard: pasteboard, includeInClipboard: true
            )
        }

        let files = try XCTUnwrap(pasteboard.readObjects(forClasses: [NSURL.self]) as? [URL])
        XCTAssertEqual(files.count, 2)
        XCTAssertEqual(Set(files.map(\.lastPathComponent)).count, 2)
        for file in files {
            XCTAssertTrue(FileManager.default.isReadableFile(atPath: file.path))
            XCTAssertEqual(file.pathExtension, "png")
            try? FileManager.default.removeItem(at: file)
        }
    }

    func testClosingOneCardKeepsBothQueuedScreenshotsOnClipboard() throws {
        let settings = makeSettings()
        settings.quickAccessAutoClose = false
        settings.quickAccessCloseAfterDrag = false
        settings.screenshotClipboardContent = .image
        let coordinator = CaptureCoordinator(settings: settings)
        let pasteboard = makePasteboard()
        let result = try makeCaptureResult()
        defer { coordinator.closeAllQuickAccess() }

        let cards = (0..<2).map { _ in
            let id = UUID()
            XCTAssertTrue(coordinator.copyScreenshotToClipboard(result, entryID: id, pasteboard: pasteboard))
            return coordinator.showQuickAccess(
                for: result, entryID: id, autoUpload: false, pasteboard: pasteboard, includeInClipboard: true
            )
        }
        let files = try XCTUnwrap(pasteboard.readObjects(forClasses: [NSURL.self]) as? [URL])
        XCTAssertEqual(files.count, 2)
        defer { files.forEach { try? FileManager.default.removeItem(at: $0) } }

        cards[0].onClose?()

        XCTAssertEqual(pasteboard.readObjects(forClasses: [NSURL.self]) as? [URL], files)
    }

    func testQuickAccessCopiesScreenshotAndRecordingInEitherCaptureOrder() throws {
        let directory = FileManager.default.temporaryDirectory
            .appending(path: "capso-mixed-clipboard-\(UUID())", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let recordingURL = directory.appending(path: "recording.mp4")
        try Data([1, 2, 3]).write(to: recordingURL)

        for recordingFirst in [true, false] {
            let settings = makeSettings()
            settings.quickAccessAutoClose = false
            settings.quickAccessCloseAfterDrag = false
            settings.screenshotClipboardContent = .image
            let coordinator = CaptureCoordinator(settings: settings)
            let pasteboard = makePasteboard()
            let recording = RecordingPreviewWindow(
                thumbnail: nil, duration: "0:01", state: RecordingPreviewState(), settings: settings
            )
            defer {
                coordinator.closeAllQuickAccess()
                recording.close()
            }

            func copyRecording() {
                XCTAssertTrue(RecordingClipboard.copy(fileURL: recordingURL, pasteboard: pasteboard))
                recording.clipboardItem = CaptureCardClipboardItem(
                    pasteboard: pasteboard, fileURL: { recordingURL },
                    shouldCloseAfterPaste: { false }, onConfirmedPaste: {}
                )
                CaptureCardStack.shared.add(recording)
                CaptureCardStack.shared.publishClipboard(pasteboard)
            }

            if recordingFirst { copyRecording() }
            let result = try makeCaptureResult()
            let id = UUID()
            XCTAssertTrue(coordinator.copyScreenshotToClipboard(result, entryID: id, pasteboard: pasteboard))
            coordinator.showQuickAccess(
                for: result, entryID: id, autoUpload: false, pasteboard: pasteboard, includeInClipboard: true
            )
            if !recordingFirst { copyRecording() }

            let files = try XCTUnwrap(pasteboard.readObjects(forClasses: [NSURL.self]) as? [URL])
            XCTAssertEqual(files.map(\.pathExtension), recordingFirst ? ["mp4", "png"] : ["png", "mp4"])
            for file in files where file.pathExtension == "png" {
                XCTAssertTrue(FileManager.default.isReadableFile(atPath: file.path))
                try? FileManager.default.removeItem(at: file)
            }
        }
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
            for: try makeCaptureResult(), entryID: UUID(), autoUpload: false,
            pasteboard: makePasteboard()
        )
        defer { window.orderOut(nil) }
        RunLoop.current.run(until: Date().addingTimeInterval(0.6))

        window.onSave?()
        RunLoop.current.run(until: Date().addingTimeInterval(0.5))
        XCTAssertTrue(window.isVisible)
        XCTAssertFalse(window.ignoresMouseEvents)

        settings.setExportLocation(exportRoot)
        window.onSave?()
        RunLoop.current.run(until: Date().addingTimeInterval(0.5))
        XCTAssertFalse(window.isVisible)
        let files = try FileManager.default.contentsOfDirectory(at: exportRoot, includingPropertiesForKeys: nil)
        XCTAssertTrue(files.contains { $0.pathExtension == "png" })
    }

    func testFilePathContentCopiesReadableManagedFileWithoutPreview() throws {
        let settings = makeSettings()
        settings.screenshotClipboardContent = .filePath
        settings.screenshotOutputFormat = .png
        let coordinator = CaptureCoordinator(settings: settings)
        let pasteboard = makePasteboard()

        XCTAssertTrue(coordinator.copyScreenshotToClipboard(
            try makeCaptureResult(),
            entryID: UUID(),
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
            entryID: UUID(),
            preferredFileURL: savedURL,
            pasteboard: pasteboard
        ))

        XCTAssertEqual(pasteboard.string(forType: .string), savedURL.path)
    }

    func testDefaultPostCaptureCopiesFilePathWhenPreviewIsDisabled() throws {
        let settings = makeSettings()
        settings.screenshotShowPreview = false
        settings.screenshotAutoCopy = true
        settings.screenshotAutoSave = false
        settings.screenshotClipboardContent = .filePath
        let coordinator = CaptureCoordinator(settings: settings)
        let pasteboard = makePasteboard()

        coordinator.applyDefaultPostCaptureActions(
            try makeCaptureResult(),
            entryID: UUID(),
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
        settings.screenshotAutoCopy = true
        settings.screenshotAutoSave = true
        settings.screenshotClipboardContent = .filePath
        let coordinator = CaptureCoordinator(settings: settings)
        let pasteboard = makePasteboard()

        coordinator.applyDefaultPostCaptureActions(
            try makeCaptureResult(),
            entryID: UUID(),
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

    func testQuickAccessCopyReusesAutoSaveOutputPath() throws {
        let settings = makeSettings()
        let exportDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ScreenshotClipboardQuickAccessTests", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: exportDirectory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: exportDirectory) }
        settings.setExportLocation(exportDirectory)
        settings.screenshotAutoCopy = false
        settings.screenshotAutoSave = true
        settings.screenshotClipboardContent = .filePath
        let coordinator = CaptureCoordinator(settings: settings)
        let pasteboard = makePasteboard()
        let result = try makeCaptureResult()
        let entryID = UUID()

        let savedFileURL = try XCTUnwrap(coordinator.applyDefaultPostCaptureActions(
            result,
            entryID: entryID,
            pasteboard: pasteboard
        ))
        let window = coordinator.showQuickAccess(
            for: result,
            entryID: entryID,
            autoUpload: false,
            preferredFileURL: savedFileURL,
            pasteboard: pasteboard
        )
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
        settings.screenshotAutoCopy = true
        settings.screenshotAutoSave = false
        settings.screenshotClipboardContent = .filePath
        let coordinator = CaptureCoordinator(settings: settings)
        let pasteboard = makePasteboard()
        let result = try makeCaptureResult()
        let entryID = UUID()

        coordinator.applyDefaultPostCaptureActions(
            result,
            entryID: entryID,
            pasteboard: pasteboard
        )
        let temporaryPath = try XCTUnwrap(pasteboard.string(forType: .string))
        defer { try? FileManager.default.removeItem(atPath: temporaryPath) }

        let window = coordinator.showQuickAccess(
            for: result,
            entryID: entryID,
            autoUpload: false,
            pasteboard: pasteboard
        )
        window.onSave?()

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

    func testHistoryScreenshotCopyUsesExistingReadableFilePath() throws {
        let settings = makeSettings()
        settings.screenshotClipboardContent = .filePath
        let coordinator = HistoryCoordinator(settings: settings)
        let pasteboard = makePasteboard()
        let sourceURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("capso-history-\(UUID().uuidString)")
            .appendingPathExtension("png")
        try Data([0x89, 0x50, 0x4E, 0x47]).write(to: sourceURL)
        defer { try? FileManager.default.removeItem(at: sourceURL) }

        XCTAssertTrue(coordinator.copyScreenshotToClipboard(
            try makeCaptureResult().image,
            preferredFileURL: sourceURL,
            pasteboard: pasteboard
        ))

        XCTAssertEqual(pasteboard.string(forType: .string), sourceURL.path)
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

    private func makeCaptureResult() throws -> CaptureResult {
        let context = try XCTUnwrap(CGContext(
            data: nil,
            width: 8,
            height: 6,
            bitsPerComponent: 8,
            bytesPerRow: 32,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.setFillColor(CGColor(red: 0.1, green: 0.5, blue: 0.8, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 8, height: 6))
        return CaptureResult(
            image: try XCTUnwrap(context.makeImage()),
            mode: .area,
            captureRect: CGRect(x: 0, y: 0, width: 8, height: 6),
            windowName: "Terminal",
            appName: "Agent",
            timestamp: Date(timeIntervalSince1970: 1_800),
            displayID: 1
        )
    }
}
