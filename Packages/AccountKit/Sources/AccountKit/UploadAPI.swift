import Foundation
import Network
import Synchronization

public enum UploadError: Error, Equatable, Sendable {
    case quotaExceeded, fileTooLarge, accessRequired, notSignedIn, tooManyUploads, dailyUploadLimit
    case maintenance, rateLimited(retryAfter: TimeInterval?), offlineMode, invalidFile
    case sourceUnavailable, sourceChanged, diskFull, localStorage
    case busy, unavailable, invalidResponse, completionPending, expired
}

public struct UploadHistory: Codable, Sendable, Equatable {
    public let id: UUID
    public let version: String?
    public init(id: UUID, version: String? = nil) {
        self.id = id
        self.version = version
    }
}

public struct UploadResult: Sendable, Equatable {
    public enum Kind: String, Sendable {
        case originalRecording, editedRecording, recording
        case originalScreenshot, editedScreenshot, screenshot, gif
    }
    public let kind: Kind
    public let bytes: Int64
    public let id: UUID
    public let link: URL
    public let history: UploadHistory?
    public let cancellationRequested: Bool
}

/// Cancellation and the handoff of the first completion request have one ordering.
final class UploadBoundary: Sendable {
    private struct State {
        var submitted = false
        var cancelled = false
    }
    private let state = Mutex(State())
    var cancelled: Bool { state.withLock { $0.cancelled } }
    var submitted: Bool { state.withLock { $0.submitted } }

    func cancel(_ task: Task<URL, Error>) {
        let stop = state.withLock {
            $0.cancelled = true
            return !$0.submitted
        }
        if stop { task.cancel() }
    }

    func submit() throws {
        try state.withLock {
            if $0.cancelled && !$0.submitted { throw CancellationError() }
            $0.submitted = true
        }
    }
}

struct UploadAPI: Sendable {
    static let confirmationInterval: TimeInterval = 10
    static let lifetime: TimeInterval = 24 * 60 * 60
    let session: AccountSession
    let owner: AccountSession.UploadOwner
    let client: CloudClient
    let boundary: UploadBoundary
    let now: @Sendable () -> Date
    let sleep: @Sendable (TimeInterval) async throws -> Void

    var waiting: @Sendable (Bool) async -> Void = { _ in }
    let waitForNetwork: @Sendable () async throws -> Bool

    /// True only when the monitor observed an unavailable path before recovery.
    static func reconnect() async throws -> Bool {
        // Subscribe only after a loss. A path can already be back by the time
        // the transport reports the interrupted request.
        let monitor = NWPathMonitor()
        defer { monitor.cancel() }
        var waited = false
        for await path in monitor {
            try Task.checkCancellation()
            if path.status == .satisfied { return waited }
            waited = true
        }
        throw CancellationError()
    }

    func pause() async throws -> Bool {
        await waiting(true)
        do {
            async let waited = waitForNetwork()
            try await sleep(2)
            let observed = try await waited
            await waiting(false)
            return observed
        } catch {
            await waiting(false)
            throw error
        }
    }

    struct Request: Encodable {
        let id: UUID
        var type: String?
        var bytes: Int64?
        var numbers: [Int]?
        var parts: [Tag]?
    }
    struct Tag: Encodable { let number: Int; let etag: String }
    struct Part: Decodable {
        let number: Int
        let bytes: Int64
        let etag: String?
        let url: URL?
    }
    struct Reply: Decodable {
        let id: UUID
        let state: String?
        let link: URL?
        let partSize: Int64?
        let partCount: Int?
        let urls: [Part]?
        let parts: [Part]?
        let bytes: Int64?

        func shareLink() throws -> URL {
            guard let link, link.scheme == "https", link.host != nil,
                  link.user == nil, link.password == nil else { throw UploadError.invalidResponse }
            return link
        }
    }
    enum Operation: String { case start, urls, parts, complete, cancel }
    enum Failure: Error { case retryCompletion, refreshAddress, disconnected, retry }

    func check() async throws {
        try Task.checkCancellation()
        guard !client.http.offline() else { throw UploadError.offlineMode }
        guard try await session.uploadOwner() == owner else { throw UploadError.notSignedIn }
    }

    func request(_ op: Operation, _ body: Request, created: Date,
                 beforeCompletion: (@Sendable () throws -> Void)? = nil) async throws -> Reply {
        var retries = 0
        // Only recovery replays a completion without a new handoff.
        let minimumDelay = op == .complete && beforeCompletion == nil ? Self.confirmationInterval : 0
        let deadline = created.addingTimeInterval(Self.lifetime)
        while now() < deadline {
            try await check()
            do {
                return try await send(op, body, beforeCompletion: beforeCompletion)
            } catch Failure.disconnected where op != .cancel && !boundary.submitted {
                _ = try await pause()
            } catch Failure.disconnected where op == .complete && retries < 5,
                    Failure.retry where op != .cancel && retries < 5 {
                try await sleep(max(minimumDelay, Double(1 << retries)))
                retries += 1
            } catch UploadError.busy where op == .complete && retries < 7 {
                // A lost response can leave a two-minute completion lease.
                try await sleep(max(minimumDelay, Double(1 << retries)))
                retries += 1
            } catch Failure.retry, Failure.disconnected {
                throw UploadError.unavailable
            }
        }
        throw UploadError.expired
    }

    private func send(_ op: Operation, _ body: Request,
                      beforeCompletion: (@Sendable () throws -> Void)?) async throws -> Reply {
        let http = client.http
        let result: CloudHTTP.Reply
        do {
            result = try await session.forUpload(owner) { token in
                var request = URLRequest(url: client.config.server.appending(path: "uploads/" + op.rawValue),
                                         cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
                request.httpMethod = "POST"
                request.httpBody = try JSONEncoder().encode(body)
                request.setValue("application/json", forHTTPHeaderField: "Content-Type")
                request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
                try Task.checkCancellation()
                guard !http.offline() else { throw UploadError.offlineMode }
                if op == .complete && !boundary.submitted {
                    try beforeCompletion?()
                    try boundary.submit()
                }
                let reply = try await http.send(request)
                try CloudHTTP.checkDevice(reply)
                if reply.status == 401 { throw Unauthorized() }
                return reply
            }
        } catch CloudAccount.Issue.sessionExpired { throw UploadError.notSignedIn }
        catch CloudAccount.Issue.offlineMode { throw UploadError.offlineMode }
        catch CloudAccount.Issue.noConnection { throw Failure.disconnected }
        catch let error as URLError { throw Self.network(error) }

        if result.status != 200 {
            struct Problem: Decodable { let code: String?; let maintenance: Bool? }
            let issue = try? JSONDecoder().decode(Problem.self, from: result.data)
            if issue?.maintenance == true { throw UploadError.maintenance }
            switch issue?.code {
            case "quota_exceeded": throw UploadError.quotaExceeded
            case "file_too_large": throw UploadError.fileTooLarge
            case "access_required": throw UploadError.accessRequired
            case "too_many_uploads": throw UploadError.tooManyUploads
            case "daily_limit": throw UploadError.dailyUploadLimit
            case "invalid_file": throw UploadError.invalidFile
            case "busy": throw UploadError.busy
            case "not_found", "expired", "cancelled", "restart_required": throw UploadError.expired
            case "already_complete", "retry_completion": throw Failure.retryCompletion
            default:
                if result.status == 429 { throw UploadError.rateLimited(retryAfter: result.retryAfter) }
                if result.status >= 500 || result.status == 408 { throw Failure.retry }
                throw UploadError.invalidResponse
            }
        }
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        guard let reply = try? decoder.decode(Reply.self, from: result.data), reply.id == body.id else {
            throw UploadError.invalidResponse
        }
        return reply
    }

    static func network(_ error: URLError) -> Failure {
        switch error.code {
        case .notConnectedToInternet, .networkConnectionLost, .dataNotAllowed: .disconnected
        default: .retry
        }
    }
}
