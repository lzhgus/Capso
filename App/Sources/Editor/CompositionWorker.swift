import EditorKit
import EffectsKit
import ExportKit
import Foundation
import SharedKit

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

    private static let argument = "--compose-recording"
    private enum Event: Codable {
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
        guard parent > 1, let path = executable(parent), path == executable(getpid()),
              let data = try? FileHandle.standardInput.readToEnd(),
              let job = try? JSONDecoder().decode(Self.self, from: data),
              let quality = ExportQuality(rawValue: job.quality),
              let codec = VideoCodec(rawValue: job.codec) else { exit(EXIT_FAILURE) }
        let monitor = DispatchSource.makeProcessSource(identifier: parent, eventMask: .exit, queue: .global())
        monitor.setEventHandler { exit(EXIT_FAILURE) }
        monitor.resume()
        guard getppid() == parent else { exit(EXIT_FAILURE) }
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

    func run(progress: @escaping @Sendable (Double) -> Void,
             status: @escaping @Sendable (ExportStatus) -> Void) async throws {
        let process = Process()
        let input = Pipe(), output = Pipe()
        process.executableURL = Bundle.main.executableURL
        process.arguments = [Self.argument]
        process.qualityOfService = background ? .utility : .userInitiated
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        // Only the private pipes carry project data. Do not inherit launch
        // arguments or injection settings from the application host.
        process.environment = [:]
        let data = try JSONEncoder().encode(self)
        try Task.checkCancellation()
        try process.run()
        try await withTaskCancellationHandler {
            defer {
                if process.isRunning { process.terminate() }
                process.waitUntilExit()
            }
            try Task.checkCancellation()
            let writer = input.fileHandleForWriting
            _ = fcntl(writer.fileDescriptor, F_SETNOSIGPIPE, 1)
            try writer.write(contentsOf: data)
            try writer.close()
            var complete = false
            for try await line in output.fileHandleForReading.bytes.lines {
                try Task.checkCancellation()
                switch try JSONDecoder().decode(Event.self, from: Data(line.utf8)) {
                case .progress(let fraction): progress(fraction)
                case .status(let stage, let fraction):
                    if let stage = ExportStage(rawValue: stage) {
                        status(ExportStatus(stage: stage, fractionCompleted: fraction))
                    }
                case .failure(let error): throw error
                case .complete: complete = true
                }
            }
            process.waitUntilExit()
            try Task.checkCancellation()
            guard complete, process.terminationStatus == 0 else { throw ExportError.frameExtractionFailed }
        } onCancel: {
            if process.isRunning { process.terminate() }
        }
    }
}
