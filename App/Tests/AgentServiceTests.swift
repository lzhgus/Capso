import AppKit
import AVKit
import CaptureKit
import HistoryKit
import SharedKit
import Synchronization
import SwiftUI
import UserNotifications
import XCTest
@testable import AgentKit
@testable import Capso

@MainActor
final class AgentServiceTests: XCTestCase {
    func testUploadProgressStaysHiddenForFastUploadsAndCancelOnlyFiresOnce() async throws {
        let quick = AgentUploadProgress()
        quick.begin(agent: "Demo", delay: .milliseconds(10)) { XCTFail("Unexpected cancellation") }
        quick.finish()
        try await Task.sleep(for: .milliseconds(60))
        XCTAssertNil(quick.panel)
        XCTAssertFalse(quick.cancelled)

        let display = AgentUploadProgress()
        var cancellations = 0
        let panel = display.makePanel(agent: "Demo")
        defer { panel.close() }
        display.begin(agent: "Demo") { cancellations += 1 }
        defer { display.finish() }
        XCTAssertTrue(panel.styleMask.contains(.nonactivatingPanel))
        let stack = try XCTUnwrap(panel.contentView as? NSStackView)
        let controls = try XCTUnwrap(stack.arrangedSubviews.last as? NSStackView)
        let bar = try XCTUnwrap(controls.arrangedSubviews.first as? NSProgressIndicator)
        display.update(5, 8)
        display.update(2, 8)
        XCTAssertEqual(bar.doubleValue, 62)
        let cancel = try XCTUnwrap(controls.arrangedSubviews.last as? NSButton)
        cancel.performClick(nil)
        cancel.performClick(nil)
        XCTAssertTrue(display.cancelled)
        XCTAssertEqual(cancellations, 1)
    }

    func testEnlargingScreenshotKeepsTheOriginalConsentAndDeadline() async throws {
        let file = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString + ".png")
        defer { try? FileManager.default.removeItem(at: file) }
        let bitmap = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 2400, pixelsHigh: 1600,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(to: file)
        let consent = UploadConsent(agent: "Tester", file: file, duration: nil, expires: nil)
        let panel = ConsentPanel(upload: consent)
        panel.alphaValue = 0
        panel.ignoresMouseEvents = true
        defer { panel.close() }
        let clock = Mutex(ContinuousClock.now)
        let approvals = ApprovalCenter(store: SessionOnlyStore(), now: { clock.withLock { $0 } },
            uploadPrompt: { _ in await panel.ask() }) { _, _ in .deny }
        let session = UUID()
        let task = Task {
            try await approvals.approveUpload(consent, session: session,
                identity: AgentIdentity(executable: "client", signer: nil, parentPID: 42), connected: { true })
        }
        defer { Task { await approvals.end(session) } }
        let deadline = ContinuousClock.now + .seconds(4)
        while !panel.isVisible && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(panel.isVisible)
        let frame = panel.frame
        let stack = try XCTUnwrap(panel.contentView as? NSStackView)
        let preview = try XCTUnwrap(stack.arrangedSubviews.compactMap { $0 as? NSButton }.first)
        let hint = try XCTUnwrap(stack.arrangedSubviews.compactMap { $0 as? NSButton }.last)
        XCTAssertEqual(hint.title, String(localized: "Click to enlarge"))
        XCTAssertEqual(preview.frame.size, NSSize(width: 420, height: 250))
        let deny = try XCTUnwrap(panel.defaultButtonCell)
        XCTAssertEqual(deny.title, String(localized: "Deny"))
        clock.withLock { $0 += .seconds(44) }
        preview.performClick(nil)
        let enlarged = try XCTUnwrap(panel.contentView as? NSStackView)
        let scroll = try XCTUnwrap(enlarged.arrangedSubviews.first as? NSScrollView)
        let image = try XCTUnwrap(scroll.documentView as? NSImageView)
        XCTAssertTrue(image.image === preview.image)
        XCTAssertEqual(image.frame.size, NSSize(width: 2400, height: 1600))
        XCTAssertTrue(scroll.allowsMagnification && scroll.hasHorizontalScroller && scroll.hasVerticalScroller)
        try XCTUnwrap(enlarged.arrangedSubviews.last as? NSButton).performClick(nil)
        XCTAssertTrue(panel.contentView === stack)
        XCTAssertEqual(panel.frame, frame)
        XCTAssertTrue(panel.defaultButtonCell === deny)
        hint.performClick(nil)
        XCTAssertFalse(panel.contentView === stack)
        panel.cancelOperation(nil)
        XCTAssertTrue(panel.contentView === stack)
        preview.performClick(nil)
        clock.withLock { $0 += .seconds(1) }
        while panel.isVisible && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertFalse(panel.isVisible)
        if panel.isVisible { await approvals.end(session) }
        do {
            try await task.value
            XCTFail("Expired approval must not upload")
        } catch { XCTAssertEqual(error as? AgentFailure, .timeout) }
    }

    func testUploadConsentDoesNotActivateOrDefaultToPublishingAndPlaysExactFile() async throws {
        let movie = try await DualAudioFixture.make(audioTrackCount: 0, durationSeconds: 1)
        defer { try? FileManager.default.removeItem(at: movie) }
        let panel = ConsentPanel(upload: UploadConsent(agent: "Tester", file: movie, duration: 1, expires: nil))
        defer { panel.close() }
        XCTAssertTrue(panel.styleMask.contains(.nonactivatingPanel))
        XCTAssertEqual(panel.defaultButtonCell?.title, String(localized: "Deny"))
        XCTAssertEqual(panel.defaultButtonCell?.keyEquivalent, "\r")
        let stack = try XCTUnwrap(panel.contentView as? NSStackView)
        let buttons = try XCTUnwrap(stack.arrangedSubviews.last as? NSStackView)
        let send = try XCTUnwrap(buttons.arrangedSubviews.first as? NSButton)
        XCTAssertEqual(send.keyEquivalent, "")
        XCTAssertFalse(send.cell === panel.defaultButtonCell)
        let view = try XCTUnwrap(stack.arrangedSubviews.compactMap { $0 as? AVPlayerView }.first)
        let player = try XCTUnwrap(view.player)
        let asset = try XCTUnwrap(player.currentItem?.asset as? AVURLAsset)
        XCTAssertEqual(asset.url, movie)
        let playable = try await asset.load(.isPlayable)
        XCTAssertTrue(playable)
        let deadline = ContinuousClock.now + .seconds(5)
        while !send.isEnabled && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertTrue(send.isEnabled)
        XCTAssertFalse(player.allowsExternalPlayback)
    }

    func testShowingSettingsDoesNotLaunchChildProcesses() async throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let root = URL(fileURLWithPath: "/private/tmp").appendingPathComponent(suite)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }
        let settings = AppSettings(defaults: defaults)
        let history = HistoryCoordinator(settings: settings, store: try HistoryStore(directory: root))
        let service = AgentService(history: history, bundleID: "test.app", defaults: defaults,
                                   support: root, approvalStore: SessionOnlyStore(), onEnable: {}) { false }
        defer { service.stop() }
        service.setEnabled(true)
        XCTAssertNil(service.runtime.failure)
        let model = PreferencesViewModel(settings: settings, permissionManager: PermissionManager())
        let clients = AgentConnections(bundleID: "test.app", executable: "/Applications/Capso.app/Contents/MacOS/Capso",
                                       home: root, temporaryDirectory: root)
        let content = AgentSettingsView(viewModel: model, service: service, connections: clients)
            .defaultAppStorage(defaults)
        var before = rusage()
        XCTAssertEqual(getrusage(RUSAGE_CHILDREN, &before), 0)
        let view = NSHostingView(rootView: content)
        view.frame = NSRect(x: 0, y: 0, width: 460, height: 850)
        view.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(300))
        var after = rusage()
        XCTAssertEqual(getrusage(RUSAGE_CHILDREN, &after), 0)
        XCTAssertEqual(before.ru_utime.tv_usec, after.ru_utime.tv_usec)
        XCTAssertEqual(before.ru_stime.tv_usec, after.ru_stime.tv_usec)
        XCTAssertEqual(before.ru_minflt, after.ru_minflt)
        XCTAssertNil(view.window)
    }

    func testSettingsToggleRestartsListenerWithNewHistoryEpoch() async throws {
        let suite = "agent-settings-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let root = URL(fileURLWithPath: "/private/tmp").appendingPathComponent(UUID().uuidString)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }
        let settings = AppSettings(defaults: defaults)
        let history = HistoryCoordinator(settings: settings, store: try HistoryStore(directory: root))
        let endpoint = try AgentEndpoint(bundleID: "test.app", support: root)
        let coordinator = RecordingCoordinator(settings: settings)
        var warmups = 0
        let service = AgentService(history: history, bundleID: "test.app", defaults: defaults,
                                   support: root, approvalStore: SessionOnlyStore(), coordinator: coordinator,
                                   onEnable: { warmups += 1 }) { false }
        defer { service.stop() }
        XCTAssertNil(service.recordings)
        XCTAssertEqual(warmups, 0)
        XCTAssertFalse(service.runtime.enabled)
        XCTAssertFalse(FileManager.default.fileExists(atPath: endpoint.path))
        service.setEnabled(true)
        XCTAssertNotNil(service.recordings)
        XCTAssertTrue(coordinator.agentTools === service.recordings)
        XCTAssertNil(service.runtime.failure)
        let first = try XCTUnwrap(settings.agentHistoryStart)
        XCTAssertTrue(FileManager.default.fileExists(atPath: endpoint.path))
        let empty = await service.emptyHistory()
        XCTAssertEqual(empty?.start, first)
        XCTAssertEqual(empty?.hidden, 0)
        service.setEnabled(false)
        XCTAssertNil(settings.agentHistoryStart)
        XCTAssertFalse(FileManager.default.fileExists(atPath: endpoint.path))
        service.setEnabled(true)
        XCTAssertNotNil(service.recordings)
        XCTAssertTrue(coordinator.agentTools === service.recordings)
        XCTAssertGreaterThan(try XCTUnwrap(settings.agentHistoryStart), first)
        XCTAssertTrue(FileManager.default.fileExists(atPath: endpoint.path))
        defaults.removeObject(forKey: "agentHistoryStart")
        for _ in 0..<100 where service.runtime.enabled { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertFalse(service.runtime.enabled)
        settings.aiAgentsEnabled = true
        for _ in 0..<100 where !service.runtime.enabled { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(service.runtime.enabled)
        XCTAssertEqual(warmups, 3)
        XCTAssertTrue(FileManager.default.fileExists(atPath: endpoint.path))
    }

    func testToolsRespectHistoryDecisions() async throws {
        let suite = "agent-tests-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try HistoryStore(directory: root)
        let settings = AppSettings(defaults: defaults)
        settings.historyEnabled = true
        let history = HistoryCoordinator(settings: settings, store: store)
        let source = AgentService.source(history: history, defaults: defaults)
        let tools = CaptureTools(source: source)
        let context = try XCTUnwrap(CGContext(data: nil, width: 20, height: 10, bitsPerComponent: 8,
                                             bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                             bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        let image = try XCTUnwrap(context.makeImage())
        let bytes = try XCTUnwrap(ImageUtilities.pngData(from: image))
        func insert(_ mode: HistoryCaptureMode, start: Date?, annotated: Bool = false) throws -> HistoryEntry {
            let row = HistoryEntry(captureMode: mode, imageWidth: 20, imageHeight: 10,
                                   sourceAppName: "Sensitive", thumbnailFileName: "thumb.jpg",
                                   fullImageFileName: "capture.png", fileSize: Int64(bytes.count), agentHistoryStart: start)
            let folder = store.entriesDirectory.appendingPathComponent(row.id.uuidString)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try bytes.write(to: folder.appendingPathComponent("capture.png"))
            if annotated {
                try store.insert(row, exporting: AnnotationSnapshot(
                    annotatedImage: image, annotations: [], crop: nil, canvasOffset: .zero, hiddenRegions: [], masks: []
                ))
            } else {
                try store.insert(row)
            }
            return row
        }

        func refused(_ row: HistoryEntry, _ reason: AgentFailure) async {
            do {
                _ = try await source.read(row.id)
                XCTFail("Unexpected image access")
            } catch {
                XCTAssertEqual(error as? AgentFailure, reason)
            }
            for name in ["get_capture_image", "read_capture"] {
                do {
                    _ = try await tools.call(name, arguments: ["id": .string(row.id.uuidString)])
                    XCTFail("Tool returned a restricted capture")
                } catch {
                    XCTAssertTrue([reason, .notFound].contains(error as? AgentFailure))
                }
            }
        }

        let old = try insert(.area, start: nil)
        await refused(old, .disabled)
        settings.aiAgentsEnabled = true
        let start = try XCTUnwrap(settings.agentHistoryStart)
        let policy = try await source.policy()
        XCTAssertTrue(policy.hideCredentials)
        await refused(old, .old)
        for mode in [HistoryCaptureMode.pdfPage, .gif, .recording] {
            await refused(try insert(mode, start: start), .unsupported)
        }
        let editing = try insert(.area, start: start)
        try store.beginEditing(HistoryEdit(entryID: editing.id))
        await refused(editing, .editing)
        let annotated = try insert(.window, start: start, annotated: true)
        let before = try await tools.call("list_captures", arguments: [:])
        XCTAssertTrue(String(decoding: try before.data(), as: UTF8.self).contains(annotated.id.uuidString))
        let json = store.entriesDirectory.appendingPathComponent(annotated.id.uuidString)
            .appendingPathComponent("annotations.json")
        try FileManager.default.removeItem(at: json)
        await refused(annotated, .unavailable)
        let after = try await tools.call("list_captures", arguments: [:])
        XCTAssertFalse(String(decoding: try after.data(), as: UTF8.self).contains("Sensitive"))
        let active = try insert(.fullscreen, start: start)
        settings.historyEnabled = false
        await refused(active, .historyDisabled)
        settings.historyEnabled = true
        settings.aiAgentsEnabled = false
        settings.aiAgentsEnabled = true
        await refused(active, .old)
    }

    func testSilentCaptureShowsNonactivatingToastWhenNotificationsAreDenied() async throws {
        let key = NSApp.keyWindow
        var deliveries = 0
        let toast = CaptureCoordinator.announceAgentCapture(
            agent: "Orbit", app: "Can\nvas\u{202e}" + String(repeating: "X", count: 200),
            displayID: CGMainDisplayID(), playSound: false
        ) { request in
            // Discard the request just as a disabled notification center would.
            deliveries += 1
            XCTAssertEqual(request.content.interruptionLevel, .passive)
            XCTAssertTrue(request.content.body.contains("Orbit"))
            XCTAssertTrue(request.content.body.contains("Canvas"))
            XCTAssertFalse(request.content.body.contains("\u{202e}"))
            XCTAssertFalse(request.content.body.contains(String(repeating: "X", count: 43)))
        }
        defer { toast.orderOut(nil) }
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertEqual(deliveries, 1)
        XCTAssertTrue(toast.isVisible)
        XCTAssertGreaterThan(toast.alphaValue, 0)
        XCTAssertTrue(toast.ignoresMouseEvents)
        XCTAssertFalse(toast.isKeyWindow)
        XCTAssertTrue(NSApp.keyWindow === key)
        let next = CaptureCoordinator.announceAgentCapture(
            agent: "Orbit", app: "Canvas", displayID: CGMainDisplayID(), playSound: false
        ) { _ in }
        defer { next.orderOut(nil) }
        XCTAssertFalse(toast.isVisible)
        XCTAssertTrue(next.isVisible)
        XCTAssertFalse(next.isKeyWindow)
    }

    func testAgentToastStaysForThreeSecondsOnCapturedDisplayAndFallsBackToMain() async throws {
        let main = try XCTUnwrap(NSScreen.main)
        let target = NSScreen.screens.first { $0.displayID != main.displayID } ?? main
        let toast = CaptureCoordinator.announceAgentCapture(
            agent: "Orbit", app: "Canvas", displayID: target.displayID, playSound: false
        ) { _ in }
        defer { toast.orderOut(nil) }
        try await Task.sleep(for: .milliseconds(2300))
        XCTAssertTrue(toast.isVisible)
        XCTAssertEqual(toast.screen?.displayID, target.displayID)
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while toast.isVisible && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertFalse(toast.isVisible)

        let fallback = CaptureCoordinator.announceAgentCapture(
            agent: "Orbit", app: "Canvas", displayID: kCGNullDirectDisplay, playSound: false
        ) { _ in }
        defer { fallback.orderOut(nil) }
        XCTAssertEqual(fallback.screen?.displayID, NSScreen.main?.displayID)
    }

    private func windowFixture() async throws -> (HistoryCoordinator, HistoryStore, CapturePolicy, CaptureResult) {
        let suite = "agent-window-tests-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        addTeardownBlock {
            UserDefaults.standard.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }
        let store = try HistoryStore(directory: root)
        let settings = AppSettings(defaults: defaults)
        settings.historyEnabled = true
        settings.aiAgentsEnabled = true
        let history = HistoryCoordinator(settings: settings, store: store)
        let policy = try await AgentService.source(history: history, defaults: defaults).policy()
        let context = try XCTUnwrap(CGContext(data: nil, width: 32, height: 16, bitsPerComponent: 8,
                                             bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                             bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        let result = CaptureResult(image: try XCTUnwrap(context.makeImage()), mode: .window,
                                   captureRect: CGRect(x: 0, y: 0, width: 32, height: 16), windowName: "Title",
                                   appName: "Editor", appBundleIdentifier: "test.editor", displayID: 1, pixelScale: 1)
        return (history, store, policy, result)
    }

    func testAgentWindowSaveDoesNotWaitForLaterCaptures() async throws {
        let (history, store, policy, result) = try await windowFixture()
        // Both inserts enter the main actor queue before either can finish.
        let saves = ["First", "Second"].map { name in
            Task { try await AgentService.saveWindow(result, agent: name, policy: policy, history: history) }
        }
        var returned = Set<UUID>()
        for save in saves {
            do { returned.insert(try await save.value) }
            catch { XCTFail("Save reported \(error)") }
        }
        let stored = try store.fetchAll()
        XCTAssertEqual(stored.count, 2)
        XCTAssertEqual(returned, Set(stored.map(\.id)))
    }

    func testAgentWindowIsCommittedAndReadableInItsOriginalEpoch() async throws {
        let (history, store, policy, result) = try await windowFixture()
        let settings = history.settings
        let id = try await AgentService.saveWindow(result, agent: "Client", policy: policy, history: history)
        let row = try XCTUnwrap(store.fetchAll().first)
        XCTAssertEqual(row.id, id)
        XCTAssertEqual(row.agentName, "Client")
        XCTAssertEqual(row.captureMode, .window)
        XCTAssertEqual(row.agentState, .original)
        XCTAssertEqual(row.sourceWindowTitle, "Title")
        XCTAssertEqual(row.sourceAppName, "Editor")
        let original = try await history.agentCapture(id: id)
        XCTAssertTrue(original.isOriginal)
        settings.historyEnabled = false
        do {
            _ = try await AgentService.saveWindow(result, agent: "Client", policy: policy, history: history)
            XCTFail("Saved with history disabled")
        } catch {
            XCTAssertEqual(error as? AgentFailure, .historyDisabled)
        }
        XCTAssertEqual(try store.fetchAll().count, 1)
    }

    func testSocketVerifiesActualHostedSignatureAndAuditToken() async throws {
        let root = URL(fileURLWithPath: "/private/tmp").appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let endpoint = try AgentEndpoint(bundleID: "test.app", support: root)
        @Sendable func verifyPeer(_ channel: LineChannel, line: UInt = #line) {
            XCTAssertEqual(try PeerIdentity.verify(channel.fd), getpid(), line: line)
        }

        let clientVerified = XCTestExpectation(description: "Client checked server")
        let serverFinished = expectation(description: "Server finished peer verification")
        let server = try AgentListener(endpoint: endpoint) { channel in
            verifyPeer(channel)
            // Peer credentials are only available while both endpoints are open.
            let result = await XCTWaiter.fulfillment(of: [clientVerified], timeout: 3)
            XCTAssertEqual(result, .completed, "Client verification timed out")
            channel.stop()
            serverFinished.fulfill()
        }
        defer { server.stop() }
        let client = try endpoint.connect()
        defer { client.stop() }
        Task.detached {
            verifyPeer(client)
            clientVerified.fulfill()
        }
        await fulfillment(of: [serverFinished], timeout: 5)
    }
}

private struct SessionOnlyStore: ApprovalStore {
    func load() throws -> [Approval] { [] }
    func save(_ approvals: [Approval]) { XCTFail("Session approval persisted") }
}

extension AgentServiceTests {
    func testIsolatedBridgeProcessUsesStdioAndItsDirectParent() async throws {
        let id = try XCTUnwrap(Bundle.main.bundleIdentifier)
        try XCTSkipUnless(id.contains(".agenttest"), "Requires an isolated test bundle identifier.")
        let root = URL(fileURLWithPath: "/tmp").appendingPathComponent(String(UUID().uuidString.prefix(8)))
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let library = root.appendingPathComponent("Library")
        // The preferences daemon resolves the bundle domain independently of HOME.
        let defaults = UserDefaults.standard
        try XCTSkipIf(defaults.object(forKey: "agentHistoryStart") != nil)
        let disabled = Process()
        disabled.executableURL = try XCTUnwrap(Bundle.main.executableURL)
        disabled.environment = ["CFFIXED_USER_HOME": root.path, "HOME": root.path]
        disabled.arguments = ["--mcp"]
        let disabledInput = Pipe(), disabledOutput = Pipe()
        disabled.standardInput = disabledInput
        disabled.standardOutput = disabledOutput
        let exited = expectation(description: "Disabled bridge exits without startup")
        disabled.terminationHandler = { _ in exited.fulfill() }
        try disabled.run()
        let initialize = #"{"jsonrpc":"2.0","id":7,"method":"initialize"}"# + "\n"
        try disabledInput.fileHandleForWriting.write(contentsOf: Data(initialize.utf8))
        try disabledInput.fileHandleForWriting.close()
        await fulfillment(of: [exited], timeout: 3)
        guard !disabled.isRunning else { disabled.terminate(); return }
        XCTAssertEqual(disabled.terminationStatus, 1)
        let reply = try XCTUnwrap(disabledOutput.fileHandleForReading.readToEnd())
        let rejected = try JSONDecoder().decode(JSON.self, from: reply)
        XCTAssertEqual(rejected["id"], 7)
        XCTAssertEqual(rejected["error"]?["message"], .string(AgentFailure.disabled.message))
        XCTAssertFalse(FileManager.default.fileExists(atPath: library.appendingPathComponent("Application Support/\(id)").path))

        defaults.set(Date(), forKey: "agentHistoryStart")
        defaults.synchronize()
        defer {
            defaults.removeObject(forKey: "agentHistoryStart")
            defaults.synchronize()
        }
        let endpoint = try AgentEndpoint(bundleID: id, support: library.appendingPathComponent("Application Support"))
        let prompted = expectation(description: "Consent uses the test host as the parent")
        let center = ApprovalCenter(store: SessionOnlyStore()) { name, parent in
            XCTAssertEqual(name, "Test Client")
            XCTAssertEqual(parent.parentPID, getpid())
            prompted.fulfill()
            return .session
        }
        let source = CaptureSource(policy: { CapturePolicy(enabledSince: Date.distantPast) },
                                   candidates: { [] }, read: { _ in throw AgentFailure.notFound }, recognize: { _ in [] })
        let server = try AgentListener(endpoint: endpoint, approvals: center, tools: CaptureTools(source: source), version: "1")
        defer { server.stop() }
        let process = Process()
        process.executableURL = try XCTUnwrap(Bundle.main.executableURL)
        process.arguments = ["--mcp"]
        process.environment = ["CFFIXED_USER_HOME": root.path, "HOME": root.path]
        let input = Pipe(), output = Pipe()
        process.standardInput = input
        process.standardOutput = output
        let finished = expectation(description: "CLI terminated at EOF")
        process.terminationHandler = { _ in finished.fulfill() }
        try process.run()
        defer { if process.isRunning { process.terminate() } }
        let requests = """
        {"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","clientInfo":{"name":"Test Client","version":"1"},"capabilities":{}}}
        {"jsonrpc":"2.0","method":"notifications/initialized"}
        {"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"list_captures","arguments":{}}}

        """
        try input.fileHandleForWriting.write(contentsOf: Data(requests.utf8))
        try input.fileHandleForWriting.close()
        await fulfillment(of: [finished, prompted], timeout: 12)
        guard !process.isRunning else { return }
        XCTAssertEqual(process.terminationStatus, 0)
        let data = try XCTUnwrap(output.fileHandleForReading.readToEnd())
        let replies = try data.split(separator: 10).map { try JSONDecoder().decode(JSON.self, from: $0) }
        XCTAssertEqual(replies.map { $0["id"] }, [1, 2])
        XCTAssertEqual(replies.last?["result"]?["isError"], false)
    }
}
