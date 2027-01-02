@testable import AccountKit
@testable import EditorKit
import HistoryKit
import SharedKit
import XCTest
@testable import Capso

@MainActor
final class TranscriptPageTests: XCTestCase {
    @MainActor
    private final class Server {
        let owner = UUID()
        let file = UUID()
        let link = URL(string: "https://share.invalid/s/abcdefghijklmnopqrstuv")!
        var signedIn = true
        var active = true
        var supported = true
        var selected = true
        var offline = false
        var published: Data?
        var writes: [Data?] = []
        var reads = 0
        var readError: UploadError?
        var failure: UploadError?
        var wait: (() async -> Void)?
        var beforeReply: (() async -> Void)?
        var delays: [TimeInterval] = []

        func page(_ defaults: UserDefaults) -> TranscriptPage {
            TranscriptPage(defaults: defaults, access: { [self] in
                .resolve(owner: signedIn ? owner : nil, selected: selected, supported: supported, active: active)
            }, offline: { [self] in offline }, sleep: { [self] in delays.append($0); failure = nil },
            read: { [self] url, id, _ in
                XCTAssertEqual(url, link)
                XCTAssertEqual(owner, id)
                reads += 1
                if let readError { throw readError }
                let result = TranscriptPage.Remote(id: file, published: published != nil)
                await beforeReply?()
                return result
            }, write: { [self] data, url, fileID, id in
                XCTAssertEqual(link, url)
                XCTAssertEqual(id, owner)
                if let fileID { XCTAssertEqual(fileID, file) }
                writes.append(data)
                await wait?()
                if let failure { throw failure }
                published = data
                return file
            })
        }
    }

    private func makeDefaults() throws -> UserDefaults {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { UserDefaults.standard.removePersistentDomain(forName: suite) }
        return defaults
    }

    private func project(_ text: String = "Original") -> RecordingProject {
        RecordingProject(sourceVideoURL: URL(fileURLWithPath: "/fixture.mov"), videoDuration: 6,
                         videoSize: .zero, recordingAreaSize: .zero,
                         audioTracks: [.init(id: 0, label: "Voice"), .init(id: 1, label: "Other")],
                         transcript: Transcript(locale: "en", trackIDs: [0], texts: [text, "words."],
                                                times: [0, 1, 1, 2]))
    }

    func testEachGateAndPreservationAcrossExpiry() async throws {
        let server = Server()
        let page = server.page(try makeDefaults())
        var p = project()
        p.showTranscriptOnSharePage = true
        p.addChapter(at: 0, title: "Saved")
        page.attach(server.link, raw: true, verified: nil)
        let editor = EditorCoordinator(project: p, outputFormat: .mp4)
        editor.transcriptPage = page
        defer { editor.prepareForClose() }
        for flag in [\Server.signedIn, \.active, \.selected, \.supported] {
            server[keyPath: flag] = false
            XCTAssertFalse(editor.chaptersEnabled)
            XCTAssertEqual(page.state(for: p), .hidden)
            editor.addChapter(at: 3)
            editor.renameChapter(at: 0, to: "Rejected")
            editor.suggestChapters()
            editor.setTranscriptSharing(true)
            page.saved(p)
            await page.refresh()
            await page.waitForIdle()
            XCTAssertEqual(editor.currentManifest().project, p)
            server[keyPath: flag] = true
            XCTAssertTrue(editor.chaptersEnabled)
        }
        XCTAssertEqual(server.reads, 1) // Only an expired owner can still withdraw.
        XCTAssertTrue(server.writes.isEmpty)
        server.active = false
        let manifest = editor.currentManifest()
        let reopened = try JSONDecoder().decode(CapsoProjectManifest.self, from: JSONEncoder().encode(manifest))
        server.active = true
        XCTAssertTrue(reopened.project.showTranscriptOnSharePage)
        XCTAssertEqual(reopened.project.chapters, p.chapters)
    }

    func testSwitchAndSuccessfulSavesControlPublicText() async throws {
        let server = Server()
        let page = server.page(try makeDefaults())
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let manifest = folder.appendingPathComponent("project.json")
        let editor = EditorCoordinator(project: project(), outputFormat: .mp4, persistenceTarget: .historyManifest(manifest))
        defer { editor.prepareForClose() }
        editor.transcriptPage = page
        XCTAssertEqual(page.state(for: editor.project), .off)
        editor.addChapter(at: 0)
        XCTAssertTrue(editor.flushPendingProjectSave())
        XCTAssertTrue(server.writes.isEmpty)
        editor.setTranscriptSharing(true)
        XCTAssertEqual(page.state(for: editor.project), .nextUpload)
        XCTAssertTrue(server.writes.isEmpty)

        // The public URL is already usable when the video completes.
        page.attach(server.link, raw: false, verified: editor.project, owner: server.owner, file: server.file)
        page.saved(editor.project)
        XCTAssertEqual(page.state(for: editor.project), .updating)
        await page.waitForIdle()
        XCTAssertEqual(server.writes.count, 1)
        guard case .updated = page.state(for: editor.project) else { return XCTFail("Missing upload receipt") }
        try editor.applyTranscriptEdits([.setText(0, "Corrected")])
        XCTAssertEqual(server.writes.count, 1)
        XCTAssertTrue(editor.flushPendingProjectSave())
        await page.waitForIdle()
        let corrected = String(decoding: try XCTUnwrap(server.published), as: UTF8.self)
        XCTAssertTrue(corrected.contains("Corrected"))
        XCTAssertFalse(corrected.contains("Original"))
        XCTAssertEqual(page.link, server.link)
        editor.renameChapter(at: 0, to: "Introduction")
        XCTAssertTrue(editor.flushPendingProjectSave())
        await page.waitForIdle()
        XCTAssertTrue(String(decoding: try XCTUnwrap(server.published), as: UTF8.self).contains("Introduction"))
        let publicVersion = server.published
        editor.addCut(at: 1)
        XCTAssertTrue(editor.flushPendingProjectSave())
        await page.waitForIdle()
        XCTAssertEqual(page.state(for: editor.project), .changed)
        XCTAssertEqual(server.published, publicVersion)
        XCTAssertEqual(server.writes.count, 3)
        editor.setTranscriptSharing(false)
        await page.waitForIdle()
        XCTAssertNil(server.published)
        XCTAssertEqual(page.state(for: editor.project), .off)
        editor.undo()
        XCTAssertFalse(editor.project.showTranscriptOnSharePage)
        XCTAssertTrue(editor.flushPendingProjectSave())
        XCTAssertEqual(server.writes.count, 4)
        XCTAssertFalse(try CapsoProjectBundle.loadManifest(from: manifest, rebindingVideoURL: editor.project.sourceVideoURL,
                                                           cursorTelemetryURL: nil).project.showTranscriptOnSharePage)
    }

    func testLegacyLinksRequireEvidenceOfTimingAndKeepUploadedCC() async throws {
        for raw in [false, true] {
            let server = Server()
            let defaults = try makeDefaults()
            var p = project()
            p.showTranscriptOnSharePage = true
            if !raw {
                p.trimRegions = [.init(startTime: 4, endTime: 5)]
                p.captionStyle.enabled = true
                p.captions = [.init(startTime: 0, endTime: 1, text: "Caption")]
            }
            let page = server.page(defaults)
            page.attach(server.link, raw: raw, verified: nil)
            if !raw {
                page.saved(p)
                XCTAssertEqual(page.state(for: p), .changed)
                XCTAssertTrue(server.writes.isEmpty)
                page.attach(server.link, raw: false, verified: p)
            }
            p.captionStyle.enabled = false
            let reopened = server.page(defaults)
            reopened.attach(server.link, raw: raw, verified: nil)
            XCTAssertNotNil(try p.transcriptForUpload(), "raw=\(raw)")
            XCTAssertEqual(reopened.state(for: p), .nextUpload, "raw=\(raw)")
            reopened.saved(p)
            await reopened.waitForIdle()
            let body = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(server.published)) as? [String: Any])
            XCTAssertEqual(body["cc"] as? Bool, raw)
            p.effectSegments = [.init(startTime: 0, endTime: 2, payload: .speed(.init(rate: 2, muteAudio: false)))]
            reopened.saved(p)
            await reopened.waitForIdle()
            XCTAssertEqual(reopened.state(for: p), .changed)
            XCTAssertEqual(server.writes.count, 1)
        }
    }

    func testOfflineRetryAndStickyWithdrawalWarning() async throws {
        let server = Server()
        let defaults = try makeDefaults()
        let page = server.page(defaults)
        page.attach(server.link, raw: true, verified: nil)
        var p = project()
        p.showTranscriptOnSharePage = true
        page.saved(p)
        await page.waitForIdle()
        let original = server.published
        server.offline = true
        p.transcript = project("Changed").transcript
        page.saved(p)
        XCTAssertEqual(page.state(for: p), .offline)
        XCTAssertEqual(server.published, original)
        server.offline = false
        page.reconnect()
        await page.waitForIdle()
        XCTAssertNotEqual(server.published, original)
        let updated = server.published
        server.failure = .unavailable
        p.transcript = project("ChangedAgain").transcript
        page.saved(p)
        await page.waitForIdle()
        XCTAssertEqual(page.state(for: p), .failed)
        XCTAssertEqual(server.published, updated)
        server.failure = nil
        page.saved(p)
        await page.waitForIdle()
        XCTAssertNotEqual(server.published, updated)
        p.showTranscriptOnSharePage = false
        server.failure = .unavailable
        page.saved(p, removing: true)
        await page.waitForIdle()
        XCTAssertNotNil(server.published)
        XCTAssertEqual(page.state(for: p), .removalFailed)
        let reopened = server.page(defaults)
        reopened.attach(server.link, raw: true, verified: nil)
        await reopened.refresh()
        XCTAssertEqual(reopened.state(for: p), .removalFailed)
        server.failure = nil
        reopened.saved(p)
        await reopened.waitForIdle()
        XCTAssertNil(server.published)
        XCTAssertEqual(reopened.state(for: p), .off)
    }

    func testExpiredOwnerUsesServerPresenceEvenWithNoLocalReceipt() async throws {
        let server = Server()
        server.active = false
        server.published = Data("Remote".utf8)
        let defaults = try makeDefaults()
        let page = server.page(defaults)
        page.attach(server.link, raw: false, verified: nil)
        let p = project()
        await page.refresh()
        XCTAssertEqual(page.state(for: p), .removeOnly)
        let reopened = server.page(defaults)
        reopened.attach(server.link, raw: false, verified: nil)
        server.offline = true
        await reopened.refresh()
        XCTAssertEqual(reopened.state(for: p), .removeOnly)
        server.offline = false
        server.published = nil
        await reopened.refresh()
        XCTAssertEqual(reopened.state(for: p), .hidden)
        server.published = Data("Remote".utf8)
        await reopened.refresh()
        reopened.saved(p, removing: true)
        await reopened.waitForIdle()
        XCTAssertEqual(server.writes.count, 1)
        XCTAssertNil(server.published)
        XCTAssertEqual(reopened.state(for: p), .hidden)
    }

    func testMutedOrEmptyVideoDoesNotSendAChapterOnlyDocument() async throws {
        let server = Server()
        let page = server.page(try makeDefaults())
        page.attach(server.link, raw: true, verified: nil)
        var p = project()
        await page.refresh()
        p.transcript = nil
        XCTAssertEqual(page.state(for: p), .noTranscript)
        p.transcript = project().transcript
        p.addChapter(at: 0, title: "Manual")
        p.showTranscriptOnSharePage = true
        p.audioTracks[0].volume = 0
        XCTAssertEqual(page.state(for: p), .mutedTrack)
        page.saved(p)
        p.audioTracks[1].isMuted = true
        XCTAssertEqual(page.state(for: p), .soundOff)
        page.saved(p)
        await page.waitForIdle()
        XCTAssertTrue(server.writes.isEmpty)
        p.audioTracks[0].volume = 1
        page.saved(p)
        await page.waitForIdle()
        XCTAssertEqual(server.writes.count, 1)
    }

    func testTurningOffWhilePublishingWaitsForTheLastPut() async throws {
        let server = Server()
        let page = server.page(try makeDefaults())
        page.attach(server.link, raw: true, verified: nil)
        var p = project()
        p.showTranscriptOnSharePage = true
        let (entered, signal) = AsyncStream<Void>.makeStream()
        let (delayed, release) = AsyncStream<Void>.makeStream()
        server.wait = {
            signal.finish()
            for await _ in delayed {}
        }
        page.saved(p)
        for await _ in entered {}
        server.wait = nil
        p.showTranscriptOnSharePage = false
        page.saved(p, removing: true)
        release.finish()
        await page.waitForIdle()
        XCTAssertEqual(server.writes.count, 2)
        XCTAssertNil(server.published)
        XCTAssertEqual(page.state(for: p), .off)
    }

    func testOldLookupCannotOverrideASaveAndRetryHonorsServerDelay() async throws {
        let server = Server()
        let page = server.page(try makeDefaults())
        page.attach(server.link, raw: true, verified: nil)
        var p = project()
        p.showTranscriptOnSharePage = true
        server.failure = .rateLimited(retryAfter: 3)
        server.beforeReply = {
            page.saved(p)
            await page.waitForIdle()
        }
        await page.refresh()
        server.beforeReply = nil
        XCTAssertEqual(server.delays, [3])
        XCTAssertNotNil(server.published)
        guard case .updated = page.state(for: p) else { return XCTFail("A stale read hid the updated text") }
    }

    func testQueuedPublicationRechecksTimelineConsentAndAudioBeforeReconnect() async throws {
        for mode in ["cut", "mute", "off", "unsupported"] {
            let server = Server()
            let page = server.page(try makeDefaults())
            page.attach(server.link, raw: true, verified: nil)
            var p = project()
            p.showTranscriptOnSharePage = true
            server.offline = true
            page.saved(p)
            switch mode {
            case "cut": p.trimRegions = [.init(startTime: 0, endTime: 1)]
            case "mute": p.audioTracks[0].isMuted = true
            case "off": p.showTranscriptOnSharePage = false
            default: server.supported = false
            }
            page.saved(p, removing: mode == "off")
            server.offline = false
            page.reconnect()
            await page.waitForIdle()
            XCTAssertTrue(server.writes.isEmpty, mode)
        }
    }

    func testRemoteWithdrawalIsNotUndoneByUnrelatedSave() async throws {
        let server = Server()
        let page = server.page(try makeDefaults())
        page.attach(server.link, raw: true, verified: nil)
        var p = project()
        p.showTranscriptOnSharePage = true
        page.saved(p)
        await page.waitForIdle()
        server.published = nil
        await page.refresh()
        p.showsCursor.toggle()
        page.saved(p)
        await page.waitForIdle()
        XCTAssertNil(server.published)
        XCTAssertEqual(server.writes.count, 1)
        p.showTranscriptOnSharePage = false
        page.saved(p, removing: true)
        p.showTranscriptOnSharePage = true
        page.saved(p)
        await page.waitForIdle()
        XCTAssertNotNil(server.published)
    }

    func testUnmutingLocallyCannotPublishWordsAbsentFromUploadedVideo() async throws {
        let server = Server()
        let page = server.page(try makeDefaults())
        var p = project()
        p.showTranscriptOnSharePage = true
        p.audioTracks[0].isMuted = true
        page.attach(server.link, raw: false, verified: p)
        await page.refresh()
        page.saved(p)
        XCTAssertEqual(page.state(for: p), .mutedTrack)
        p.audioTracks[0].isMuted = false
        page.saved(p)
        await page.waitForIdle()
        XCTAssertEqual(page.state(for: p), .changed)
        XCTAssertTrue(server.writes.isEmpty)
    }

    func testMutedLocalAudioNeverDeniesAnExistingPublication() async throws {
        let server = Server()
        let page = server.page(try makeDefaults())
        var p = project()
        p.showTranscriptOnSharePage = true
        page.attach(server.link, raw: true, verified: nil)
        page.saved(p)
        await page.waitForIdle()
        let original = try XCTUnwrap(server.published)
        for i in p.audioTracks.indices {
            p.audioTracks[i].volume = 0
            page.saved(p)
            await page.waitForIdle()
            XCTAssertEqual(page.state(for: p), .changed)
            XCTAssertEqual(server.published, original)
        }
        XCTAssertEqual(server.writes.count, 1)
        p.showTranscriptOnSharePage = false
        page.saved(p, removing: true)
        await page.waitForIdle()
        XCTAssertNil(server.published)
    }

    func testFailedLookupDoesNotImplyAbsenceOrPublishOnRetry() async throws {
        let server = Server()
        let page = server.page(try makeDefaults())
        page.attach(server.link, raw: true, verified: nil)
        server.published = Data("Published".utf8)
        server.readError = .unavailable
        await page.refresh()
        XCTAssertEqual(page.state(for: project()), .off)
        var on = project()
        on.showTranscriptOnSharePage = true
        XCTAssertEqual(page.state(for: on), .lookupFailed)
        server.readError = nil
        await page.refresh()
        XCTAssertEqual(page.state(for: project()), .removeOnly)
        server.readError = .unavailable
        await page.refresh()
        XCTAssertEqual(page.state(for: project()), .lookupFailed)
        XCTAssertTrue(server.writes.isEmpty)
    }

    func testLocalLimitFailureIsDistinctFromRetryableUploadFailure() async throws {
        let server = Server()
        let page = server.page(try makeDefaults())
        page.attach(server.link, raw: true, verified: nil)
        var p = project()
        p.showTranscriptOnSharePage = true
        for i in 0...100 { p.addChapter(at: Double(i) / 20, title: "Section") }
        page.saved(p)
        await page.waitForIdle()
        XCTAssertEqual(page.state(for: p), .limit(.chapterCount))
        XCTAssertTrue(server.writes.isEmpty)
        p.removeAllChapters()
        page.saved(p)
        await page.waitForIdle()
        XCTAssertNotNil(server.published)
    }

    func testRetryActionPublishesSavedCorrectionThenWithdrawsAfterExpiry() async throws {
        let server = Server()
        let page = server.page(try makeDefaults())
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let editor = EditorCoordinator(project: project(), outputFormat: .mp4,
                                       persistenceTarget: .historyManifest(root.appendingPathComponent("project.json")))
        defer { editor.prepareForClose() }
        editor.transcriptPage = page
        page.attach(server.link, raw: true, verified: nil)
        editor.setTranscriptSharing(true)
        await page.waitForIdle()
        let initial = try XCTUnwrap(server.published)
        server.failure = .unavailable
        try editor.applyTranscriptEdits([.setText(0, "Revised")])
        XCTAssertTrue(editor.flushPendingProjectSave())
        await page.waitForIdle()
        XCTAssertEqual(page.state(for: editor.project), .failed)
        XCTAssertEqual(server.published, initial)
        server.failure = nil
        editor.retryTranscriptSharing()
        await page.waitForIdle()
        XCTAssertNotEqual(server.published, initial)
        guard case .updated = page.state(for: editor.project) else { return XCTFail("Expected saved correction") }
        server.active = false
        server.failure = .unavailable
        editor.setTranscriptSharing(false)
        await page.waitForIdle()
        XCTAssertEqual(page.state(for: editor.project), .removalFailed)
        XCTAssertNotNil(server.published)
        server.failure = nil
        editor.retryTranscriptSharing()
        await page.waitForIdle()
        XCTAssertEqual(page.state(for: editor.project), .hidden)
        XCTAssertNil(server.published)
    }

    func testPublicationUsesTheSavedProjectAfterBlurAnalysis() async throws {
        let server = Server()
        let defaults = try makeDefaults()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try HistoryStore(directory: root)
        let entry = HistoryEntry(captureMode: .recording, imageWidth: 160, imageHeight: 120,
                                 thumbnailFileName: "thumbnail.jpg", fullImageFileName: "rec.mov", fileSize: 0)
        try store.insert(entry)
        let history = HistoryCoordinator(settings: AppSettings(defaults: defaults), store: store,
                                         networkPolicy: NetworkPolicy(isOffline: true))
        let page = server.page(defaults)
        history.transcriptPages[entry.id] = page
        let url = try XCTUnwrap(history.storedManifestURL(for: entry.id))
        let target = NormalizedRect(x: 0.2, y: 0.4, width: 0.3, height: 0.1)
        var before = project()
        before.showTranscriptOnSharePage = true
        before.effectSegments = [.init(startTime: 0, endTime: 6, payload: .blur(.init(rect: target)))]
        let editor = EditorCoordinator(project: before, outputFormat: .mp4, persistenceTarget: .historyManifest(url))
        defer { editor.prepareForClose() }
        editor.transcriptPage = page
        try CapsoProjectBundle.saveManifest(editor.currentManifest(), to: url)
        try Data().write(to: url.deletingLastPathComponent().appendingPathComponent(entry.fullImageFileName))
        history.recordingExports.flushEdits = { _ in editor.flushPendingProjectSave() }
        editor.selectedEffectSegmentID = before.effectSegments.first?.id
        let track = BlurFollowTrack(axis: .vertical, target: target, interval: 0...6, length: 120, breadth: 160,
                                    frames: [.init(time: 0, span: 46..<62, state: .visible)], referenceTime: 0)
        editor.blurFollow.analyze = { _, _, _, _, _ in track }
        editor.followBlur()
        var exported: RecordingProject?
        editor.requestExport(.save) { exported = $0.project }
        try editor.applyTranscriptEdits([.setText(0, "Corrected")])
        XCTAssertNil(exported)
        await editor.blurFollow.task?.value
        XCTAssertEqual(exported?.effectSegments.first?.blurTrack, track)
        XCTAssertTrue(server.writes.isEmpty)

        // History flushes pending edits before it takes the upload snapshot.
        let snapshot = try history.recordingSnapshot(entry, action: .upload)
        let video = try XCTUnwrap(snapshot.project)
        XCTAssertEqual(video.effectSegments, exported?.effectSegments)
        XCTAssertEqual(video.transcript, exported?.transcript)
        XCTAssertNotEqual(try video.transcriptForUpload(), try before.transcriptForUpload())
        history.recordingPublished(entry.id, link: server.link, uploaded: video,
                                   access: CloudAccess(configuration: nil, enabled: false, defaults: defaults),
                                   owner: server.owner, file: server.file)
        await page.waitForIdle()
        XCTAssertEqual(server.writes.count, 1)
        XCTAssertEqual(server.published, try video.transcriptForUpload())
    }

    func testHistoryRechecksSavedConsentAndRecoveredVersion() async throws {
        let server = Server()
        let defaults = try makeDefaults()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try HistoryStore(directory: root)
        let entry = HistoryEntry(captureMode: .recording, imageWidth: 160, imageHeight: 120,
                                 thumbnailFileName: "thumbnail.jpg", fullImageFileName: "rec.mov", fileSize: 0)
        try store.insert(entry)
        let history = HistoryCoordinator(settings: AppSettings(defaults: defaults), store: store,
                                         networkPolicy: NetworkPolicy(isOffline: true))
        let access = CloudAccess(configuration: nil, enabled: false, defaults: defaults)
        let page = server.page(defaults)
        history.transcriptPages[entry.id] = page
        let url = try XCTUnwrap(history.storedManifestURL(for: entry.id))
        var p = project()
        p.showTranscriptOnSharePage = true
        func save(_ value: RecordingProject) throws {
            try CapsoProjectBundle.saveManifest(.init(outputFormat: "mp4", exportQualityRawValue: "maximum",
                                                      videoCodecRawValue: "h264", project: value), to: url)
            history.recordingExports.invalidate(url)
        }
        var off = p
        off.showTranscriptOnSharePage = false
        try save(off)
        history.recordingPublished(entry.id, link: server.link, uploaded: p, access: access,
                                   owner: server.owner, file: server.file)
        await page.waitForIdle()
        XCTAssertTrue(server.writes.isEmpty)
        let version = history.recordingExports.version(at: url)
        try save(p)
        let stale = UploadResult(kind: .editedRecording, bytes: 4, id: server.file, link: server.link,
                                 history: .init(id: entry.id, version: version), cancellationRequested: false)
        history.recoverTranscript(stale, access: access)
        await page.waitForIdle()
        XCTAssertTrue(server.writes.isEmpty)
        let current = history.recordingExports.version(at: url)
        let result = UploadResult(kind: .editedRecording, bytes: 4, id: server.file, link: server.link,
                                  history: .init(id: entry.id, version: current), cancellationRequested: false)
        history.recoverTranscript(result, access: access)
        await page.waitForIdle()
        XCTAssertEqual(server.writes.count, 1)
        XCTAssertTrue(history.setCloudURL(id: entry.id, url: server.link.absoluteString, version: current))
        XCTAssertTrue(history.transcriptPage(for: url, project: p, access: access) === page)
        let copy = root.appendingPathComponent("copy").appendingPathComponent(url.lastPathComponent)
        XCTAssertNil(history.transcriptPage(for: copy, project: p, access: access).link)
        history.removeUploadedLink(server.link)
        XCTAssertNil(page.link)
    }
}
