import Foundation
import OSLog
import SharedKit

enum Endpoint: String, Sendable {
    case saveTranscript, removeTranscript
    case devices, renameDevice, removeDevice, replaceDevice, reselectDevices
    case sendCode, verify, refresh, logout, status, checkout, portal, requestRefund, withdrawRefund, files, deleteFile
}

struct CloudHTTP: Sendable {
    struct RateLimit: Error {
        let retryAfter: TimeInterval?
        var seconds: TimeInterval { retryAfter ?? 60 }
    }
    static let requestTimeout: TimeInterval = 15
    typealias Reply = (data: Data, status: Int, retryAfter: TimeInterval?)
    typealias Send = @Sendable (URLRequest) async throws -> Reply
    let send: Send
    let offline: @Sendable () -> Bool
    let log: @Sendable (Endpoint, Int) -> Void

    // Bound by AccountSession for the duration of an authorized operation.
    @TaskLocal static var isCurrentAccount: (@Sendable () async -> Bool)?

    static func live() -> Self {
        let transport = CloudTransport()
        let logger = Logger(subsystem: "com.awesomemacapps.capso", category: "AccountKit")
        return Self(send: { try await transport.send($0) }, offline: {
            NetworkPolicy.process.isOffline || NetworkPolicy().isOffline
        }, log: { event, status in
            logger.debug("\(event.rawValue, privacy: .public) \(status, privacy: .public)")
        })
    }

    static func checkDevice(_ reply: Reply) throws {
        struct Reason: Decodable { let code: String }
        if reply.status == 401, (try? JSONDecoder().decode(Reason.self, from: reply.data))?.code == "device_removed" {
            throw CloudAccount.Issue.deviceRemoved
        }
    }

    private func read(_ request: URLRequest) async throws -> Reply {
        var first = request
        first.timeoutInterval = 6
        do {
            return try await send(first)
        } catch where CloudTransport.stalled(error) {
            try Task.checkCancellation()
            if let check = Self.isCurrentAccount, !(await check()) { throw CancellationError() }
            try Task.checkCancellation()
            guard !offline() else { throw CloudAccount.Issue.offlineMode }
            return try await send(request)
        }
    }

    func request(_ event: Endpoint, url: URL, body: [String: String]? = nil,
                 token: String? = nil, document: Data? = nil) async throws -> (Data, Int) {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData,
                                 timeoutInterval: Self.requestTimeout)
        request.httpMethod = switch event {
        case .saveTranscript: "PUT"
        case .renameDevice: "PATCH"
        case .status, .files, .devices: "GET"
        case .withdrawRefund, .deleteFile, .removeTranscript, .removeDevice: "DELETE"
        default: "POST"
        }
        if let payload = try document ?? body.map({ try JSONEncoder().encode($0) }) {
            request.httpBody = payload
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        if let token { request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization") }
        try Task.checkCancellation()
        guard !offline() else { throw CloudAccount.Issue.offlineMode }
        let silent = event == .verify || event == .refresh || event == .logout
        let result: Reply
        do {
            result = request.httpMethod == "GET" ? try await read(request) : try await send(request)
        } catch CloudAccount.Issue.offlineMode {
            throw CloudAccount.Issue.offlineMode
        } catch {
            try Task.checkCancellation()
            if error is CancellationError || (error as? URLError)?.code == .cancelled {
                throw CancellationError()
            }
            if !silent { log(event, 0) }
            if let error = error as? URLError,
               [.notConnectedToInternet, .networkConnectionLost, .dataNotAllowed].contains(error.code) {
                throw CloudAccount.Issue.noConnection
            }
            throw CloudAccount.Issue.unavailable
        }
        if !silent { log(event, result.status) }
        try Self.checkDevice(result)
        if result.status == 429 {
            let delay = result.retryAfter.flatMap { $0.isFinite && $0 > 0 ? min($0, 3600) : nil }
            if event == .saveTranscript || event == .removeTranscript || event == .verify ||
                event == .refresh || (event == .sendCode && delay != nil) {
                throw RateLimit(retryAfter: delay)
            }
        }
        return (result.data, result.status)
    }
}

final class NoRedirects: NSObject, URLSessionTaskDelegate {
    private let progress: (@Sendable (Int64) -> Void)?

    init(progress: (@Sendable (Int64) -> Void)? = nil) { self.progress = progress }

    func urlSession(_ session: URLSession, task: URLSessionTask, didSendBodyData bytesSent: Int64,
                    totalBytesSent: Int64, totalBytesExpectedToSend: Int64) {
        progress?(totalBytesSent)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

/// Share connections until a stall. A late failure from an old session must
/// never evict its replacement or interrupt a concurrent transfer.
actor CloudTransport {
    private final class Connection: Sendable {
        let session: URLSession
        init(_ configuration: URLSessionConfiguration) {
            session = URLSession(configuration: configuration, delegate: NoRedirects(), delegateQueue: nil)
        }

        deinit { session.finishTasksAndInvalidate() }
    }

    private var current: Connection?
    private let configuration: URLSessionConfiguration

    init(files: Bool = false, protocols: [AnyClass]? = nil) {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.urlCredentialStorage = nil
        config.timeoutIntervalForRequest = files ? 60 : CloudHTTP.requestTimeout
        if !files { config.timeoutIntervalForResource = CloudHTTP.requestTimeout }
        if let protocols { config.protocolClasses = protocols }
        configuration = config
    }

    static func stalled(_ error: Error) -> Bool {
        guard let code = (error as? URLError)?.code else { return false }
        return code == .timedOut || code == .networkConnectionLost
    }

    func usingSession<T: Sendable>(_ operation: @Sendable (URLSession) async throws -> T) async throws -> T {
        try Task.checkCancellation()
        let connection = current ?? Connection(configuration)
        current = connection
        do {
            return try await operation(connection.session)
        } catch {
            if current === connection, Self.stalled(error) { current = nil }
            throw error
        }
    }

    func send(_ request: URLRequest) async throws -> CloudHTTP.Reply {
        let (data, response) = try await usingSession { session in
            guard request.timeoutInterval < CloudHTTP.requestTimeout else { return try await session.data(for: request) }
            // URLRequest limits inactivity. Bound the entire first read even if bytes trickle in.
            return try await withThrowingTaskGroup(of: (Data, URLResponse).self) { group in
                group.addTask { try await session.data(for: request) }
                group.addTask {
                    try await Task.sleep(for: .seconds(request.timeoutInterval))
                    throw URLError(.timedOut)
                }
                defer { group.cancelAll() }
                guard let result = try await group.next() else { throw CancellationError() }
                return result
            }
        }
        guard let response = response as? HTTPURLResponse else { throw CloudAccount.Issue.unavailable }
        return (data, response.statusCode, response.value(forHTTPHeaderField: "Retry-After").flatMap(TimeInterval.init))
    }
}
