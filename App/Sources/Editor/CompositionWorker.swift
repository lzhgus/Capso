import EditorKit
import EffectsKit
import ExportKit
import Foundation
import SharedKit
import Synchronization
import os

/// Core Image can accumulate a Metal program per composed frame on a device
/// kept alive by Vision. Scope that device to one export. The parent owns the
/// staging directory and is the only process that can publish the result.
struct CompositionWorker: Codable, Sendable {
    let project: RecordingProject
    let telemetry: CursorTelemetryData?
    let quality: String
    let codec: String
    let destination: URL
    let background: Bool

    init(project: RecordingProject, visibleCaptions: [CaptionCue], telemetry: CursorTelemetryData?,
         quality: String, codec: String, destination: URL, background: Bool) {
        var snapshot = project
        snapshot.transcript = nil
        snapshot.removeAllChapters()
        snapshot.showTranscriptOnSharePage = false
        // Original recognition text can contain speech removed from the export.
        snapshot.captions = project.captionStyle.enabled ? visibleCaptions.map {
            CaptionCue(id: $0.id, startTime: $0.startTime, endTime: $0.endTime, text: $0.text)
        } : []
        self.project = snapshot
        self.telemetry = telemetry
        self.quality = quality
        self.codec = codec
        self.destination = destination
        self.background = background
    }

    private static let argument = "--compose-recording"
    private static let logger = Logger(subsystem: "com.awesomemacapps.capso", category: "CompositionWorker")

    struct Launch: Sendable {
        var idleLimit: Duration = .seconds(60)
        var exitLimit: Duration = .seconds(5)
        var start: @Sendable (Process, URL) throws -> Void = { process, _ in try process.run() }
    }

    struct Unavailable: Error {}

    enum Event: Codable {
        case progress(Double)
        case status(String, Double)
        case failure(ExportError)
        case complete

        func send() {
            guard var data = try? JSONEncoder().encode(self) else { exit(EXIT_FAILURE) }
            data.append(10)
            do { try FileHandle.standardOutput.write(contentsOf: data) }
            catch { exit(EXIT_FAILURE) }
        }
    }

    static func runIfRequested() {
        guard CommandLine.arguments.dropFirst().first == argument else { return }
        let parent = getppid()
        guard parent > 1, let path = executable(parent), path == executable(getpid()) else { exit(EXIT_FAILURE) }
        let monitor = DispatchSource.makeProcessSource(identifier: parent, eventMask: .exit, queue: .global())
        monitor.setEventHandler { exit(EXIT_FAILURE) }
        monitor.resume()
        guard getppid() == parent,
              let data = try? FileHandle.standardInput.readToEnd(),
              let job = try? JSONDecoder().decode(Self.self, from: data),
              let quality = ExportQuality(rawValue: job.quality),
              let codec = VideoCodec(rawValue: job.codec) else { exit(EXIT_FAILURE) }
        Task.detached(priority: job.background ? .utility : .userInitiated) {
            defer { withExtendedLifetime(monitor) {} }
            do {
                _ = try await RecordingProjectExporter(project: job.project).export(
                    format: .mp4, quality: quality, codec: codec, destination: job.destination,
                    progress: { Event.progress($0).send() },
                    status: { Event.status($0.stage.rawValue, $0.fractionCompleted).send() },
                    worker: job
                )
                Event.complete.send()
                exit(EXIT_SUCCESS)
            } catch {
                Event.failure(error as? ExportError ?? .exportSessionFailed(error.localizedDescription)).send()
                exit(EXIT_FAILURE)
            }
        }
        dispatchMain()
    }

    private static func executable(_ pid: pid_t) -> String? {
        var path = [CChar](repeating: 0, count: 4096)
        guard proc_pidpath(pid, &path, UInt32(path.count)) > 0 else { return nil }
        return String(decoding: path.prefix { $0 != 0 }.map(UInt8.init(bitPattern:)), as: UTF8.self)
    }

    func run(child: ChildProcessExit, launch: Launch, progress: @escaping @Sendable (Double) -> Void,
             status: @escaping @Sendable (ExportStatus) -> Void) async throws {
        let process = child.process
        let input = Pipe(), output = Pipe()
        process.executableURL = Bundle.main.executableURL
        process.arguments = [Self.argument]
        process.qualityOfService = background ? .utility : .userInitiated
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        process.environment = [:]
        let data = try JSONEncoder().encode(self)
        try Task.checkCancellation()
        do {
            try launch.start(process, destination)
        } catch {
            if process.isRunning {
                child.stop()
                _ = await child.wait(timeout: launch.exitLimit)
                guard !process.isRunning else {
                    Self.log(error, process: process, fallback: false)
                    throw ExportError.frameExtractionFailed
                }
            }
            if Task.isCancelled || error is CancellationError || Self.isCancelledExport(error) {
                Self.log(CancellationError(), process: nil, fallback: false)
                throw CancellationError()
            }
            Self.log(error, process: nil, fallback: true)
            throw Unavailable()
        }

        let watchdog = Watchdog(limit: launch.idleLimit)
        let timeout = Task.detached { await watchdog.monitor(child) }
        var receivedEvent = false
        var complete = false
        var exportError: ExportError?
        var ioError: Error?
        await withTaskCancellationHandler {
            do {
                try Task.checkCancellation()
                // Drain stdout even on EPIPE. It may already contain a real failure.
                ioError = await Self.write(data, to: input.fileHandleForWriting)
                var loggedUnexpectedOutput = false
                let decoder = JSONDecoder()
                for try await line in output.fileHandleForReading.bytes.lines {
                    try Task.checkCancellation()
                    guard let event = try? decoder.decode(Event.self, from: Data(line.utf8)) else {
                        if !loggedUnexpectedOutput {
                            Self.logger.debug("Ignored unrecognized worker output")
                            loggedUnexpectedOutput = true
                        }
                        continue
                    }
                    receivedEvent = true
                    switch event {
                    case .progress(let fraction):
                        watchdog.advance(fraction)
                        progress(fraction)
                    case .status(let stage, let fraction):
                        if let stage = ExportStage(rawValue: stage) {
                            watchdog.advance(fraction, stage: stage)
                            status(ExportStatus(stage: stage, fractionCompleted: fraction))
                        }
                    case .failure(let error): exportError = error
                    case .complete: complete = true
                    }
                }
            } catch {
                ioError = error
                child.stop()
            }
        } onCancel: {
            child.stop()
        }

        timeout.cancel()
        // EOF starts a separate, short deadline. A complete message alone
        // cannot publish a file if the writer hangs or exits abnormally.
        let confirmed = await child.wait(timeout: launch.exitLimit)
        let failure: Error
        if Task.isCancelled {
            failure = CancellationError()
        } else if watchdog.expired || !confirmed {
            failure = WorkerTimeout()
        } else if let exportError {
            failure = exportError
        } else if let ioError {
            failure = ioError
        } else if complete, process.terminationReason == .exit, process.terminationStatus == 0 {
            return
        } else {
            failure = ExportError.frameExtractionFailed
        }
        let fallback = !receivedEvent && !(failure is WorkerTimeout) && !(failure is CancellationError)
        Self.log(failure, process: process, fallback: fallback)
        if fallback { throw Unavailable() }
        if failure is WorkerTimeout { throw ExportError.frameExtractionFailed }
        throw failure
    }

    /// Large projects can fill the pipe before the child starts reading.
    private static func write(_ data: Data, to writer: FileHandle) async -> Error? {
        _ = fcntl(writer.fileDescriptor, F_SETNOSIGPIPE, 1)
        let bytes = data.withUnsafeBytes { DispatchData(bytes: $0) }
        return await withCheckedContinuation { continuation in
            DispatchIO.write(toFileDescriptor: writer.fileDescriptor, data: bytes, runningHandlerOn: .global()) { _, code in
                try? writer.close()
                continuation.resume(returning: code == 0 ? nil : POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO))
            }
        }
    }

    private static func isCancelledExport(_ error: Error) -> Bool {
        if case ExportError.cancelled = error { return true }
        return false
    }

    private struct WorkerTimeout: Error {}

    private static func log(_ error: Error, process: Process?, fallback: Bool) {
        let reason: String
        if let process, process.isRunning {
            reason = "exit unconfirmed"
        } else if let process {
            let kind = process.terminationReason == .exit ? "exit" : "signal"
            reason = "\(kind)=\(process.terminationStatus)"
        } else {
            reason = "not launched"
        }
        let type: String
        if let export = error as? ExportError {
            type = switch export {
            case .cancelled: "cancelled"
            case .sourceFileNotFound: "sourceFileNotFound"
            case .exportSessionFailed: "exportSessionFailed"
            case .frameExtractionFailed: "frameExtractionFailed"
            case .gifCreationFailed: "gifCreationFailed"
            }
        } else {
            // Restrict diagnostics to type names and numeric codes. An error's
            // description, userInfo and even custom domains can contain paths.
            let nsError = error as NSError
            let underlying = nsError.userInfo[NSUnderlyingErrorKey] as? NSError
            if let underlying, underlying.domain == NSPOSIXErrorDomain {
                type = "POSIX(\(underlying.code))"
            } else if nsError.domain == NSPOSIXErrorDomain {
                type = "POSIX(\(nsError.code))"
            } else if nsError.domain == NSCocoaErrorDomain {
                type = "Cocoa(\(nsError.code))"
            } else {
                type = String(describing: Swift.type(of: error))
            }
        }
        logger.error("Worker failure: \(type, privacy: .public) \(reason, privacy: .public) fallback=\(fallback, privacy: .public)")
    }

    /// Only an advance in stage or fraction resets the idle deadline.
    /// SuspendingClock excludes time the Mac spends asleep.
    final class Watchdog: Sendable {
        private struct State {
            var deadline: SuspendingClock.Instant
            var fraction = -1.0
            var stage: ExportStage?
            var expired = false
        }

        private let state: Mutex<State>
        private let limit: Duration

        init(limit: Duration) {
            self.limit = limit
            state = Mutex(State(deadline: .now.advanced(by: limit)))
        }

        var expired: Bool { state.withLock { $0.expired } }
        var deadline: SuspendingClock.Instant { state.withLock { $0.deadline } }

        func advance(_ fraction: Double, stage: ExportStage? = nil, now: SuspendingClock.Instant = .now) {
            state.withLock { state in
                guard fraction > state.fraction || (stage != nil && stage != state.stage) else { return }
                if let stage { state.stage = stage }
                state.fraction = max(fraction, state.fraction)
                // Audio analysis and finishWriting have no intermediate progress.
                let extraTime = stage == .preparing || stage == .trimming || fraction >= 0.95
                state.deadline = now.advanced(by: extraTime ? limit * 3 : limit)
            }
        }

        func monitor(_ child: ChildProcessExit) async {
            while !Task.isCancelled {
                // A transition from preparation to encoding can shorten the deadline.
                let wake = min(deadline, SuspendingClock.now.advanced(by: limit))
                do { try await Task.sleep(until: wake, clock: .suspending) }
                catch { return }
                guard child.process.isRunning else { return }
                let stalled = state.withLock { state in
                    guard state.deadline <= .now else { return false }
                    state.expired = true
                    return true
                }
                if stalled {
                    // Also unblock a full stdin pipe or a worker ignoring SIGTERM.
                    child.stop()
                    return
                }
            }
        }
    }
}
