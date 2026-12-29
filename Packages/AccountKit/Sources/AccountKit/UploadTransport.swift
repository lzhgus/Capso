import Foundation
import Synchronization

/// Keep retries and callbacks from parallel tasks from counting the same bytes twice.
final class UploadBytes: Sendable {
    private struct State {
        var counts: [Int: Int64] = [:]
        var sent: Int64 = 0
        var last: ContinuousClock.Instant?
    }
    private let state = Mutex(State())
    private let total: Int64
    private let callback: @Sendable (Int64, Int64) -> Void

    init(total: Int64, callback: @escaping @Sendable (Int64, Int64) -> Void) {
        self.total = total
        self.callback = callback
    }

    func sent(for part: Int) -> Int64 {
        state.withLock { $0.counts[part] ?? 0 }
    }

    func report(_ part: Int, sent: Int64, now: ContinuousClock.Instant = .now) {
        state.withLock { value in
            let previous = value.counts[part, default: 0]
            guard sent > previous, sent - previous <= total - value.sent else { return }
            value.sent += sent - previous
            value.counts[part] = sent
            // At most nine intermediate updates per second, plus the final byte.
            if let last = value.last, value.sent < total, now - last < .milliseconds(112) { return }
            value.last = now
            callback(value.sent, total)
        }
    }
}

struct UploadTransport: Sendable {
    typealias Progress = @Sendable (Int64) -> Void
    typealias Put = @Sendable (URLRequest, URL, @escaping Progress) async throws -> (status: Int, tag: String?)
    let put: Put

    static func live() -> Self {
        let transport = CloudTransport(files: true)
        return Self { request, file, progress in
            let (_, response) = try await transport.usingSession { session in
                try await session.upload(for: request, fromFile: file, delegate: NoRedirects(progress: progress))
            }
            guard let http = response as? HTTPURLResponse else { throw UploadError.invalidResponse }
            if http.statusCode == 429 {
                let delay = http.value(forHTTPHeaderField: "Retry-After").flatMap(TimeInterval.init)
                throw UploadError.rateLimited(retryAfter: delay)
            }
            return (http.statusCode, http.value(forHTTPHeaderField: "ETag"))
        }
    }

    func send(_ part: UploadAPI.Part, file: URL, progress: UploadBytes) async throws -> String {
        guard let url = part.url, url.scheme == "https", url.user == nil, url.password == nil,
              url.port == nil, url.fragment == nil, let host = url.host,
              host.hasSuffix(".r2.cloudflarestorage.com") else { throw UploadError.invalidResponse }
        // Never derive a storage request from an authenticated API request.
        var request = URLRequest(url: url)
        request.httpMethod = "PUT"
        request.setValue(String(part.bytes), forHTTPHeaderField: "Content-Length")
        let result: (status: Int, tag: String?)
        do {
            result = try await put(request, file) { sent in
                if sent <= part.bytes { progress.report(part.number, sent: sent) }
            }
        } catch let error as URLError { throw UploadAPI.network(error) }
        switch result.status {
        case 403: throw UploadAPI.Failure.refreshAddress
        case 404: throw UploadError.expired
        case 300...399: throw UploadError.invalidResponse
        case 200..<300:
            guard let raw = result.tag else { throw UploadAPI.Failure.retry }
            let tag = raw.hasPrefix("\"") && raw.hasSuffix("\"") ? String(raw.dropFirst().dropLast()) : raw
            guard !tag.isEmpty, tag.utf8.count <= 1024, tag.rangeOfCharacter(from: .controlCharacters) == nil else {
                throw UploadError.invalidResponse
            }
            progress.report(part.number, sent: part.bytes)
            return tag
        default: throw UploadAPI.Failure.retry
        }
    }
}

/// Limit temporary slices across simultaneous transfers, including while retrying a part.
actor UploadSlots {
    static let shared = UploadSlots()
    static let width = 3
    private var available = width
    private var waiters: [(UUID, CheckedContinuation<Void, Error>)] = []

    func withSlot<T: Sendable>(_ work: @Sendable () async throws -> T) async throws -> T {
        if available > 0 {
            available -= 1
        } else {
            let id = UUID()
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { waiters.append((id, $0)) }
            } onCancel: {
                Task { await self.remove(id) }
            }
        }
        defer {
            if waiters.isEmpty { available += 1 }
            else { waiters.removeFirst().1.resume() }
        }
        try Task.checkCancellation()
        return try await work()
    }

    private func remove(_ id: UUID) {
        if let index = waiters.firstIndex(where: { $0.0 == id }) {
            waiters.remove(at: index).1.resume(throwing: CancellationError())
        }
    }
}
