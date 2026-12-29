import Foundation
import Security
import Testing
@testable import AccountKit

@MainActor
struct DeviceTests {
    private let challenge = UUID().uuidString.lowercased()
    private let a = UUID(), b = UUID(), c = UUID(), d = UUID()
    private let revision = UUID()
    private let email = "person@example.invalid"

    private func list(_ ids: [UUID], challenge: String? = nil, login: String? = nil) -> String {
        let rows = ids.enumerated().map { index, id in
            """
            {"id":"\(id)","version":"\(revision)","current":\(index == 0 && challenge == nil),
             "added_at":"2026-12-01T00:00:00Z","last_used":"2027-01-0\(8-index)T12:00:00.123456+00:00","name":"Mac mini"}
            """
        }.joined(separator: ",")
        var prefix = login.map { String($0.dropLast()) + "," } ?? "{"
        if let challenge { prefix += "\"challenge\":\"\(challenge)\",\"code\":\"device_limit_reached\"," }
        return prefix + "\"device_limit\":4,\"devices\":[\(rows)]}"
    }

    private func choose(_ fixture: Fixture) async -> CloudAccount {
        let account = fixture.account()
        fixture.enqueue("/otp", 202)
        fixture.enqueue("/auth/v1/verify", 409, list([a,b,c,d], challenge: challenge, login: fixture.login()))
        await account.sendCode(to: email)
        await account.verify(code: "123456")
        return account
    }

    @Test func installationOnlyOnExplicitAbsence() throws {
        let id = UUID()
        var adds = 0
        func add(_ value: UUID) -> OSStatus { adds += 1; return errSecSuccess }
        for bad in ["", "unreadable"] {
            #expect(throws: CloudAccount.Issue.storage) { try Installation.identifier(read: { bad }, insert: add) }
        }
        #expect(throws: CloudAccount.Issue.storage) {
            try Installation.identifier(read: { throw CloudAccount.Issue.storage }, insert: add)
        }
        #expect(try Installation.identifier(read: { id.uuidString }, insert: add) == id)
        #expect(adds == 0)
        #expect(throws: CloudAccount.Issue.storage) {
            try Installation.identifier(read: { nil }, insert: { _ in errSecInteractionNotAllowed })
        }
        var reads = 0
        let winner = try Installation.identifier(read: {
            reads += 1
            return reads == 1 ? nil : id.uuidString
        }, insert: { _ in errSecDuplicateItem })
        #expect(winner == id)
        #expect(Installation.family("MacBookPro16,1") == "MacBook Pro")
        #expect(Installation.family("Unknown Computer") == "Mac")
    }

    @Test func keychainFailureBeforeCodeOrVerification() async {
        let f = Fixture()
        let account = f.account()
        f.store.installationFailure.withLock { $0 = true }
        await account.sendCode(to: email)
        #expect(account.issue == .storage && f.paths.isEmpty)
        f.store.installationFailure.withLock { $0 = false }
        f.enqueue("/otp", 202)
        await account.sendCode(to: email)
        f.store.installationFailure.withLock { $0 = true }
        await account.verify(code: "123456")
        #expect(account.issue == .storage && f.paths == ["/otp"])
    }

    @Test func failedSessionSaveReleasesSlot() async {
        let f = Fixture()
        let account = f.account()
        f.store.failWrites()
        f.enqueue("/otp", 202)
        f.enqueue("/auth/v1/verify", 200, f.login())
        f.enqueue("/auth/v1/logout", 204)
        await account.sendCode(to: email)
        await account.verify(code: "123456")
        #expect(f.paths == ["/otp", "/auth/v1/verify", "/auth/v1/logout"])
        #expect(account.issue == .storage && account.accountID == nil)
    }

    @Test func fullListReselectsWithoutNewCodeOrAutomaticReplacement() async throws {
        let f = Fixture()
        let account = await choose(f)
        let original = try #require(account.selection)
        #expect(original.suggested?.id == d)
        #expect(account.accountID == nil && f.store.item == nil)
        f.advance(901)
        let next = UUID().uuidString.lowercased()
        f.enqueue("/devices/replace", 409)
        f.enqueue("/devices/reselect", 200, list([a,b,c,d], challenge: next))
        await account.replaceDevice(original.suggested, in: original)
        #expect(account.issue == .selectionChanged && f.store.item == nil)
        #expect(f.paths == ["/otp","/auth/v1/verify","/devices/replace","/devices/reselect"])
        let choice = try #require(account.selection)
        #expect(choice.challenge == next)
        await account.replaceDevice(original.suggested, in: original)
        #expect(f.requests.count == 4)
        f.advance(2700)
        f.enqueue("/auth/v1/token", 200, f.login("new"))
        f.enqueue("/devices/replace", 200, "{}")
        f.enqueue("/status", 200, #"{"auto_renew":false,"device_limit":4}"#)
        f.enqueue("/devices", 200, list([a,b,c,d]))
        await account.replaceDevice(choice.suggested, in: choice)
        #expect(account.devices?.deviceLimit == 4 && account.accountID == f.uid && account.selection == nil)
        #expect(f.store.item?.refreshToken == "long-new")
        for (index, value) in [(2,challenge), (5,next)] {
            let body = try #require(f.requests[index].httpBody)
            let payload = try JSONDecoder().decode([String:String].self, from: body)
            #expect(payload == ["challenge":value, "id":d.uuidString, "version":revision.uuidString])
        }
        #expect(!f.logs.contains(next) && !f.logs.contains(email))
    }

    @Test func freedSlotRequiresExplicitContinue() async throws {
        let f = Fixture()
        let account = await choose(f)
        let first = try #require(account.selection)
        f.enqueue("/devices/replace", 409)
        f.enqueue("/devices/reselect", 200, list([a,b], challenge: UUID().uuidString))
        await account.replaceDevice(first.suggested, in: first)
        let changed = try #require(account.selection)
        #expect(!changed.full && changed.suggested == nil && f.store.item == nil)
        f.enqueue("/devices/replace", 200, "{}")
        f.enqueue("/status", 200, Fixture.active)
        await account.replaceDevice(nil, in: changed)
        #expect(account.accountID == f.uid)
    }

    @Test func abandonThenSwitchAccountsOnSameInstallation() async throws {
        let f = Fixture()
        let account = await choose(f)
        f.enqueue("/auth/v1/logout", 204)
        await account.signOut()
        #expect(account.selection == nil && f.store.writes == 0)
        #expect(f.requests.last?.value(forHTTPHeaderField: "Authorization") == "Bearer short-one")
        let other = UUID()
        f.enqueue("/otp", 202)
        f.enqueue("/auth/v1/verify", 200, f.login("other", id: other))
        f.enqueue("/status", 200, Fixture.active)
        await account.sendCode(to: "other@example.invalid")
        await account.verify(code: "654321")
        #expect(account.accountID == other && account.devices == nil)
        let ids = try sentInstallations(f)
        try #require(ids.count == 2)
        #expect(ids[0] != ids[1])
        #expect(!ids.contains(f.store.installation))
    }

    private func sentInstallations(_ f: Fixture) throws -> [UUID] {
        try f.requests.filter { $0.url?.path == "/auth/v1/verify" }.map { request in
            let body = try #require(request.httpBody)
            let payload = try JSONDecoder().decode([String: String].self, from: body)
            return try #require(payload["installation_id"].flatMap(UUID.init(uuidString:)))
        }
    }

    @Test func sameMacReusesOnlyTheNormalizedAccountIdentifier() async throws {
        let f = Fixture()
        for address in [email, "  PERSON@Example.INVALID  "] {
            let account = f.account()
            f.enqueue("/otp", 202)
            f.enqueue("/auth/v1/verify", 200, f.login())
            f.enqueue("/status", 200, Fixture.active)
            f.enqueue("/auth/v1/logout", 204)
            await account.sendCode(to: address)
            await account.verify(code: "123456")
            #expect(account.accountID == f.uid)
            await account.signOut()
        }
        let ids = try sentInstallations(f)
        try #require(ids.count == 2)
        #expect(ids[0] == ids[1])
        #expect(ids[0] != f.store.installation)
        #expect(ids[0] != Installation.scopedID(seed: UUID(), email: email))
        #expect(!f.logs.contains(f.store.installation.uuidString))
    }

    @Test func lostReplacementReplyRetriesTheSamePendingSession() async throws {
        let f = Fixture()
        let account = await choose(f)
        let choice = try #require(account.selection)
        f.enqueue("/devices/replace", 503)
        await account.replaceDevice(choice.suggested, in: choice)
        #expect(account.selection == choice && account.issue == .unavailable && f.store.item == nil)
        f.enqueue("/devices/replace", 200, list([a,b,c,d]))
        f.enqueue("/status", 200, Fixture.active)
        await account.replaceDevice(choice.suggested, in: choice)
        #expect(account.accountID == f.uid && account.issue == nil && account.selection == nil)
        #expect(f.paths == ["/otp","/auth/v1/verify","/devices/replace","/devices/replace","/status"])
        for request in f.requests where request.url?.path == "/devices/replace" {
            #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer short-one")
            let body = try #require(request.httpBody)
            let payload = try JSONDecoder().decode([String: String].self, from: body)
            #expect(payload["challenge"] == choice.challenge && payload["installation_id"] == nil)
        }
    }

    @Test func uploadStatusReturnsBeforeASlowDeviceListFails() async throws {
        let f = Fixture()
        try f.seed()
        f.enqueue("/auth/v1/token", 200, f.login())
        f.enqueue("/status", 200, #"{"available_until":"2030-01-01T00:00:00Z","auto_renew":true,"device_limit":4}"#)
        f.enqueue("/devices", 503)
        let (pending, release) = AsyncStream<Void>.makeStream()
        let http = f.http { request in
            if request.url?.path == "/devices" {
                for await _ in pending {}
            }
            return try await f.send(request)
        }
        let account = CloudAccount(configuration: f.config, http: http, store: f.store)
        var returned = false
        let refresh = Task {
            await account.refreshStatus(waitForDevices: false)
            returned = true
        }
        let deadline = ContinuousClock.now + .seconds(3)
        while (!returned || !account.isLoadingDevices), ContinuousClock.now < deadline { await Task.yield() }
        #expect(returned && account.isLoadingDevices)
        #expect(account.uploadAvailability == .active && account.status?.autoRenew == true)
        release.finish()
        await refresh.value
        let finished = ContinuousClock.now + .seconds(3)
        while account.isLoadingDevices, ContinuousClock.now < finished { await Task.yield() }
        #expect(account.deviceListFailed && account.issue == nil)
        #expect(account.uploadAvailability == .active)
        #expect(f.paths == ["/auth/v1/token", "/status", "/devices"])
    }

    @Test func revisitingAfterDisconnectionKeepsTheLastListUntilRemoval() async throws {
        let f = Fixture()
        try f.seed()
        let active = #"{"available_until":"2030-01-01T00:00:00Z","auto_renew":true,"device_limit":4}"#
        f.enqueue("/auth/v1/token", 200, f.login())
        f.enqueue("/status", 200, active)
        f.enqueue("/devices", 200, list([a,b,c,d]))
        let account = f.account()
        await account.refreshStatus()
        let original = try #require(account.devices)
        #expect(original.full)

        f.enqueue("/status", 0)
        await account.refreshStatus()
        #expect(account.issue == .noConnection && account.status?.autoRenew == true)
        #expect(account.devices == original)
        f.enqueue("/status", 200, active)
        f.enqueue("/devices", 0)
        await account.refreshStatus()
        #expect(account.deviceListFailed && account.devices == original)
        #expect(account.uploadAvailability == .active)
        f.enqueue("/status", 200, active)
        f.enqueue("/devices", 200, list([a,b]))
        await account.refreshStatus()
        #expect(!account.deviceListFailed && account.devices?.devices.count == 2)

        f.enqueue("/status", 401, #"{"code":"device_removed"}"#)
        await account.refreshStatus()
        #expect(account.issue == .deviceRemoved && account.state == .signedOut)
        #expect(account.devices == nil && account.status == nil && f.store.item == nil)
        #expect(f.paths == ["/auth/v1/token", "/status", "/devices", "/status",
                            "/status", "/devices", "/status", "/devices", "/status"])
    }

    @Test func deviceListFailureIsLocalAndRetryOnlyLoadsDevices() async throws {
        let f = Fixture()
        try f.seed()
        f.enqueue("/auth/v1/token", 200, f.login())
        f.enqueue("/status", 200, """
        {"available_until":"2030-01-01T00:00:00Z","auto_renew":true,"device_limit":4,
         "storage":{"used_bytes":7,"reserved_bytes":0,"quota_bytes":99,"max_file_bytes":20}}
        """)
        f.enqueue("/devices", 503)
        let account = f.account()
        await account.refreshStatus()
        let original = try #require(account.status)
        #expect(original.storage?.usedBytes == 7 && original.autoRenew)
        #expect(account.issue == nil && account.state == .signedIn && account.uploadAvailability == .active)
        #expect(account.deviceListFailed && account.devices == nil && !account.isLoadingDevices)
        for status in [200, 409] {
            f.enqueue("/devices", status, "{}")
            await account.refreshDevices()
            #expect(account.deviceListFailed && account.issue == nil && account.status == original)
        }
        f.enqueue("/devices", 200, list([a,b]))
        await account.refreshDevices()
        #expect(!account.deviceListFailed && account.devices?.devices.count == 2)
        #expect(account.issue == nil && account.status == original)
        #expect(f.paths == ["/auth/v1/token","/status","/devices","/devices","/devices","/devices"])
        f.enqueue("/devices", 503)
        await account.refreshDevices()
        #expect(account.deviceListFailed && account.devices == nil)
        f.enqueue("/devices", 401, #"{"code":"device_removed"}"#)
        await account.refreshDevices()
        #expect(!account.deviceListFailed && account.issue == .deviceRemoved)
        #expect(account.status == nil && account.accountID == nil)
    }

    @Test func renameAndRemoveAreVersioned() async throws {
        let f = Fixture()
        try f.seed()
        f.enqueue("/auth/v1/token", 200, f.login())
        f.enqueue("/status", 200, #"{"auto_renew":false,"device_limit":4}"#)
        f.enqueue("/devices", 200, list([a,b]))
        let account = f.account()
        await account.refreshStatus()
        let device = try #require(account.devices?.devices.last)
        let path = "/devices/" + b.uuidString
        f.enqueue(path, 200, list([a,b]))
        await account.renameDevice(device, to: " Test\nMac ")
        #expect(f.requests.last?.httpMethod == "PATCH")
        let body = try #require(f.requests.last?.httpBody)
        #expect(try JSONDecoder().decode([String:String].self, from: body) == ["name":"TestMac","version":revision.uuidString])
        f.enqueue(path, 200, list([a]))
        await account.removeDevice(device)
        #expect(f.requests.last?.httpMethod == "DELETE")
        #expect(f.requests.last?.url?.query == "version=" + revision.uuidString)
        #expect(account.devices?.devices.count == 1)
    }

    @Test func removedDuringRefreshButUnavailableKeepsSession() async throws {
        let f = Fixture()
        try f.seed()
        let account = f.account()
        f.enqueue("/auth/v1/token", 503)
        await account.refreshStatus()
        #expect(f.store.item != nil && account.issue == .unavailable)
        f.enqueue("/auth/v1/token", 401, #"{"code":"device_removed"}"#)
        await account.refreshStatus()
        #expect(f.store.item == nil && account.issue == .deviceRemoved && account.accountID == nil)
        await account.refreshStatus()
        #expect(account.issue == .deviceRemoved)
    }

    @Test func removalStopsActiveUpload() async throws {
        let server = try UploadTestServer(size: 4)
        let f = server.f
        let http = f.http { request in
            if request.url?.path == "/status" { return try await f.send(request) }
            return try await server.send(request)
        }
        let account = CloudAccount(configuration: f.config, http: http, store: f.store,
                                   uploadRoot: server.root, transport: UploadTransport(put: server.put))
        f.enqueue("/auth/v1/verify", 200, f.login())
        _ = try await account.session.verify(email: email, code: "123456")
        server.log.withLock { $0.pause = "put" }
        let upload = Task { try await server.run(account.uploads) }
        try await server.wait { @Sendable in $0.started }
        f.enqueue("/status", 401, #"{"code":"device_removed"}"#)
        await account.refreshStatus()
        let result = await upload.result
        if case .success = result { Issue.record("Removed device finished uploading") }
        #expect(server.snapshot.networkCancelled && server.snapshot.completed.isEmpty)
        #expect(account.issue == .deviceRemoved && f.store.item == nil)
    }

    @Test func abandoningExpiredSelectionRevokesPendingSessionWithoutSavingIt() async {
        let f = Fixture()
        let account = await choose(f)
        f.advance(3601)
        f.enqueue("/auth/v1/token", 200, f.login("pending"))
        f.enqueue("/auth/v1/logout", 204)
        await account.signOut()
        #expect(f.requests.last?.value(forHTTPHeaderField: "Authorization") == "Bearer short-pending")
        #expect(f.store.writes == 0 && account.accountID == nil && account.selection == nil)
    }

    @Test func removedDeviceReportsSignInOnTheUploadThatDetectedIt() async throws {
        let server = try UploadTestServer(size: 4)
        let f = server.f
        let account = CloudAccount(configuration: f.config, http: f.http(send: server.send), store: f.store,
                                   uploadRoot: server.root, transport: UploadTransport(put: server.put))
        f.enqueue("/auth/v1/verify", 200, f.login())
        _ = try await account.session.verify(email: email, code: "123456")
        server.log.withLock { $0.reject = (401, "device_removed", nil) }
        await #expect(throws: UploadError.notSignedIn) { try await server.run(account.uploads) }
        #expect(account.issue == .deviceRemoved && f.store.item == nil)
        await #expect(throws: UploadError.notSignedIn) { try await account.restoreUploadSession() }
        #expect(server.snapshot.calls == ["start"] && server.snapshot.puts.isEmpty)
    }

    @Test func uploadEndpointRemovalDoesNotRotateOrRetry() async throws {
        let server = try UploadTestServer(size: 4)
        let session = try await server.makeSession()
        server.log.withLock { $0.reject = (401, "device_removed", nil) }
        let uploader = server.uploader(session: session)
        do {
            _ = try await server.run(uploader)
            Issue.record("Revoked device started an upload")
        } catch UploadError.notSignedIn {}
        #expect(server.snapshot.calls == ["start"])
        #expect(server.f.store.item == nil && server.snapshot.puts.isEmpty)
        #expect(!server.f.paths.contains("/auth/v1/token"))
    }

    @Test func cleanupIsIndependentOfLinkExpiry() async throws {
        let f = Fixture()
        let client = CloudClient(config: f.config, http: f.http())
        for value in ["null", "\"2027-02-01T02:00:00Z\""] {
            f.enqueue("/status", 200, """
            {"auto_renew":false,"storage":{"used_bytes":7,"reserved_bytes":0,"quota_bytes":99,
            "max_file_bytes":20,"device_limit":4,"links_until":"2027-01-17T00:00:00Z","delete_after":\(value)}}
            """)
            let status = try await client.status(token: "test")
            #expect(status.deviceLimit == 4)
            let storage = try #require(status.storage)
            #expect(storage.linksUntil != nil)
            #expect((storage.deleteAfter == nil) == (value == "null"))
            if let date = storage.deleteAfter { #expect(date == (try? Date("2027-02-01T02:00:00Z", strategy: .iso8601))) }
        }
    }
}
