import Darwin
import Foundation
import Synchronization

public struct AgentEndpoint: Sendable {
    public let directory: URL
    public var path: String { directory.appendingPathComponent("mcp.sock").path }

    public init(bundleID: String, support: URL? = nil) throws {
        guard !bundleID.isEmpty, bundleID != ".", bundleID != "..", !bundleID.contains("/"),
              let root = support ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
        else { throw AgentFailure.unavailable }
        directory = root.appendingPathComponent(bundleID, isDirectory: true)
            .appendingPathComponent("agents", isDirectory: true)
        guard path.utf8.count < MemoryLayout.size(ofValue: sockaddr_un().sun_path) else {
            throw POSIXError(.ENAMETOOLONG)
        }
    }

    private func socketAddress(_ body: (UnsafePointer<sockaddr>, socklen_t) -> Int32) throws {
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: path.utf8) }
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { body($0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard result == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    }

    func connect() throws -> LineChannel {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw AgentFailure.disconnected }
        let channel = LineChannel(fd)
        try socketAddress { Darwin.connect(fd, $0, $1) }
        return channel
    }

    fileprivate func listen() throws -> (Int32, Int32) {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let lock = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        func systemError() -> POSIXError { POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        guard lock >= 0 else { throw systemError() }
        var fd: Int32 = -1
        do {
            var state = stat()
            guard fstat(lock, &state) == 0 else { throw systemError() }
            guard state.st_uid == geteuid() else { throw POSIXError(.EACCES) }
            guard fchmod(lock, 0o700) == 0, flock(lock, LOCK_EX | LOCK_NB) == 0 else { throw systemError() }
            fd = socket(AF_UNIX, SOCK_STREAM, 0)
            guard fd >= 0, fcntl(fd, F_SETFD, FD_CLOEXEC) == 0 else { throw systemError() }
            if lstat(path, &state) == 0 {
                guard state.st_mode & S_IFMT == S_IFSOCK, state.st_uid == geteuid() else {
                    throw POSIXError(.EEXIST)
                }
                guard unlink(path) == 0 else { throw systemError() }
            }
            try socketAddress { Darwin.bind(fd, $0, $1) }
            guard chmod(path, 0o600) == 0, fcntl(fd, F_SETFL, O_NONBLOCK) == 0, Darwin.listen(fd, 16) == 0 else {
                let error = systemError()
                unlink(path)
                throw error
            }
            return (fd, lock)
        } catch {
            if fd >= 0 { close(fd) }
            close(lock)
            throw error
        }
    }
}

/// One reader per stream. Shutdown wakes a blocked read without recycling its descriptor.
final class LineChannel: @unchecked Sendable {
    let fd: Int32
    private var buffer = Data()
    private let ownsDescriptor: Bool
    init(_ fd: Int32, ownsDescriptor: Bool = true) {
        self.fd = fd
        self.ownsDescriptor = ownsDescriptor
        if ownsDescriptor {
            var enabled: Int32 = 1
            _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
            _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &enabled, socklen_t(MemoryLayout.size(ofValue: enabled)))
        }
    }

    deinit { if ownsDescriptor { close(fd) } }
    func stop() { shutdown(fd, SHUT_RDWR) }
    var connected: Bool {
        var byte: UInt8 = 0
        let n = recv(fd, &byte, 1, MSG_PEEK | MSG_DONTWAIT)
        return n > 0 || (n == -1 && (errno == EAGAIN || errno == EINTR))
    }

    func next(limit: Int = 1_048_576) throws -> Data? {
        var bytes = [UInt8](repeating: 0, count: 16384)
        var scanned = 0
        while true {
            if let newline = buffer.dropFirst(scanned).firstIndex(of: 10) {
                let line = Data(buffer[..<newline])
                buffer.removeSubrange(...newline)
                guard line.count <= limit else { throw AgentFailure.invalidArguments }
                if line.isEmpty { scanned = 0; continue }
                return line
            }
            guard buffer.count <= limit else { throw AgentFailure.invalidArguments }
            scanned = buffer.count
            let count = Darwin.read(fd, &bytes, bytes.count)
            if count == -1 && errno == EINTR { continue }
            guard count >= 0 else { throw AgentFailure.disconnected }
            if count == 0 { return nil }
            buffer.append(contentsOf: bytes.prefix(count))
        }
    }

    func send(_ line: Data) throws {
        var message = line
        message.append(10)
        try message.withUnsafeBytes { bytes in
            var offset = 0
            while offset < bytes.count {
                let n = Darwin.write(fd, bytes.baseAddress!.advanced(by: offset), bytes.count - offset)
                if n == -1 && errno == EINTR { continue }
                guard n > 0 else { throw AgentFailure.disconnected }
                offset += n
            }
        }
    }
}

public final class AgentListener: @unchecked Sendable {
    private let endpoint: AgentEndpoint
    private let source: any DispatchSourceRead
    private let lock: Int32
    private let state = Mutex<[Int32: LineChannel]?>([:])

    init(endpoint: AgentEndpoint, serve: @escaping @Sendable (LineChannel) async -> Void) throws {
        self.endpoint = endpoint
        let listener: Int32
        (listener, lock) = try endpoint.listen()
        source = DispatchSource.makeReadSource(fileDescriptor: listener, queue: .global(qos: .utility))
        source.setCancelHandler { close(listener) }
        source.setEventHandler { [weak self] in
            while true {
                let fd = accept(listener, nil, nil)
                if fd == -1 && errno == EINTR { continue }
                guard fd >= 0 else { break }
                guard fcntl(fd, F_SETFL, 0) == 0 else { close(fd); continue }
                let stream = LineChannel(fd)
                guard let self else { break }
                let accepted = self.state.withLock { clients in
                    guard clients != nil else { return false }
                    clients?[fd] = stream
                    return true
                }
                guard accepted else { break }
                Task.detached { [weak self] in
                    await serve(stream)
                    self?.state.withLock { $0?[fd] = nil }
                }
            }
        }
        source.resume()
    }

    public func stop() {
        state.withLock { clients in
            guard let active = clients else { return }
            clients = nil
            source.cancel()
            active.values.forEach { $0.stop() }
            unlink(endpoint.path)
            close(lock)
        }
    }

    deinit { stop() }
}
