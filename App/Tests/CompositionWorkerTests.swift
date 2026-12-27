import AVFoundation
import EditorKit
import EffectsKit
import ExportKit
import SharedKit
import Synchronization
import XCTest
@testable import Capso

@MainActor
final class CompositionWorkerTests: XCTestCase {
    private func makeProject() async throws -> RecordingProject {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        let clip = try await DualAudioFixture.make(audioTrackCount: 0, durationSeconds: 1,
                                                  width: 320, height: 240, centerStripe: true)
        let source = folder.appendingPathComponent("source.mov")
        try FileManager.default.moveItem(at: clip, to: source)
        let size = CGSize(width: 320, height: 240)
        return RecordingProject(
            sourceVideoURL: source, showsCursor: false, videoDuration: 1, videoSize: size,
            recordingAreaSize: size, backgroundStyle: BackgroundStyle(enabled: true)
        )
    }

    @discardableResult
    private func export(_ project: RecordingProject, to url: URL,
                        launch: CompositionWorker.Launch,
                        status: @escaping @Sendable (ExportStatus) -> Void = { _ in }) async throws -> URL {
        try await RecordingProjectExporter(project: project, workerLaunch: launch).export(
            format: .mp4, quality: .maximum, codec: .h264, destination: url,
            progress: { _ in }, status: status
        )
    }

    private func assertClean(_ directory: URL) throws {
        let files = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        XCTAssertFalse(files.contains { $0.hasPrefix(".capso-export-") })
    }

    func testLaunchFailureFallsBackWithBackgroundPolicyAndCleansBeforeRendering() async throws {
        let project = try await makeProject()
        let directory = project.sourceVideoURL.deletingLastPathComponent()
        let destination = directory.appendingPathComponent("result.mp4")
        let launch = CompositionWorker.Launch { process, stage in
            try Data("partial".utf8).write(to: stage)
            process.executableURL = directory.appendingPathComponent("missing")
            try process.run()
        }
        try await ForegroundMedia.$backgroundExport.withValue(true) {
            _ = try await export(project, to: destination, launch: launch) { status in
                XCTAssertFalse(ForegroundMedia.active)
                if status.stage == .preparing {
                    XCTAssertTrue(ForegroundMedia.backgroundExport)
                    let files = try? FileManager.default.contentsOfDirectory(atPath: directory.path)
                    XCTAssertEqual(files?.filter { $0.hasPrefix(".capso-export-") }, [])
                }
            }
        }
        let duration = try await AVURLAsset(url: destination).load(.duration)
        XCTAssertGreaterThan(duration.seconds, 0.9)
        try assertClean(directory)
    }

    func testCancellingFallbackPreservesExistingFileAndRemovesBothStages() async throws {
        let project = try await makeProject()
        let directory = project.sourceVideoURL.deletingLastPathComponent()
        let destination = directory.appendingPathComponent("existing.mp4")
        let original = Data("original".utf8)
        try original.write(to: destination)
        let task = Task {
            let launch = CompositionWorker.Launch { _, stage in
                try Data("partial".utf8).write(to: stage)
                throw POSIXError(.ENOENT)
            }
            try await export(project, to: destination, launch: launch) { status in
                if status.stage == .preparing { withUnsafeCurrentTask { $0?.cancel() } }
            }
        }
        do {
            try await task.value
            XCTFail("Cancelled fallback published its output")
        } catch is CancellationError {
        } catch ExportError.cancelled {}
        XCTAssertTrue(task.isCancelled)
        XCTAssertEqual(try Data(contentsOf: destination), original)
        try assertClean(directory)
    }

    func testExitWithoutEventsIncludingBrokenInputPipeFallsBack() async throws {
        let project = try await makeProject()
        let directory = project.sourceVideoURL.deletingLastPathComponent()
        let destination = directory.appendingPathComponent("result.mp4")
        for closeEarly in [false, true] {
            let launch = CompositionWorker.Launch { process, stage in
                try Data("partial".utf8).write(to: stage)
                process.executableURL = URL(fileURLWithPath: "/bin/sh")
                process.arguments = ["-c", closeEarly ? "exit 9" : "/bin/cat >/dev/null; exit 9"]
                // Make the write to stdin deterministically hit EPIPE.
                if closeEarly {
                    let input = try XCTUnwrap(process.standardInput as? Pipe)
                    process.standardInput = FileHandle.nullDevice
                    try input.fileHandleForReading.close()
                }
                try process.run()
            }
            try await export(project, to: destination, launch: launch)
            let tracks = try await AVURLAsset(url: destination).loadTracks(withMediaType: .video)
            XCTAssertEqual(tracks.count, 1)
            try assertClean(directory)
        }
    }

    private func workerExitingNormally(lines: [String]) -> CompositionWorker.Launch {
        CompositionWorker.Launch { process, stage in
            try Data("worker output".utf8).write(to: stage)
            process.executableURL = URL(fileURLWithPath: "/bin/sh")
            process.arguments = ["-c", #"/bin/cat >/dev/null; printf '%s\n' "$@""#, "worker"] + lines
            try process.run()
        }
    }

    func testUnexpectedOutputBetweenProgressAndCompletionPreservesWorkerResult() async throws {
        let project = try await makeProject()
        let directory = project.sourceVideoURL.deletingLastPathComponent()
        let destination = directory.appendingPathComponent("result.mp4")
        let encoder = JSONEncoder()
        let launch = workerExitingNormally(lines: [
            String(decoding: try encoder.encode(CompositionWorker.Event.progress(0.5)), as: UTF8.self),
            "framework diagnostic",
            String(decoding: try encoder.encode(CompositionWorker.Event.complete), as: UTF8.self)
        ])
        try await export(project, to: destination, launch: launch)
        XCTAssertEqual(try Data(contentsOf: destination), Data("worker output".utf8))
        try assertClean(directory)
    }

    func testNormalExitWithOnlyUnrecognizedOutputFallsBack() async throws {
        let project = try await makeProject()
        let directory = project.sourceVideoURL.deletingLastPathComponent()
        let destination = directory.appendingPathComponent("result.mp4")
        let launch = workerExitingNormally(lines: ["framework diagnostic", #"{"event":"complete"}"#])
        try await export(project, to: destination, launch: launch)
        let tracks = try await AVURLAsset(url: destination).loadTracks(withMediaType: .video)
        XCTAssertEqual(tracks.count, 1)
        try assertClean(directory)
    }

    private func failingWorker(_ event: CompositionWorker.Event) throws -> CompositionWorker.Launch {
        let line = String(decoding: try JSONEncoder().encode(event), as: UTF8.self)
        return CompositionWorker.Launch { process, stage in
            try Data("partial".utf8).write(to: stage)
            process.executableURL = URL(fileURLWithPath: "/bin/sh")
            process.arguments = ["-c", #"printf '%s\n' "$1"; kill -KILL "$$""#, "worker", line]
            let input = try XCTUnwrap(process.standardInput as? Pipe)
            process.standardInput = FileHandle.nullDevice
            try input.fileHandleForReading.close()
            try process.run()
        }
    }

    func testExplicitExportErrorWinsOverBrokenPipe() async throws {
        let project = try await makeProject()
        let directory = project.sourceVideoURL.deletingLastPathComponent()
        let destination = directory.appendingPathComponent("result.mp4")
        do {
            try await export(project, to: destination, launch: failingWorker(.failure(.sourceFileNotFound)))
            XCTFail("An explicit failure must not retry the valid project")
        } catch ExportError.sourceFileNotFound {}
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
        try assertClean(directory)
    }

    func testCrashAfterProgressOrStatusDoesNotRetryOrPublish() async throws {
        let project = try await makeProject()
        let directory = project.sourceVideoURL.deletingLastPathComponent()
        let destination = directory.appendingPathComponent("result.mp4")
        for event in [CompositionWorker.Event.progress(0.2), .status("preparing", 0)] {
            do {
                try await export(project, to: destination, launch: failingWorker(event))
                XCTFail("Retried a worker that had already started")
            } catch {
                XCTAssertFalse(error is CompositionWorker.Unavailable)
            }
            XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
            try assertClean(directory)
        }
    }

    func testCancellationBeforeFirstEventDoesNotStartFallback() async throws {
        let project = try await makeProject()
        let directory = project.sourceVideoURL.deletingLastPathComponent()
        let destination = directory.appendingPathComponent("result.mp4")
        let task = Task {
            let launch = CompositionWorker.Launch { process, _ in
                process.executableURL = URL(fileURLWithPath: "/bin/sleep")
                process.arguments = ["15"]
                try process.run()
                withUnsafeCurrentTask { $0?.cancel() }
            }
            try await export(project, to: destination, launch: launch) { _ in XCTFail("Unexpected retry") }
        }
        do {
            try await task.value
            XCTFail("Cancelled export succeeded")
        } catch is CancellationError {}
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
        try assertClean(directory)
    }

    func testOnlyAdvancingProgressExtendsDeadlineAndSlowPhasesGetExtraTime() {
        let watchdog = CompositionWorker.Watchdog(limit: .seconds(60))
        let start = SuspendingClock.now
        watchdog.advance(0, stage: .preparing, now: start)
        XCTAssertEqual(watchdog.deadline, start.advanced(by: .seconds(180)))
        watchdog.advance(0.05, stage: .compositing, now: start.advanced(by: .seconds(100)))
        XCTAssertEqual(watchdog.deadline, start.advanced(by: .seconds(160)))
        watchdog.advance(0.05, stage: .compositing, now: start.advanced(by: .seconds(150)))
        XCTAssertEqual(watchdog.deadline, start.advanced(by: .seconds(160)))
        watchdog.advance(0.051, now: start.advanced(by: .seconds(155)))
        XCTAssertEqual(watchdog.deadline, start.advanced(by: .seconds(215)))
        watchdog.advance(0.95, now: start.advanced(by: .seconds(210)))
        XCTAssertEqual(watchdog.deadline, start.advanced(by: .seconds(390)))
    }

    func testExitBeforeWaitIsRemembered() async throws {
        let child = ChildProcessExit()
        child.process.executableURL = URL(fileURLWithPath: "/usr/bin/true")
        try child.process.run()
        let deadline = SuspendingClock.now + .seconds(3)
        while child.process.isRunning && SuspendingClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertFalse(child.process.isRunning)
        let natural = await child.wait(timeout: .seconds(1))
        XCTAssertTrue(natural)
        XCTAssertEqual(child.process.terminationStatus, 0)
    }

    func testCompleteCannotPublishAfterBadExitOrExitTimeout() async throws {
        let project = try await makeProject()
        let directory = project.sourceVideoURL.deletingLastPathComponent()
        let destination = directory.appendingPathComponent("existing.mp4")
        let original = Data("original".utf8)
        try original.write(to: destination)
        let complete = String(decoding: try JSONEncoder().encode(CompositionWorker.Event.complete), as: UTF8.self)
        for ending in ["exit 9", "kill -KILL $$", "trap 'exit 0' TERM; exec 1>&-; while :; do :; done",
                       "trap '' TERM; exec 1>&-; exec /bin/sleep 15"] {
            let worker = Mutex<Process?>(nil)
            let launch = CompositionWorker.Launch(exitLimit: .milliseconds(150)) { process, stage in
                try Data("partial".utf8).write(to: stage)
                process.executableURL = URL(fileURLWithPath: "/bin/sh")
                process.arguments = ["-c", #"/bin/cat >/dev/null; printf '%s\n' "$1"; "# + ending, "worker", complete]
                try process.run()
                worker.withLock { $0 = process }
            }
            let start = SuspendingClock.now
            do {
                try await export(project, to: destination, launch: launch)
                XCTFail("Published without a timely clean exit")
            } catch ExportError.frameExtractionFailed {}
            XCTAssertLessThan(SuspendingClock.now - start, .seconds(5))
            let process = try XCTUnwrap(worker.withLock { $0 })
            XCTAssertFalse(process.isRunning)
            XCTAssertEqual(kill(process.processIdentifier, 0), -1)
            XCTAssertEqual(errno, ESRCH)
            XCTAssertEqual(try Data(contentsOf: destination), original)
            try assertClean(directory)
        }
    }

    func testMissingExitNotificationCannotPublishOrRetry() async throws {
        let project = try await makeProject()
        let directory = project.sourceVideoURL.deletingLastPathComponent()
        let destination = directory.appendingPathComponent("result.mp4")
        let complete = String(decoding: try JSONEncoder().encode(CompositionWorker.Event.complete), as: UTF8.self)
        let lateNotification = Mutex<(@Sendable () -> Void)?>(nil)
        let launch = CompositionWorker.Launch(exitLimit: .milliseconds(100)) { process, stage in
            let handler = try XCTUnwrap(process.terminationHandler)
            lateNotification.withLock { $0 = { handler(process) } }
            process.terminationHandler = nil
            try Data("partial".utf8).write(to: stage)
            process.executableURL = URL(fileURLWithPath: "/bin/sh")
            process.arguments = ["-c", #"/bin/cat >/dev/null; printf '%s\n' "$1""#, "worker", complete]
            try process.run()
        }
        let start = SuspendingClock.now
        do {
            try await export(project, to: destination, launch: launch)
            XCTFail("Missing exit confirmation")
        } catch ExportError.frameExtractionFailed {}
        XCTAssertLessThan(SuspendingClock.now - start, .seconds(5))
        // A delayed handler must not resume a continuation that already timed out.
        let notify = try XCTUnwrap(lateNotification.withLock { $0 })
        notify()
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
        try assertClean(directory)
    }

    func testCancellationKillsUnresponsiveWorkerBeforeRemovingStaging() async throws {
        let project = try await makeProject()
        let directory = project.sourceVideoURL.deletingLastPathComponent()
        let destination = directory.appendingPathComponent("cancelled.mp4")
        let progress = String(decoding: try JSONEncoder().encode(CompositionWorker.Event.progress(0.5)), as: UTF8.self)
        let worker = Mutex<Process?>(nil)
        let launch = CompositionWorker.Launch { process, stage in
            try Data("partial".utf8).write(to: stage)
            process.executableURL = URL(fileURLWithPath: "/bin/sh")
            process.arguments = ["-c", #"/bin/cat >/dev/null; trap '' TERM; printf '%s\n' "$1"; exec /bin/sleep 15"#,
                                 "worker", progress]
            try process.run()
            worker.withLock { $0 = process }
        }
        let start = SuspendingClock.now
        let task = Task {
            try await RecordingProjectExporter(project: project, workerLaunch: launch).export(
                format: .mp4, quality: .maximum, codec: .h264, destination: destination,
                progress: { _ in withUnsafeCurrentTask { $0?.cancel() } }, status: { _ in }
            )
        }
        do {
            _ = try await task.value
            XCTFail("Published after cancellation")
        } catch is CancellationError {}
        XCTAssertLessThan(SuspendingClock.now - start, .seconds(5))
        let process = try XCTUnwrap(worker.withLock { $0 })
        XCTAssertFalse(process.isRunning)
        XCTAssertEqual(process.terminationReason, .uncaughtSignal)
        XCTAssertEqual(process.terminationStatus, SIGKILL)
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
        try assertClean(directory)
    }

    func testStalledWorkerIsKilledWithoutRetryEvenBeforeFirstEvent() async throws {
        let project = try await makeProject()
        let directory = project.sourceVideoURL.deletingLastPathComponent()
        let destination = directory.appendingPathComponent("result.mp4")
        let launch = CompositionWorker.Launch(idleLimit: .milliseconds(200)) { process, _ in
            process.executableURL = URL(fileURLWithPath: "/bin/sleep")
            process.arguments = ["15"]
            try process.run()
        }
        let start = SuspendingClock.now
        do {
            try await export(project, to: destination, launch: launch)
            XCTFail("A timeout must not trigger another export")
        } catch ExportError.frameExtractionFailed {}
        XCTAssertLessThan(SuspendingClock.now - start, .seconds(5))
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
        try assertClean(directory)
    }

    func testParentExitStopsActualWorkerEvenWithInputStillOpen() async throws {
        let executable = try XCTUnwrap(Bundle.main.executableURL)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let fifo = directory.appendingPathComponent("input")
        let pidFile = directory.appendingPathComponent("child")
        guard mkfifo(fifo.path, 0o600) == 0 else { throw POSIXError(.EIO) }
        let fd = open(fifo.path, O_RDWR | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw POSIXError(.EIO) }
        let input = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? input.close() }

        // Both processes exec the test host in worker mode. Hold the child at
        // the gate until its parent has the executable identity it expects.
        let parent = Process()
        parent.executableURL = URL(fileURLWithPath: "/bin/sh")
        parent.arguments = ["-c", """
            (read gate || exit 1; exec "$1" --compose-recording) < "$2" &
            echo $! > "$3"
            exec "$1" --compose-recording
            """, "parent", executable.path, fifo.path, pidFile.path]
        parent.environment = [:]
        let parentInput = Pipe()
        defer { try? parentInput.fileHandleForWriting.close() }
        parent.standardInput = parentInput
        parent.standardOutput = FileHandle.nullDevice
        parent.standardError = FileHandle.nullDevice
        try parent.run()
        defer { if parent.isRunning { parent.terminate() } }

        @MainActor func waitUntil(_ condition: () -> Bool) async throws {
            let deadline = SuspendingClock.now.advanced(by: .seconds(5))
            while !condition() {
                if SuspendingClock.now >= deadline { throw POSIXError(.ETIMEDOUT) }
                try await Task.sleep(for: .milliseconds(10))
            }
        }
        func isHost(_ pid: pid_t) -> Bool {
            var path = [CChar](repeating: 0, count: 4096)
            guard proc_pidpath(pid, &path, UInt32(path.count)) > 0 else { return false }
            let name = String(decoding: path.prefix { $0 != 0 }.map(UInt8.init(bitPattern:)), as: UTF8.self)
            return URL(fileURLWithPath: name).resolvingSymlinksInPath() == executable.resolvingSymlinksInPath()
        }

        try await waitUntil { isHost(parent.processIdentifier) }
        let pidText = try String(contentsOf: pidFile, encoding: .utf8)
        let child = try XCTUnwrap(pid_t(pidText.trimmingCharacters(in: .whitespacesAndNewlines)))
        try input.write(contentsOf: Data("go\n".utf8))
        try await waitUntil { isHost(child) }
        // Consuming a partial job proves the monitor is installed. Do not
        // close the FIFO: EOF would let the worker exit without its monitor.
        try input.write(contentsOf: Data("{".utf8))
        try await waitUntil {
            var item = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            return poll(&item, 1, 0) == 0
        }
        guard parent.isRunning, isHost(parent.processIdentifier), isHost(child) else {
            return XCTFail("Expected two live worker processes")
        }
        XCTAssertEqual(kill(parent.processIdentifier, SIGTERM), 0)
        try await waitUntil { !parent.isRunning && kill(child, 0) == -1 && errno == ESRCH }
    }

    func testWorkerAndInProcessMatchEveryFrameWithCaptionsKeysAndCamera() async throws {
        var project = try await makeProject()
        let directory = project.sourceVideoURL.deletingLastPathComponent()
        project.backgroundStyle.enabled = false
        project.captions = [CaptionCue(startTime: 0, endTime: 1, text: "Save changes")]
        project.captionStyle = CaptionStyle(position: .top, size: .large)
        project.keystrokeOverlay = KeystrokeOverlayStyle(position: .bottomLeft, size: .large)
        let telemetry = CursorTelemetryData(
            recordingAreaWidth: 320, recordingAreaHeight: 240, events: [],
            keystrokes: [KeystrokeEvent(timestamp: 0.1, label: "⌘S", isCommand: true)]
        )
        let cursor = directory.appendingPathComponent("cursor.json")
        try JSONEncoder().encode(telemetry).write(to: cursor)
        project.cursorTelemetryURL = cursor
        let camera = try await DualAudioFixture.make(audioTrackCount: 0, durationSeconds: 1,
                                                     color: { @Sendable t in (0, 1 - t / 2, 0) })
        defer { try? FileManager.default.removeItem(at: camera) }
        project.cameraVideoURL = camera
        project.cameraOverlay = CameraOverlayStyle(shape: .square, sizeFraction: 0.3, shadowEnabled: false)

        let workerURL = directory.appendingPathComponent("worker.mp4")
        let localURL = directory.appendingPathComponent("local.mp4")
        let launchedProcess = Mutex<Process?>(nil)
        let launch = CompositionWorker.Launch { process, _ in
            try process.run()
            // Keep the real process so an accidental fallback cannot pass this comparison.
            launchedProcess.withLock { $0 = process }
        }
        try await export(project, to: workerURL, launch: launch)
        let completed = try XCTUnwrap(launchedProcess.withLock { $0 })
        XCTAssertEqual(completed.terminationReason, .exit)
        XCTAssertEqual(completed.terminationStatus, 0)
        try await export(project, to: localURL, launch: .init { _, _ in throw POSIXError(.ENOENT) })

        try await captureEncoderInputs(project, in: directory)
        let worker = try await decodedFrames(workerURL)
        let local = try await decodedFrames(localURL)
        XCTAssertEqual(worker.count, 30)
        XCTAssertEqual(local.count, 30)
        for (index, pair) in zip(worker, local).enumerated() {
            XCTAssertEqual(pair.0.time, pair.1.time)
            XCTAssertEqual(pair.0.time, CMTime(value: Int64(index), timescale: 30))

            // The probe names each sample by presentation time in 60,000ths of a second.
            let suffix = "-\(index * 2000).bgra"
            let workerInput = try Data(contentsOf: directory.appendingPathComponent("worker" + suffix))
            let localInput = try Data(contentsOf: directory.appendingPathComponent("local" + suffix))
            XCTAssertEqual(workerInput.count, 320 * 240 * 4)
            XCTAssertEqual(workerInput, localInput, "Encoder input at frame \(index)")
            // Catch a missing layer even if both compositors omitted it.
            if index == 15 { checkOverlays(workerInput) }

            checkDecodedPixels(pair.0.pixels, against: workerInput, frame: index, route: "worker")
            checkDecodedPixels(pair.1.pixels, against: localInput, frame: index, route: "local")
        }
    }

    private func captureEncoderInputs(_ project: RecordingProject, in directory: URL) async throws {
        try JSONEncoder().encode(project).write(to: directory.appendingPathComponent("project.json"))
        let child = ChildProcessExit()
        child.process.executableURL = Bundle.main.bundleURL.deletingLastPathComponent()
            .appendingPathComponent("CompositionProbe")
        child.process.currentDirectoryURL = directory
        try child.process.run()
        let exited = await child.wait(timeout: .seconds(60))
        guard exited, child.process.terminationReason == .exit, child.process.terminationStatus == 0 else {
            return XCTFail("The frame probe did not finish successfully")
        }

        let files = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        XCTAssertEqual(files.filter { $0.hasSuffix(".bgra") }.count, 60)
    }

    private func checkDecodedPixels(_ pixels: Data, against input: Data, frame: Int, route: String) {
        guard pixels.count == 320 * 240 * 4, input.count == pixels.count else {
            return XCTFail("Unexpected \(route) frame size at \(frame)")
        }
        // Only catch gross corruption here. Different H.264 encoders can quantize
        // the same input differently. 25 dB allows about 14 levels RMS in 8-bit RGB.
        let squaredError = pixels.withUnsafeBytes { (decoded: UnsafeRawBufferPointer) in
            input.withUnsafeBytes { (source: UnsafeRawBufferPointer) in
                var sum = 0
                for offset in stride(from: 0, to: source.count, by: 4) {
                    for channel in 0..<3 { // Skip alpha in BGRA.
                        let delta = Int(decoded[offset + channel]) - Int(source[offset + channel])
                        sum += delta * delta
                    }
                }
                return sum
            }
        }
        guard squaredError > 0 else { return }
        let mse = Double(squaredError) / Double(pixels.count / 4 * 3)
        let psnr = 10 * log10(255.0 * 255.0 / mse)
        XCTAssertGreaterThanOrEqual(psnr, 25, "\(route) RGB PSNR at frame \(frame)")
    }

    private func checkOverlays(_ pixels: Data) {
        guard pixels.count == 320 * 240 * 4 else { return XCTFail("Unexpected frame size") }
        // At 0.5 s all overlays are visible. The source is black outside the center stripe.
        func brightPixels(_ xs: Range<Int>, _ ys: Range<Int>) -> Int {
            var count = 0
            for y in ys {
                for x in xs where pixels[(y * 320 + x) * 4 + 1] > 90 { count += 1 }
            }
            return count
        }
        XCTAssertGreaterThan(brightPixels(105..<150, 24..<48), 80, "Caption at top")
        XCTAssertGreaterThan(brightPixels(20..<56, 196..<224), 60, "Shortcut at bottom left")
        XCTAssertEqual(brightPixels(210..<302, 130..<222), 92 * 92, "Camera at bottom right")
    }

    private func decodedFrames(_ file: URL) async throws -> [(time: CMTime, pixels: Data)] {
        let asset = AVURLAsset(url: file)
        let tracks = try await asset.loadTracks(withMediaType: .video)
        let track = try XCTUnwrap(tracks.first)
        let duration = try await asset.load(.duration)
        let size = try await track.load(.naturalSize)
        XCTAssertEqual(duration, CMTime(seconds: 1, preferredTimescale: 600))
        XCTAssertEqual(size, CGSize(width: 320, height: 240))
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA
        ])
        reader.add(output)
        guard reader.startReading() else { throw ExportError.frameExtractionFailed }
        var result: [(CMTime, Data)] = []
        while let sample = output.copyNextSampleBuffer() {
            let image = try XCTUnwrap(CMSampleBufferGetImageBuffer(sample))
            CVPixelBufferLockBaseAddress(image, .readOnly)
            defer { CVPixelBufferUnlockBaseAddress(image, .readOnly) }
            let base = try XCTUnwrap(CVPixelBufferGetBaseAddress(image))
            var pixels = Data()
            for row in 0..<CVPixelBufferGetHeight(image) {
                let address = base.advanced(by: row * CVPixelBufferGetBytesPerRow(image))
                pixels.append(address.assumingMemoryBound(to: UInt8.self), count: CVPixelBufferGetWidth(image) * 4)
            }
            result.append((CMSampleBufferGetPresentationTimeStamp(sample), pixels))
        }
        XCTAssertEqual(reader.status, .completed)
        return result
    }
}
