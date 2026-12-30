import Foundation
import Testing
@testable import AccountKit

struct SessionTests {
    @Test(arguments: [1, 4_000_000_000])
    func remoteClockDoesNotChangeLifetime(absoluteExpiry: Int) async throws {
        let f = Fixture()
        let session = f.session()
        let login = f.login(lifetime: 120).replacingOccurrences(
            of: #""expires_in":120"#, with: #""expires_in":120,"expires_at":\#(absoluteExpiry)"#
        )
        f.enqueue("/auth/v1/verify", 200, login)
        _ = try await session.verify(email: "person@example.invalid", code: "123456")
        f.advance(59)
        f.enqueue("/status", 200, Fixture.noAccess)
        _ = try await session.status()
        f.advance(1)
        f.enqueue("/auth/v1/token", 200, f.login("two"))
        f.enqueue("/status", 200, Fixture.active)
        _ = try await session.status()
        #expect(f.paths == ["/auth/v1/verify", "/status", "/auth/v1/token", "/status"])
    }

    @Test func refreshAtSixtySecondsAndPersistBeforeUse() async throws {
        let f = Fixture()
        let session = f.session()
        f.enqueue("/auth/v1/verify", 200, f.login(lifetime: 120))
        _ = try await session.verify(email: "person@example.invalid", code: "123456")
        f.advance(59)
        f.enqueue("/status", 200, Fixture.noAccess)
        _ = try await session.status()
        #expect(f.paths == ["/auth/v1/verify", "/status"])
        f.advance(1)
        f.enqueue("/auth/v1/token", 200, f.login("two"))
        f.enqueue("/status", 200, Fixture.active)
        _ = try await session.status()
        #expect(f.requests[2].url?.absoluteString == "https://worker.invalid/auth/v1/token")
        #expect(f.requests[2].value(forHTTPHeaderField: "apikey") == nil)
        #expect(f.requests[2].value(forHTTPHeaderField: "Authorization") == nil)
        let body = try #require(f.requests[2].httpBody)
        #expect(try JSONDecoder().decode([String: String].self, from: body) == ["refresh_token": "long-one"])
        #expect(f.store.item?.refreshToken == "long-two")
        #expect(f.requests.last?.value(forHTTPHeaderField: "Authorization") == "Bearer short-two")
    }

    @Test func tenRequestsShareOneRotation() async throws {
        let f = Fixture()
        try f.seed()
        let session = f.session { request in
            if request.url?.path == "/status" {
                #expect(f.store.item?.refreshToken == "long-new")
                #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer short-new")
            } else {
                for _ in 0..<10 { await Task.yield() }
            }
            return try await f.send(request)
        }
        f.enqueue("/auth/v1/token", 200, f.login("new"))
        for _ in 0..<10 { f.enqueue("/status", 200, Fixture.active) }
        try await withThrowingTaskGroup(of: Void.self) { group in
            for _ in 0..<10 {
                group.addTask { _ = try await session.status() }
            }
            try await group.waitForAll()
        }
        #expect(f.paths.filter { $0 == "/auth/v1/token" }.count == 1)
        #expect(f.store.reads == 1)
        #expect(f.store.writes == 2)
    }

    @Test(arguments: [200, 401])
    func retryUnauthorizedOnlyOnce(second: Int) async throws {
        let f = Fixture()
        let session = f.session()
        try f.seed()
        f.enqueue("/auth/v1/token", 200, f.login())
        f.enqueue("/status", 401)
        f.enqueue("/auth/v1/token", 200, f.login("two"))
        f.enqueue("/status", second, Fixture.active)
        do {
            _ = try await session.status()
            #expect(second == 200)
        } catch CloudAccount.Issue.unavailable {
            #expect(second == 401)
        }
        #expect(f.paths == ["/auth/v1/token", "/status", "/auth/v1/token", "/status"])
        #expect(f.store.item?.refreshToken == "long-two")
    }

    @Test @MainActor func confirmedExpiryClearsSession() async throws {
        let f = Fixture()
        try f.seed()
        f.enqueue("/auth/v1/token", 401, #"{"code":"session_expired"}"#)
        let account = f.account()
        await account.refreshStatus()
        #expect(account.state == .signedOut)
        #expect(account.issue == .sessionExpired)
        #expect(account.email == nil)
        #expect(f.store.item == nil)
        #expect(f.store.deletes == 1)
    }

    @Test @MainActor func savedSessionSurvivesRateLimitAndRotatesOnTheSameAccount() async throws {
        let f = Fixture()
        let saved = #"{"accountID":"\#(f.uid.uuidString)","email":"person@example.invalid","refreshToken":"long-original"}"#
        try f.store.save(JSONDecoder().decode(Credentials.self, from: Data(saved.utf8)))
        let account = f.account()
        f.enqueue("/auth/v1/token", 429, retryAfter: 120)
        await account.refreshStatus()
        #expect(account.state == .signedIn)
        #expect(account.email == "person@example.invalid")
        #expect(f.store.item?.refreshToken == "long-original")
        f.advance(119)
        await account.refreshStatus()
        #expect(f.paths == ["/auth/v1/token"])
        #expect(f.logs.isEmpty)
        f.advance(1)
        f.enqueue("/auth/v1/token", 200, f.login("rotated"))
        f.enqueue("/status", 200, Fixture.active)
        await account.refreshStatus()
        #expect(f.paths == ["/auth/v1/token", "/auth/v1/token", "/status"])
        #expect(f.requests.allSatisfy { $0.url?.host == "worker.invalid" })
        #expect(f.store.item?.refreshToken == "long-rotated")
        #expect(f.store.deletes == 0)
        #expect(account.issue == nil)
    }

    @Test(arguments: [0, 302, 400, 401, 429, 503])
    @MainActor func transientFailureKeepsCredentials(status: Int) async throws {
        let f = Fixture()
        try f.seed()
        let failure = status == 401 ? #"{"code":"unavailable"}"# : #"{"code":"session_expired"}"#
        f.enqueue("/auth/v1/token", status, failure)
        let account = f.account()
        await account.refreshStatus()
        #expect(account.issue == (status == 0 ? .noConnection : .unavailable))
        #expect(f.store.item?.refreshToken == "long-original")
        #expect(f.logs.isEmpty)
        f.advance(60)
        f.enqueue("/auth/v1/token", 200, f.login())
        f.enqueue("/status", 200, Fixture.active)
        await account.refreshStatus()
        #expect(account.issue == nil)
        #expect(f.store.item?.refreshToken == "long-one")
    }

    @Test func failedSecureWriteCannotReleaseTheNewToken() async throws {
        let f = Fixture()
        try f.seed()
        f.store.failWrites()
        f.enqueue("/auth/v1/token", 200, f.login())
        do {
            _ = try await f.session().status()
            Issue.record("Expected a storage error")
        } catch CloudAccount.Issue.storage {}
        #expect(f.paths == ["/auth/v1/token"])
        #expect(f.store.item == nil)
    }

    @Test(.timeLimit(.minutes(1))) func lateUnauthorizedResponseDoesNotRotateTwice() async throws {
        let f = Fixture()
        try f.seed()
        let (arrived, arrival) = AsyncStream<Void>.makeStream()
        let (resume, release) = AsyncStream<Void>.makeStream()
        let session = f.session { request in
            if request.url?.path == "/checkout",
               request.value(forHTTPHeaderField: "Authorization") == "Bearer short-one" {
                arrival.finish()
                for await _ in resume {}
                return (Data(), 401, nil)
            }
            return try await f.send(request)
        }
        f.enqueue("/auth/v1/token", 200, f.login())
        f.enqueue("/status", 401)
        f.enqueue("/auth/v1/token", 200, f.login("two"))
        f.enqueue("/status", 200, Fixture.active)
        f.enqueue("/checkout", 200, Fixture.checkout)
        let slow = Task { try await session.checkout(.annual) }
        for await _ in arrived {}
        defer { release.finish() }
        _ = try await session.status()
        release.finish()
        _ = try await slow.value
        #expect(f.paths == ["/auth/v1/token", "/status", "/auth/v1/token", "/status", "/checkout"])
        #expect(f.store.item?.refreshToken == "long-two")
    }

    @Test func checkoutRetriesWithTheSamePlanAndFreshAuthorization() async throws {
        let f = Fixture()
        try f.seed()
        f.enqueue("/auth/v1/token", 200, f.login())
        f.enqueue("/checkout", 401)
        f.enqueue("/auth/v1/token", 200, f.login("two"))
        f.enqueue("/checkout", 200, Fixture.checkout)
        _ = try await f.session().checkout(.monthly)
        let requests = f.requests.filter { $0.url?.path == "/checkout" }
        try #require(requests.count == 2)
        #expect(requests[0].httpBody == requests[1].httpBody)
        #expect(requests[1].value(forHTTPHeaderField: "Authorization") == "Bearer short-two")
    }
}
