import Foundation
import Testing
@testable import AccountKit

struct CloudHTTPTests {
    private let url = URL(string: "https://worker.invalid/read")!

    @Test(arguments: [Endpoint.files, .status, .devices], [URLError.Code.timedOut, .networkConnectionLost])
    func readsRetryOnceWithSameAuthorization(event: Endpoint, error: URLError.Code) async throws {
        let f = Fixture()
        let http = f.http { request in
            let count = f.trace.withLock { $0.requests.append(request); return $0.requests.count }
            if count == 1 { throw URLError(error) }
            return (Data("ok".utf8), 200, nil)
        }
        let (data, status) = try await http.request(event, url: url, token: "example")
        #expect(status == 200 && data == Data("ok".utf8))
        #expect(f.requests.map(\.timeoutInterval) == [6, 15])
        #expect(f.requests.allSatisfy {
            $0.httpMethod == "GET" && $0.url == url && $0.cachePolicy == .reloadIgnoringLocalCacheData
                && $0.value(forHTTPHeaderField: "Authorization") == "Bearer example"
        })
    }

    @Test(arguments: [URLError.Code.timedOut, .networkConnectionLost, .cancelled, .notConnectedToInternet,
                      .dataNotAllowed, .secureConnectionFailed])
    func onlyStallsGetASecondAttempt(error: URLError.Code) async {
        let f = Fixture()
        let http = f.http { request in
            f.trace.withLock { $0.requests.append(request) }
            throw URLError(error)
        }
        await #expect(throws: (any Error).self) { try await http.request(.files, url: url) }
        let retry = error == .timedOut || error == .networkConnectionLost
        #expect(f.requests.map(\.timeoutInterval) == (retry ? [6, 15] : [6]))
    }

    @Test(arguments: [200, 302, 408, 429, 503])
    func invalidPayloadOrHTTPErrorDoesNotRetry(status: Int) async {
        let f = Fixture()
        f.enqueue("/status", status, "invalid")
        let client = CloudClient(config: f.config, http: f.http())
        await #expect(throws: (any Error).self) { try await client.status(token: "test") }
        #expect(f.paths == ["/status"])
    }

    @Test(arguments: [Endpoint.checkout, .refresh, .deleteFile, .renameDevice], [URLError.Code.timedOut, .networkConnectionLost])
    func writesRetireTheConnectionWithoutReplaying(event: Endpoint, error: URLError.Code) async throws {
        let f = Fixture()
        let transport = CloudTransport()
        let original = try await transport.usingSession { $0 }
        let http = f.http { request in
            try await transport.usingSession { session in
                f.trace.withLock { $0.requests.append(request) }
                if request.httpMethod != "GET" {
                    #expect(session === original)
                    throw URLError(error)
                }
                #expect(session !== original)
                return (Data(), 200, nil)
            }
        }
        await #expect(throws: (any Error).self) { try await http.request(event, url: url) }
        _ = try await http.request(.status, url: url)
        #expect(f.requests.map(\.timeoutInterval) == [15, 6])
    }

    @Test(arguments: [false, true])
    func offlineOrCancelledWhileWaiting(cancel: Bool) async throws {
        let f = Fixture()
        let http = f.http { request in
            f.trace.withLock { $0.requests.append(request) }
            if cancel { withUnsafeCurrentTask { $0?.cancel() } }
            else { f.offline = true }
            throw URLError(.timedOut)
        }
        let read = Task { try await http.request(.devices, url: url) }
        do {
            _ = try await read.value
            Issue.record("Stale read succeeded")
        } catch is CancellationError { #expect(cancel) }
        catch CloudAccount.Issue.offlineMode { #expect(!cancel) }
        #expect(f.paths == ["/read"])
    }

    @Test(.timeLimit(.minutes(1)), arguments: [false, true])
    func signOutOrReplacementPreventsRetry(replace: Bool) async throws {
        let f = Fixture()
        let (arrived, arrival) = AsyncStream<Void>.makeStream()
        let (resume, release) = AsyncStream<Void>.makeStream()
        let session = f.session { request in
            if request.url?.path == "/status" {
                f.trace.withLock { $0.requests.append(request) }
                arrival.finish()
                for await _ in resume {}
                throw URLError(.networkConnectionLost)
            }
            return try await f.send(request)
        }
        f.enqueue("/auth/v1/verify", 200, f.login())
        _ = try await session.verify(email: "first@example.invalid", code: "123456")
        let read = Task { try await session.status() }
        defer { release.finish() }
        for await _ in arrived {}
        f.enqueue("/auth/v1/logout", 204)
        try await session.signOut()
        if replace {
            f.enqueue("/auth/v1/verify", 200, f.login("replacement", id: UUID()))
            _ = try await session.verify(email: "next@example.invalid", code: "123456")
        }
        release.finish()
        await #expect(throws: CancellationError.self) { try await read.value }
        #expect(f.paths.filter { $0 == "/status" }.count == 1)
    }

    @Test(.timeLimit(.minutes(1)))
    func stalledReadMovesToFreshSessionWhileAnotherRequestFinishes() async throws {
        let transport = CloudTransport(protocols: [Stub.self])
        let original = try await transport.usingSession { $0 }
        let http = Fixture().http { try await transport.send($0) }
        let slow = Task { try await http.request(.portal, url: url.appending(path: "slow")) }
        for await pending in Stub.pending {
            defer { pending() }
            let start = ContinuousClock.now
            _ = try await http.request(.files, url: url)
            #expect(start.duration(to: .now) >= .seconds(5))
            let replacement = try await transport.usingSession { $0 }
            #expect(original !== replacement)
            #expect(replacement.configuration.urlCache == nil)
            #expect(replacement.configuration.urlCredentialStorage == nil)
            #expect(replacement.configuration.httpCookieStorage == nil)
            #expect(replacement.delegate is NoRedirects)
            break
        }
        #expect(try await slow.value.1 == 200)
    }

    @Test(arguments: [false, true])
    func lateErrorDoesNotInvalidateReplacement(files: Bool) async throws {
        let transport = CloudTransport(files: files)
        let original = try await transport.usingSession { $0 }
        await #expect(throws: URLError.self) {
            try await transport.usingSession { old in
                #expect(old === original)
                do { try await transport.usingSession { _ in throw URLError(.timedOut) } }
                catch URLError.timedOut {}
                let replacement = try await transport.usingSession { $0 }
                #expect(replacement !== original)
                replacement.sessionDescription = "replacement"
                throw URLError(.networkConnectionLost)
            }
        }
        let active = try await transport.usingSession { $0 }
        #expect(active.sessionDescription == "replacement")
    }

    private final class Stub: URLProtocol, @unchecked Sendable {
        static let (pending, yieldPending) = AsyncStream<@Sendable () -> Void>.makeStream()

        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
        override func startLoading() {
            if request.url?.lastPathComponent == "slow" {
                Self.yieldPending.yield { self.finish() }
                Self.yieldPending.finish()
            } else if request.timeoutInterval == 15 {
                finish()
            }
            // Leave the first read unanswered so its real deadline has to fire.
        }
        func finish() {
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocolDidFinishLoading(self)
        }
        override func stopLoading() {}
    }
}
