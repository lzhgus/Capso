import AppKit
import CaptureKit
import enum AgentKit.AgentUploadFailure
import EditorKit
import HistoryKit
import enum RecordingKit.RecordingFormat
import SharedKit
import SwiftUI
import Testing
import UniformTypeIdentifiers
import os
@testable import AccountKit
@testable import ShareKit
@testable import Capso

private final class UploadFixture: CredentialStore {
    func installationID() throws -> UUID { UUID() }
    let reads = OSAllocatedUnfairLock(initialState: 0)
    let calls = OSAllocatedUnfairLock(initialState: [String]())
    let uid = UUID()
    let signedIn: Bool
    let subscribed: Bool

    init(signedIn: Bool = true, subscribed: Bool = false) {
        self.signedIn = signedIn
        self.subscribed = subscribed
    }
    let next = UUID()
    let hidden = UUID()
    let declared = OSAllocatedUnfairLock(initialState: (type: "", bytes: 0))
    let failure = OSAllocatedUnfairLock(initialState: Optional<String>.none)
    let pauseCompletion = OSAllocatedUnfairLock(initialState: false)
    let rejectDelete = OSAllocatedUnfairLock(initialState: false)
    let link = URL(string: "https://127.0.0.1/s/abcdefghijklmnopqrst-_")!
    let config = CloudConfiguration(values: ["CapsoCloudURL": "https://127.0.0.1"])!

    func load() throws -> Credentials? {
        reads.withLock { $0 += 1 }
        guard signedIn else { return nil }
        return Credentials(accountID: uid, email: "test@example.invalid", refreshToken: "fake")
    }
    func save(_ credentials: Credentials) throws {}
    func delete() throws {}

    func send(_ request: URLRequest) async throws -> CloudHTTP.Reply {
        let path = try #require(request.url?.path)
        calls.withLock { $0.append(path) }
        let body: String
        if path == "/auth/v1/token" {
            body = """
            {"access_token":"fake","refresh_token":"rotated","expires_in":3600,
             "user":{"id":"\(uid)","email":"test@example.invalid"}}
            """
        } else if path == "/status" {
            body = """
            {"auto_renew":false,"available_until":\(subscribed ? "\"2040-01-01T00:00:00Z\"" : "null"),"offers":["monthly"],"storage":{"used_bytes":12000,
             "reserved_bytes":0,"quota_bytes":500000,"max_file_bytes":17000,"links_until":"2027-02-02T10:00:00Z"}}
            """
        } else if path == "/uploads/start", let failure = failure.withLock({ $0 }) {
            let data = try #require(request.httpBody)
            let json = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
            let type = try #require(json["type"] as? String)
            let bytes = try #require(json["bytes"] as? Int)
            declared.withLock { $0 = (type, bytes) }
            let status = switch failure {
            case "daily_limit": 429
            case "file_too_large": 413
            case "access_required": 403
            default: 409
            }
            return (Data("{\"code\":\"\(failure)\"}".utf8), status, nil)
        } else if path == "/files" {
            if let query = request.url?.query {
                #expect(query == "cursor=\(next.uuidString)")
                body = """
                {"items":[{"id":"\(hidden)","created_at":"2026-01-01T12:00:00Z","type":"video/mp4",
                 "bytes":55231,"link":null}],"next_cursor":null}
                """
            } else {
                body = """
                {"items":[{"id":"\(next)","link":"\(link)","type":"image/png","bytes":35,
                 "created_at":"2026-02-01T00:00:00.123Z"}],"next_cursor":"\(next)"}
                """
            }
        } else if request.httpMethod == "DELETE" {
            if rejectDelete.withLock({ $0 }) { return (Data(), 503, nil) }
            body = #"{"deleted":true}"#
        } else {
            let data = try #require(request.httpBody)
            let json = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
            let id = try #require(json["id"] as? String)
            switch path {
            case "/uploads/start":
                body = """
                {"state":"uploading","id":"\(id)","link":"\(link)","part_size":4,"part_count":1,
                 "urls":[{"number":1,"bytes":4,"url":"https://example.r2.cloudflarestorage.com/part"}]}
                """
            case "/uploads/complete":
                while pauseCompletion.withLock({ $0 }) { try await Task.sleep(for: .milliseconds(5)) }
                body = """
                {"state":"ready","id":"\(id)","link":"\(link)","bytes":4}
                """
            default: throw URLError(.badServerResponse)
            }
        }
        return (Data(body.utf8), 200, nil)
    }
}

@MainActor
struct CloudDestinationTests {
    @Test(arguments: [false, true])
    func automaticUploadChecksBlurBeforePublishingTheMatchingTranscript(_ timelineChanged: Bool) async throws {
        let name = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: name))
        let root = FileManager.default.temporaryDirectory.appending(path: name)
        let board = NSPasteboard.withUniqueName()
        defer {
            defaults.removePersistentDomain(forName: name)
            try? FileManager.default.removeItem(at: root)
            board.releaseGlobally()
        }
        let store = try HistoryStore(directory: root)
        let entry = HistoryEntry(captureMode: .recording, imageWidth: 160, imageHeight: 120,
                                 thumbnailFileName: "thumb.jpg", fullImageFileName: "rec.mov", fileSize: 0)
        try store.insert(entry)
        let policy = NetworkPolicy(isOffline: false)
        let history = HistoryCoordinator(settings: AppSettings(defaults: defaults), store: store, networkPolicy: policy)
        let manifest = try #require(history.storedManifestURL(for: entry.id))
        let video = try await DualAudioFixture.make(audioTrackCount: 1, durationSeconds: 2)
        defer { try? FileManager.default.removeItem(at: video) }

        var project = RecordingProject(sourceVideoURL: video, videoDuration: 2, videoSize: .zero,
                                       recordingAreaSize: .zero, transcript: Transcript(
                                        locale: "en", trackIDs: [0], texts: ["Original", "words."], times: [0, 1, 1, 2]))
        project.showTranscriptOnSharePage = true
        try CapsoProjectBundle.saveManifest(.init(outputFormat: "mp4", project: project), to: manifest)

        let fixture = UploadFixture(subscribed: true)
        let http = CloudHTTP(send: { request in
            guard request.url?.path == "/uploads/start" else { return try await fixture.send(request) }
            let body = try #require(request.httpBody)
            let json = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
            let id = try #require(json["id"] as? String)
            let bytes = try #require(json["bytes"] as? Int)
            fixture.calls.withLock { $0.append("/uploads/start") }
            let reply = #"{"state":"ready","id":"\#(id)","link":"\#(fixture.link)","bytes":\#(bytes)}"#
            return (Data(reply.utf8), 200, nil)
        }, offline: { false }, log: { _, _ in })
        let account = CloudAccount(configuration: fixture.config, http: http, store: fixture,
                                   uploadRoot: root.appending(path: "uploads"),
                                   transport: UploadTransport { _, _, _ in throw URLError(.badServerResponse) })
        let access = CloudAccess(configuration: fixture.config, enabled: true, defaults: defaults, account: account)
        let destination = CloudDestination(access: access, account: account, history: history)
        history.shareCoordinator = ShareCoordinator(pasteboard: board, destination: destination, networkPolicy: policy)
        var writes: [Data?] = []
        let page = TranscriptPage(defaults: defaults, access: { .init(owner: fixture.uid, canUpload: true) },
                                  offline: { false }, read: { _, _, _ in nil }, write: { [weak history] data, link, _, _ in
            #expect(link == fixture.link)
            #expect(history?.recordingEntry(entry.id)?.cloudURL == link.absoluteString)
            writes.append(data)
            return fixture.next
        })
        history.transcriptPages[entry.id] = page
        let session = BlurFollowSession()
        history.recordingExports.isAnalyzingBlur = { $0 == manifest && session.progress != nil }
        do {
            _ = try await history.uploadRecording(url: video, mode: .recording, entryID: entry.id,
                                                  waitForCopy: { session.progress = 0 })
            Issue.record("Analysis started before transfer")
        } catch RecordingDeliveryError.analyzingBlur {}
        #expect(!fixture.calls.withLock { $0.contains("/uploads/start") })
        #expect(page.link == nil && writes.isEmpty)

        // Retrying an original video can publish text only on the original timeline.
        session.reset()
        project.transcript = Transcript(locale: "en", trackIDs: [0], texts: ["Corrected", "words."], times: [0, 1, 1, 2])
        if timelineChanged { project.trimRegions = [.init(startTime: 0, endTime: 1)] }
        try CapsoProjectBundle.saveManifest(.init(outputFormat: "mp4", project: project), to: manifest)
        let link = try await history.uploadRecording(url: video, mode: .recording, entryID: entry.id)
        await page.waitForIdle()
        #expect(page.link == link)
        #expect(fixture.calls.withLock { $0.filter { $0 == "/uploads/start" }.count } == 1)
        if timelineChanged {
            #expect(writes.isEmpty)
        } else {
            let expected = try #require(try project.transcriptForUpload(cc: true))
            #expect(writes == [Optional(expected)])
        }
    }

    private func transcriptLogin(_ fixture: UploadFixture, defaults: UserDefaults,
                                 other: UploadFixture? = nil) async -> CloudAccess {
        let http = CloudHTTP(send: { request in
            if request.httpMethod == "PUT" {
                fixture.calls.withLock { $0.append("PUT") }
                if fixture.failure.withLock({ $0 != nil }) { return (Data(), 503, nil) }
                return (Data(#"{"saved":true}"#.utf8), 200, nil)
            }
            switch request.url?.path {
            case "/otp": return (Data(), 202, nil)
            case "/auth/v1/logout": return (Data(), 204, nil)
            case "/auth/v1/verify":
                let other = try #require(other)
                let login = #"{"access_token":"new","refresh_token":"next","expires_in":3600,"user":{"id":"\#(other.uid)","email":"other@example.invalid"}}"#
                return (Data(login.utf8), 200, nil)
            case "/status":
                let reply = #"{"auto_renew":false,"available_until":"2040-01-01T00:00:00Z","offers":["monthly"],"storage":{"used_bytes":1,"reserved_bytes":0,"quota_bytes":2,"max_file_bytes":2,"supports_transcript":true}}"#
                return (Data(reply.utf8), 200, nil)
            case "/files":
                let reply = """
                {"items":[{"id":"\(fixture.next)","link":"\(fixture.link)","type":"video/mp4","bytes":1,"created_at":"","transcript":true}]}
                """
                return (Data(reply.utf8), 200, nil)
            default: return try await fixture.send(request)
            }
        }, offline: { false }, log: { _, _ in })
        let account = CloudAccount(configuration: fixture.config, http: http, store: fixture)
        await account.refreshStatus()
        return CloudAccess(configuration: fixture.config, enabled: true, defaults: defaults, account: account)
    }

    @Test(arguments: ["recover", "exhaust", "reenable", "switch", "signOut", "success", "coalesce", "putFailure"])
    func failedWithdrawalRetriesWithoutUserAction(_ mode: String) async throws {
        let name = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        defaults.set(true, forKey: "UploadToCapsoCloud")
        let user = UploadFixture()
        let other = UploadFixture()
        let access = await transcriptLogin(user, defaults: defaults, other: other)
        defer { withExtendedLifetime(access) {} }
        let account = try #require(access.openedAccount)
        let queue = TranscriptWithdrawals(defaults: defaults, owner: user.uid)
        let page = access.transcripts.makePage()
        page.attach(user.link, raw: true, verified: nil)
        await page.refresh()
        var project = RecordingProject(sourceVideoURL: URL(fileURLWithPath: "/fixture.mov"),
                                       videoDuration: 2, videoSize: .zero, recordingAreaSize: .zero,
                                       transcript: Transcript(locale: "en", trackIDs: [0], texts: ["Hello"], times: [0, 1]))
        #expect(page.state(for: project) == .removeOnly)
        func attempts() -> Int {
            user.calls.withLock { $0.filter { $0.hasSuffix("/transcript") }.count }
        }
        #expect(access.transcripts.withdrawalRetry == nil)
        var delays: [Duration] = []
        access.transcripts.waitForWithdrawalRetry = { delay in
            delays.append(delay)
            #expect(attempts() == delays.count)
            #expect(page.state(for: project) == .removalFailed)
            switch mode {
            case "recover" where delays.count == 2:
                user.rejectDelete.withLock { $0 = false }
            case "coalesce" where delays.count == 1:
                // A second failed withdrawal during the wait shares this timer.
                page.saved(project, removing: true)
                await page.waitForIdle()
                #expect(attempts() == 2)
                user.rejectDelete.withLock { $0 = false }
            case "reenable":
                project.showTranscriptOnSharePage = true
                page.saved(project)
                await page.waitForIdle()
            case "signOut", "switch":
                await account.signOut()
                #expect(account.accountID == nil)
                if mode == "switch" {
                    await account.sendCode(to: "other@example.invalid")
                    await account.verify(code: "123456")
                    #expect(account.accountID == other.uid)
                }
            default: break
            }
        }
        user.rejectDelete.withLock { $0 = mode != "success" }
        if mode == "putFailure" {
            user.failure.withLock { $0 = "unavailable" }
            project.showTranscriptOnSharePage = true
        }
        page.saved(project, removing: !project.showTranscriptOnSharePage)
        await page.waitForIdle()
        await access.transcripts.withdrawalRetry?.task.value
        #expect(access.transcripts.withdrawalRetry == nil)
        switch mode {
        case "recover":
            #expect(delays == [.seconds(60), .seconds(300)])
            #expect(attempts() == 3)
            #expect(queue.entries.isEmpty)
            #expect(page.state(for: project) == .off)
        case "exhaust":
            #expect(delays == [.seconds(60), .seconds(300), .seconds(900)])
            #expect(attempts() == 4)
            #expect(queue.entries.count == 1)
            #expect(page.state(for: project) == .removalFailed)
        case "coalesce":
            #expect(delays == [.seconds(60)])
            #expect(attempts() == 3)
            #expect(queue.entries.isEmpty)
        case "putFailure":
            #expect(delays.isEmpty)
            #expect(user.calls.withLock { $0.contains("PUT") })
            #expect(attempts() == 0)
        case "success":
            #expect(delays.isEmpty)
            #expect(attempts() == 1)
            #expect(queue.entries.isEmpty)
            #expect(page.state(for: project) == .off)
        default:
            #expect(delays == [.seconds(60)])
            #expect(attempts() == 1)
            #expect(queue.entries.isEmpty == (mode == "reenable"))
            if mode == "reenable" {
                guard case .updated = page.state(for: project) else {
                    Issue.record("Re-enabled text missing")
                    return
                }
            }
        }
    }

    @Test(arguments: ["exit", "failure", "reopened"])
    func withdrawalsResumeOnlyForTheirOwnerWithoutAnEditor(_ mode: String) async throws {
        let name = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        defaults.set(true, forKey: "UploadToCapsoCloud")
        let user = UploadFixture()
        let other = UploadFixture()
        let path = "/files/\(user.next)/transcript"
        func attempts(_ fixture: UploadFixture) -> Int {
            fixture.calls.withLock { $0.filter { $0.hasSuffix("/transcript") }.count }
        }
        func recover(_ fixture: UploadFixture) async throws {
            let access = await transcriptLogin(fixture, defaults: defaults)
            let account = try #require(access.openedAccount)
            await access.transcripts.restore(account)
        }
        var project = RecordingProject(sourceVideoURL: URL(fileURLWithPath: "/fixture.mov"),
                                       videoDuration: 2, videoSize: .zero, recordingAreaSize: .zero)
        do {
            let access = await transcriptLogin(user, defaults: defaults)
            defer { withExtendedLifetime(access) {} }
            let page = access.transcripts.makePage()
            page.attach(user.link, raw: true, verified: nil)
            await page.refresh()
            #expect(page.state(for: project) == .removeOnly)
            user.rejectDelete.withLock { $0 = true }
            page.saved(project, removing: true)
            if mode == "exit" {
                page.detach() // The process cannot finish the scheduled task.
            } else {
                await page.waitForIdle()
                #expect(attempts(user) == 1)
            }
            if mode == "reopened" {
                project.showTranscriptOnSharePage = true
                page.saved(project)
            }
        }
        let before = attempts(user)
        await Task.yield()
        user.rejectDelete.withLock { $0 = false }
        try await recover(other)
        #expect(attempts(other) == 0)
        try await recover(user)
        let expected = mode == "reopened" ? 0 : 1
        #expect(user.calls.withLock { $0.filter { $0 == path }.count } == before + expected)
        try await recover(user)
        #expect(attempts(user) == before + expected)
    }

    @Test func firstClickCancelsAgentUploadInNonKeyPanel() async throws {
        let display = AgentUploadProgress()
        var cancellations = 0
        display.begin(agent: "Test", delay: .seconds(60)) { cancellations += 1 }
        let panel = display.makePanel(agent: "Test")
        defer { display.finish(); panel.close() }
        // AppKit needs an ordered window for button tracking, even for local events.
        panel.alphaValue = 0
        panel.orderBack(nil)
        try await Task.sleep(for: .milliseconds(100))
        let stack = try #require(panel.contentView as? NSStackView)
        stack.layoutSubtreeIfNeeded()
        let controls = try #require(stack.arrangedSubviews.last as? NSStackView)
        let button = try #require(controls.arrangedSubviews.last as? NSButton)
        let frame = button.convert(button.bounds, to: nil)
        let point = NSPoint(x: frame.midX, y: frame.midY)
        func mouse(_ type: NSEvent.EventType) throws -> NSEvent {
            try #require(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                                            timestamp: ProcessInfo.processInfo.systemUptime,
                                            windowNumber: panel.windowNumber, context: nil,
                                            eventNumber: 1, clickCount: 1, pressure: 1))
        }
        let down = try mouse(.leftMouseDown)
        let up = try mouse(.leftMouseUp)
        try #require(stack.superview?.hitTest(point) === button)
        #expect(panel.styleMask.contains(.nonactivatingPanel))
        #expect(panel.isMovableByWindowBackground)
        #expect(!button.mouseDownCanMoveWindow)
        #expect(button.acceptsFirstMouse(for: down))
        #expect(!panel.isKeyWindow)
        // Let AppKit track the button, whether it handles mouse-up in a nested
        // tracking loop or on the next turn of the main run loop.
        NSApp.postEvent(up, atStart: true)
        panel.sendEvent(down)
        display.update(36, 100)
        if let event = NSApp.nextEvent(matching: .leftMouseUp, until: .distantPast,
                                       inMode: .default, dequeue: false), event.window === panel {
            _ = NSApp.nextEvent(matching: .leftMouseUp, until: .distantPast, inMode: .default, dequeue: true)
            panel.sendEvent(event)
        }
        #expect(display.cancelled)
        #expect(cancellations == 1)
    }

    @Test(arguments: [CloudAccount.Issue.deviceRemoved, .sessionExpired])
    func refreshKeepsContentButBlocksMutationsUntilSignOut(_ reason: CloudAccount.Issue) async throws {
        let fixture = UploadFixture()
        let (started, signal) = AsyncStream<Void>.makeStream()
        let (pending, release) = AsyncStream<Void>.makeStream()
        defer { release.finish() }
        let http = CloudHTTP(send: { request in
            let path = request.url?.path
            if path == "/auth/v1/token", fixture.calls.withLock({ $0.isEmpty }) {
                return try await fixture.send(request)
            }
            let initial = fixture.calls.withLock { paths in
                defer { paths.append(path ?? "") }
                return !paths.contains("/status")
            }
            if path == "/devices" {
                let list = """
                {"device_limit":4,"devices":[{"id":"\(fixture.next)","version":"\(fixture.hidden)","name":"Mac",
                "current":false,"added_at":"2026-01-01T00:00:00Z","last_used":"2026-01-01T00:00:00Z"}]}
                """
                return (Data(list.utf8), 200, nil)
            }
            if initial {
                let snapshot = """
                {"auto_renew":true,"available_until":"2030-01-01T00:00:00Z","device_limit":4,"refund":{"state":"eligible"}}
                """
                return (Data(snapshot.utf8), 200, nil)
            }
            if path == "/status" {
                signal.finish()
                for await _ in pending {}
            }
            let code = reason == .deviceRemoved ? "device_removed" : "session_expired"
            return (Data(#"{"code":"\#(code)"}"#.utf8), 401, nil)
        }, offline: { false }, log: { _,_ in })
        let account = CloudAccount(configuration: fixture.config, http: http, store: fixture)
        await account.refreshStatus()
        let previous = CloudPage(account, offline: false)
        let device = try #require(previous.devices?.devices.first)
        let check = Task {
            defer { signal.finish() }
            await account.refreshStatus()
        }
        for await _ in started {}
        let page = CloudPage(account, offline: false)
        #expect(page.state == .loading && !page.checkingAccount && page.showStatus)
        #expect(page.status?.autoRenew == true && page.status == previous.status)
        #expect(page.devices == previous.devices && page.deviceActionsDisabled)
        await account.renameDevice(device, to: "New name")
        await account.removeDevice(device)
        await account.requestRefund()
        await account.startPayment(.monthly) { _ in Issue.record("Unexpected checkout"); return false }
        #expect(fixture.calls.withLock { $0 } == ["/auth/v1/token", "/status", "/devices", "/status"])
        release.finish()
        await check.value
        let signedOut = CloudPage(account, offline: false)
        #expect(signedOut.state == .signedOut && signedOut.issue == reason)
        #expect(signedOut.email == nil && signedOut.status == nil && signedOut.devices == nil)
    }

    @Test(arguments: [false, true])
    func shareSettingsReadOnlyKnownAccount(_ selected: Bool) async throws {
        let name = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let fixture = UploadFixture(subscribed: true)
        let http = CloudHTTP(send: { request in
            switch request.url?.path {
            case "/status":
                fixture.calls.withLock { $0.append("/status") }
                return (Data(#"{"auto_renew":false,"device_limit":4}"#.utf8), 200, nil)
            case "/devices":
                fixture.calls.withLock { $0.append("/devices") }
                return (Data(#"{"device_limit":4,"devices":[]}"#.utf8), 200, nil)
            default: return try await fixture.send(request)
            }
        }, offline: { false }, log: { _,_ in })
        let account = CloudAccount(configuration: fixture.config, http: http, store: fixture)
        let first = CloudAccess(configuration: fixture.config, enabled: true, defaults: defaults, account: account)
        first.select(selected)
        #expect(!first.showsAccountEntry)
        #expect(first.visitSettings(.cloudShare, offline: false) == nil)
        first.rememberAccount(true)
        let access = CloudAccess(configuration: fixture.config, enabled: true, defaults: defaults, account: account)
        #expect(access.showsAccountEntry == !selected)
        #expect(access.visitSettings(.cloud, offline: true) == nil)
        #expect(access.visitSettings(.cloudShare, offline: true) == nil)
        #expect(fixture.reads.withLock { $0 } == 0)
        let visit = access.visitSettings(.cloudShare, offline: false)
        if !selected {
            #expect(visit == nil)
            #expect(account.email == nil)
            #expect(fixture.reads.withLock { $0 } == 0)
            #expect(fixture.calls.withLock { $0 }.isEmpty)
        }
        let check = access.visitSettings(.cloud, offline: false)
        if selected { #expect(visit == check && visit != nil) }
        await check?.value
        for _ in 0..<100 where account.devices == nil { try await Task.sleep(for: .milliseconds(5)) }
        #expect(account.devices != nil)
        #expect(fixture.calls.withLock { $0 } == ["/auth/v1/token", "/status", "/devices"])
        #expect(access.selected == selected)
        #expect(access.showsAccountEntry == !selected)
        #expect(access.visitSettings(.cloudShare, offline: false) == nil)
        #expect(defaults.bool(forKey: "UploadToCapsoCloud") == selected)
        access.rememberAccount(false)
        let reopened = CloudAccess(configuration: fixture.config, enabled: true, defaults: defaults)
        #expect(!reopened.hasLocalAccount && !reopened.showsAccountEntry)
    }

    @Test func accountPageReentryCoalescesChecksAndDetectsRemoval() async throws {
        let fixture = UploadFixture(subscribed: true)
        let removed = OSAllocatedUnfairLock(initialState: false)
        let http = CloudHTTP(send: { request in
            if removed.withLock({ $0 }) {
                fixture.calls.withLock { $0.append(request.url!.path) }
                return (Data(#"{"code":"device_removed"}"#.utf8), 401, nil)
            }
            return try await fixture.send(request)
        }, offline: { false }, log: { _,_ in })
        let account = CloudAccount(configuration: fixture.config, http: http, store: fixture)
        let name = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let access = CloudAccess(configuration: fixture.config, enabled: true, defaults: defaults, account: account)
        access.rememberAccount(true)
        let start = ContinuousClock.now
        let first = try #require(access.refreshAccountPage(now: start))
        let concurrent = access.refreshAccountPage(now: start)
        #expect(concurrent == first)
        await first.value
        #expect(account.uploadAvailability == .active)
        removed.withLock { $0 = true }
        #expect(access.refreshAccountPage(now: start + .seconds(2)) == nil)
        #expect(fixture.calls.withLock { $0 } == ["/auth/v1/token", "/status"])
        await access.refreshAccountPage(now: start + .seconds(3))?.value
        #expect(fixture.calls.withLock { $0 } == ["/auth/v1/token", "/status", "/status"])
        #expect(account.state == .signedOut && account.issue == .deviceRemoved)
        #expect(account.email == nil && account.status == nil)
        #expect(access.showsAccountEntry)
        let reopened = CloudAccess(configuration: fixture.config, enabled: true, defaults: defaults)
        #expect(reopened.showsAccountEntry && reopened.openedAccount == nil)
    }

    @Test(arguments: ["own","signedOut","subscription","success","blocked"])
    func agentUsesSelectedAccountAndPersistsOnlyCompletedLinks(_ mode: String) async throws {
        let name = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: name))
        let root = FileManager.default.temporaryDirectory.appending(path: name)
        defer {
            defaults.removePersistentDomain(forName: name)
            try? FileManager.default.removeItem(at: root)
        }
        let authorized = mode == "success" || mode == "blocked"
        let fixture = UploadFixture(signedIn: mode != "signedOut", subscribed: authorized)
        let account = CloudAccount(configuration: fixture.config,
            http: .init(send: fixture.send, offline: { false }, log: { _,_ in }), store: fixture,
            uploadRoot: root.appending(path: "uploads"), transport: UploadTransport { _,_,_ in (200, "part") })
        var messages: [String] = []
        var choices: [String] = []
        let notices = CloudUploadNotices { text, actions in
            messages.append(text)
            choices = actions.map { $0.0 }
        }
        let access = CloudAccess(configuration: fixture.config, enabled: true, defaults: defaults,
                                 notices: notices, account: account)
        access.select(mode != "own")
        if !authorized {
            let failure: AgentUploadFailure = mode == "own" ? .destination : mode == "signedOut" ? .signedOut : .subscription
            await #expect(throws: failure) { try await access.prepareAgentUpload() }
            if mode == "own" { #expect(fixture.reads.withLock { $0 } == 0) }
            if mode != "subscription" { #expect(fixture.calls.withLock { $0 }.isEmpty) }
            return
        }
        let owner = try await access.prepareAgentUpload()
        let store = try HistoryStore(directory: root.appending(path: "history"))
        let history = HistoryCoordinator(settings: AppSettings(defaults: defaults), store: store)
        let entry = HistoryEntry(captureMode: .window, imageWidth: 1, imageHeight: 1,
                                 thumbnailFileName: "thumb.png", fullImageFileName: "test.png", fileSize: 42)
        try store.insert(entry)
        let file = root.appending(path: "image.png")
        try Data([1,2,3,4]).write(to: file)
        await #expect(throws: AgentUploadFailure.changed) {
            try await access.publishAgentFile(file, owner: UUID(), entry: entry.id, history: history, agent: "Tester", onCancel: {}) { _,_ in }
        }
        let reader = mode == "blocked" ? try holdHistoryReader(store) : nil
        defer { try? reader?.close() }
        let link = try await access.publishAgentFile(file, owner: owner, entry: entry.id, history: history, agent: "Tester", onCancel: {}) { _,_ in }
        #expect(link == fixture.link)
        if mode == "blocked" {
            #expect(try store.fetchAll().first?.cloudURL == nil)
            let message = try #require(messages.first)
            #expect(messages.count == 1)
            #expect(message.contains(String(localized: "The file is public, but its link couldn’t be added to history.")))
            #expect(choices == [String(localized: "Keep"), String(localized: "Delete")])
        } else {
            #expect(messages.isEmpty)
            #expect(try store.fetchAll().first?.cloudURL == link.absoluteString)
        }
        #expect(fixture.calls.withLock { $0 } == ["/auth/v1/token","/status","/uploads/start","/uploads/complete"])
    }

    @Test func cancelAfterAgentSubmissionKeepsHistoryAndOffersDeletion() async throws {
        let name = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: name))
        let root = FileManager.default.temporaryDirectory.appending(path: name)
        let fixture = UploadFixture(subscribed: true)
        defer {
            fixture.pauseCompletion.withLock { $0 = false }
            defaults.removePersistentDomain(forName: name)
            try? FileManager.default.removeItem(at: root)
        }
        let account = CloudAccount(configuration: fixture.config,
            http: .init(send: fixture.send, offline: { false }, log: { _,_ in }), store: fixture,
            uploadRoot: root.appending(path: "uploads"), transport: UploadTransport { _,_,_ in (200, "part") })
        var choices: [String] = []
        let notices = CloudUploadNotices { _, actions in choices = actions.map { $0.0 } }
        let access = CloudAccess(configuration: fixture.config, enabled: true, defaults: defaults,
                                 notices: notices, account: account)
        access.select(true)
        let owner = try await access.prepareAgentUpload()
        let store = try HistoryStore(directory: root.appending(path: "history"))
        let history = HistoryCoordinator(settings: AppSettings(defaults: defaults), store: store)
        var row = entry("")
        row.cloudURL = nil
        try store.insert(row)
        let file = root.appending(path: "image.png")
        try Data([1,2,3,4]).write(to: file)
        let display = AgentUploadProgress()
        let panel = display.makePanel(agent: "Tester")
        defer { panel.close() }
        let stack = try #require(panel.contentView as? NSStackView)
        let controls = try #require(stack.arrangedSubviews.last as? NSStackView)
        let cancel = try #require(controls.arrangedSubviews.last as? NSButton)
        fixture.pauseCompletion.withLock { $0 = true }
        let requested = OSAllocatedUnfairLock(initialState: false)
        let task = Task {
            try await access.publishAgentFile(file, owner: owner, entry: row.id, history: history,
                agent: "Tester", display: display, onCancel: { requested.withLock { $0 = true } }) { _,_ in }
        }
        let deadline = ContinuousClock.now + .seconds(4)
        while !fixture.calls.withLock({ $0.contains("/uploads/complete") }) {
            try #require(ContinuousClock.now < deadline)
            try await Task.sleep(for: .milliseconds(5))
        }
        cancel.performClick(nil)
        #expect(requested.withLock { $0 })
        fixture.pauseCompletion.withLock { $0 = false }
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(choices == [String(localized: "Keep"), String(localized: "Delete")])
        #expect(try store.fetchAll().first?.cloudURL == fixture.link.absoluteString)
    }

    @Test(arguments: [1, 2])
    func ownStorageFailureWarnsOnceAndStillDeletesLocalEntries(count: Int) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try HistoryStore(directory: root)
        let history = HistoryCoordinator(settings: AppSettings(), store: store)
        let own = DelayedUploadDestination()
        own.deletionError = .serverFailure
        history.shareCoordinator = ShareCoordinator(destination: own)
        let rows = (0..<count).map { entry("https://127.0.0.1/item\($0).png") }
        for row in rows { try store.insert(row) }
        var messages: [String] = []
        let notices = CloudUploadNotices { text, actions in
            messages.append(text)
            #expect(actions.isEmpty)
        }
        await history.deleteEntries(rows, alsoDeleteCloud: true, notices: notices)
        #expect(own.deleted.count == count)
        #expect(messages == [String(localized: "Some files couldn’t be deleted and may still be public.")])
        #expect(try store.fetchAll().isEmpty)
    }

    @Test func ownStorageUsesOriginalKeyEvenAfterPublicDomainChanges() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let history = HistoryCoordinator(settings: AppSettings(), store: try HistoryStore(directory: root))
        let own = DelayedUploadDestination()
        history.shareCoordinator = ShareCoordinator(destination: own)
        let old = entry("https://old.invalid/s/abc1234.png")
        let cloud = UploadFixture().link.absoluteString
        var messages: [String] = []
        let notices = CloudUploadNotices { text, actions in
            messages.append(text)
            #expect(actions.map { $0.0 } == [String(localized: "Manage Files…")])
        }
        await history.deleteEntries([old, entry(cloud), entry(cloud + "?other")], alsoDeleteCloud: true, notices: notices)
        #expect(own.deleted == ["abc1234.png"])
        #expect(messages == [String(localized: "Capso Cloud files are still public. Delete them in Manage Files.")])
        await history.deleteEntries([entry(cloud), entry("https://old.invalid/file.png")],
                                    alsoDeleteCloud: false, notices: notices)
        #expect(own.deleted == ["abc1234.png"] && messages.count == 1)
    }

    private func entry(_ link: String) -> HistoryEntry {
        var row = HistoryEntry(captureMode: .area, imageWidth: 1, imageHeight: 1,
                               thumbnailFileName: "thumb.png", fullImageFileName: "test.png", fileSize: 42)
        row.cloudURL = link
        return row
    }

    @Test func cloudSkipsOwnStorageWithoutRestoringSessionAndWarnsOnceAfterEachBatch() async throws {
        let name = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: name))
        let root = FileManager.default.temporaryDirectory.appending(path: name)
        defer {
            defaults.removePersistentDomain(forName: name)
            try? FileManager.default.removeItem(at: root)
        }
        let store = try HistoryStore(directory: root)
        let history = HistoryCoordinator(settings: AppSettings(defaults: defaults), store: store)
        let fixture = UploadFixture()
        let account = CloudAccount(configuration: fixture.config,
            http: .init(send: fixture.send, offline: { false }, log: { _,_ in }), store: fixture)
        let access = CloudAccess(configuration: fixture.config, enabled: true, defaults: defaults, account: account)
        access.select(true)
        let destination = try #require(access.destination(offline: false, history: history))
        history.shareCoordinator = ShareCoordinator(destination: destination)
        var messages: [String] = []
        let notices = CloudUploadNotices { text, actions in
            #expect(actions.isEmpty)
            #expect((try? store.fetchAll().isEmpty) == true)
            messages.append(text)
        }
        let message = String(localized: "Files in your own storage are still public. Delete them there.")
        let old = "https://old.invalid/s/abc1234.png"
        let first = entry(old)
        try store.insert(first)
        await history.deleteEntries([first], alsoDeleteCloud: true, notices: notices)
        #expect(messages == [message])
        #expect(fixture.reads.withLock { $0 } == 0 && fixture.calls.withLock { $0 }.isEmpty)
        let batch = [entry(old), entry("https://old.invalid/xyz3456.mp4"),
                     entry(fixture.link.absoluteString), entry(fixture.link.absoluteString)]
        for row in batch { try store.insert(row) }
        await history.deleteEntries(batch, alsoDeleteCloud: true, notices: notices)
        #expect(messages == [message, message])
        #expect(fixture.calls.withLock { $0 } == ["/auth/v1/token", "/files", "/files/" + fixture.next.uuidString])
        #expect(try store.fetchAll().isEmpty)
    }

    @Test(arguments: ["missing", "failed", "mixed"])
    func missingFilesAndDeletionFailuresHaveDifferentNotices(_ scenario: String) async throws {
        let name = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: name))
        let root = FileManager.default.temporaryDirectory.appending(path: name)
        defer {
            defaults.removePersistentDomain(forName: name)
            try? FileManager.default.removeItem(at: root)
        }
        let store = try HistoryStore(directory: root)
        let history = HistoryCoordinator(settings: AppSettings(defaults: defaults), store: store)
        let fixture = UploadFixture()
        fixture.rejectDelete.withLock { $0 = true }
        let account = CloudAccount(configuration: fixture.config,
            http: .init(send: fixture.send, offline: { false }, log: { _,_ in }), store: fixture)
        let access = CloudAccess(configuration: fixture.config, enabled: true, defaults: defaults, account: account)
        access.select(true)
        let destination = try #require(access.destination(offline: false, history: history))
        history.shareCoordinator = ShareCoordinator(destination: destination)
        var batch: [HistoryEntry] = []
        if scenario != "failed" { batch.append(entry("https://127.0.0.1/s/abcdefghijklmnopqrstuv")) }
        if scenario != "missing" { batch.append(entry(fixture.link.absoluteString)) }
        for row in batch { try store.insert(row) }
        var messages: [String] = []
        let notices = CloudUploadNotices { text, actions in
            messages.append(text)
            #expect(actions.map { $0.0 } == (scenario == "missing" ? [] : [String(localized: "Manage Files…")]))
        }
        await history.deleteEntries(batch, alsoDeleteCloud: true, notices: notices)
        var expected: [String] = []
        if scenario != "failed" { expected.append(String(localized: "Some files weren’t found in this account. They may already be deleted or belong to another account.")) }
        if scenario != "missing" { expected.append(String(localized: "Some files couldn’t be deleted and may still be public.")) }
        #expect(messages == [expected.joined(separator: "\n")])
        #expect(try store.fetchAll().isEmpty)
    }

    @Test func fullSlotsConfirmPendingAndOfferToReviewUnattachedFiles() async throws {
        let name = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: name))
        let root = FileManager.default.temporaryDirectory.appending(path: name)
        defer {
            defaults.removePersistentDomain(forName: name)
            try? FileManager.default.removeItem(at: root)
        }
        let fixture = UploadFixture()
        let account = CloudAccount(configuration: fixture.config,
            http: .init(send: fixture.send, offline: { false }, log: { _,_ in }),
            store: fixture, uploadRoot: root)
        var actions: [CloudUploadNotices.Action] = []
        let notices = CloudUploadNotices { message, buttons in
            #expect(message.contains("public"))
            actions = buttons
        }
        let access = CloudAccess(configuration: fixture.config, enabled: true, defaults: defaults, notices: notices)
        access.select(true)
        let journal = UploadFiles(root: root.appending(path: fixture.uid.uuidString))
        try journal.prepare()
        let record = UploadRecord(id: UUID(), created: Date(), identity: "prior", bytes: 4, modified: 0,
                                  generation: "old", type: "image/png", history: .init(id: UUID()),
                                  phase: .completing, tags: [1:"opaque"])
        try journal.save(record)
        let history = HistoryCoordinator(settings: AppSettings(), store: try HistoryStore(directory: root.appending(path: "history")))
        let destination = CloudDestination(access: access, account: account, history: history)
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let share = ShareCoordinator(pasteboard: board, destination: destination, copiesLinkWhenUploadStarts: { true })
        let before = board.changeCount
        let file = root.appending(path: "new.png")
        try Data([1,2,3,4]).write(to: file)
        fixture.failure.withLock { $0 = "too_many_uploads" }
        await #expect(throws: ShareError.self) { try await share.upload(file: file, contentType: "image/png") }
        #expect(fixture.calls.withLock { $0 } == ["/auth/v1/token","/uploads/start","/uploads/complete","/uploads/start"])
        #expect(board.changeCount == before)
        #expect(try journal.records(now: .now).isEmpty)
        try #require(actions.map(\.0) == ["Keep","Delete"])
        let reopened = CloudAccess(configuration: fixture.config, enabled: true, defaults: defaults)
        #expect(reopened.reviews(for: account)?.ids == [record.id])
        actions[0].1()
        #expect(access.reviews(for: account)?.ids.isEmpty == true)
        #expect(CloudAccess(configuration: fixture.config, enabled: true, defaults: defaults)
            .reviews(for: account)?.ids.isEmpty == true)
        #expect(fixture.calls.withLock { $0.count } == 4)
    }

    @Test func endedLinksUseTheCutoffAndOnlyPromiseRecoveryForRemainingFiles() {
        let cutoff = Date(timeIntervalSince1970: 1_800_000_000)
        let cleanup = cutoff.addingTimeInterval(86400)
        let before = cutoff.addingTimeInterval(-1)
        let d1 = cutoff.formatted(date: .abbreviated, time: .omitted)
        let d2 = cleanup.formatted(date: .abbreviated, time: .omitted)
        #expect(CloudUploadProblem.ended(cutoff, deleteAfter: cleanup, now: before) ==
            "Links work until \(d1). File cleanup starts no earlier than \(d2). Renew to keep your files.")
        #expect(CloudUploadProblem.ended(cutoff, now: before) ==
            "Links work until \(d1). Files will be removed later. Renew to keep them.")
        #expect(CloudUploadProblem.ended(cutoff, deleteAfter: cleanup, now: cutoff) ==
            "Links stopped working on \(d1). File cleanup starts no earlier than \(d2). Renew to restore your links and keep your files.")
        for now in [cleanup, cleanup.addingTimeInterval(1)] {
            #expect(CloudUploadProblem.ended(cutoff, deleteAfter: cleanup, now: now) ==
                "Links stopped working on \(d1). Files may already have been removed. Renew to restore links to any that remain.")
        }
        #expect(CloudUploadProblem.ended(cutoff, now: cutoff) ==
            "Links stopped working on \(d1). Files will be removed later. Renew to restore links to files that are still stored.")
        #expect(CloudUploadProblem.ended(nil, now: cutoff) == "Files will be removed later. Renew to keep them.")
    }

    @Test(arguments: ["unopened", "signedOut", "noStatus", "unknown", "onHold", "active",
                      "grace", "missing", "expired", "refunded", "ownStorage"])
    func historyCopyUsesOnlyTheCurrentAccountCache(_ scenario: String) async throws {
        let name = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: name))
        let board = NSPasteboard.withUniqueName()
        defer {
            board.releaseGlobally()
            defaults.removePersistentDomain(forName: name)
        }
        let fixture = UploadFixture()
        let http = CloudHTTP(send: { request in
            let reply = try await fixture.send(request)
            guard request.url?.path == "/status" else { return reply }
            var data = try #require(JSONSerialization.jsonObject(with: reply.data) as? [String: Any])
            var storage = try #require(data["storage"] as? [String: Any])
            storage["links_until"] = "2001-01-01T00:00:00Z"
            switch scenario {
            case "unknown": data["problem"] = "unknown"
            case "onHold": data["problem"] = "payment_on_hold"
            case "active": data["available_until"] = "2999-01-01T00:00:00Z"
            case "grace": storage["links_until"] = "2999-01-01T00:00:00Z"
            case "refunded": data["refund"] = ["state": "refunded"]; storage["links_until"] = nil
            case "missing": storage["links_until"] = nil
            default: break
            }
            data["storage"] = storage
            return (try JSONSerialization.data(withJSONObject: data), 200, nil)
        }, offline: { false }, log: { _,_ in })
        let account = CloudAccount(configuration: fixture.config, http: http, store: fixture)
        var messages: [String] = []
        let notices = CloudUploadNotices { text, actions in
            messages.append(text)
            #expect(actions.map(\.0) == ["Subscribe Again"])
        }
        let access = CloudAccess(configuration: fixture.config, enabled: true, defaults: defaults,
                                 notices: notices, account: scenario == "unopened" ? nil : account)
        if scenario == "noStatus" {
            try await account.restoreUploadSession()
        } else if scenario != "unopened", scenario != "signedOut" {
            await account.refreshStatus()
            try #require(account.status != nil)
        }
        let calls = fixture.calls.withLock { $0 }
        let reads = fixture.reads.withLock { $0 }
        let saved = defaults.persistentDomain(forName: name) ?? [:]
        let link = scenario == "ownStorage" ? "https://127.0.0.1/capture.png" : fixture.link.absoluteString
        access.copyHistoryLink(link, to: board)
        #expect(board.string(forType: .string) == link)
        let warn = scenario == "expired" || scenario == "refunded"
        #expect(messages == (warn ? ["Link copied. Links from your current Capso Cloud account are off right now."] : []))
        #expect(fixture.calls.withLock { $0 } == calls)
        #expect(fixture.reads.withLock { $0 } == reads)
        #expect((access.openedAccount == nil) == (scenario == "unopened"))
        #expect(NSDictionary(dictionary: saved).isEqual(to: defaults.persistentDomain(forName: name) ?? [:]))
    }

    @Test func contextMenuCopiesBothCurrentAndOldLinksWithTheAccountNotice() async throws {
        let name = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: name))
        let root = FileManager.default.temporaryDirectory.appending(path: name)
        let board = NSPasteboard.withUniqueName()
        defer {
            board.releaseGlobally()
            try? FileManager.default.removeItem(at: root)
            defaults.removePersistentDomain(forName: name)
        }
        let history = HistoryCoordinator(settings: AppSettings(defaults: defaults),
            store: try HistoryStore(directory: root), sidebarDefaults: defaults)
        let fixture = UploadFixture()
        let http = CloudHTTP(send: { request in
            if request.url?.path == "/status" {
                return (Data(#"{"auto_renew":false,"refund":{"state":"refunded"}}"#.utf8), 200, nil)
            }
            return try await fixture.send(request)
        }, offline: { false }, log: { _,_ in })
        let account = CloudAccount(configuration: fixture.config, http: http, store: fixture)
        await account.refreshStatus()
        var messages: [String] = []
        let notices = CloudUploadNotices { text, _ in messages.append(text) }
        let access = CloudAccess(configuration: fixture.config, enabled: true, defaults: defaults,
                                 notices: notices, account: account)
        for old in [false, true] {
            var entry = HistoryEntry(captureMode: .recording, imageWidth: 1, imageHeight: 1,
                thumbnailFileName: "thumb.png", fullImageFileName: "movie.mp4", fileSize: 4,
                cloudURL: fixture.link.absoluteString)
            entry.cloudVersion = "raw"
            let manifest = try #require(history.storedManifestURL(for: entry.id))
            try FileManager.default.createDirectory(at: manifest.deletingLastPathComponent(), withIntermediateDirectories: true)
            if old { try Data("{}".utf8).write(to: manifest) }
            try #require(history.hasOlderLink(entry) == old)
            let card = HistoryItemView(entry: entry, coordinator: history, copyLink: { access.copyHistoryLink($0, to: board) })
            let menu = NSHostingMenu(rootView: card.contextMenu)
            menu.update()
            let title = old ? String(localized: "Copy Old Link") : String(localized: "Copy Cloud Link")
            let index = try #require(menu.items.firstIndex { $0.title == title })
            board.clearContents()
            messages.removeAll()
            menu.performActionForItem(at: index)
            #expect(board.string(forType: .string) == fixture.link.absoluteString)
            #expect(messages.count == 1)
            #expect(messages.first?.contains("this link") == false)
        }
    }

    @Test(arguments: [true, false])
    func fileListCopyUsesTheLinkStateWithoutChangingTheURL(_ active: Bool) throws {
        let fixture = UploadFixture()
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let file = CloudFilePage.Item(id: UUID(), type: "image/png", bytes: 123, createdAt: "", link: fixture.link)
        let status = CloudAccount.Status(availableUntil: nil, autoRenew: false, storage:
            .init(usedBytes: 1, reservedBytes: 0, quotaBytes: 2, maxFileBytes: 2, linksUntil: active ? .distantFuture : .distantPast))
        let content = CloudFilesContent(items: [file], state: .signedIn, status: status, load: {}, delete: { _ in }, done: {})
        #expect(content.copyHelp == (active ? nil : "This link is off right now."))
        #expect(CloudFileList.copy(file, to: board))
        #expect(board.string(forType: .string) == fixture.link.absoluteString)
        #expect(content.copiedTitle == (active ? "Link copied" : "Copied · link is off"))
    }

    @Test func publicFileReminderFollowsServerLinkExpiry() {
        let now = Date()
        func status(_ until: Date?, links: Date?) -> CloudAccount.Status {
            .init(availableUntil: until, autoRenew: false, canManage: false,
                  storage: .init(usedBytes: 1, reservedBytes: 0, quotaBytes: 2, maxFileBytes: 2, linksUntil: links))
        }
        #expect(CloudFileList.linksActive(status(.distantFuture, links: nil), now: now))
        #expect(CloudFileList.linksActive(status(nil, links: .distantFuture), now: now))
        #expect(CloudFileList.linksActive(status(.distantPast, links: .distantFuture), now: now))
        #expect(!CloudFileList.linksActive(status(nil, links: now), now: now))
        #expect(!CloudFileList.linksActive(status(nil, links: nil), now: now))
        #expect(!CloudFileList.linksActive(nil, now: now))
        let refunded = CloudAccount.Status(availableUntil: nil, autoRenew: false, refund: .init(state: .refunded))
        #expect(!CloudFileList.linksActive(refunded, now: now))
        let link = UploadFixture().link.absoluteString
        let cutoff = status(nil, links: now)
        #expect(CloudAccess.shouldWarnOnCopy(link, state: .signedIn, status: cutoff, now: now))
        #expect(!CloudAccess.shouldWarnOnCopy(link, state: .signedOut, status: cutoff, now: now))
        #expect(!CloudAccess.shouldWarnOnCopy(link, state: .signedIn, status: cutoff, now: now.addingTimeInterval(-1)))
    }

    @Test func reviewsAreAccountScopedAndRequireACompleteFileListing() async throws {
        let name = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let fixture = UploadFixture()
        let account = CloudAccount(configuration: fixture.config,
            http: .init(send: fixture.send, offline: { false }, log: { _,_ in }), store: fixture)
        let access = CloudAccess(configuration: fixture.config, enabled: true, defaults: defaults)
        #expect(access.reviews(for: account) == nil)
        access.select(true)
        #expect(access.reviews(for: account) == nil)
        #expect(fixture.reads.withLock { $0 } == 0)
        try await account.restoreUploadSession()
        let reviews = try #require(access.reviews(for: account))
        let removed = UUID(), new = UUID()
        reviews.add(removed)
        reviews.add(fixture.hidden)
        #expect(UploadReviews(owner: UUID(), defaults: defaults).ids.isEmpty)
        access.select(false)
        #expect(access.reviews(for: account) == nil)
        #expect(access.settingsReviews(for: account)?.ids == [removed, fixture.hidden])
        #expect(fixture.reads.withLock { $0 } == 1)
        access.select(true)
        #expect(fixture.calls.withLock { $0 }.isEmpty)
        let list = CloudFileList()
        await list.load(account, reviews: reviews)
        #expect(reviews.ids == [removed, fixture.hidden])
        reviews.add(new)
        await list.load(account, reviews: reviews)
        #expect(reviews.ids == [new, fixture.hidden])
        #expect(UploadReviews(owner: fixture.uid, defaults: defaults).ids == reviews.ids)
    }

    @Test func fileListPaginatesAndOnlyClearsLinksAfterConfirmedDeletion() async throws {
        let fixture = UploadFixture()
        let http = CloudHTTP(send: fixture.send, offline: { false }, log: { _,_ in })
        let account = CloudAccount(configuration: fixture.config, http: http, store: fixture)
        let list = CloudFileList()
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        await list.load(account)
        let file = try #require(list.items.first)
        #expect(list.cursor == fixture.next && file.bytes == 35)
        #expect(CloudFileList.copy(file, to: board))
        #expect(board.string(forType: .string) == fixture.link.absoluteString)
        await list.load(account)
        #expect(list.items.map(\.id) == [fixture.next, fixture.hidden])
        #expect(list.cursor == nil && !list.loadFailed)
        let hidden = try #require(list.items.last)
        let count = board.changeCount
        #expect(!CloudFileList.copy(hidden, to: board))
        #expect(board.changeCount == count)
        var cleared = [URL?]()
        fixture.rejectDelete.withLock { $0 = true }
        await list.delete(file, from: account) { cleared.append($0) }
        #expect(list.deleteFailed && cleared.isEmpty && list.items.count == 2)
        fixture.rejectDelete.withLock { $0 = false }
        await list.delete(file, from: account) { cleared.append($0) }
        #expect(!list.deleteFailed && cleared == [fixture.link])
        #expect(list.items.map(\.id) == [fixture.hidden])
        #expect(fixture.calls.withLock { $0.last } == "/files/\(file.id.uuidString)")
    }

    @Test func uploadLimitAndLinkDeadlineAreFromTheServer() async throws {
        let fixture = UploadFixture()
        let account = CloudAccount(configuration: fixture.config,
            http: .init(send: fixture.send, offline: { false }, log: { _,_ in }), store: fixture)
        try await account.restoreUploadSession()
        let status = try await account.uploadStatus()
        #expect(account.status == nil && account.state == .signedIn)
        let page = CloudPage(state: .signedIn, status: status)
        #expect(page.ended && page.showStatus && page.showOffers)
        let deadline = try #require(status.storage?.linksUntil)
        let ended = CloudUploadProblem(.accessRequired, status: status)
        #expect(ended.action == .renew)
        #expect(ended.message.contains(deadline.formatted(date: .abbreviated, time: .omitted)))
        let limit = CloudUploadProblem(.fileTooLarge, status: status)
        #expect(limit.message.contains(cloudSize(17000)))
        #expect(!CloudUploadProblem(.fileTooLarge, status: nil).message.contains(cloudSize(17000)))
    }

    @Test func cleanupDateUsesLocalCalendarAndIsNotTheLinkDeadline() throws {
        let links = try Date("2027-02-15T21:00:00Z", strategy: .iso8601)
        let cleanup = try Date("2027-03-03T01:00:00Z", strategy: .iso8601)
        let short = cleanup.formatted(date: .abbreviated, time: .omitted)
        let text = CloudUploadProblem.ended(links, deleteAfter: cleanup, now: .distantPast)
        #expect(text.contains(links.formatted(date: .abbreviated, time: .omitted)))
        #expect(text.contains(short))
        #expect(!CloudUploadProblem.ended(links).contains(short))
        #expect(CloudUploadProblem.ended(nil, deleteAfter: cleanup).contains(short))
    }

    @Test func noInventedExpiryAndRefundedUsersKeepTheirOffers() {
        let usage = CloudAccount.Storage(usedBytes: 10, reservedBytes: 1, quotaBytes: 55, maxFileBytes: 47, linksUntil: nil)
        var page = CloudPage(state: .signedIn, status: .init(availableUntil: nil, autoRenew: false,
                              offers: [.monthly], storage: usage))
        #expect(page.ended && page.showOffers)
        let hasDate = CloudUploadProblem.ended(nil).contains { $0.isNumber }
        #expect(!hasDate)
        page.status = .init(availableUntil: nil, autoRenew: false, offers: [.monthly],
                            refund: .init(state: .refunded), storage: usage)
        #expect(!page.ended && page.showOffers && page.showStatus)
        page.status = .init(availableUntil: Date(timeIntervalSince1970: 1), autoRenew: true, storage: usage)
        #expect(!page.ended)
    }

    @Test func uploadMessagesOfferTheRightAction() {
        #expect(cloudSize(7 * 1024 * 1024 * 1024).replacingOccurrences(of: "\u{a0}", with: " ") == "7 GB")
        #expect(CloudUploadProblem(.notSignedIn, status: nil).action == .signIn)
        #expect(CloudUploadProblem(.quotaExceeded, status: nil).action == .files)
        #expect(CloudUploadProblem(.completionPending, status: nil).action == .files)
        #expect(CloudUploadProblem(.accessRequired, status: nil).action == .subscribe)
        #expect(CloudUploadProblem(.accessRequired, status: .init(availableUntil: nil, autoRenew: false,
                problem: .onHold)).action == .manage)
        #expect(CloudUploadProblem(.rateLimited(retryAfter: 123), status: nil).message == "Try again in 3 minutes.")
        #expect(CloudUploadProblem(.offlineMode, status: nil).message == CaptureCoordinator.humanizeShareError(.offline))
        let errors: [UploadError] = [.dailyUploadLimit, .tooManyUploads, .quotaExceeded, .diskFull,
                                     .invalidFile, .fileTooLarge, .sourceChanged, .maintenance]
        #expect(Set(errors.map { CloudUploadProblem($0, status: nil).message }).count == errors.count)
    }

    @Test func fullStorageDoesNotPromptAgainUntilSpaceIsAvailable() {
        let notices = CloudUploadNotices()
        #expect(notices.shouldShow(.quotaExceeded, automatic: true))
        notices.statusChanged(.init(availableUntil: Date(), autoRenew: true,
            storage: .init(usedBytes: 6, reservedBytes: 4, quotaBytes: 10, maxFileBytes: 6, linksUntil: nil)))
        #expect(!notices.shouldShow(.quotaExceeded, automatic: true))
        notices.statusChanged(.init(availableUntil: Date(), autoRenew: true,
            storage: .init(usedBytes: 6, reservedBytes: 0, quotaBytes: 10, maxFileBytes: 6, linksUntil: nil)))
        #expect(notices.shouldShow(.quotaExceeded, automatic: true))
    }

    @Test func rejectedUploadsUseTheDestinationErrorAndNoPartTransport() async throws {
        let name = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: name))
        let root = FileManager.default.temporaryDirectory.appending(path: name)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer {
            defaults.removePersistentDomain(forName: name)
            try? FileManager.default.removeItem(at: root)
        }
        let fixture = UploadFixture()
        let access = CloudAccess(configuration: fixture.config, enabled: true, defaults: defaults)
        access.select(true)
        let account = CloudAccount(configuration: fixture.config,
            http: .init(send: fixture.send, offline: { false }, log: { _,_ in }), store: fixture,
            uploadRoot: root.appending(path: "uploads"), transport: UploadTransport { _,_,_ in
                Issue.record("Rejected uploads must not transfer data")
                throw URLError(.badServerResponse)
            })
        let share = ShareCoordinator(destination: CloudDestination(access: access, account: account, history: nil))
        let file = root.appending(path: "sample.png")
        try Data([1,2,3,4]).write(to: file)
        for (code, error) in [("file_too_large", UploadError.fileTooLarge), ("quota_exceeded", .quotaExceeded),
                              ("too_many_uploads", .tooManyUploads), ("daily_limit", .dailyUploadLimit),
                              ("access_required", .accessRequired)] {
            fixture.failure.withLock { $0 = code }
            let activity = UploadRegistry.Handle().start { _ in
                try await share.upload(file: file, contentType: "image/png")
            }
            await #expect(throws: ShareError.self) { try await activity.value() }
            let status = try await account.uploadStatus()
            #expect(activity.cloudProblem == CloudUploadProblem(error, status: status))
        }
    }

    @Test(arguments: ["quota_exceeded", "daily_limit", "too_many_uploads", "rate", "maintenance",
                      "access_required", "disabled", "signedOut"])
    func repeatedAutomaticRejectionsStayRetryable(_ reason: String) async throws {
        let name = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: name))
        let root = FileManager.default.temporaryDirectory.appending(path: name)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let board = NSPasteboard.withUniqueName()
        defer {
            board.releaseGlobally()
            defaults.removePersistentDomain(forName: name)
            try? FileManager.default.removeItem(at: root)
        }
        let fixture = UploadFixture(signedIn: reason != "signedOut")
        fixture.failure.withLock { $0 = reason == "disabled" ? "access_required" : reason }
        let http = CloudHTTP(send: { request in
            if request.url?.path == "/status", reason == "disabled" {
                fixture.calls.withLock { $0.append("/status") }
                return (Data(), 403, nil)
            }
            if request.url?.path == "/uploads/start" {
                if reason == "rate" { return (Data(), 429, 72) }
                if reason == "maintenance" { return (Data(#"{"maintenance":true}"#.utf8), 503, nil) }
            }
            return try await fixture.send(request)
        }, offline: { false }, log: { _,_ in })
        let account = CloudAccount(configuration: fixture.config, http: http, store: fixture,
            uploadRoot: root.appending(path: "uploads"), transport: UploadTransport { _,_,_ in
                Issue.record("A rejected upload must not transfer any parts")
                throw URLError(.badServerResponse)
            })
        var messages: [String] = []
        var actions: [String] = []
        let notices = CloudUploadNotices { message, buttons in
            messages.append(message)
            actions = buttons.map { $0.0 }
        }
        let access = CloudAccess(configuration: fixture.config, enabled: true, defaults: defaults, notices: notices)
        access.select(true)
        let destination = CloudDestination(access: access, account: account, history: nil)
        let share = ShareCoordinator(pasteboard: board, destination: destination)
        let file = root.appending(path: "sample.png")
        try Data([1,2,3,4]).write(to: file)
        for (automatic, quiet) in [(true, false), (true, true), (false, false), (true, false)] {
            let activity = UploadRegistry.Handle().start(automatic: automatic) { _ in
                try await share.upload(file: file, contentType: "image/png")
            }
            await #expect(throws: ShareError.self) { try await activity.value() }
            guard case .failed(let error) = share.state else {
                Issue.record("A suppressed rejection was reported as cancellation")
                return
            }
            let problem = try #require(activity.cloudProblem)
            #expect(!problem.message.isEmpty)
            #expect(error == .unknown(problem.message))
            try #require(problem.markerOnly == quiet)
            if quiet {
                #expect(CaptureCoordinator.uploadFailureMessage(error, activity: activity) == nil)
            }
            if reason == "disabled" {
                #expect(problem.message == String(localized: "This account is disabled."))
                #expect(problem.action == nil)
            }
        }
        // A card already reported this reason. Background captures must still
        // replace the shared notice on every failure, including text-only ones.
        let settings = AppSettings(defaults: defaults)
        let store = try HistoryStore(directory: root.appending(path: "history"))
        let history = HistoryCoordinator(settings: settings, store: store, sidebarDefaults: defaults)
        let capture = CaptureCoordinator(settings: settings)
        capture.historyCoordinator = history
        let result = try sampleCapture()
        for count in 1...2 {
            let id = UUID()
            capture.performShareAfterCapture(result: result, entryID: id, coord: share, automatic: true)
            let activity = try #require(history.uploads[id])
            await #expect(throws: ShareError.self) { try await activity.value() }
            let problem = try #require(activity.cloudProblem)
            #expect(!problem.markerOnly)
            #expect(messages == Array(repeating: problem.message, count: count))
            #expect(actions == [problem.action?.title].compactMap { $0 })
        }
        if reason == "disabled" || reason == "access_required" {
            #expect(fixture.calls.withLock { $0.filter { $0 == "/status" }.count } == 3)
        }
    }

    private func sampleCapture() throws -> CaptureResult {
        let context = try #require(CGContext(data: nil, width: 16, height: 16, bitsPerComponent: 8,
            bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        return CaptureResult(image: try #require(context.makeImage()), mode: .area, captureRect: .zero)
    }

    @Test func backgroundRecordingFailuresShareOneNoticePresenter() async throws {
        let name = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: name))
        let root = FileManager.default.temporaryDirectory.appending(path: name)
        let board = NSPasteboard.withUniqueName()
        defer {
            defaults.removePersistentDomain(forName: name)
            try? FileManager.default.removeItem(at: root)
            board.releaseGlobally()
        }
        let settings = AppSettings(defaults: defaults)
        let history = HistoryCoordinator(settings: settings, store: try HistoryStore(directory: root), sidebarDefaults: defaults)
        let recorder = RecordingCoordinator(settings: settings)
        recorder.historyCoordinator = history
        var messages: [String] = []
        let notices = CloudUploadNotices { message, _ in messages.append(message) }
        let fixture = UploadFixture()
        let access = CloudAccess(configuration: fixture.config, enabled: true, defaults: defaults, notices: notices)
        access.automatic = true
        let http = CloudHTTP(send: fixture.send, offline: { false }, log: { _,_ in })
        let account = CloudAccount(configuration: fixture.config, http: http, store: fixture)
        let destination = CloudDestination(access: access, account: account, history: history)
        history.shareCoordinator = ShareCoordinator(pasteboard: board, destination: destination)
        // Exercise the failure before export, without a video encoder or a server.
        for format in [RecordingKit.RecordingFormat.video, .gif] {
            let id = UUID()
            recorder.startAutomaticUploadIfNeeded(url: root.appending(path: "missing.mov"), format: format, entryID: id)
            let activity = try #require(history.uploads[id])
            await #expect(throws: ShareError.self) { try await activity.value() }
        }
        #expect(messages == Array(repeating: String(localized: "Couldn't prepare recording for upload."), count: 2))
        #expect(fixture.calls.withLock { $0 }.isEmpty)
    }

    @Test(arguments: [true, false])
    func quietFailureRespectsAutoClose(_ enabled: Bool) async throws {
        let name = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: name))
        let root = FileManager.default.temporaryDirectory.appending(path: name)
        let board = NSPasteboard.withUniqueName()
        defer {
            defaults.removePersistentDomain(forName: name)
            try? FileManager.default.removeItem(at: root)
            board.releaseGlobally()
        }
        let settings = AppSettings(defaults: defaults)
        settings.quickAccessAutoClose = enabled
        settings.quickAccessAutoCloseInterval = 1
        let fixture = UploadFixture()
        fixture.failure.withLock { $0 = "daily_limit" }
        let http = CloudHTTP(send: fixture.send, offline: { false }, log: { _,_ in })
        let account = CloudAccount(configuration: fixture.config, http: http, store: fixture, uploadRoot: root)
        let notices = CloudUploadNotices { _,_ in Issue.record("A card can show its own failure marker") }
        let access = CloudAccess(configuration: fixture.config, enabled: true, defaults: defaults, notices: notices)
        access.select(true)
        #expect(notices.shouldShow(.dailyUploadLimit, automatic: true))
        let destination = CloudDestination(access: access, account: account, history: nil)
        let share = ShareCoordinator(pasteboard: board, destination: destination)
        let handle = UploadRegistry.Handle()
        let screen = try #require(NSScreen.main)
        let window = QuickAccessWindow(result: try sampleCapture(), settings: settings, screen: screen,
                                       shareCoordinator: share, autoUpload: true, uploadHandle: handle)
        defer { window.contentView = nil; window.close() }
        let host = try #require(window.contentView)
        var closed = false
        window.onClose = { closed = true }
        window.pointerLocation = { NSPoint(x: -10_000, y: -10_000) }
        window.resumeAutoDismiss()
        // A timer accidentally restarted when the failure arrives would use this new interval.
        if enabled { settings.quickAccessAutoCloseInterval = 60 }
        host.layoutSubtreeIfNeeded()
        let activity = try #require(handle.activity)
        await #expect(throws: ShareError.self) { try await activity.value() }
        #expect(activity.cloudProblem?.markerOnly == true)
        #expect(!closed)
        let deadline = ContinuousClock.now + .seconds(2)
        while !closed && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        #expect(closed == enabled)
        #expect(!window.isVisible)
    }

    @Test func enabledCloudRemainsIdleWithoutAnAccount() async throws {
        let name = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let fixture = UploadFixture(signedIn: false)
        let account = CloudAccount(configuration: fixture.config,
            http: .init(send: fixture.send, offline: { false }, log: { _,_ in }), store: fixture)
        let access = CloudAccess(configuration: fixture.config, enabled: true, defaults: defaults, account: account)
        #expect(access.isAvailable && !access.selected && !access.automatic)
        access.becameActive()
        access.checkPending()
        #expect(access.destination(offline: false, history: nil) == nil)
        #expect(fixture.reads.withLock { $0 } == 0)
        await access.refreshAccountPage()?.value
        #expect(account.state == .signedOut)
        #expect(fixture.calls.withLock { $0 }.isEmpty)
    }

    @Test func destinationSelectionAndAutomaticSwitchesAreIndependent() throws {
        let name = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let settings = AppSettings(defaults: defaults)
        settings.cloudShareAutoUploadEnabled = true
        let config = UploadFixture().config
        let access = CloudAccess(configuration: config, enabled: true, defaults: defaults)
        #expect(!access.selected)
        #expect(access.destination(offline: false, history: nil) == nil)
        access.checkPending()
        #expect(access.openedAccount == nil)
        access.select(true)
        #expect(!access.automatic)
        #expect(access.destination(offline: true, history: nil) == nil)
        #expect(access.openedAccount == nil)
        access.automatic = true
        settings.cloudShareAutoUploadEnabled = false
        access.select(false)
        #expect(!defaults.bool(forKey: "cloudShareAutoUploadEnabled"))
        let restored = CloudAccess(configuration: config, enabled: true, defaults: defaults)
        #expect(restored.automatic && !restored.selected)
        restored.select(true)
        restored.rememberAccount(true)
        let disabled = CloudAccess(configuration: config, enabled: false, defaults: defaults)
        #expect(!disabled.isAvailable && !disabled.selected)
        #expect(!disabled.showsAccountEntry)
        #expect(disabled.visitSettings(.cloud, offline: false) == nil)
        #expect(disabled.visitSettings(.cloudShare, offline: false) == nil)
        #expect(disabled.openedAccount == nil)
        #expect(disabled.destination(offline: false, history: nil) == nil)
        #expect(!PreferencesTab.visibleTabs.contains(.cloud))
    }

    @Test func capturedDestinationDeliversEarlyLinkAndProgressEvenAfterSwitch() async throws {
        let name = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: name))
        let root = FileManager.default.temporaryDirectory.appending(path: name)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let board = NSPasteboard.withUniqueName()
        defer {
            defaults.removePersistentDomain(forName: name)
            try? FileManager.default.removeItem(at: root)
            board.releaseGlobally()
        }
        let fixture = UploadFixture()
        let access = CloudAccess(configuration: fixture.config, enabled: true, defaults: defaults)
        access.select(true)
        access.automatic = true
        let http = CloudHTTP(send: fixture.send, offline: { false }, log: { _,_ in })
        let early: @MainActor @Sendable () -> Void = {
            #expect(board.string(forType: .string) == fixture.link.absoluteString)
            board.clearContents()
            board.setString("another copy", forType: .string)
            access.select(false)
        }
        let transport = UploadTransport { request, _, progress in
            #expect(request.value(forHTTPHeaderField: "Authorization") == nil)
            await early()
            progress(4)
            return (200, "part")
        }
        let account = CloudAccount(configuration: fixture.config, http: http, store: fixture,
                                   uploadRoot: root.appending(path: "uploads"), transport: transport)
        let cloud = CloudDestination(access: access, account: account, history: nil)
        let share = ShareCoordinator(pasteboard: board, destination: cloud, copiesLinkWhenUploadStarts: { true })
        let file = root.appending(path: "sample.png")
        try Data([1,2,3,4]).write(to: file)
        var saved: URL?
        let activity = UploadRegistry.Handle().start(automatic: true) { activity in
            try await share.upload(file: file, contentType: "image/png", progress: activity.report) { saved = $0 }
        }
        let result = try await activity.value()
        #expect(saved == result && result == fixture.link)
        #expect(activity.automatic && activity.progress?.sent == 4)
        #expect(!access.selected && board.string(forType: .string) == "another copy")
        #expect(fixture.calls.withLock { $0 } == ["/auth/v1/token", "/uploads/start", "/uploads/complete"])
    }

    @Test func offlineRestorationAndBackgroundWorkAreSilent() async throws {
        let fixture = UploadFixture()
        let http = CloudHTTP(send: fixture.send, offline: { true }, log: { _,_ in })
        let account = CloudAccount(configuration: fixture.config, http: http, store: fixture)
        await #expect(throws: UploadError.offlineMode) { try await account.restoreUploadSession() }
        #expect(await account.confirmPendingUploads().isEmpty)
        #expect(fixture.reads.withLock { $0 } == 0)
        await account.refreshStatus()
        #expect(fixture.calls.withLock { $0 }.isEmpty)
    }

    @Test(arguments: [UploadError.notSignedIn, .quotaExceeded, .accessRequired, .dailyUploadLimit,
                      .tooManyUploads, .rateLimited(retryAfter: 72), .maintenance])
    func automaticErrorsResetOnManualUploadOrRecovery(_ error: UploadError) {
        let notices = CloudUploadNotices()
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let visible = (0..<3).map { offset in
            notices.shouldShow(error, automatic: true, now: now.addingTimeInterval(Double(offset * 4)))
        }
        #expect(visible == [true, false, false])
        #expect(notices.shouldShow(error, automatic: false))
        #expect(notices.shouldShow(error, automatic: false))
        #expect(notices.shouldShow(error, automatic: true, now: now))
        notices.reset()
        #expect(notices.shouldShow(error, automatic: true, now: now))
    }

    @Test func automaticDailyLimitResetsAtUTCMidnightOnly() throws {
        let notices = CloudUploadNotices()
        let midnight = try Date("2026-12-28T00:00:00Z", strategy: .iso8601)
        #expect(notices.shouldShow(.dailyUploadLimit, automatic: true, now: midnight.addingTimeInterval(-8)))
        notices.spaceFreed()
        notices.statusChanged(.init(availableUntil: Date(), autoRenew: true))
        #expect(notices.shouldShow(.maintenance, automatic: true))
        #expect(!notices.shouldShow(.dailyUploadLimit, automatic: true, now: midnight.addingTimeInterval(-1)))
        #expect(notices.shouldShow(.dailyUploadLimit, automatic: true, now: midnight))
        #expect(!notices.shouldShow(.dailyUploadLimit, automatic: true, now: midnight.addingTimeInterval(1)))
    }

    @Test func automaticRejectionsResetOnlyWhenTheirConditionClears() {
        let notices = CloudUploadNotices()
        #expect(notices.shouldShow(.notSignedIn, automatic: true))
        #expect(notices.shouldShow(.maintenance, automatic: true))
        #expect(notices.shouldShow(.tooManyUploads, automatic: true))
        #expect(notices.shouldShow(.rateLimited(retryAfter: 120), automatic: true))
        #expect(!notices.shouldShow(.rateLimited(retryAfter: 75), automatic: true))
        #expect(!notices.shouldShow(.rateLimited(retryAfter: nil), automatic: true))
        notices.statusChanged(nil)
        #expect(!notices.shouldShow(.notSignedIn, automatic: true))
        #expect(!notices.shouldShow(.maintenance, automatic: true))
        notices.statusChanged(.init(availableUntil: nil, autoRenew: false,
            storage: .init(usedBytes: 0, reservedBytes: 3, quotaBytes: 10, maxFileBytes: 6, linksUntil: nil)))
        #expect(notices.shouldShow(.notSignedIn, automatic: true))
        #expect(notices.shouldShow(.maintenance, automatic: true))
        #expect(!notices.shouldShow(.tooManyUploads, automatic: true))
        notices.statusChanged(.init(availableUntil: Date(), autoRenew: true,
            storage: .init(usedBytes: 0, reservedBytes: 0, quotaBytes: 10, maxFileBytes: 6, linksUntil: nil)))
        #expect(notices.shouldShow(.tooManyUploads, automatic: true))
        #expect(!notices.shouldShow(.rateLimited(retryAfter: 60), automatic: true))
    }

    @Test func expiredRefundedAndDisabledAccountsNeedRestoredAccess() {
        let expired = CloudAccount.Status(availableUntil: nil, autoRenew: false,
            storage: .init(usedBytes: 1, reservedBytes: 0, quotaBytes: 10, maxFileBytes: 6, linksUntil: Date()))
        let refunded = CloudAccount.Status(availableUntil: nil, autoRenew: false, refund: .init(state: .refunded))
        // All three receive access_required. Disabled accounts cannot fetch a status.
        for status in [expired, refunded, nil] {
            let notices = CloudUploadNotices()
            #expect(notices.shouldShow(.accessRequired, automatic: true))
            notices.statusChanged(status)
            #expect(!notices.shouldShow(.accessRequired, automatic: true))
            notices.statusChanged(.init(availableUntil: Date(), autoRenew: false))
            #expect(notices.shouldShow(.accessRequired, automatic: true))
        }
    }

    @Test func temporaryAndFileSpecificFailuresRemainVisible() {
        let notices = CloudUploadNotices()
        for error in [UploadError.unavailable, .fileTooLarge, .invalidFile, .completionPending, .busy] {
            #expect(notices.shouldShow(error, automatic: true))
            #expect(notices.shouldShow(error, automatic: true))
        }
    }

    @Test(arguments: [UploadResult.Kind.originalRecording, .editedRecording, .originalScreenshot, .editedScreenshot])
    func lateUploadIdentifiesThePublishedVersionAndKeepsItAcrossLaunches(kind: UploadResult.Kind) async throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let fixture = UploadFixture()
        let account = CloudAccount(configuration: fixture.config,
            http: .init(send: fixture.send, offline: { false }, log: { _,_ in }), store: fixture)
        try await account.restoreUploadSession()
        let reviews = UploadReviews(owner: fixture.uid, defaults: defaults)
        let result = UploadResult(kind: kind, bytes: 17422, id: UUID(), link: fixture.link, history: nil,
                                  cancellationRequested: true)
        var message = ""
        let notices = CloudUploadNotices { text, _ in message = text }
        notices.published(result, account: account, history: nil, reviews: reviews)
        #expect(message.contains(kind.label) && message.contains(cloudSize(result.bytes)))
        let reopened = UploadReviews(owner: fixture.uid, defaults: defaults)
        #expect(reopened.kinds[result.id] == kind)
        reopened.resolve(result.id)
        #expect(UploadReviews(owner: fixture.uid, defaults: defaults).kinds.isEmpty)
    }

    @Test(arguments: [true, false])
    func lateCancelRequiresExplicitDeletionAndPreservesTheLinkOnFailure(fails: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try HistoryStore(directory: root)
        let history = HistoryCoordinator(settings: AppSettings(), store: store)
        let fixture = UploadFixture()
        let item = HistoryEntry(captureMode: .area, imageWidth: 1, imageHeight: 1,
                                thumbnailFileName: "thumb.png", fullImageFileName: "test.png", fileSize: 42)
        try store.insert(item)
        let result = UploadResult(kind: .originalScreenshot, bytes: 42, id: UUID(), link: fixture.link, history: .init(id: item.id), cancellationRequested: true)
        await history.recoverUpload(result)
        fixture.rejectDelete.withLock { $0 = fails }
        let http = CloudHTTP(send: fixture.send, offline: { false }, log: { _,_ in })
        let account = CloudAccount(configuration: fixture.config, http: http, store: fixture)
        try await account.restoreUploadSession()
        var actions: [CloudUploadNotices.Action] = []
        let notices = CloudUploadNotices { _, buttons in actions = buttons }
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let reviews = UploadReviews(owner: fixture.uid, defaults: defaults)
        notices.published(result, account: account, history: history, reviews: reviews)
        try #require(actions.count == 2)
        #expect(UploadReviews(owner: fixture.uid, defaults: defaults).ids == [result.id])
        actions[0].1()
        #expect(fixture.calls.withLock { $0 }.isEmpty)
        #expect(reviews.ids.isEmpty)
        notices.published(result, account: account, history: history, reviews: reviews)
        actions[1].1()
        let deadline = ContinuousClock.now + .seconds(3)
        while ContinuousClock.now < deadline {
            if fails ? actions.count == 1 : try store.fetchAll().first?.cloudURL == nil { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(fixture.calls.withLock { $0.last } == "/files/" + result.id.uuidString)
        #expect(try store.fetchAll().first?.cloudURL == (fails ? fixture.link.absoluteString : nil))
        #expect(reviews.ids.contains(result.id) == fails)
        if fails { #expect(actions.first?.0 == "Manage Files…") }
    }

    private func holdHistoryReader(_ store: HistoryStore) throws -> FileHandle {
        let reader = Process()
        let input = Pipe()
        let output = Pipe()
        reader.executableURL = URL(fileURLWithPath: "/usr/bin/sqlite3")
        reader.arguments = ["-readonly", store.storageDirectory.appending(path: "history.sqlite").path]
        reader.standardInput = input
        reader.standardOutput = output
        try reader.run()
        let handle = input.fileHandleForWriting
        try handle.write(contentsOf: Data("BEGIN; SELECT count(*) FROM history_entries;\n".utf8))
        let ready = try output.fileHandleForReading.read(upToCount: 2)
        try #require(ready == Data("1\n".utf8))
        return handle
    }

    @Test(arguments: ["unchanged", "image", "recording", "deleted", "replaced"])
    func recoveryRechecksHistoryAfterContention(_ change: String) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try HistoryStore(directory: root)
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let history = HistoryCoordinator(settings: AppSettings(defaults: defaults), store: store)
        let recording = change == "recording"
        let item = HistoryEntry(captureMode: recording ? .recording : .area, imageWidth: 1, imageHeight: 1,
                                thumbnailFileName: "thumb.png", fullImageFileName: recording ? "clip.mov" : "test.png",
                                fileSize: 4)
        let folder = store.entriesDirectory.appending(path: item.id.uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("test".utf8).write(to: folder.appending(path: item.fullImageFileName))
        try store.insert(item)
        history.loadEntries()
        try #require(history.entries.first?.id == item.id)
        let result = UploadResult(kind: recording ? .originalRecording : .originalScreenshot,
                                  bytes: 4, id: UUID(), link: UploadFixture().link,
                                  history: .init(id: item.id, version: recording ? "raw" : nil),
                                  cancellationRequested: false)
        let reader = try holdHistoryReader(store)
        // This task cannot release the reader until recovery yields the main actor.
        let edit = Task { @MainActor in
            try reader.close()
            switch change {
            case "image":
                let context = try #require(CGContext(data: nil, width: 2, height: 2, bitsPerComponent: 8,
                    bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
                let image = try #require(context.makeImage())
                let saved = await history.replaceImage(for: item, with: image, pixelScale: 1).value
                try #require(saved)
            case "recording":
                let manifest = try #require(history.storedManifestURL(for: item.id))
                try Data("{}".utf8).write(to: manifest)
                try #require(history.recordingExports.version(at: manifest) != "raw")
            case "deleted":
                history.deleteEntry(item)
            case "replaced":
                try #require(history.setCloudURL(id: item.id, url: "newer"))
            default: break
            }
        }
        let saved = await history.recoverUpload(result)
        try await edit.value
        #expect(saved == (change == "unchanged"))
        let expected = change == "unchanged" ? result.link.absoluteString : (change == "replaced" ? "newer" : nil)
        let rows = try store.fetchAll()
        #expect(rows.count == (change == "deleted" ? 0 : 1))
        #expect(history.entries.count == rows.count)
        #expect(rows.first?.cloudURL == expected)
        #expect(history.entries.first?.cloudURL == expected)
    }

    @Test func recoveryAndDeletionCannotOverwriteANewerLink() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try HistoryStore(directory: root)
        let history = HistoryCoordinator(settings: AppSettings(), store: store)
        let item = HistoryEntry(captureMode: .area, imageWidth: 1, imageHeight: 1,
                                thumbnailFileName: "thumb.png", fullImageFileName: "test.png", fileSize: 42)
        try store.insert(item)
        let link = UploadFixture().link
        let result = UploadResult(kind: .originalScreenshot, bytes: 42, id: UUID(), link: link, history: .init(id: item.id), cancellationRequested: true)
        await history.recoverUpload(result)
        #expect(try store.fetchAll().first?.cloudURL == link.absoluteString)
        history.removeUploadedLink(link)
        #expect(try store.fetchAll().first?.cloudURL == nil)
        try store.setCloudURL(id: item.id, url: "other")
        #expect(await !history.recoverUpload(result))
        history.removeUploadedLink(link)
        #expect(try store.fetchAll().first?.cloudURL == "other")
        try store.setCloudURL(id: item.id, url: nil)
        let older = UploadResult(kind: .originalScreenshot, bytes: 42, id: UUID(), link: link, history: .init(id: item.id, version: "prior-edit"),
                                 cancellationRequested: false)
        #expect(await !history.recoverUpload(older))
        #expect(try store.fetchAll().first?.cloudURL == nil)
        try store.delete(id: item.id)
        #expect(await !history.recoverUpload(result))
    }

    @Test(arguments: [false, true])
    func pngConversionPreservesPixelsProfileAndAlphaAndCleansUp(heic: Bool) async throws {
        let source = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: source) }
        let space = try #require(CGColorSpace(name: CGColorSpace.displayP3))
        let context = try #require(CGContext(data: nil, width: 32, height: 16, bitsPerComponent: 8,
            bytesPerRow: 0, space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(red: 1, green: 0, blue: 0, alpha: 0.5)
        context.fill(CGRect(x: 0, y: 0, width: 32, height: 16))
        let type = heic ? UTType.heic : .png
        let output = try #require(CGImageDestinationCreateWithURL(source as CFURL, type.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(output, try #require(context.makeImage()), nil)
        try #require(CGImageDestinationFinalize(output))
        var result: CloudDestination.Conversion? = try await CloudDestination.convertHEIC(source)
        let file = try #require(result?.file)
        let second = try await CloudDestination.convertHEIC(source)
        #expect(try Data(contentsOf: file) == Data(contentsOf: second.file))
        let image = try #require(CGImageSourceCreateWithURL(file as CFURL, nil))
        let decoded = try #require(CGImageSourceCreateImageAtIndex(image, 0, nil))
        #expect(decoded.width == 32 && decoded.height == 16)
        #expect(decoded.colorSpace?.name == space.name)
        let original = try #require(CGImageSourceCreateWithURL(source as CFURL, nil))
        let input = try #require(CGImageSourceCreateImageAtIndex(original, 0, nil))
        let alpha: [CGImageAlphaInfo] = [.first, .last, .premultipliedFirst, .premultipliedLast]
        #expect(alpha.contains(decoded.alphaInfo) == alpha.contains(input.alphaInfo))
        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await CloudDestination.convertHEIC(source)
        }
        await #expect(throws: CancellationError.self) { try await cancelled.value }
        if heic {
            let fixture = UploadFixture()
            let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: root) }
            let account = CloudAccount(configuration: fixture.config,
                http: .init(send: fixture.send, offline: { false }, log: { _,_ in }),
                store: fixture, uploadRoot: root)
            let access = CloudAccess(configuration: fixture.config, enabled: true)
            let share = ShareCoordinator(destination: CloudDestination(access: access, account: account, history: nil))
            fixture.failure.withLock { $0 = "file_too_large" }
            let activity = UploadRegistry.Handle().start { _ in
                try await share.upload(file: source, contentType: "image/heic")
            }
            await #expect(throws: ShareError.self) { try await activity.value() }
            #expect(activity.cloudProblem?.message.contains("exceeds the upload limit") == true)
            #expect(fixture.declared.withLock { $0.type } == "image/png")
            #expect(try fixture.declared.withLock { $0.bytes } == Data(contentsOf: file).count)
        }
        result = nil
        #expect(!FileManager.default.fileExists(atPath: file.path))
        #expect(FileManager.default.fileExists(atPath: source.path))
    }
}
