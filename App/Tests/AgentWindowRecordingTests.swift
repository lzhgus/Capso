import CoreMedia
import EffectsKit
import EditorKit
@testable import RecordingKit
import AgentKit
import AppKit
import HistoryKit
import SharedKit
import XCTest
@testable import Capso

@MainActor
final class AgentWindowRecordingTests: XCTestCase {
    func testExportedCursorReachesEachReportedTarget() async throws {
        let size = CGSize(width: 900, height: 692)
        let marks: [(time: Double, x: Double, y: Double, type: CursorEventType)] = [
            (0, 450, 346, .leftClick), (0.1, 730, 550, .rightClick),
            (0.2, 170, 150, .keyDown), (5, 896, 230, .leftClick)
        ]
        let video = try await DualAudioFixture.make(audioTrackCount: 0, durationSeconds: 7,
                                                     width: 900, height: 692)
        let cursor = video.appendingPathExtension("json")
        let result = video.appendingPathExtension("mp4")
        defer { for url in [video, cursor, result] { try? FileManager.default.removeItem(at: url) } }
        let telemetry = CursorTelemetry(recordingRect: CGRect(origin: .zero, size: size), reportsOnly: true)
        telemetry.start()
        telemetry.alignOrigin(toHostTime: 0)
        for mark in marks {
            XCTAssertEqual(telemetry.report(x: mark.x / size.width, y: mark.y / size.height,
                                            type: mark.type, at: mark.time), mark.time)
        }
        telemetry.stop()
        try telemetry.save(to: cursor)
        let project = try CapsoProjectManifest.agentRecording(video: video, cursor: cursor, duration: 7,
                                                             pixels: size, area: size).project
        _ = try await RecordingProjectExporter(project: project).export(
            format: .mp4, quality: .maximum, codec: .h264, destination: result,
            progress: { _ in }, status: { _ in }
        )
        let zoom = ZoomInterpolator(segments: project.zoomSegments, frameSize: size)
        for mark in marks {
            let frame = await RecordingCoordinator.recordingFrame(result, at: mark.time)
            let bitmap = NSBitmapImageRep(cgImage: try XCTUnwrap(frame))
            let transform = zoom.transform(at: mark.time, cursorPosition: nil)
            let target = NormalizedRect(x: mark.x / size.width, y: mark.y / size.height, width: 0, height: 0)
                .transformed(by: transform)
            let x = target.x * size.width
            let y = target.y * size.height
            guard (2..<(size.width - 2)).contains(x), (2..<(size.height - 2)).contains(y) else {
                XCTFail("Target outside zoomed frame at \(mark.time) (\(x), \(y))")
                continue
            }
            // Only the arrow's white outline can light up the black source in all three channels.
            var distance = Double.infinity
            for row in (Int(y) - 2)...(Int(y) + 2) {
                for col in (Int(x) - 2)...(Int(x) + 2) {
                    guard let pixel = bitmap.colorAt(x: col, y: row)?.usingColorSpace(.sRGB),
                          min(pixel.redComponent, pixel.greenComponent, pixel.blueComponent) > 0.6 else { continue }
                    distance = min(distance, hypot(Double(col) - x, Double(row) - y))
                }
            }
            XCTAssertLessThanOrEqual(distance, 2, "Missing cursor tip at \(mark.time)")
        }
    }

    func testFrameBetweenKeyFrames() async throws {
        let url = try await DualAudioFixture.make(audioTrackCount: 0, durationSeconds: 3,
            maxKeyFrameInterval: 150, color: { @Sendable t in
                (floor(t * 4) / 12, 0, 0)
            })
        defer { try? FileManager.default.removeItem(at: url) }
        for time in [0.95, 1.95, 2.95] {
            let image = await RecordingCoordinator.recordingFrame(url, at: time)
            let bitmap = NSBitmapImageRep(cgImage: try XCTUnwrap(image))
            let pixel = try XCTUnwrap(bitmap.colorAt(x: 80, y: 60)?.usingColorSpace(.sRGB))
            XCTAssertEqual(pixel.redComponent, floor(time * 4) / 12, accuracy: 0.06)
        }
    }

    func testOffscreenWindowStillExists() {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 120, height: 80),
                              styleMask: .titled, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let id = CGWindowID(window.windowNumber)
        let recorder = ScreenRecorder()
        window.orderFront(nil)
        XCTAssertTrue(recorder.windowExists(id))
        window.orderOut(nil)
        XCTAssertTrue(recorder.windowExists(id))
        XCTAssertFalse(recorder.windowExists(0))
    }

    private final class Driver: WindowRecordingDriver {
        var onFirstVideoFrame: (@Sendable (TimeInterval) -> Void)?
        var onDiskSpaceLow: (@MainActor () -> Void)?
        var onStreamInterrupted: (@MainActor (Error) -> Void)?
        var config: RecordingConfig?
        var failStart = false
        var failStop = false
        var stopAction: ((RecordingResult) async throws -> RecordingResult)?
        var stops = 0
        var exists = true
        var hasPermission = true
        var availableBytes: Int64? = .max
        let directory = FileManager.default.temporaryDirectory

        func windowExists(_ id: CGWindowID) -> Bool { exists && id == 42 }

        func startRecording(config: RecordingConfig, excludeWindowIDs: [CGWindowID]) async throws {
            self.config = config
            if failStart { throw RecordingError.writerFailedToStart }
        }

        func stopRecording() async throws -> RecordingResult {
            stops += 1
            if failStop { throw RecordingError.noFramesCaptured }
            let url = try XCTUnwrap(config?.cursorTelemetryURL).appendingPathExtension("mov")
            let result = RecordingResult(fileURL: url, duration: 1, format: .video, size: CGSize(width: 400, height: 300))
            return try await stopAction?(result) ?? result
        }
    }

    private let source = AgentRecordingSource(agentName: "Atlas", appName: "Canvas",
                                              bundleID: "test.canvas", windowTitle: "Drawing")
    private let driver = Driver()
    private var outcomes: [AgentWindowRecording.Outcome] = []

    private func coordinator() throws -> RecordingCoordinator {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { UserDefaults.standard.removePersistentDomain(forName: suite) }
        return RecordingCoordinator(settings: AppSettings(defaults: defaults))
    }

    private func start(_ coordinator: RecordingCoordinator) async throws -> AgentWindowRecording {
        try await coordinator.startAgentRecording(
            windowID: 42, size: CGSize(width: 400, height: 300), source: source, driver: driver
        ) { [weak self] outcome in
            self?.outcomes.append(outcome)
            if let url = outcome.cursorURL {
                self?.addTeardownBlock { try? FileManager.default.removeItem(at: url) }
            }
        }
    }

    private func finished() async throws -> AgentWindowRecording.Outcome {
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while outcomes.isEmpty && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(driver.stops, 1)
        XCTAssertEqual(outcomes.count, 1)
        return try XCTUnwrap(outcomes.first)
    }

    func testLateStreamStopCannotAffectNextSessionOrDuplicateHistory() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }
        let store = try HistoryStore(directory: root)
        let settings = AppSettings(defaults: defaults)
        settings.historyEnabled = true
        let history = HistoryCoordinator(settings: settings, store: store, sidebarDefaults: defaults)
        let owner = RecordingCoordinator(settings: settings)
        let video = root.appendingPathComponent("movie.mov")
        try FileManager.default.moveItem(at: await DualAudioFixture.make(audioTrackCount: 0), to: video)
        var late: AgentRecordingStop.Completion?
        driver.stopAction = { _ in
            let movie = RecordingResult(fileURL: video, duration: 0.5, format: .video, size: CGSize(width: 160, height: 120))
            return try await AgentRecordingStop.finish(movie, hasFrames: true, limit: .milliseconds(40),
                defaults: defaults, stopStream: { late = $0 }, finishWriter: { $0(.sealed) })
        }
        let first = try await start(owner)
        InterruptedRecording.mark(video, cursorTelemetryURL: driver.config?.cursorTelemetryURL,
                                  agentSource: source, defaults: defaults)
        first.stop()
        let outcome = try await finished()
        guard case .interrupted = outcome.reason else { return XCTFail("Expected interruption") }
        let saved = try await owner.finalizeRecording(outcome, reason: .interrupted, id: UUID(), source: source,
                                                      history: history, defaults: defaults) { _, _ in XCTFail() }
        XCTAssertNotNil(saved)
        driver.stopAction = nil
        let next = try await start(owner)
        let completeStream = try XCTUnwrap(late)
        completeStream(true)
        completeStream(false)
        first.stop()
        await Task.yield()
        XCTAssertTrue(owner.isRecording)
        XCTAssertEqual(outcomes.count, 1)
        XCTAssertEqual(try store.fetchAll().count, 1)
        XCTAssertTrue(InterruptedRecording.prepareAgentRecovery(defaults: defaults).isEmpty)
        next.stop()
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while owner.isRecording && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(outcomes.count, 2)
        XCTAssertFalse(owner.isRecording)
    }

    func testHandoffAllowsBothStopPhasesAndTimeToReleaseTheRecorder() {
        XCTAssertEqual(ScreenRecorder.agentHandoffLimit, .seconds(12))
        XCTAssertEqual(ScreenRecorder.agentHandoffLimit - AgentRecordingStop.phaseLimit * 2, .seconds(2))
    }

    func testWriterTimeoutYieldsToUserAndKeepsRecoveryFiles() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }
        let store = try HistoryStore(directory: root)
        let settings = AppSettings(defaults: defaults)
        settings.historyEnabled = true
        let history = HistoryCoordinator(settings: settings, store: store, sidebarDefaults: defaults)
        let owner = RecordingCoordinator(settings: settings)
        let video = root.appendingPathComponent("movie.mov")
        try FileManager.default.moveItem(at: await DualAudioFixture.make(audioTrackCount: 0), to: video)
        var late: AgentRecordingStop.WriterCompletion?
        driver.stopAction = { result in
            let movie = RecordingResult(fileURL: video, duration: result.duration, format: .video, size: result.size)
            return try await AgentRecordingStop.finish(movie, hasFrames: true, limit: .milliseconds(40),
                defaults: defaults, stopStream: { _ in }, finishWriter: { late = $0 })
        }
        let session = try await start(owner)
        InterruptedRecording.mark(video, cursorTelemetryURL: driver.config?.cursorTelemetryURL,
                                  agentSource: source, defaults: defaults)
        session.stop()
        var resumed = 0
        XCTAssertTrue(owner.yieldToUser {
            XCTAssertFalse(owner.blocksAgentCapture)
            resumed += 1
        })
        let outcome = try await finished()
        guard case .interrupted = outcome.reason else { return XCTFail("Expected interruption") }
        let deadline = ContinuousClock.now.advanced(by: .seconds(1))
        while resumed == 0 && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(resumed, 1)
        var notices = 0
        do {
            _ = try await owner.finalizeRecording(outcome, reason: .interrupted, id: UUID(), source: source,
                                                   history: history, defaults: defaults) { _, _ in notices += 1 }
            XCTFail("Unsealed movie delivered")
        } catch RecordingFailure.save {}
        XCTAssertEqual(notices, 1)
        let completeWriter = try XCTUnwrap(late)
        completeWriter(.sealed)
        await Task.yield()
        XCTAssertTrue(try store.fetchAll().isEmpty)
        let recovery = InterruptedRecording.prepareAgentRecovery(defaults: defaults)
        XCTAssertEqual(recovery.map(\.videoURL), [video])
        XCTAssertNotNil(try XCTUnwrap(recovery.first).cursorTelemetryURL)
        owner.historyCoordinator = history
        await owner.recoverAgentRecordings(recovery, destination: root.appendingPathComponent("export.mp4"),
                                          defaults: defaults) { _, _ in }
        XCTAssertEqual(try store.fetchAll().count, 1)
        XCTAssertTrue(InterruptedRecording.prepareAgentRecovery(defaults: defaults).isEmpty)
    }

    func testDiscardDoesNotRecoverAnUnsealedMovie() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }
        let store = try HistoryStore(directory: root)
        let settings = AppSettings(defaults: defaults)
        let history = HistoryCoordinator(settings: settings, store: store, sidebarDefaults: defaults)
        let video = root.appendingPathComponent("movie.mov")
        let cursor = root.appendingPathComponent("cursor.json")
        try Data([1]).write(to: video)
        try Data([2]).write(to: cursor)
        InterruptedRecording.mark(video, cursorTelemetryURL: cursor, agentSource: source, defaults: defaults)
        InterruptedRecording.awaitHistoryInsert(defaults: defaults)
        let error = UnfinishedAgentRecording(fileURL: video)
        let outcome = AgentWindowRecording.Outcome(reason: .interrupted(error), recording: .failure(error), cursorURL: cursor)
        let owner = RecordingCoordinator(settings: settings)
        let saved = try await owner.finalizeRecording(outcome, reason: .discarded, id: UUID(), source: source,
                                                       history: history, defaults: defaults) { _, _ in XCTFail() }
        XCTAssertNil(saved)
        XCTAssertTrue(try store.fetchAll().isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: video.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: cursor.path))
        XCTAssertTrue(InterruptedRecording.prepareAgentRecovery(defaults: defaults).isEmpty)
    }

    func testHandoffDeadlineWarnsOnceAndDoesNotResumeLater() async throws {
        let owner = try coordinator()
        let session = try await start(owner)
        var resumed = false
        XCTAssertTrue(owner.yieldToUser(timeout: .milliseconds(30)) { resumed = true })
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while owner.recordingBusyToast == nil && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(owner.recordingBusyToast?.isVisible == true)
        owner.recordingBusyToast?.close()
        session.stop()
        _ = try await finished()
        XCTAssertFalse(resumed)
    }

    func testCountdownReservesRecordingSlot() async throws {
        let coordinator = try coordinator()
        let screen = try XCTUnwrap(NSScreen.main)
        let countdown = CountdownWindow(selectionRect: .zero, screen: screen)
        coordinator.countdownWindow = countdown
        defer { countdown.close() }
        XCTAssertTrue(coordinator.blocksAgentCapture)
        do {
            _ = try await start(coordinator)
            XCTFail("Countdown must prevent an agent from starting")
        } catch RecordingError.alreadyRecording {}
        XCTAssertNil(driver.config)
    }

    func testFailedInsertKeepsOriginalAndRecoveryMarker() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }
        let store = try HistoryStore(directory: root)
        let settings = AppSettings(defaults: defaults)
        settings.historyEnabled = true
        let history = HistoryCoordinator(settings: settings, store: store, sidebarDefaults: defaults)
        let coordinator = RecordingCoordinator(settings: settings)
        let video = root.appendingPathComponent("capture.mov")
        let cursor = root.appendingPathComponent("capture.cursor.json")
        try Data([1, 2]).write(to: video)
        try Data([3, 4]).write(to: cursor)
        InterruptedRecording.mark(video, cursorTelemetryURL: cursor, agentSource: source, defaults: defaults)
        InterruptedRecording.awaitHistoryInsert(defaults: defaults)
        let result = RecordingResult(fileURL: video, duration: 3, format: .video, size: CGSize(width: 10, height: 10))
        let outcome = AgentWindowRecording.Outcome(reason: .stopped, recording: .success(result), cursorURL: cursor)
        // A file in place of the entries directory makes the copy fail without touching permissions.
        try FileManager.default.removeItem(at: store.entriesDirectory)
        try Data().write(to: store.entriesDirectory)
        var message = ""
        do {
            _ = try await coordinator.finalizeRecording(outcome, reason: .agent, id: UUID(), source: source,
                                                        history: history, defaults: defaults) { _, body in message = body }
            XCTFail("Must not hand back frames from an uncommitted file")
        } catch RecordingFailure.save {}
        XCTAssertTrue(message.contains("Capso"))
        XCTAssertTrue(try store.fetchAll().isEmpty)
        let recovered = try XCTUnwrap(InterruptedRecording.prepareAgentRecovery(defaults: defaults).first)
        XCTAssertEqual(recovered.agentSource, source)
        XCTAssertEqual(try Data(contentsOf: recovered.videoURL), Data([1, 2]))
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(recovered.cursorTelemetryURL)), Data([3, 4]))
    }

    func testRecoveryPrefersHistorySkipsAlreadyCommittedAndDropsCorruptFiles() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }
        let store = try HistoryStore(directory: root)
        let settings = AppSettings(defaults: defaults)
        settings.historyEnabled = true
        let coordinator = RecordingCoordinator(settings: settings)
        let history = HistoryCoordinator(settings: settings, store: store, sidebarDefaults: defaults)
        coordinator.historyCoordinator = history
        let target = root.appendingPathComponent("export.mp4")
        let good = root.appendingPathComponent("valid.mov")
        let bad = root.appendingPathComponent("broken.mov")
        let duplicate = root.appendingPathComponent("duplicate.mov")
        try FileManager.default.moveItem(at: await DualAudioFixture.make(audioTrackCount: 0), to: good)
        try FileManager.default.copyItem(at: good, to: duplicate)
        try Data([42]).write(to: bad)
        for file in [good, bad] {
            InterruptedRecording.mark(file, agentSource: source, defaults: defaults)
            InterruptedRecording.awaitHistoryInsert(defaults: defaults)
        }
        var notices = 0
        await coordinator.recoverAgentRecordings(InterruptedRecording.prepareAgentRecovery(defaults: defaults),
                                                 destination: target, defaults: defaults) { _, _ in notices += 1 }
        XCTAssertEqual(notices, 1)
        let entry = try XCTUnwrap(store.fetchAll().first)
        XCTAssertEqual(entry.agentName, source.agentName)
        XCTAssertTrue(try history.containsRecording(entry.id))
        let project = try XCTUnwrap(history.storedManifestURL(for: entry.id))
        XCTAssertTrue(FileManager.default.fileExists(atPath: project.path))
        InterruptedRecording.mark(duplicate, agentSource: source, defaults: defaults)
        InterruptedRecording.awaitHistoryInsert(defaults: defaults)
        InterruptedRecording.associate(duplicate, with: entry.id, defaults: defaults)
        await coordinator.recoverAgentRecordings(InterruptedRecording.prepareAgentRecovery(defaults: defaults),
                                                 destination: target, defaults: defaults) { _, _ in XCTFail("Duplicate") }
        XCTAssertEqual(try store.fetchAll().count, 1)
        XCTAssertTrue(InterruptedRecording.prepareAgentRecovery(defaults: defaults).isEmpty)
        for url in [good, bad, duplicate, target] { XCTAssertFalse(FileManager.default.fileExists(atPath: url.path)) }
    }

    func testWriterWithoutVideoReportsNoFramesAndSkipsHistoryAndRecovery() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }
        let store = try HistoryStore(directory: root)
        let settings = AppSettings(defaults: defaults)
        settings.historyEnabled = true
        let history = HistoryCoordinator(settings: settings, store: store, sidebarDefaults: defaults)
        let coordinator = RecordingCoordinator(settings: settings)
        let session = try await start(coordinator)
        // Keep a file present so a stray recovery marker cannot go unnoticed.
        let video = root.appendingPathComponent("empty.mov")
        try Data().write(to: video)
        InterruptedRecording.mark(video, agentSource: source, defaults: defaults)
        driver.stopAction = { result in
            let movie = RecordingResult(fileURL: video, duration: result.duration, format: .video, size: result.size)
            return try await AgentRecordingStop.finish(movie, hasFrames: true, defaults: defaults,
                stopStream: { $0(true) }, finishWriter: { $0(.noFrames) })
        }
        session.stop()
        let outcome = try await finished()
        guard case .failure(RecordingError.noFramesCaptured) = outcome.recording else {
            return XCTFail("The writer accepted no video frames")
        }
        XCTAssertNil(outcome.cursorURL)
        XCTAssertFalse(coordinator.blocksAgentCapture)
        var messages: [String] = []
        do {
            _ = try await coordinator.finalizeRecording(outcome, reason: .agent, id: UUID(), source: source,
                                                        history: history, defaults: defaults) { _, text in messages.append(text) }
            XCTFail("An empty stream must not produce a result")
        } catch RecordingFailure.noFrames {}
        XCTAssertEqual(messages, [String(localized: "No video frames were recorded.")])
        XCTAssertTrue(try store.fetchAll().isEmpty)
        XCTAssertTrue(InterruptedRecording.prepareAgentRecovery(defaults: defaults).isEmpty)
    }

    func testPendingRecordingsSurviveFailedExportAndRetryWithoutOverwriting() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? fm.removeItem(at: root)
        }
        let coordinator = RecordingCoordinator(settings: AppSettings(defaults: defaults))
        var videos: [URL] = []
        for name in ["a.mov", "b.mov"] {
            let video = root.appendingPathComponent(name)
            try fm.moveItem(at: await DualAudioFixture.make(audioTrackCount: 0), to: video)
            videos.append(video)
            InterruptedRecording.mark(video, agentSource: source, defaults: defaults)
            InterruptedRecording.awaitHistoryInsert(defaults: defaults)
            // Simulate a crash after an insert attempt with no database available at relaunch.
            InterruptedRecording.associate(video, with: UUID(), defaults: defaults)
        }
        let folder = root.appendingPathComponent("exports")
        let target = folder.appendingPathComponent("Movie.mp4")
        try Data([1]).write(to: folder)
        let first = InterruptedRecording.prepareAgentRecovery(defaults: defaults)
        await coordinator.recoverAgentRecordings(first, destination: target, defaults: defaults) { _, _ in
            XCTFail("No success notification after export failure")
        }
        XCTAssertTrue(videos.allSatisfy { fm.fileExists(atPath: $0.path) })
        let retry = InterruptedRecording.prepareAgentRecovery(defaults: defaults)
        XCTAssertEqual(retry.count, 2)
        try fm.removeItem(at: folder)
        try fm.createDirectory(at: folder, withIntermediateDirectories: false)
        try Data([42]).write(to: target)
        var notifications: [String] = []
        await coordinator.recoverAgentRecordings(retry, destination: target, defaults: defaults) { _, body in
            notifications.append(body)
        }
        XCTAssertEqual(try Data(contentsOf: target), Data([42]))
        for name in ["Movie 2.mp4", "Movie 3.mp4"] {
            XCTAssertTrue(notifications.contains { $0.contains(name) })
            XCTAssertTrue(fm.fileExists(atPath: folder.appendingPathComponent(name).path))
        }
        XCTAssertFalse(videos.contains { fm.fileExists(atPath: $0.path) })
        XCTAssertTrue(InterruptedRecording.prepareAgentRecovery(defaults: defaults).isEmpty)
    }

    func testHistoryShutdownExportsOnlyToTheUsersDirectory() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let video = try await DualAudioFixture.make(audioTrackCount: 0)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: video)
        }
        let store = try HistoryStore(directory: root)
        let settings = AppSettings(defaults: defaults)
        settings.historyEnabled = false
        let folder = root.appendingPathComponent("output")
        settings.setExportLocation(folder)
        let history = HistoryCoordinator(settings: settings, store: store, sidebarDefaults: defaults)
        let coordinator = RecordingCoordinator(settings: settings)
        let result = RecordingResult(fileURL: video, duration: 0.5, format: .video, size: CGSize(width: 160, height: 120))
        let outcome = AgentWindowRecording.Outcome(reason: .stopped, recording: .success(result), cursorURL: nil)
        InterruptedRecording.mark(video, agentSource: source, defaults: defaults)
        InterruptedRecording.awaitHistoryInsert(defaults: defaults)
        var message = ""
        do {
            _ = try await coordinator.finalizeRecording(outcome, reason: .historyOff, id: UUID(), source: source,
                                                        history: history, defaults: defaults) { _, body in message = body }
            XCTFail("The agent must not receive the user's export")
        } catch RecordingFailure.historyOff {}
        XCTAssertTrue(try store.fetchAll().isEmpty)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path).filter { $0.hasSuffix(".mp4") }.count, 1)
        XCTAssertTrue(message.contains("output"))
        XCTAssertTrue(InterruptedRecording.prepareAgentRecovery(defaults: defaults).isEmpty)
    }

    func testDiscardRemovesRecordingAndReportedEvents() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let video = root.appendingPathComponent("capture.mov")
        let cursor = root.appendingPathComponent("capture.cursor.json")
        for url in [video, cursor] { try Data([1]).write(to: url) }
        try RecordingCoordinator.discardRecording(video: video, cursor: cursor)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)
    }

    func testSilentWindowCaptureAndReportedClicks() async throws {
        let owner = try coordinator()
        let session = try await start(owner)
        XCTAssertTrue(owner.blocksAgentCapture)
        let config = try XCTUnwrap(driver.config)
        XCTAssertEqual(config.target, .window(windowID: 42))
        XCTAssertEqual(config.agentSource, source)
        XCTAssertFalse(config.showCursor)
        XCTAssertTrue(config.showsCursorInEditor == true)
        XCTAssertFalse(config.captureMicrophone)
        XCTAssertFalse(config.captureSystemAudio)
        XCTAssertNil(config.cameraVideoURL)
        do {
            _ = try await start(owner)
            XCTFail("Allowed a second recording")
        } catch RecordingError.alreadyRecording {}
        XCTAssertEqual(session.report(x: 0.1, y: 0.8, type: .leftClick), 0)
        driver.onFirstVideoFrame?(CMClockGetTime(CMClockGetHostTimeClock()).seconds - 0.5)
        let time = try XCTUnwrap(session.report(x: 0.75, y: 0.2, type: .keyDown))
        XCTAssertGreaterThanOrEqual(time, 0.5)
        session.stop()
        XCTAssertNil(session.report(x: 0, y: 0, type: .leftClick))
        let outcome = try await finished()
        guard case .stopped = outcome.reason else { return XCTFail("Expected explicit stop") }
        XCTAssertEqual(try outcome.recording.get().fileURL, config.cursorTelemetryURL?.appendingPathExtension("mov"))
        let data = try CursorTelemetry.load(from: XCTUnwrap(outcome.cursorURL))
        XCTAssertEqual(data.events.map(\.timestamp), [0, 0, time, time])
        XCTAssertEqual(data.events.map(\.type), [.move, .leftClick, .move, .keyDown])
        XCTAssertEqual(data.recordingAreaWidth, 400)
        XCTAssertFalse(owner.isRecording)
    }

    func testStartupErrorsReleaseTheSlot() async throws {
        let owner = try coordinator()
        do {
            driver.availableBytes = DiskSpace.recommendedToStartRecording - 1
            _ = try await start(owner)
            XCTFail("Started with low space")
        } catch AgentWindowRecording.StartError.lowDiskSpace {}
        do {
            driver.availableBytes = .max
            driver.hasPermission = false
            _ = try await start(owner)
            XCTFail("Started without permission")
        } catch AgentWindowRecording.StartError.noPermission {}
        driver.hasPermission = true
        driver.exists = false
        do {
            _ = try await start(owner)
            XCTFail("Started without a window")
        } catch RecordingError.windowNotFound(42) {}
        XCTAssertNil(driver.config)
        driver.exists = true
        driver.failStart = true
        do {
            _ = try await start(owner)
            XCTFail("Ignored a start error")
        } catch RecordingError.writerFailedToStart {}
        XCTAssertFalse(owner.blocksAgentCapture)
        XCTAssertTrue(outcomes.isEmpty)
    }

    func testLowSpaceKeepsVideoAndWinsConcurrentStop() async throws {
        let owner = try coordinator()
        let session = try await start(owner)
        driver.onDiskSpaceLow?()
        driver.onStreamInterrupted?(RecordingError.notRecording)
        session.stop()
        let outcome = try await finished()
        guard case .lowDiskSpace = outcome.reason else { return XCTFail("Expected low space") }
        _ = try outcome.recording.get()
        XCTAssertFalse(owner.isRecording)
    }

    func testWindowDisappearsWithoutStreamError() async throws {
        let owner = try coordinator()
        _ = try await start(owner)
        driver.exists = false
        let outcome = try await finished()
        guard case .windowClosed = outcome.reason else { return XCTFail("Expected closed window") }
        _ = try outcome.recording.get()
        XCTAssertFalse(owner.isRecording)
    }

    func testStreamInterruptionWithExistingWindow() async throws {
        let owner = try coordinator()
        _ = try await start(owner)
        driver.onStreamInterrupted?(RecordingError.cancelled)
        let outcome = try await finished()
        guard case .interrupted(RecordingError.cancelled) = outcome.reason else {
            return XCTFail("Expected the stream error")
        }
        _ = try outcome.recording.get()
        XCTAssertFalse(owner.isRecording)
    }

    func testWindowClosedBeforeFirstFrame() async throws {
        let owner = try coordinator()
        _ = try await start(owner)
        driver.failStop = true
        driver.exists = false
        driver.onStreamInterrupted?(RecordingError.notRecording)
        let outcome = try await finished()
        guard case .windowClosed = outcome.reason,
              case .failure(RecordingError.noFramesCaptured) = outcome.recording else {
            return XCTFail("Expected closed window with no frames")
        }
        XCTAssertNil(outcome.cursorURL)
        XCTAssertFalse(owner.isRecording)
    }
}
