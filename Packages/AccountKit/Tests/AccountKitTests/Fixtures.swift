import Foundation
import os
@testable import AccountKit

final class MemoryStore: CredentialStore {
    let installation = UUID()
    let installationFailure = OSAllocatedUnfairLock(initialState: false)
    func installationID() throws -> UUID {
        if installationFailure.withLock({ $0 }) { throw CocoaError(.fileReadNoPermission) }
        return installation
    }
    private struct Storage {
        var item: Credentials?
        var reads = 0
        var writes = 0
        var deletes = 0
        var rejectWrites = false
    }
    private let data = OSAllocatedUnfairLock(initialState: Storage())

    var item: Credentials? { data.withLock { $0.item } }
    var reads: Int { data.withLock { $0.reads } }
    var writes: Int { data.withLock { $0.writes } }
    var deletes: Int { data.withLock { $0.deletes } }

    func load() -> Credentials? {
        data.withLock { $0.reads += 1; return $0.item }
    }

    func save(_ credentials: Credentials) throws {
        try data.withLock {
            if $0.rejectWrites { throw CocoaError(.fileWriteUnknown) }
            $0.writes += 1
            $0.item = credentials
        }
    }

    func failWrites() { data.withLock { $0.rejectWrites = true } }
    func delete() { data.withLock { $0.deletes += 1; $0.item = nil } }
}

final class Fixture: Sendable {
    static let values = [
        "CapsoCloudURL": "https://worker.invalid",
    ]
    static let noAccess = #"{"available_until":null,"auto_renew":false}"#
    static let active = #"{"available_until":"2030-01-01T00:00:00.123456+00:00","auto_renew":true}"#
    static let extended = #"{"available_until":"2031-01-01T00:00:00Z","auto_renew":false}"#
    static let checkout = #"{"url":"https://checkout.invalid/private"}"#
    let uid = UUID()
    let store = MemoryStore()
    let config = CloudConfiguration(values: values)!

    struct Reply: Sendable {
        let path: String
        let status: Int
        let body: String
        let retryAfter: TimeInterval?
    }

    struct Trace: Sendable {
        var requests: [URLRequest] = []
        var replies: [Reply] = []
        var logs: [String] = []
        var sleeps: [TimeInterval] = []
        var date = Date(timeIntervalSince1970: 1_800_000_000)
        var offline = false
    }

    let trace = OSAllocatedUnfairLock(initialState: Trace())
    var requests: [URLRequest] { trace.withLock { $0.requests } }
    var paths: [String] { requests.map { $0.url!.path } }
    var sleeps: [TimeInterval] { trace.withLock { $0.sleeps } }
    var logs: String { trace.withLock { $0.logs.joined(separator: " ") } }
    var offline: Bool {
        get { trace.withLock { $0.offline } }
        set { trace.withLock { $0.offline = newValue } }
    }

    func now() -> Date { trace.withLock { $0.date } }
    func advance(_ seconds: TimeInterval) { trace.withLock { $0.date.addTimeInterval(seconds) } }

    func sleep(_ seconds: TimeInterval) async throws {
        try Task.checkCancellation()
        trace.withLock {
            $0.sleeps.append(seconds)
            $0.date.addTimeInterval(seconds)
        }
        await Task.yield()
    }

    func enqueue(_ path: String, _ status: Int = 200, _ body: String = "", retryAfter: TimeInterval? = nil) {
        trace.withLock { $0.replies.append(Reply(path: path, status: status, body: body, retryAfter: retryAfter)) }
    }

    func login(_ suffix: String = "one", lifetime: Int = 3600, id: UUID? = nil) -> String {
        """
        {"access_token":"short-\(suffix)","refresh_token":"long-\(suffix)","expires_in":\(lifetime),
         "user":{"id":"\((id ?? uid).uuidString)","email":"person@example.invalid"}}
        """
    }

    func seed() throws {
        try store.save(Credentials(accountID: uid, email: "person@example.invalid", refreshToken: "long-original"))
    }

    func send(_ request: URLRequest) async throws -> CloudHTTP.Reply {
        let reply = trace.withLock { state -> Reply? in
            state.requests.append(request)
            guard let first = state.replies.first, first.path == request.url?.path else {
                return nil
            }
            return state.replies.removeFirst()
        }
        guard let reply else { throw URLError(.badServerResponse) }
        if reply.status == 0 { throw URLError(.notConnectedToInternet) }
        return (Data(reply.body.utf8), reply.status, reply.retryAfter)
    }

    func http(send: CloudHTTP.Send? = nil) -> CloudHTTP {
        CloudHTTP(send: send ?? { [self] request in try await self.send(request) },
                  offline: { [self] in offline }, log: { [self] event, status in
            trace.withLock { $0.logs.append("\(event.rawValue) \(status)") }
        })
    }

    @MainActor
    func account(sleep: (@Sendable (TimeInterval) async throws -> Void)? = nil) -> CloudAccount {
        CloudAccount(configuration: config, http: http(), store: store, now: { self.now() },
                     sleep: sleep ?? { try await self.sleep($0) })
    }

    func session(send: CloudHTTP.Send? = nil) -> AccountSession {
        let transport = http(send: send)
        return AccountSession(auth: AuthClient(config: config, http: transport),
                              cloud: CloudClient(config: config, http: transport),
                              store: store, now: { self.now() })
    }
}
