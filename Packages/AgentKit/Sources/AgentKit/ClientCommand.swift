import Darwin
import Foundation

struct ClientOutput: Sendable {
    let status: Int32
    let text: String
}

enum ClientCommand {
    typealias Run = @Sendable (URL, [String], Duration) async throws -> ClientOutput

    static func locate(_ name: String) -> URL? {
        let files = FileManager.default
        let home = files.homeDirectoryForCurrentUser
        var directories = [".local/bin", ".claude/local", ".npm-global/bin", ".volta/bin", ".bun/bin"]
            .map { home.appendingPathComponent($0) }
        directories += ["/opt/homebrew/bin", "/usr/local/bin"].map { URL(fileURLWithPath: $0) }
        let node = home.appendingPathComponent(".nvm/versions/node")
        if let versions = try? files.contentsOfDirectory(atPath: node.path) {
            directories += versions.sorted { $0.localizedStandardCompare($1) == .orderedDescending }
                .map { node.appendingPathComponent($0).appendingPathComponent("bin") }
        }
        directories += (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":")
            .filter { $0.hasPrefix("/") }.map { URL(fileURLWithPath: String($0)) }
        return directories.lazy.map { $0.appendingPathComponent(name) }.first {
            files.isExecutableFile(atPath: $0.path) && (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == false
        }
    }

    static func run(_ url: URL, arguments: [String], timeout: Duration) async throws -> ClientOutput {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                continuation.resume(with: Result { try execute(url, arguments, timeout) })
            }
        }
    }

    // A client may leave a child holding a pipe open. Never wait for EOF past the deadline.
    private static func execute(_ url: URL, _ arguments: [String], _ timeout: Duration) throws -> ClientOutput {
        let process = Process()
        process.executableURL = url
        process.arguments = arguments
        process.currentDirectoryURL = FileManager.default.temporaryDirectory
        var environment = ProcessInfo.processInfo.environment
        environment["PATH"] = [url.deletingLastPathComponent().path, "/opt/homebrew/bin", "/usr/local/bin",
                               environment["PATH"] ?? "/usr/bin:/bin"].joined(separator: ":")
        environment["NO_COLOR"] = "1"
        process.environment = environment
        process.standardInput = FileHandle.nullDevice
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        let fd = pipe.fileHandleForReading.fileDescriptor
        guard fcntl(fd, F_SETFL, O_NONBLOCK) == 0 else { throw ConnectionError.failed }
        let deadline = ContinuousClock.now + timeout
        try process.run()
        var output = Data()
        var buffer = [UInt8](repeating: 0, count: 8192)
        while ContinuousClock.now < deadline {
            let count = read(fd, &buffer, buffer.count)
            if count > 0 {
                guard output.count + count <= 131072 else { break }
                output.append(contentsOf: buffer.prefix(count))
            } else if count < 0 && errno == EINTR {
                continue
            } else if count < 0 && errno != EAGAIN {
                break
            } else if !process.isRunning {
                // Drain bytes written between the last read and process exit.
                let remaining = read(fd, &buffer, buffer.count)
                if remaining > 0 {
                    output.append(contentsOf: buffer.prefix(remaining))
                    continue
                }
                return ClientOutput(status: process.terminationStatus, text: String(decoding: output, as: UTF8.self))
            } else {
                usleep(20_000)
            }
        }
        if process.isRunning { kill(process.processIdentifier, SIGKILL) }
        throw ConnectionError.failed
    }
}
