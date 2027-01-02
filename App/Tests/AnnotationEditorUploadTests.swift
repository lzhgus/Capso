import AppKit
import AnnotationKit
import CaptureKit
import ExportKit
import HistoryKit
import enum RecordingKit.RecordingFormat
@testable import ShareKit
import SharedKit
import SQLite3
import UserNotifications
import XCTest
import SwiftUI
@testable import Capso

@MainActor
final class AnnotationEditorUploadTests: XCTestCase {
    func testEditorCaptureAndRecordingUploadsSuppressOnlyCancellationMessages() async {
        XCTAssertNil(CaptureCoordinator.uploadFailureMessage(CancellationError()))
        XCTAssertNil(CaptureCoordinator.uploadFailureMessage(URLError(.cancelled)))
        XCTAssertNil(CaptureCoordinator.uploadFailureMessage(ExportError.cancelled))
        let error = ShareError.unknown("Transfer failed")
        XCTAssertEqual(CaptureCoordinator.uploadFailureMessage(error), "Transfer failed")
        let message = await Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return CaptureCoordinator.uploadFailureMessage(error)
        }.value
        XCTAssertNil(message)
    }

    func testAutomaticFailureUsesAuthorizedNotificationOnly() async {
        let activity = UploadActivity()
        activity.automatic = true
        var events: [String] = []
        let notifications = CaptureNotificationDelivery(
            authorizationStatus: { events.append("status"); return .authorized },
            authorize: { XCTFail("Already authorized"); return true },
            send: { request in
                events.append("send")
                XCTAssertEqual(request.content.title, String(localized: "Cloud share failed"))
                XCTAssertEqual(request.content.body, String(localized: "Cloud credentials are invalid."))
            },
            showFailure: { _ in XCTFail("Duplicate toast") }
        )
        await notifications.uploadFailed(ShareError.invalidCredentials, activity: activity)?.value
        XCTAssertEqual(events, ["status", "send"])
    }

    func testAutomaticFailureFallsBackOnceWhenDeniedOrDeliveryFails() async {
        for status in [UNAuthorizationStatus.denied, .authorized] {
            var events: [String] = []
            let notifications = CaptureNotificationDelivery(
                authorizationStatus: { status },
                authorize: { XCTFail("Permission already decided"); return false },
                send: { _ in events.append("send"); throw URLError(.unknown) },
                showFailure: { text in
                    events.append("toast")
                    XCTAssertFalse(text.isEmpty)
                }
            )
            let activity = UploadActivity()
            activity.automatic = true
            await notifications.uploadFailed(ShareError.quotaExceeded, activity: activity)?.value
            XCTAssertEqual(events, status == .authorized ? ["send", "toast"] : ["toast"])
        }
    }

    func testUnansweredNotificationPromptDoesNotDelayOrRepeatFailure() async throws {
        for granted in [true, false] {
            let activity = UploadActivity()
            activity.automatic = true
            let prompt = PendingUpload()
            defer { prompt.finish(false) }
            var events: [String] = []
            let notifications = CaptureNotificationDelivery(
                authorizationStatus: { .notDetermined },
                authorize: {
                    events.append("prompt")
                    let answer = await prompt.run()
                    events.append("answered")
                    return answer
                },
                send: { _ in XCTFail("This failure was already shown") },
                showFailure: { _ in events.append("toast") }
            )
            let delivery = notifications.uploadFailed(ShareError.invalidCredentials, activity: activity)
            var finished = false
            Task {
                await delivery?.value
                finished = true
            }
            try await waitUntil { prompt.count == 1 && finished }
            XCTAssertEqual(events, ["toast", "prompt"])
            prompt.finish(granted)
            try await waitUntil { events.contains("answered") }
            XCTAssertEqual(events, ["toast", "prompt", "answered"])
        }
    }

    func testAutomaticFailureShowsOnlyExactS3Reasons() async {
        let activity = UploadActivity()
        activity.automatic = true
        var messages: [String] = []
        let notifications = CaptureNotificationDelivery(
            authorizationStatus: { .authorized },
            authorize: { XCTFail("Already authorized"); return false },
            send: { request in
                messages.append(request.content.body)
                throw URLError(.unknown)
            },
            showFailure: { messages.append($0) }
        )
        for reason in ["Bucket not found — verify the bucket name in Cloud Share settings", "Invalid S3 endpoint URL"] {
            messages.removeAll()
            await notifications.uploadFailed(ShareError.unknown(reason), activity: activity)?.value
            XCTAssertEqual(messages, [reason, String(localized: "Upload failed: \(reason)")])
            messages.removeAll()
            await notifications.uploadFailed(ShareError.unknown(reason + ": /private/example"), activity: activity)?.value
            XCTAssertEqual(messages, ["", String(localized: "Cloud share failed")])
        }
    }

    func testStorageServerFailureKeepsOnlyTheSafeExplanation() async {
        let activity = UploadActivity()
        activity.automatic = true
        let reason = String(localized: "The server couldn’t complete the request. Try again.")
        var messages: [String] = []
        let notifications = CaptureNotificationDelivery(
            authorizationStatus: { .authorized },
            authorize: { XCTFail("Already authorized"); return false },
            send: { request in
                messages.append(request.content.body)
                throw URLError(.unknown)
            },
            showFailure: { messages.append($0) }
        )
        await notifications.uploadFailed(ShareError.serverFailure, activity: activity)?.value
        XCTAssertEqual(messages, [reason, String(localized: "Upload failed: \(reason)")])
    }

    func testAutomaticFailureDoesNotExposeStorageDetails() async {
        let raw = "https://example.invalid/files?key=secret-123 /Users/test/private.mov"
        let errors: [Error] = [
            ShareError.network(underlying: raw), ShareError.invalidURLPrefix(reason: raw),
            ShareError.unknown(raw), NSError(domain: "test", code: 1, userInfo: [NSLocalizedDescriptionKey: raw])
        ]
        var messages: [String] = []
        let notifications = CaptureNotificationDelivery(
            authorizationStatus: { .authorized },
            authorize: { XCTFail("Already authorized"); return false },
            send: { request in
                messages.append(request.content.title + request.content.body)
                throw ShareError.unknown(raw)
            },
            showFailure: { messages.append($0) }
        )
        let activity = UploadActivity()
        activity.automatic = true
        for error in errors {
            await notifications.uploadFailed(error, activity: activity)?.value
        }
        XCTAssertEqual(messages.count, 2 * errors.count)
        for message in messages {
            XCTAssertFalse(message.isEmpty)
            for token in ["example.invalid", "secret-123", "private.mov"] {
                XCTAssertFalse(message.contains(token))
            }
        }
    }

    func testCancelledAndCloudFailuresDoNotSendAgain() async {
        let notifications = CaptureNotificationDelivery(
            authorizationStatus: { XCTFail("Unexpected status lookup"); return .denied },
            authorize: { XCTFail("Unexpected authorization"); return false },
            send: { _ in XCTFail("Unexpected notification") },
            showFailure: { _ in XCTFail("Unexpected fallback") }
        )
        let activity = UploadActivity()
        activity.automatic = true
        for error: Error in [CancellationError(), URLError(.cancelled), ExportError.cancelled] {
            XCTAssertNil(notifications.uploadFailed(error, activity: activity))
        }
        await Task {
            withUnsafeCurrentTask { $0?.cancel() }
            XCTAssertNil(notifications.uploadFailed(ShareError.quotaExceeded, activity: activity))
        }.value
        var count = 0
        activity.backgroundNotices = CloudUploadNotices { _, _ in count += 1 }
        XCTAssertNil(notifications.uploadFailed(ShareError.quotaExceeded, activity: activity))
        XCTAssertEqual(count, 1)
    }

    func testManualFailureAndSuccessDoNotUseAutomaticFallback() async {
        var attempts = 0
        let notifications = CaptureNotificationDelivery(
            authorizationStatus: { XCTFail("Unexpected status lookup"); return .denied },
            authorize: { attempts += 1; return false },
            send: { _ in XCTFail("Denied") },
            showFailure: { _ in XCTFail("Unexpected fallback") }
        )
        await notifications.uploadFailed(ShareError.invalidCredentials, activity: UploadActivity())?.value
        await notifications.post(title: "Done", body: "Copied").value
        XCTAssertEqual(attempts, 2)
    }

    func testAutomaticFailureFallbackForScreenshotVideoAndGIF() async throws {
        let fixture = try Fixture(destination: StubDestination(fails: true))
        defer { fixture.tearDown() }
        let history = fixture.history
        let share = try XCTUnwrap(fixture.capture.shareCoordinator)
        history.shareCoordinator = share
        history.settings.cloudShareAutoUploadEnabled = true
        let recorder = RecordingCoordinator(settings: history.settings)
        recorder.historyCoordinator = history
        var messages: [String] = []
        let notifications = CaptureNotificationDelivery(
            authorizationStatus: { .denied },
            authorize: { XCTFail("Already denied"); return false },
            send: { _ in XCTFail("Denied") },
            showFailure: { messages.append($0) }
        )
        let image = CaptureResult(image: try makeImage(), mode: .area, captureRect: .zero)
        let id = UUID()
        fixture.capture.performShareAfterCapture(result: image, entryID: id, coord: share,
                                                 automatic: true, notifications: notifications)
        try await waitUntil { messages.count == 1 && history.uploads[id] == nil }
        let missing = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        for (index, format) in [RecordingKit.RecordingFormat.video, .gif].enumerated() {
            let entry = UUID()
            recorder.startAutomaticUploadIfNeeded(url: missing, format: format, entryID: entry,
                                                   notifications: notifications)
            try await waitUntil { messages.count == index + 2 && history.uploads[entry] == nil }
        }
        XCTAssertEqual(messages.count, 3)
    }

    func testCaptureInFlightAndHistoryUseOneTransferAndCancelTogether() async throws {
        let gate = PendingUpload()
        let fixture = try Fixture(destination: StubDestination(fails: false, gate: gate))
        defer { gate.finish(false); fixture.tearDown() }
        let history = fixture.history
        let coordinator = try XCTUnwrap(fixture.capture.shareCoordinator)
        history.shareCoordinator = coordinator
        let entry = try await savedEntry(in: fixture)
        let result = CaptureResult(image: try makeImage(), mode: .area, captureRect: .zero)
        fixture.capture.performShareAfterCapture(result: result, entryID: entry.id, coord: coordinator)
        let quickAccess = history.uploadHandle(for: entry.id)
        let editor = EditorUploads(source: quickAccess)
        let activity = try XCTUnwrap(quickAccess.activity)
        try await waitUntil { gate.count == 1 && activity.progress != nil }
        history.startUpload(entry) { XCTFail("Unexpected failure: \($0)") }
        let card = try XCTUnwrap(history.uploadActivity(for: entry.id))
        XCTAssertTrue(activity === card)
        XCTAssertTrue(editor.handle(edited: false).activity === card)
        XCTAssertNil(editor.handle(edited: true).activity)
        XCTAssertEqual(card.progress?.fraction, 0.3)
        // Both controls are clicked before either view has been refreshed.
        quickAccess.activity?.cancel()
        card.cancel()
        gate.finish(true)
        do { _ = try await activity.value(); XCTFail("Unexpected completion") }
        catch is CancellationError {}
        XCTAssertEqual(gate.count, 1)
        XCTAssertNil(history.uploads[entry.id])
        XCTAssertNil(try fixture.store.fetchAll().first?.cloudURL)
    }

    func testHistoryFirstSharesProgressAndReplacementUsesANewTransfer() async throws {
        let gate = PendingUpload()
        let fixture = try Fixture(destination: StubDestination(fails: false, gate: gate))
        defer { gate.finish(false); fixture.tearDown() }
        let history = fixture.history
        history.shareCoordinator = fixture.capture.shareCoordinator
        let entry = try await savedEntry(in: fixture)
        let original = history.uploadHandle(for: entry.id)
        history.startUpload(entry) { XCTFail("Unexpected failure: \($0)") }
        let first = try XCTUnwrap(original.activity)
        let duplicate = original.start { _ in
            XCTFail("A second transfer started")
            throw CancellationError()
        }
        XCTAssertTrue(first === duplicate)
        try await waitUntil { gate.count == 1 && first.progress != nil }
        let replaced = await history.replaceImage(for: entry, with: try makeImage(width: 45), pixelScale: 1).value
        XCTAssertTrue(replaced)
        gate.finish(true)
        _ = try await first.value()
        XCTAssertNil(try fixture.store.fetchAll().first?.cloudURL)
        history.startUpload(entry) { XCTFail("Unexpected failure: \($0)") }
        let second = try XCTUnwrap(history.uploads[entry.id])
        XCTAssertNil(original.activity)
        try await waitUntil { gate.count == 2 }
        gate.finish(true)
        _ = try await second.value()
        XCTAssertNotNil(try fixture.store.fetchAll().first?.cloudURL)
    }

    func testSavedRevisionAndEditorDraftRetireOnlyTheInFlightOriginal() async throws {
        for draft in [false, true] {
            let destination = DelayedUploadDestination()
            let fixture = try Fixture(destination: destination)
            defer { destination.releaseAll(); fixture.tearDown() }
            let history = fixture.history
            let entry = try await savedEntry(in: fixture)
            let source = history.uploadHandle(for: entry.id)
            let editor = EditorUploads(source: source)
            let originalCoordinator = ShareCoordinator(pasteboard: fixture.board, destination: destination, copiesLinkWhenUploadStarts: { true })
            history.shareCoordinator = originalCoordinator
            let capture = CaptureResult(image: try makeImage(), mode: .area, captureRect: .zero)
            fixture.capture.performShareAfterCapture(result: capture, entryID: entry.id, coord: originalCoordinator)
            let original = try XCTUnwrap(source.activity)
            try await destination.waitFor("first upload request") { destination.keys.count == 1 }
            let replacement = ShareCoordinator(pasteboard: fixture.board, destination: destination)
            history.shareCoordinator = replacement
            let image = try makeImage(width: 45)
            let edited: UploadActivity
            if draft {
                let handle = editor.handle(edited: true)
                XCTAssertFalse(try XCTUnwrap(original.task).isCancelled)
                edited = handle.start { activity in
                    try await EditedImageUpload.upload(
                        image, pixelScale: 1, output: .init(format: .png, quality: 1),
                        using: replacement, progress: activity.report
                    )
                }
                XCTAssertTrue(edited === handle.start { _ in throw CancellationError() })
                XCTAssertTrue(edited === history.uploadActivity(for: entry))
            } else {
                let saved = await history.replaceImage(for: entry, with: image, pixelScale: 1).value
                XCTAssertTrue(saved)
                XCTAssertFalse(try XCTUnwrap(original.task).isCancelled)
                XCTAssertNil(history.uploadActivity(for: entry))
                history.startUpload(entry) { XCTFail("Unexpected error: \($0)") }
                edited = try XCTUnwrap(history.uploadActivity(for: entry))
            }
            XCTAssertTrue(try XCTUnwrap(original.task).isCancelled)
            try await destination.waitFor("second upload request") { destination.keys.count == 2 }
            destination.finish(1)
            let url = try await edited.value()
            destination.finish(0)
            do { _ = try await original.value(); XCTFail("Original was published") }
            catch is CancellationError {}
            try await destination.waitFor("remote cleanup") { !destination.deleted.isEmpty }
            XCTAssertEqual(destination.deleted, [destination.keys[0]])
            XCTAssertEqual(destination.keys.count, 2)
            XCTAssertEqual(url.lastPathComponent, destination.keys[1])
            XCTAssertEqual(fixture.board.string(forType: .string), url.absoluteString)
            XCTAssertEqual(try fixture.store.fetchAll().first?.cloudURL, draft ? nil : url.absoluteString)
        }
    }

    func testImageCommitSurvivesImmediateCancellationAndRespectsPreviousLinkChoice() async throws {
        for removeOld in [false, true] {
            let destination = DelayedUploadDestination()
            let fixture = try Fixture(destination: destination)
            defer { destination.releaseAll(); fixture.tearDown() }
            let history = fixture.history
            history.shareCoordinator = fixture.capture.shareCoordinator
            var entry = try await savedEntry(in: fixture)
            entry.cloudURL = "https://example.invalid/previous.png"
            let activity = history.uploadHandle(for: entry.id).start { transfer in
                let link = try await history.uploadEntry(entry, deletePrevious: removeOld, progress: transfer.report)
                transfer.cancel()
                return link
            }
            try await destination.waitFor("first upload request") { destination.keys.count == 1 }
            destination.finish(0)
            let link = try await activity.value()
            XCTAssertTrue(try XCTUnwrap(activity.task).isCancelled)
            XCTAssertEqual(try fixture.store.fetchAll().first?.cloudURL, link.absoluteString)
            XCTAssertEqual(fixture.board.string(forType: .string), link.absoluteString)
            XCTAssertEqual(destination.deleted, removeOld ? ["previous.png"] : [])
        }
    }

    func testFinishedImageSurvivesSuccessfulDraftAndRevisionUploads() async throws {
        for draft in [false, true] {
            let destination = DelayedUploadDestination()
            let fixture = try Fixture(destination: destination)
            defer { destination.releaseAll(); fixture.tearDown() }
            let history = fixture.history
            history.shareCoordinator = fixture.capture.shareCoordinator
            let entry = try await savedEntry(in: fixture)
            let editor = EditorUploads(source: history.uploadHandle(for: entry.id))
            history.startUpload(entry) { XCTFail("Unexpected error: \($0)") }
            let first = try XCTUnwrap(editor.source.activity)
            try await destination.waitFor("first upload request") { destination.keys.count == 1 }
            destination.finish(0)
            let original = try await first.value()
            XCTAssertEqual(try fixture.store.fetchAll().first?.cloudURL, original.absoluteString)
            let failed = editor.draft.start { _ in throw ShareError.notConfigured }
            _ = await failed.task?.value
            XCTAssertTrue(destination.deleted.isEmpty)
            XCTAssertEqual(try fixture.store.fetchAll().first?.cloudURL, original.absoluteString)
            if draft {
                let task = editor.draft.start { _ in URL(string: "https://example.invalid/edited.png")! }
                _ = try await task.value()
                XCTAssertEqual(try fixture.store.fetchAll().first?.cloudURL, original.absoluteString)
            } else {
                let saved = await history.replaceImage(for: entry, with: try makeImage(width: 45), pixelScale: 1).value
                XCTAssertTrue(saved)
                let edited = try XCTUnwrap(fixture.store.fetchAll().first)
                XCTAssertNil(edited.cloudURL)
                XCTAssertFalse(history.hasOlderLink(edited))
                XCTAssertTrue(destination.deleted.isEmpty)
                history.startUpload(edited) { XCTFail("Unexpected error: \($0)") }
                let task = try XCTUnwrap(history.uploadActivity(for: entry))
                try await destination.waitFor("second upload request") { destination.keys.count == 2 }
                destination.finish(1)
                let link = try await task.value()
                XCTAssertEqual(try fixture.store.fetchAll().first?.cloudURL, link.absoluteString)
            }
            XCTAssertTrue(destination.deleted.isEmpty)
        }
    }

    func testStoredVersionTakesPriorityOverAnIndependentDraft() async throws {
        let fixture = try Fixture(destination: StubDestination(fails: false))
        defer { fixture.tearDown() }
        let id = UUID()
        let editor = EditorUploads(source: fixture.history.uploadHandle(for: id))
        let draft = editor.handle(edited: true).start { _ in
            try await Task.sleep(for: .seconds(2))
            throw CancellationError()
        }
        let original = editor.handle(edited: false).start { _ in
            try await Task.sleep(for: .seconds(2))
            throw CancellationError()
        }
        XCTAssertFalse(original === draft)
        XCTAssertTrue(fixture.history.uploadActivity(for: id) === original)
        fixture.history.uploadActivity(for: id)?.cancel()
        _ = await original.task?.value
        XCTAssertFalse(try XCTUnwrap(draft.task).isCancelled)
        XCTAssertTrue(fixture.history.uploadActivity(for: id) === draft)
        fixture.history.uploads.cancel(id)
        _ = await draft.task?.value
        XCTAssertNil(fixture.history.uploadActivity(for: id))
    }

    func testStagingCleanupOnlyReclaimsAbandonedTransferDirectories() throws {
        let manager = FileManager.default
        let root = manager.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? manager.removeItem(at: root) }
        let staging = try UploadStaging(root: root)
        let active = staging.directory.appending(path: "export.mp4")
        let orphan = root.appending(path: UUID().uuidString + ".upload")
        let cache = root.appending(path: "history-exports")
        let unrelated = root.appending(path: "notes.upload")
        let source = root.appending(path: UUID().uuidString + ".mov")
        let alias = root.appending(path: UUID().uuidString + ".upload")
        for directory in [orphan, cache, unrelated] {
            try manager.createDirectory(at: directory, withIntermediateDirectories: false)
            try Data([1]).write(to: directory.appending(path: "export.mp4"))
        }
        try Data([2]).write(to: active)
        try Data([3]).write(to: source)
        try manager.createSymbolicLink(at: alias, withDestinationURL: cache)
        UploadStaging.removeAbandoned(in: root)
        XCTAssertFalse(manager.fileExists(atPath: orphan.path))
        XCTAssertEqual(try Data(contentsOf: active), Data([2]))
        XCTAssertEqual(try Data(contentsOf: source), Data([3]))
        for directory in [cache, unrelated, alias] {
            XCTAssertEqual(try Data(contentsOf: directory.appending(path: "export.mp4")), Data([1]))
        }
        withExtendedLifetime(staging) {}
    }

    // MARK: - Editor windows

    func testCommandUUploadsOnceAndClosesTheEditor() async throws {
        let upload = PendingUpload()
        var closeCount = 0
        let window = try makeEditor(upload: upload) { closeCount += 1 }
        defer { window.orderOut(nil) }

        try pressCommandU(in: window)
        try await waitUntil { upload.count == 1 }
        try pressCommandU(in: window)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(upload.count, 1)
        XCTAssertEqual(closeCount, 0)

        upload.finish(true)
        try await waitUntil { closeCount == 1 }
    }

    func testFailedUploadKeepsEditorOpenAndCanBeRetried() async throws {
        let upload = PendingUpload()
        var closeCount = 0
        let window = try makeEditor(upload: upload) { closeCount += 1 }
        defer { window.orderOut(nil) }

        try pressCommandU(in: window)
        try await waitUntil { upload.count == 1 }
        upload.finish(false)
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(closeCount, 0)

        try pressCommandU(in: window)
        try await waitUntil { upload.count == 2 }
        upload.finish(true)
        try await waitUntil { closeCount == 1 }
    }

    func testEditsMadeDuringUploadKeepEditorOpen() async throws {
        let upload = PendingUpload()
        var closeCount = 0
        let window = try makeEditor(upload: upload) { closeCount += 1 }
        defer { window.orderOut(nil) }
        let document = try XCTUnwrap(window.document)

        try pressCommandU(in: window)
        try await waitUntil { upload.count == 1 }
        document.addObject(ArrowObject(
            start: CGPoint(x: 5, y: 5), end: CGPoint(x: 80, y: 80),
            style: StrokeStyle(color: .blue, lineWidth: 6)
        ))
        upload.finish(true)
        try await Task.sleep(for: .milliseconds(300))

        XCTAssertEqual(closeCount, 0)
    }

    // MARK: - All-in-One

    func testAllInOneUploadsOnceAndStaysOpenUntilItSucceeds() async throws {
        let upload = PendingUpload()
        let (toolbar, finished) = try makeAllInOne(upload: upload)
        defer { toolbar.close() }
        let session = try XCTUnwrap(toolbar.annotationOverlay?.session)

        try sendCommandU()
        try await waitUntil { upload.count == 1 }
        XCTAssertTrue(session.isUploading)
        try sendCommandU()
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(upload.count, 1)

        upload.finish(false)
        try await waitUntil { !session.isUploading }
        XCTAssertEqual(finished.count, 0)

        try sendCommandU()
        try await waitUntil { upload.count == 2 }
        upload.finish(true)
        try await waitUntil { finished.count == 1 }
    }

    func testAllInOneStaysOpenWhenEditedDuringUpload() async throws {
        let upload = PendingUpload()
        let (toolbar, finished) = try makeAllInOne(upload: upload)
        defer { toolbar.close() }
        let session = try XCTUnwrap(toolbar.annotationOverlay?.session)

        try sendCommandU()
        try await waitUntil { upload.count == 1 }
        session.document.addObject(ArrowObject(
            start: CGPoint(x: 5, y: 5), end: CGPoint(x: 80, y: 80),
            style: StrokeStyle(color: .blue, lineWidth: 6)
        ))
        upload.finish(true)
        try await waitUntil { !session.isUploading }
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(finished.count, 0)
    }

    func testAllInOneUploadFinishingAfterCancelLeavesTheNextCaptureOpen() async throws {
        let gate = PendingUpload()
        let fixture = try Fixture(destination: StubDestination(fails: false, gate: gate))
        defer { fixture.tearDown() }
        let screen = try XCTUnwrap(NSScreen.main)
        let frozen = try makeImage(width: 800, height: 600)
        func show() {
            fixture.capture.showAllInOneToolbarForTesting(
                selectionRect: CGRect(x: 100, y: 300, width: 240, height: 160), screen: screen, frozenImage: frozen
            )
        }
        func canvasIsOpen() -> Bool {
            NSApp.windows.contains { $0.isVisible && $0.level == .screenSaver + 1 }
        }
        defer { fixture.capture.dismissAllInOneForTesting() }

        show()
        try sendCommandU()
        try await waitUntil { gate.count == 1 }
        fixture.capture.dismissAllInOneForTesting()
        XCTAssertFalse(canvasIsOpen())
        show()
        gate.finish(true)
        try await waitUntil { try fixture.store.fetchAll().first?.cloudURL != nil }
        XCTAssertTrue(canvasIsOpen())

        try sendCommandU()
        try await waitUntil { gate.count == 2 }
        gate.finish(true)
        try await waitUntil { !canvasIsOpen() }
        try await waitUntil { try fixture.store.fetchAll().filter { $0.cloudURL != nil }.count == 2 }
    }

    // MARK: - History

    func testQuickAccessRedactionAcrossAllEditorOutputs() async throws {
        enum Output: CaseIterable { case save, saveAs, copy, pin, drag, upload }
        for output in Output.allCases {
            let fixture = try Fixture(destination: StubDestination(fails: false))
            defer { fixture.tearDown() }
            let history = fixture.history
            history.settings.aiAgentsEnabled = true
            history.settings.setExportLocation(fixture.store.storageDirectory)
            let source = CaptureResult(image: try makeImage(), mode: .area, captureRect: .zero)
            let id = history.saveCapture(result: source)
            let preview = fixture.capture.showQuickAccess(for: source, entryID: id, autoUpload: false, pasteboard: fixture.board)
            preview.onAnnotate?()
            let editor = try XCTUnwrap(fixture.capture.annotationWindow)
            defer { editor.close() }
            try await waitUntil { editor.isVisible }
            editor.savePanelPresentation = SavePanelPresentation(
                schedule: { $0() }, chooseURL: { _ in fixture.store.storageDirectory.appendingPathComponent("copy.png") }
            )
            editor.document.addObject(TextObject(text: "secret", origin: CGPoint(x: 10, y: 10), fontSize: 10))
            editor.document.addObject(PixelateObject(rect: CGRect(x: 0, y: 0, width: 85, height: 45)))
            let view = try XCTUnwrap((editor.contentView as? NSHostingView<AnnotationEditorView>)?.rootView)
            let export = try XCTUnwrap(AnnotationRenderer.export(
                sourceImage: view.initialSourceImage, objects: editor.document.objects,
                expandsCanvas: true, includeAnnotations: view.includeAnnotations
            ))
            // Rendering alone (including drag preparation) must not publish anything.
            do {
                _ = try await history.agentCapture(id: id)
                XCTFail("Editor exposed the original")
            } catch {
                XCTAssertEqual(error, .editing)
            }
            switch output {
            case .save: view.onSave(export)
            case .saveAs: view.onSaveAs(export)
            case .copy: view.onCopy(export)
            case .pin:
                view.onPin(export)
                fixture.capture.togglePinsVisibility()
            case .drag:
                view.onDragStarted(export)
                view.onDragEnded()
            case .upload:
                let success = await view.onUpload(export)
                XCTAssertTrue(success)
            }
            let current = try await history.agentCapture(id: id)
            XCTAssertEqual(current.imageURL.lastPathComponent, "annotated.png", String(describing: output))
            let rows = try fixture.store.fetchAll()
            XCTAssertEqual(rows.count, output == .upload ? 2 : 1)
            for row in rows {
                let capture = try await history.agentCapture(id: row.id)
                XCTAssertTrue(row.hasRedactions && row.hasAnnotations)
                XCTAssertTrue(capture.annotations.compactMap(\.text).isEmpty)
                let bytes = try Data(contentsOf: capture.imageURL)
                let bitmap = try XCTUnwrap(NSBitmapImageRep(data: bytes))
                let hidden = try XCTUnwrap(bitmap.colorAt(x: 15, y: 15)?.usingColorSpace(.deviceRGB))
                let visible = try XCTUnwrap(bitmap.colorAt(x: 15, y: 70)?.usingColorSpace(.deviceRGB))
                XCTAssertLessThan(hidden.redComponent, 0.05)
                XCTAssertGreaterThan(visible.redComponent, 0.95)
                let json = capture.imageURL.deletingLastPathComponent().appendingPathComponent("annotations.json")
                XCTAssertFalse(try String(contentsOf: json, encoding: .utf8).contains("secret"))
            }
        }
    }

    private func openPreviewEditor(_ fixture: Fixture, entry: HistoryEntry) throws -> AnnotationEditorWindow {
        let source = CaptureResult(image: try makeImage(), mode: .area, captureRect: .zero)
        let preview = fixture.capture.showQuickAccess(for: source, entryID: entry.id, autoUpload: false, pasteboard: fixture.board)
        preview.onAnnotate?()
        return try XCTUnwrap(fixture.capture.annotationWindow)
    }

    func testHistoryOffDuringEditDoesNotExposeOriginal() async throws {
        let fixture = try Fixture(destination: StubDestination(fails: false))
        defer { fixture.tearDown() }
        let history = fixture.history
        history.settings.aiAgentsEnabled = true
        let entry = try await savedEntry(in: fixture)
        history.settings.historyEnabled = false
        let editor = try openPreviewEditor(fixture, entry: entry)
        defer { editor.close() }
        try await waitUntil { editor.isVisible }
        XCTAssertEqual(try fixture.store.fetchAll().first?.agentState, .editing)
        let view = try XCTUnwrap((editor.contentView as? NSHostingView<AnnotationEditorView>)?.rootView)
        let export = try XCTUnwrap(AnnotationRenderer.export(
            sourceImage: view.initialSourceImage, objects: [], includeAnnotations: view.includeAnnotations
        ))
        view.onDragStarted(export)
        view.onDragEnded()
        editor.requestClose()
        history.settings.historyEnabled = true
        do {
            _ = try await history.agentCapture(id: entry.id)
            XCTFail("Export while history was disabled restored the original")
        } catch {
            XCTAssertEqual(error, .editing)
        }
        let dir = fixture.store.entriesDirectory.appendingPathComponent(entry.id.uuidString)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: dir.path).sorted(), ["capture.png", "thumbnail.jpg"])
    }

    func testDeletedQuickAccessEntryOpensWithoutRecreatingHistory() async throws {
        let fixture = try Fixture(destination: StubDestination(fails: false))
        defer { fixture.tearDown() }
        fixture.history.settings.aiAgentsEnabled = true
        let entry = try await savedEntry(in: fixture)
        try fixture.store.delete(id: entry.id)
        let editor = try openPreviewEditor(fixture, entry: entry)
        defer { editor.close() }
        try await waitUntil { editor.isVisible }
        let view = try XCTUnwrap((editor.contentView as? NSHostingView<AnnotationEditorView>)?.rootView)
        let export = try XCTUnwrap(AnnotationRenderer.export(
            sourceImage: view.initialSourceImage, objects: [], includeAnnotations: view.includeAnnotations
        ))
        view.onDragStarted(export)
        view.onDragEnded()
        editor.requestClose()
        do {
            _ = try await fixture.history.agentCapture(id: entry.id)
            XCTFail("Deleted capture became readable")
        } catch {
            XCTAssertEqual(error, .notFound)
        }
        XCTAssertEqual(try fixture.store.count(), 0)
    }

    func testUploadsFromDeletedQuickAccessEntryStayPrivate() async throws {
        let fixture = try Fixture(destination: StubDestination(fails: false))
        defer { fixture.tearDown() }
        fixture.history.settings.aiAgentsEnabled = true
        let entry = try await savedEntry(in: fixture)
        try fixture.store.delete(id: entry.id)
        let editor = try openPreviewEditor(fixture, entry: entry)
        defer { editor.close() }
        try await waitUntil { editor.isVisible }
        let view = try XCTUnwrap((editor.contentView as? NSHostingView<AnnotationEditorView>)?.rootView)
        editor.document.addObject(PixelateObject(rect: CGRect(x: 5, y: 5, width: 20, height: 20)))
        for count in 1...2 {
            if count == 2 { editor.document.undo() }
            let export = try XCTUnwrap(AnnotationRenderer.export(
                sourceImage: view.initialSourceImage, objects: editor.document.objects,
                includeAnnotations: view.includeAnnotations
            ))
            let uploaded = await view.onUpload(export)
            XCTAssertTrue(uploaded)
            try await waitUntil { try fixture.store.fetchAll().filter { $0.cloudURL != nil }.count == count }
        }
        let rows = try fixture.store.fetchAll()
        XCTAssertEqual(rows.count, 2)
        XCTAssertEqual(rows.filter(\.hasRedactions).count, 1)
        for row in rows {
            XCTAssertNotEqual(row.id, entry.id)
            XCTAssertEqual(row.agentState, .unavailable)
            XCTAssertNil(row.annotationFileName)
            XCTAssertNotNil(fixture.history.loadFullImage(for: row))
            do {
                _ = try await fixture.history.agentCapture(id: row.id)
                XCTFail("Upload lost the deleted source's privacy restrictions")
            } catch {
                XCTAssertEqual(error, .unavailable)
            }
        }
    }

    func testQuickAccessRefusesEditorWhenEditingMarkerWriteFails() async throws {
        let fixture = try Fixture(destination: StubDestination(fails: false))
        defer { fixture.tearDown() }
        fixture.history.settings.aiAgentsEnabled = true
        let entry = try await savedEntry(in: fixture)
        let path = fixture.store.storageDirectory.appendingPathComponent("history.sqlite").path
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open_v2(path, &db, SQLITE_OPEN_READWRITE, nil), SQLITE_OK)
        defer { sqlite3_close(db) }
        XCTAssertEqual(sqlite3_exec(db, """
            CREATE TRIGGER refuse_edit BEFORE UPDATE ON history_entries
            BEGIN SELECT RAISE(ABORT, 'write failed'); END
            """, nil, nil, nil), SQLITE_OK)
        let editor = try openPreviewEditor(fixture, entry: entry)
        defer { editor.close() }
        try await waitUntil { fixture.capture.annotationWindow == nil }
        XCTAssertFalse(editor.isVisible)
        XCTAssertEqual(try fixture.store.fetchAll().first?.agentState, .original)
    }

    func testDiscardRestoresOnlyEditsWithoutRedaction() async throws {
        for redact in [false, true] {
            let fixture = try Fixture(destination: StubDestination(fails: false))
            defer { fixture.tearDown() }
            let history = fixture.history
            history.settings.aiAgentsEnabled = true
            let entry = try await savedEntry(in: fixture)
            let editor = try openPreviewEditor(fixture, entry: entry)
            try await waitUntil { editor.isVisible }
            let arrow = ArrowObject(start: .zero, end: CGPoint(x: 50, y: 50))
            editor.document.addObject(arrow)
            if redact {
                editor.document.addObject(PixelateObject(rect: CGRect(x: 5, y: 5, width: 20, height: 20)))
            }
            editor.confirmDiscard = { true }
            editor.requestClose()
            if redact {
                do {
                    _ = try await history.agentCapture(id: entry.id)
                    XCTFail("Discarded redaction exposed original")
                } catch {
                    XCTAssertEqual(error, .editing)
                }
            } else {
                let restored = try await history.agentCapture(id: entry.id)
                XCTAssertEqual(restored.imageURL.lastPathComponent, "capture.png")
                let edit = try XCTUnwrap(history.beginAnnotationEdit(id: entry.id))
                let export = try XCTUnwrap(AnnotationRenderer.export(
                    sourceImage: makeImage(), objects: [arrow], includeAnnotations: true
                ))
                history.recordExport(export, for: edit)
                let next = try await history.agentCapture(id: entry.id)
                XCTAssertEqual(next.annotations.map(\.kind), [.arrow])
            }
        }
    }

    func testFlattenedRedactionsRejectArrowOnlyReedit() async throws {
        for mode in [RedactionMode.pixelate, .blur] {
            for insert in [true, false] {
                let fixture = try Fixture(destination: StubDestination(fails: false))
                defer { fixture.tearDown() }
                let history = fixture.history
                history.settings.aiAgentsEnabled = true
                let source = CaptureResult(image: try makeImage(), mode: .area, captureRect: .zero)
                let mask = PixelateObject(rect: CGRect(x: 5, y: 5, width: 35, height: 25), mode: mode)
                let first = try XCTUnwrap(AnnotationRenderer.export(
                    sourceImage: source.image, objects: [mask], includeAnnotations: true
                ))
                if insert {
                    fixture.capture.recordEditorExport(first, from: source)
                    try await waitUntil { try fixture.store.fetchAll().first?.agentState == .annotated }
                } else {
                    let entry = try await savedEntry(in: fixture)
                    let edit = try XCTUnwrap(history.beginAnnotationEdit(id: entry.id))
                    let saved = await history.replaceImage(for: entry, with: first.renderedImage, pixelScale: 1,
                                                           edit: edit, snapshot: first.snapshot).value
                    XCTAssertTrue(saved)
                }
                let row = try XCTUnwrap(fixture.store.fetchAll().first)
                let initial = try await history.agentCapture(id: row.id)
                XCTAssertEqual(initial.annotations.map(\.kind), [.redaction])
                let flattened = try XCTUnwrap(history.loadFullImage(for: row))
                let arrow = ArrowObject(start: CGPoint(x: 50, y: 50), end: CGPoint(x: 75, y: 75))
                let next = try XCTUnwrap(AnnotationRenderer.export(
                    sourceImage: flattened, objects: [arrow], includeAnnotations: true
                ))
                let edit = try XCTUnwrap(history.beginAnnotationEdit(id: row.id, sourceRevision: row.sourceRevision))
                let saved = await history.replaceImage(for: row, with: next.renderedImage, pixelScale: 1,
                                                       edit: edit, snapshot: next.snapshot).value
                XCTAssertTrue(saved)
                do {
                    _ = try await history.agentCapture(id: row.id)
                    XCTFail("Exposed flattened \(mode), insert: \(insert)")
                } catch {
                    XCTAssertEqual(error, .unavailable)
                }
                XCTAssertFalse(FileManager.default.fileExists(atPath: initial.imageURL.path))
            }
        }
    }

    func testReeditingMustKeepCropAndRedactionBeforeFlattening() async throws {
        for crop in [true, false] {
            let fixture = try Fixture(destination: StubDestination(fails: false))
            defer { fixture.tearDown() }
            let history = fixture.history
            history.settings.aiAgentsEnabled = true
            let entry = try await savedEntry(in: fixture)
            let source = try XCTUnwrap(history.loadFullImage(for: entry))
            let mask = PixelateObject(rect: CGRect(x: 0, y: 0, width: 20, height: 100))
            let first = try XCTUnwrap(AnnotationRenderer.export(
                sourceImage: source, objects: crop ? [] : [mask],
                cropRect: crop ? CGRect(x: 20, y: 0, width: 80, height: 100) : nil, includeAnnotations: true
            ))
            let edit = try XCTUnwrap(history.beginAnnotationEdit(id: entry.id))
            history.recordExport(first, for: edit)
            let capture = try await history.agentCapture(id: entry.id)
            XCTAssertEqual(capture.imageURL.lastPathComponent, "annotated.png")
            let next = try XCTUnwrap(history.beginAnnotationEdit(id: entry.id))
            let unsafe = try XCTUnwrap(AnnotationRenderer.export(
                sourceImage: source, objects: [], includeAnnotations: true
            ))
            let saved = await history.replaceImage(for: entry, with: unsafe.renderedImage, pixelScale: 1,
                                                   edit: next, snapshot: unsafe.snapshot).value
            XCTAssertTrue(saved)
            let folder = capture.imageURL.deletingLastPathComponent()
            XCTAssertFalse(FileManager.default.fileExists(atPath: capture.imageURL.path))
            XCTAssertFalse(FileManager.default.fileExists(atPath: folder.appendingPathComponent("annotations.json").path))
            XCTAssertNotNil(history.loadFullImage(for: entry))
            do {
                _ = try await history.agentCapture(id: entry.id)
                XCTFail("Uncovered original pixels were published")
            } catch {
                XCTAssertEqual(error, .unavailable)
            }
        }
    }

    func testDirectEditorExportsStoreOnlyProcessedImagesAndKeepPriorMasks() async throws {
        let fixture = try Fixture(destination: StubDestination(fails: false))
        defer { fixture.tearDown() }
        fixture.history.settings.aiAgentsEnabled = true
        let source = CaptureResult(image: try makeImage(), mode: .area, captureRect: .zero)
        let sequence = HistoryExportSequence()
        let crop = CGRect(x: 20, y: 0, width: 80, height: 100)
        for rect in [crop, nil] {
            let export = try XCTUnwrap(AnnotationRenderer.export(
                sourceImage: source.image, objects: [], cropRect: rect, includeAnnotations: true
            ))
            fixture.capture.recordEditorExport(export, from: source, sequence: sequence)
        }
        try await waitUntil {
            let rows = try fixture.store.fetchAll()
            return rows.count == 2 && rows.allSatisfy { $0.agentState != .editing }
        }
        let rows = try fixture.store.fetchAll()
        let cropped = try XCTUnwrap(rows.first { $0.imageWidth == 80 })
        XCTAssertEqual(fixture.history.loadFullImage(for: cropped)?.width, 80)
        XCTAssertEqual(cropped.agentState, .annotated)
        let rejected = try XCTUnwrap(rows.first { $0.imageWidth == 100 })
        XCTAssertEqual(rejected.agentState, .unavailable)
        XCTAssertNil(rejected.annotationFileName)
        let dir = fixture.store.entriesDirectory.appendingPathComponent(rejected.id.uuidString)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: dir.path).sorted(), ["capture.png", "thumbnail.jpg"])
    }

    func testDisabledAgentsDoNotAddExportsOrSidecars() async throws {
        let fixture = try Fixture(destination: StubDestination(fails: false))
        defer { fixture.tearDown() }
        let result = CaptureResult(image: try makeImage(), mode: .area, captureRect: .zero)
        let export = try XCTUnwrap(AnnotationRenderer.export(
            sourceImage: result.image, objects: [PixelateObject(rect: CGRect(x: 0, y: 0, width: 20, height: 20))],
            includeAnnotations: true
        ))
        fixture.capture.recordEditorExport(export, from: result)
        let original = try await savedEntry(in: fixture)
        XCTAssertNil(fixture.history.beginAnnotationEdit(id: original.id))
        XCTAssertEqual(try fixture.store.count(), 1)
        let dir = fixture.store.entriesDirectory.appendingPathComponent(original.id.uuidString)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: dir.path).sorted(), ["capture.png", "thumbnail.jpg"])
        fixture.history.settings.aiAgentsEnabled = true
        do {
            _ = try await fixture.history.agentCapture(id: original.id)
            XCTFail("Pre-activation capture became visible")
        } catch {
            XCTAssertEqual(error, .beforeActivation)
        }
    }

    func testUploadedEditGetsItsOwnHistoryEntryWithTheLink() async throws {
        let fixture = try Fixture(destination: StubDestination(fails: false))
        defer { fixture.tearDown() }
        let original = CaptureResult(image: try makeImage(), mode: .area, captureRect: .zero, appName: "App")
        let originalID = fixture.history.saveCapture(result: original)

        let uploaded = await fixture.capture.uploadEditedImage(try makeImage(width: 40), from: original, editor: nil)

        XCTAssertTrue(uploaded)
        try await waitUntil { try fixture.store.fetchAll().filter { $0.cloudURL != nil }.count == 1 }
        try await waitUntil { try fixture.store.fetchAll().count == 2 }
        let entries = try fixture.store.fetchAll()
        XCTAssertNil(entries.first { $0.id == originalID }?.cloudURL)
        XCTAssertEqual(entries.first { $0.id != originalID }?.imageWidth, 40)
    }

    func testFailedOrOfflineUploadAddsNothingToHistory() async throws {
        for offline in [false, true] {
            let fixture = try Fixture(destination: StubDestination(fails: true), offline: offline)
            defer { fixture.tearDown() }
            let original = CaptureResult(image: try makeImage(), mode: .area, captureRect: .zero)

            let uploaded = await fixture.capture.uploadEditedImage(original.image, from: original, editor: nil)

            XCTAssertFalse(uploaded)
            try await Task.sleep(for: .milliseconds(100))
            XCTAssertTrue(try fixture.store.fetchAll().isEmpty)
        }
    }

    func testReplacingAHistoryImageStoresTheLinkToTheNewImage() async throws {
        let fixture = try Fixture(destination: StubDestination(fails: false))
        defer { fixture.tearDown() }
        fixture.history.saveCapture(result: CaptureResult(image: try makeImage(), mode: .area, captureRect: .zero))
        try await waitUntil { try fixture.store.fetchAll().count == 1 }
        let entry = try XCTUnwrap(try fixture.store.fetchAll().first)

        fixture.history.replaceImage(
            for: entry, with: try makeImage(width: 40), pixelScale: 1, cloudURL: "https://example.com/new.png"
        )
        try await waitUntil { try fixture.store.fetchAll().first?.cloudURL == "https://example.com/new.png" }
        XCTAssertEqual(try fixture.store.fetchAll().first?.imageWidth, 40)

        fixture.history.replaceImage(for: entry, with: try makeImage(width: 50), pixelScale: 1)
        try await waitUntil { try fixture.store.fetchAll().first?.imageWidth == 50 }
        XCTAssertNil(try fixture.store.fetchAll().first?.cloudURL)
    }

    func testReplacingAHistoryImageReportsFailureAndSurvivesAMissingThumbnail() async throws {
        let fixture = try Fixture(destination: StubDestination(fails: false))
        defer { fixture.tearDown() }
        let entry = try await savedEntry(in: fixture)
        try FileManager.default.removeItem(at: try XCTUnwrap(fixture.history.thumbnailURL(for: entry)))

        let saved = await fixture.history.replaceImage(
            for: entry, with: try makeImage(width: 40), pixelScale: 1, cloudURL: "https://example.com/a.png"
        ).value
        XCTAssertTrue(saved)
        XCTAssertNotNil(fixture.history.thumbnailURL(for: entry))
        XCTAssertEqual(try fixture.store.fetchAll().first?.cloudURL, "https://example.com/a.png")

        try FileManager.default.removeItem(at: try XCTUnwrap(fixture.history.fullImageURL(for: entry)))
        let savedWithoutFile = await fixture.history.replaceImage(
            for: entry, with: try makeImage(width: 50), pixelScale: 1, cloudURL: "https://example.com/b.png"
        ).value
        XCTAssertFalse(savedWithoutFile)
        XCTAssertEqual(try fixture.store.fetchAll().first?.cloudURL, "https://example.com/a.png")
    }

    func testLastOfSeveralReplacementsWins() async throws {
        let fixture = try Fixture(destination: StubDestination(fails: false))
        defer { fixture.tearDown() }
        let entry = try await savedEntry(in: fixture)

        fixture.history.replaceImage(
            for: entry, with: try makeImage(width: 3000), pixelScale: 1, cloudURL: "https://example.com/a.png"
        )
        _ = await fixture.history.replaceImage(for: entry, with: try makeImage(width: 50), pixelScale: 1).value

        XCTAssertEqual(try fixture.store.fetchAll().first?.imageWidth, 50)
        XCTAssertNil(try fixture.store.fetchAll().first?.cloudURL)
    }

    func testUploadOfTheOldImageDoesNotLinkToItsReplacement() async throws {
        let gate = PendingUpload()
        let fixture = try Fixture(destination: StubDestination(fails: false, gate: gate))
        defer { fixture.tearDown() }
        fixture.history.shareCoordinator = fixture.capture.shareCoordinator
        let entry = try await savedEntry(in: fixture)

        let upload = Task { try await fixture.history.uploadEntry(entry) }
        try await waitUntil { gate.count == 1 }
        _ = await fixture.history.replaceImage(
            for: entry, with: try makeImage(width: 40), pixelScale: 1, cloudURL: "https://example.com/new.png"
        ).value
        gate.finish(true)
        _ = try await upload.value

        XCTAssertEqual(try fixture.store.fetchAll().first?.cloudURL, "https://example.com/new.png")
    }

    // MARK: - Helpers

    private func savedEntry(in fixture: Fixture) async throws -> HistoryEntry {
        fixture.history.saveCapture(result: CaptureResult(image: try makeImage(), mode: .area, captureRect: .zero))
        try await waitUntil { try fixture.store.fetchAll().count == 1 }
        return try XCTUnwrap(try fixture.store.fetchAll().first)
    }

    private func makeEditor(upload: PendingUpload, onClose: @escaping () -> Void) throws -> AnnotationEditorWindow {
        let window = AnnotationEditorWindow(
            image: try makeImage(),
            screenshotOutput: ScreenshotOutputOptions(format: .png, quality: 0.85),
            screenshotFilenameTemplate: "Screenshot",
            onSave: { _ in true }, onCopy: { _ in }, onPin: { _, _ in },
            onUpload: { _ in await upload.run() },
            onClose: onClose
        )
        window.show()
        return window
    }

    private func makeAllInOne(
        upload: PendingUpload
    ) throws -> (toolbar: CaptureAllInOneToolbarWindow, finished: Counter) {
        let toolbar = CaptureAllInOneToolbarWindow(
            selectionRect: CGRect(x: 100, y: 300, width: 240, height: 160),
            screen: try XCTUnwrap(NSScreen.main),
            presets: [.freeform], activePreset: .freeform,
            frozenImage: try makeImage(width: 800, height: 600)
        )
        let finished = Counter()
        toolbar.onUploadRendered = { _, _ in await upload.run() }
        toolbar.onUploadFinished = { finished.count += 1 }
        toolbar.show()
        return (toolbar, finished)
    }

    private func pressCommandU(in window: NSWindow) throws {
        window.contentView?.layoutSubtreeIfNeeded()
        _ = window.performKeyEquivalent(with: try commandU(windowNumber: window.windowNumber))
    }

    private func sendCommandU() throws {
        NSApp.sendEvent(try commandU(windowNumber: NSApp.keyWindow?.windowNumber ?? 0))
    }

    private func commandU(windowNumber: Int) throws -> NSEvent {
        try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: .command,
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: windowNumber,
            context: nil, characters: "u", charactersIgnoringModifiers: "u", isARepeat: false, keyCode: 32
        ))
    }

    private func waitUntil(_ condition: () throws -> Bool) async throws {
        for _ in 0..<150 {
            if try condition() { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTFail("Timed out")
    }

    private func makeImage(width: Int = 100, height: Int = 100) throws -> CGImage {
        let context = try XCTUnwrap(CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.setFillColor(CGColor(red: 1, green: 0, blue: 0, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return try XCTUnwrap(context.makeImage())
    }
}

@MainActor
private final class Counter {
    var count = 0
}

@MainActor
private final class PendingUpload {
    private(set) var count = 0
    private var continuation: CheckedContinuation<Bool, Never>?

    func run() async -> Bool {
        count += 1
        return await withCheckedContinuation { continuation = $0 }
    }

    func finish(_ success: Bool) {
        continuation?.resume(returning: success)
        continuation = nil
    }
}

@MainActor
private struct Fixture {
    let store: HistoryStore
    let history: HistoryCoordinator
    let capture: CaptureCoordinator
    private let directory: URL
    private let suite: String
    let board: NSPasteboard

    init(destination: any ShareDestination, offline: Bool = false) throws {
        suite = "AnnotationEditorUploadTests.\(UUID().uuidString)"
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite, isDirectory: true)
        let settings = AppSettings(defaults: try XCTUnwrap(UserDefaults(suiteName: suite)))
        settings.historyEnabled = true
        let policy = NetworkPolicy(isOffline: offline)
        store = try HistoryStore(directory: directory)
        history = HistoryCoordinator(settings: settings, store: store, networkPolicy: policy)
        capture = CaptureCoordinator(settings: settings, networkPolicy: policy)
        capture.historyCoordinator = history
        board = .withUniqueName()
        capture.editorPasteboard = board
        capture.shareCoordinator = ShareCoordinator(pasteboard: board, destination: destination, networkPolicy: policy)
    }

    func tearDown() {
        UserDefaults().removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: directory)
        board.releaseGlobally()
    }
}

private struct StubDestination: ShareDestination {
    let fails: Bool
    var gate: PendingUpload?

    func publicURL(for key: String) -> URL? {
        URL(string: "https://example.com")!.appendingPathComponent(key)
    }

    func upload(file: URL, key: String, contentType: String, events: UploadEvents) async throws -> URL {
        events.report(sent: 30, total: 100)
        _ = await gate?.run()
        if fails { throw ShareError.invalidCredentials }
        return try XCTUnwrap(publicURL(for: key))
    }

    func delete(key: String) async throws {}
    func validateConfig() async throws {}
}
