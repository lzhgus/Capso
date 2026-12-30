import Foundation
import os
import Testing
@testable import AccountKit

/// The simulated service only retains metadata. Each part is read back from
/// the file passed to the transport, never from the original request body.
final class UploadTestServer: Sendable {
    struct Log {
        var calls: [String] = []
        var ids: [UUID] = []
        var puts: [Int] = []
        var urls: [[Int]] = []
        var tags: [Int: String] = [:]
        var completed: [Int] = []
        var links: [URL] = []
        var putErrors: [Int] = []
        var reject: (Int, String, TimeInterval?)?
        var timeouts = 0
        var lostConnection = false
        var failCancel = false
        var cancelled: [UUID] = []
        var unauthorized = false
        var disconnect = false
        var offlineRecoveries = 0
        var networkCancelled = false
        var inflight = 0
        var peak = 0
        var pause: String?
        var started = false
        var ready = false
        var singleFile: URL?
        var progress: [Int64] = []
        var bytes: Int64 = 0
    }

    let log = OSAllocatedUnfairLock(initialState: Log())
    let f = Fixture()
    let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    let size: Int64
    let batch: Int
    let partSize: Int64
    var file: URL { dir.appending(path: "sensitive-original.mov") }
    var root: URL { dir.appending(path: "uploads") }
    var records: UploadFiles { UploadFiles(root: root.appending(path: f.uid.uuidString)) }
    var snapshot: Log { log.withLock { $0 } }

    init(size: Int64 = 35, partSize: Int64 = 8, batch: Int = 3) throws {
        self.size = size
        self.partSize = partSize
        self.batch = batch
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        if size > 1_000_000 {
            try Data().write(to: file)
            let handle = try FileHandle(forWritingTo: file)
            try handle.truncate(atOffset: UInt64(size))
            try handle.close()
        } else {
            try Data((0..<size).map { UInt8(truncatingIfNeeded: $0) }).write(to: file)
        }
    }

    deinit { try? FileManager.default.removeItem(at: dir) }

    func makeSession() async throws -> AccountSession {
        let session = f.session(send: send)
        f.enqueue("/auth/v1/verify", 200, f.login())
        _ = try await session.verify(email: "user@example.invalid", code: "000000")
        return session
    }

    func uploader(session: AccountSession, write: @escaping UploadSource.Write = { try $0.write(contentsOf: $1) },
                  transport: UploadTransport? = nil) -> CloudUploader {
        CloudUploader(session: session, client: CloudClient(config: f.config, http: f.http(send: send)),
                      root: root, transport: transport ?? UploadTransport(put: put),
                      waitForNetwork: {
                          let offline = self.snapshot.pause == "offline"
                          try await self.pause("offline")
                          return self.log.withLock {
                              guard $0.offlineRecoveries > 0 else { return offline }
                              $0.offlineRecoveries -= 1
                              return true
                          }
                      }, writeChunk: write,
                      now: f.now, sleep: f.sleep)
    }

    func run(_ uploader: CloudUploader, file: URL? = nil) async throws -> UploadResult {
        try await uploader.upload(file: file ?? self.file, type: "video/quicktime") { [self] sent, total in
            #expect(total == size)
            log.withLock { $0.progress.append(sent) }
        } linkReady: { [self] url in
            log.withLock { $0.links.append(url) }
        }
    }

    func wait(_ condition: (Log) -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        while !condition(snapshot), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        try #require(condition(snapshot))
    }

    private func pause(_ stage: String) async throws {
        guard snapshot.pause == stage else { return }
        log.withLock { $0.started = true }
        do {
            try await wait { $0.pause != stage }
        } catch {
            if Task.isCancelled { log.withLock { $0.networkCancelled = true } }
            throw error
        }
    }

    func send(_ request: URLRequest) async throws -> CloudHTTP.Reply {
        let url = try #require(request.url)
        if url.path.hasPrefix("/auth/") {
            if url.lastPathComponent == "token" { try await pause("rotation") }
            return try await f.send(request)
        }
        #expect(url.host == "worker.invalid" && request.httpMethod == "POST")
        #expect(request.value(forHTTPHeaderField: "Authorization")?.hasPrefix("Bearer short-") == true)
        let data = try #require(request.httpBody)
        #expect(!String(decoding: data, as: UTF8.self).contains("sensitive-original"))
        let body = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        let id = try #require(UUID(uuidString: body["id"] as? String ?? ""))
        let op = url.lastPathComponent
        log.withLock { $0.calls.append(op); $0.ids.append(id) }
        if snapshot.unauthorized {
            log.withLock { $0.unauthorized = false }
            return (Data(), 401, nil)
        }
        if snapshot.disconnect {
            log.withLock { $0.disconnect = false }
            throw URLError(.notConnectedToInternet)
        }
        if let (status, code, delay) = snapshot.reject {
            let object: [String: Any] = code == "maintenance" ? ["maintenance": true] : ["code": code]
            return (try JSONSerialization.data(withJSONObject: object), status, delay)
        }
        try await pause(op)
        var result: [String: Any] = ["id": id.uuidString.lowercased()]
        let count = Int((size - 1) / partSize + 1)
        let link = "https://share.invalid/s/example"
        func length(_ n: Int) -> Int64 { min(partSize, size - Int64(n - 1) * partSize) }
        switch op {
        case "start", "urls":
            let numbers: [Int]
            if op == "start" {
                #expect(body["bytes"] as? Int64 == size)
                #expect(body["type"] as? String == "video/quicktime")
                numbers = Array(1...min(batch, count))
            } else {
                numbers = try #require(body["numbers"] as? [Int])
                #expect(numbers.count <= batch)
                log.withLock { $0.urls.append(numbers) }
            }
            result["state"] = "uploading"
            result["link"] = link
            result["part_size"] = partSize
            result["part_count"] = count
            result["urls"] = numbers.map { n -> [String: Any] in
                ["number": n, "bytes": length(n),
                 "url": "https://example.r2.cloudflarestorage.com/\(n)?signed=private"]
            }
        case "parts":
            result["parts"] = snapshot.tags.map { n, tag -> [String: Any] in
                ["number": n, "bytes": length(n), "etag": tag]
            }
        case "complete":
            let parts = try #require(body["parts"] as? [[String: Any]])
            #expect(parts.compactMap { $0["number"] as? Int } == Array(1...count))
            #expect(parts.compactMap { $0["etag"] as? String } == (1...count).map { "opaque-\($0)" })
            let lost = log.withLock {
                $0.ready = true
                $0.completed.append(count)
                if $0.timeouts == 0 { return false }
                $0.timeouts -= 1
                return true
            }
            if lost { throw URLError(snapshot.lostConnection ? .networkConnectionLost : .timedOut) }
            result["state"] = "ready"
            result["link"] = link
            result["bytes"] = size
        case "cancel":
            log.withLock { $0.cancelled.append(id) }
            if snapshot.failCancel { throw URLError(.networkConnectionLost) }
            result["state"] = "cancelled"
        default: throw URLError(.unsupportedURL)
        }
        return (try JSONSerialization.data(withJSONObject: result), 200, nil)
    }

    func put(_ request: URLRequest, _ part: URL, _ progress: @escaping UploadTransport.Progress) async throws -> (Int, String?) {
        let n = try #require(Int(request.url?.lastPathComponent ?? ""))
        #expect(request.httpMethod == "PUT" && request.httpBody == nil)
        #expect(request.value(forHTTPHeaderField: "Authorization") == nil)
        #expect(request.value(forHTTPHeaderField: "Cookie") == nil)
        let response = log.withLock {
            $0.puts.append(n)
            $0.inflight += 1
            $0.peak = max($0.peak, $0.inflight)
            if size <= partSize { $0.singleFile = part }
            return $0.putErrors.isEmpty ? 200 : $0.putErrors.removeFirst()
        }
        defer { log.withLock { $0.inflight -= 1 } }
        try await pause("put")
        if response == 0 { throw URLError(.networkConnectionLost) }
        if response != 200 { return (response, nil) }
        let length = try #require(Int64(request.value(forHTTPHeaderField: "Content-Length") ?? ""))
        let handle = try FileHandle(forReadingFrom: part)
        defer { try? handle.close() }
        var sent: Int64 = 0
        while let chunk = try handle.read(upToCount: 256 * 1024), !chunk.isEmpty {
            if size < 1_000_000 {
                let start = Int64(n - 1) * partSize
                #expect(chunk == Data((start..<start + length).map { UInt8(truncatingIfNeeded: $0) }))
            }
            sent += Int64(chunk.count)
            progress(sent)
        }
        #expect(sent == length)
        let tag = "opaque-\(n)"
        let received = sent
        log.withLock { $0.bytes += received; $0.tags[n] = tag }
        return (200, "\"\(tag)\"")
    }
}
