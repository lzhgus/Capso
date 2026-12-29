import Foundation
import Testing
@testable import AccountKit

@MainActor
struct AccountTests {
    @Test(arguments: [200, 503])
    func restoredEmailNeverImpliesAnInactiveSubscription(response: Int) async throws {
        let f = Fixture()
        try f.seed()
        let (started, signal) = AsyncStream<Void>.makeStream()
        let (pending, release) = AsyncStream<Void>.makeStream()
        let http = f.http { request in
            if request.url?.path == "/status" {
                signal.finish()
                for await _ in pending {}
            }
            return try await f.send(request)
        }
        let account = CloudAccount(configuration: f.config, http: http, store: f.store)
        try await account.restoreUploadSession()
        #expect(account.email != nil && account.uploadAvailability == .checking)
        f.enqueue("/auth/v1/token", 200, f.login())
        f.enqueue("/status", response, Fixture.active)
        let task = Task { await account.refreshStatus() }
        for await _ in started {}
        #expect(account.uploadAvailability == .checking)
        release.finish()
        await task.value
        #expect(account.uploadAvailability == (response == 200 ? .active : .unavailable))
        f.enqueue("/status", 200, Fixture.noAccess)
        await account.refreshStatus()
        #expect(account.uploadAvailability == .inactive)
        f.enqueue("/status", 503)
        await account.refreshStatus()
        #expect(account.uploadAvailability == .unavailable)
        f.enqueue("/auth/v1/logout", 204)
        await account.signOut()
        #expect(account.uploadAvailability == .signedOut)
    }

    @Test func cancelledStatusWithoutAnIssueAllowsRetry() async throws {
        let f = Fixture()
        try f.seed()
        f.enqueue("/auth/v1/token", 200, f.login())
        let http = f.http { request in
            let reply = try await f.send(request)
            if reply.status == 499 { throw URLError(.cancelled) }
            return reply
        }
        let account = CloudAccount(configuration: f.config, http: http, store: f.store)
        try await account.restoreUploadSession()
        f.enqueue("/status", 499)
        await account.refreshStatus(waitForDevices: false)
        #expect(account.state == .signedIn && account.issue == nil && account.status == nil)
        #expect(account.uploadAvailability == .unavailable)
        f.enqueue("/status", 200, Fixture.active)
        await account.refreshStatus()
        #expect(account.uploadAvailability == .active)
    }

    @Test func storageUsesServerLimitsAndNeverInventsDates() async throws {
        let f = Fixture()
        try f.seed()
        let account = f.account()
        f.enqueue("/auth/v1/token", 200, f.login())
        for date in ["2027-04-02T12:00:00.250Z", "bad", ""] {
            f.enqueue("/status", 200, """
                {"available_until":null,"auto_renew":false,"offers":["annual"],
                 "storage":{"used_bytes":6000000000,"reserved_bytes":20,"quota_bytes":7000000000,
                 "max_file_bytes":111222,"links_until":"\(date)"}}
                """)
            await account.refreshStatus()
            let storage = try #require(account.status?.storage)
            #expect(storage.usedBytes == 6_000_000_000 && storage.reservedBytes == 20)
            #expect(storage.quotaBytes == 7_000_000_000 && storage.maxFileBytes == 111222)
            #expect((storage.linksUntil != nil) == date.hasPrefix("2027"))
        }
        for value in ["null", "{}", "false"] {
            f.enqueue("/status", 200, """
                {"available_until":null,"auto_renew":false,"offers":["monthly"],"storage":\(value)}
                """)
            await account.refreshStatus()
            #expect(account.status?.storage == nil)
            #expect(account.status?.offers == [.monthly])
        }
    }

    @Test func fileRequestsRejectOfflineAndUntrustedLinks() async throws {
        let f = Fixture()
        try f.seed()
        let account = f.account()
        try await account.restoreUploadSession()
        f.offline = true
        await #expect(throws: UploadError.offlineMode) { try await account.files() }
        await #expect(throws: UploadError.offlineMode) { try await account.deleteFile(UUID()) }
        #expect(f.requests.isEmpty)
        f.offline = false
        f.enqueue("/auth/v1/token", 200, f.login())
        f.enqueue("/files", 200, """
            {"items":[{"id":"\(UUID())","type":"image/png","bytes":3,"created_at":"","link":"file:///a"}]}
            """)
        await #expect(throws: UploadError.unavailable) { try await account.files() }
    }

    @Test func historyDeletionRequiresAnExactLinkFromThisAccount() async throws {
        let f = Fixture()
        try f.seed()
        let account = f.account()
        try await account.restoreUploadSession()
        #expect(f.requests.isEmpty)
        let target = UUID()
        let link = URL(string: "https://127.0.0.1/s/test")!
        f.enqueue("/auth/v1/token", 200, f.login())
        f.enqueue("/files", 200, #"{"items":[],"next_cursor":null}"#)
        await #expect(throws: UploadError.invalidFile) { try await account.deleteFile(matching: link) }
        #expect(!f.requests.contains { $0.httpMethod == "DELETE" })
        f.enqueue("/files", 200, """
            {"items":[],"next_cursor":"\(UUID())"}
            """)
        f.enqueue("/files", 200, """
            {"items":[{"id":"\(target)","link":"\(link)","type":"image/png","bytes":100,"created_at":"2026-12-21T00:00:00Z"}]}
            """)
        f.enqueue("/files/" + target.uuidString, 200, #"{"deleted":true}"#)
        try await account.deleteFile(matching: link)
        #expect(f.requests.last?.httpMethod == "DELETE")
        #expect(f.requests.last?.url?.lastPathComponent == target.uuidString)
    }

    @Test(arguments: ["missing", "incomplete", "cycle", "mixed"])
    func onlyCompleteListingsCanReportMissingFiles(_ scenario: String) async throws {
        let f = Fixture()
        try f.seed()
        let account = f.account()
        try await account.restoreUploadSession()
        let id = UUID()
        let a = URL(string: "https://127.0.0.1/s/abcdefghijklmnopqrstuv")!
        let b = URL(string: "https://127.0.0.1/s/abcdefghijklmnopqrstuw")!
        f.enqueue("/auth/v1/token", 200, f.login())
        f.enqueue("/files", 200, """
            {"items":[{"id":"\(id)","link":"\(a)","type":"image/png","bytes":10,"created_at":""}],
             "next_cursor":"\(id)"}
            """)
        let cycle = scenario == "cycle"
        f.enqueue("/files", scenario == "incomplete" ? 503 : 200,
                  cycle ? #"{"items":[],"next_cursor":"\#(id)"}"# : #"{"items":[]}"#)
        if !cycle && scenario != "incomplete" {
            f.enqueue("/files/" + id.uuidString, scenario == "mixed" ? 503 : 200, #"{"deleted":true}"#)
        }
        var missing = 0, deleted: [UUID] = []
        do {
            try await account.deleteFiles(matching: [a, b], onMissing: { missing += 1 }) { deleted.append($0) }
            #expect(scenario == "missing")
        } catch { #expect(scenario != "missing") }
        #expect(missing == (scenario == "missing" || scenario == "mixed" ? 1 : 0))
        #expect(deleted == (scenario == "missing" ? [id] : []))
        #expect(f.paths.filter { $0 == "/files" }.count == 2)
        #expect(f.requests.filter { $0.httpMethod == "DELETE" }.count == missing)
    }

    @Test(arguments: [false, true])
    func batchResolvesEachPageOnceBeforeDeletingEvenTheCursor(firstFails: Bool) async throws {
        let f = Fixture()
        try f.seed()
        let account = f.account()
        try await account.restoreUploadSession()
        try await account.deleteFiles(matching: []) { _ in Issue.record("Unexpected deletion") }
        #expect(f.requests.isEmpty)
        let first = UUID(), last = UUID()
        let a = URL(string: "https://127.0.0.1/s/abcdefghijklmnopqrstuv")!
        let b = URL(string: "https://127.0.0.1/s/abcdefghijklmnopqrstuw")!
        f.enqueue("/auth/v1/token", 200, f.login())
        f.enqueue("/files", 200, """
            {"items":[{"id":"\(first)","link":"\(a)","type":"image/png","bytes":10,"created_at":""}],
             "next_cursor":"\(first)"}
            """)
        f.enqueue("/files", 200, """
            {"items":[{"id":"\(last)","link":"\(b)","type":"video/mp4","bytes":100,"created_at":""}],
             "next_cursor":"\(UUID())"}
            """)
        f.enqueue("/files/" + first.uuidString, firstFails ? 503 : 200, #"{"deleted":true}"#)
        f.enqueue("/files/" + last.uuidString, 200, #"{"deleted":true}"#)
        var deleted: [UUID] = []
        do {
            try await account.deleteFiles(matching: [a, b, a]) { deleted.append($0) }
            #expect(!firstFails)
        } catch { #expect(firstFails) }
        #expect(deleted == (firstFails ? [last] : [first, last]))
        #expect(f.paths == ["/auth/v1/token", "/files", "/files", "/files/" + first.uuidString, "/files/" + last.uuidString])
        #expect(f.requests.dropFirst(2).first?.url?.query == "cursor=" + first.uuidString)
    }

    @Test func cancelledSendRestoresEmailEntryWithoutAnAlert() async {
        let f = Fixture()
        let account = f.account()
        let task = Task { await account.sendCode(to: "person@example.invalid") }
        task.cancel()
        await task.value
        #expect(account.state == .signedOut)
        #expect(account.issue == nil)
        #expect(f.requests.isEmpty)
    }

    @Test func cancelledTransportDoesNotShowServiceFailure() async {
        let f = Fixture()
        let http = f.http { _ in throw URLError(.cancelled) }
        let account = CloudAccount(configuration: f.config, http: http, store: f.store)
        await account.sendCode(to: "person@example.invalid")
        #expect(account.state == .signedOut)
        #expect(account.issue == nil)
    }

    @Test func dailyLimitDoesNotStartTheResendTimer() async {
        let f = Fixture()
        let account = f.account()
        f.enqueue("/otp", 429, #"{"code":"daily_limit"}"#)
        await account.sendCode(to: "person@example.invalid")
        #expect(account.state == .signedOut)
        #expect(account.issue == .dailyLimit)
        #expect(account.resendAfter == nil)
        f.enqueue("/otp", 429, #"{"code":"other"}"#)
        await account.sendCode(to: "person@example.invalid")
        #expect(account.issue == .unavailable)
    }

    @Test func configurationRequiresOnlyTheWorkerOrigin() throws {
        #expect(CloudConfiguration(values: ["CapsoCloudURL": "https://worker.invalid"]) != nil)
        #expect(CloudConfiguration(values: ["UnrelatedURL": "https://other.invalid"]) == nil)
        for key in Fixture.values.keys {
            var values = Fixture.values
            values[key] = nil
            #expect(CloudConfiguration(values: values) == nil)
            values[key] = "  "
            #expect(CloudConfiguration(values: values) == nil)
            values[key] = "$(NOT_CONFIGURED)"
            #expect(CloudConfiguration(values: values) == nil)
        }
        for url in ["http://worker.invalid", "https://user@worker.invalid", "https://worker.invalid/?q=1"] {
            var values = Fixture.values
            values["CapsoCloudURL"] = url
            #expect(CloudConfiguration(values: values) == nil)
        }
        #expect(CloudAccount(configuration: nil) == nil)
        #expect(AccountKeychain(bundleIdentifier: "app.dev").helper.service == "app.dev.account")
        #expect(AccountKeychain(bundleIdentifier: "app").helper.service == "app.account")
    }

    @Test(arguments: [true, false])
    func idleAccountDoesNoWork(saved: Bool) async throws {
        let f = Fixture()
        if saved { try f.seed() }
        let account = f.account()
        #expect(!account.handlePaymentReturn(.becameActive))
        #expect(!account.handlePaymentReturn(.link(URL(string: "capso://cloud?paid=1")!)))
        await Task.yield()
        #expect(account.state == .signedOut)
        #expect(f.store.reads == 0)
        #expect(f.requests.isEmpty)
    }

    @Test func sendAndVerify() async throws {
        let f = Fixture()
        let account = f.account()
        for email in ["", "missing.domain", "a@b", "a@@b.invalid", "bad\nname@b.invalid"] {
            await account.sendCode(to: email)
            #expect(account.issue == .invalidEmail)
        }
        #expect(f.requests.isEmpty)
        f.enqueue("/otp", 202)
        await account.sendCode(to: " Person@EXAMPLE.invalid ")
        #expect(account.state == .awaitingCode)
        #expect(account.pendingEmail == "person@example.invalid")
        #expect(account.resendAfter == f.now().addingTimeInterval(60))
        await account.sendCode(to: "person@example.invalid")
        #expect(f.paths == ["/otp"])
        f.advance(60)
        f.enqueue("/otp", 202)
        await account.sendCode(to: "person@example.invalid")
        #expect(account.hasResent)
        #expect(f.store.reads == 0)
        await account.verify(code: "123a45")
        #expect(account.issue == .invalidCode)
        f.enqueue("/auth/v1/verify", 200, f.login())
        f.enqueue("/status", 200, Fixture.active)
        await account.verify(code: "123456")
        #expect(account.state == .signedIn)
        #expect(account.status?.availableUntil != nil)
        #expect(account.status?.autoRenew == true)
        #expect(account.pendingEmail == nil)
        #expect(f.paths == ["/otp", "/otp", "/auth/v1/verify", "/status"])
        #expect(f.requests.map { $0.url?.host } == Array(repeating: "worker.invalid", count: 4))
        #expect(f.requests.map { $0.httpMethod } == ["POST", "POST", "POST", "GET"])
        let verify = f.requests[2]
        let body = try #require(verify.httpBody)
        let payload = try JSONDecoder().decode([String: String].self, from: body)
        let scoped = Installation.scopedID(seed: f.store.installation, email: "person@example.invalid")
        #expect(payload == ["token": "123456", "email": "person@example.invalid",
                            "installation_id": scoped.uuidString, "name": Installation.name])
        #expect(f.requests.allSatisfy { $0.value(forHTTPHeaderField: "apikey") == nil })
        #expect(verify.value(forHTTPHeaderField: "Authorization") == nil)
        #expect(f.requests[3].value(forHTTPHeaderField: "Authorization") == "Bearer short-one")
        #expect(f.requests.map(\.timeoutInterval) == [15, 15, 15, 6])
        #expect(f.requests.allSatisfy { $0.cachePolicy == .reloadIgnoringLocalCacheData })
        let saved = try #require(f.store.item)
        #expect(saved.refreshToken == "long-one")
        #expect(saved.accountID == f.uid)
        let data = try JSONEncoder().encode(saved)
        #expect(!String(decoding: data, as: UTF8.self).contains("short-one"))
        #expect(f.logs == "sendCode 202 sendCode 202 status 200")
    }

    @Test(arguments: [0, 302, 503])
    func failedSend(status: Int) async {
        let f = Fixture()
        f.enqueue("/otp", status, "private details")
        let account = f.account()
        await account.sendCode(to: "person@example.invalid")
        #expect(account.state == .signedOut)
        #expect(account.issue == (status == 0 ? .noConnection : .unavailable))
        #expect(f.logs == "sendCode \(status)")
    }

    @Test func verificationErrorsAndCooldown() async {
        let f = Fixture()
        let account = f.account()
        f.enqueue("/otp", 202)
        await account.sendCode(to: "person@example.invalid")
        f.enqueue("/auth/v1/verify", 403, #"{"error_code":"otp_expired"}"#)
        await account.verify(code: "123456")
        #expect(account.issue == .invalidCode)
        f.enqueue("/auth/v1/verify", 429)
        await account.verify(code: "654321")
        #expect(account.issue == .tooManyAttempts)
        #expect(account.verifyAfter == f.now().addingTimeInterval(60))
        #expect(!account.hasVerifyRetryAfter)
        f.advance(59)
        await account.verify(code: "654321")
        #expect(f.requests.count == 3)
        f.advance(1)
        f.enqueue("/auth/v1/verify", 400)
        await account.verify(code: "654321")
        #expect(account.issue == .invalidCode)
        #expect(f.requests.count == 4)
        #expect(f.store.item == nil)
        await account.sendCode(to: nil)
        #expect(account.state == .signedOut)
        #expect(account.pendingEmail == nil)
    }

    @Test func offlineModeSuppressesAllRequestsButAllowsLocalLogout() async throws {
        let f = Fixture()
        let account = f.account()
        f.offline = true
        await account.sendCode(to: "person@example.invalid")
        #expect(account.issue == .offlineMode)
        try f.seed()
        await account.refreshStatus()
        #expect(account.email != nil)
        #expect(account.issue == .offlineMode)
        await account.startPayment(.annual) { _ in Issue.record("Opened browser offline"); return true }
        #expect(!account.handlePaymentReturn(.becameActive))
        await account.signOut()
        #expect(f.store.item == nil)
        #expect(f.requests.isEmpty)
    }

    @Test(arguments: [204, 429, 503])
    func signOutClearsLocallyEvenOnFailure(status: Int) async throws {
        let f = Fixture()
        try f.seed()
        let account = f.account()
        f.enqueue("/auth/v1/token", 200, f.login())
        f.enqueue("/status", 403)
        await account.refreshStatus()
        #expect(account.state == .disabled)
        f.enqueue("/auth/v1/logout", status)
        await account.signOut()
        #expect(account.state == .signedOut)
        #expect(account.email == nil)
        #expect(f.store.item == nil)
        #expect(f.requests.last?.url?.absoluteString == "https://worker.invalid/auth/v1/logout")
        #expect(f.requests.last?.value(forHTTPHeaderField: "apikey") == nil)
        #expect(f.requests.last?.httpBody == nil)
        #expect(f.logs == "status 403")
        #expect(f.requests.last?.value(forHTTPHeaderField: "Authorization") == "Bearer short-one")
        await account.refreshStatus()
        #expect(f.requests.count == 3)
    }

    @Test func verificationRespectsRetryAfter() async {
        let f = Fixture()
        let account = f.account()
        f.enqueue("/otp", 202)
        await account.sendCode(to: "person@example.invalid")
        f.enqueue("/auth/v1/verify", 429, retryAfter: 235)
        await account.verify(code: "123456")
        #expect(account.verifyAfter == f.now().addingTimeInterval(235))
        f.advance(234)
        await account.verify(code: "123456")
        #expect(f.requests.count == 2)
        #expect(f.logs == "sendCode 202")
        f.advance(1)
        f.enqueue("/auth/v1/verify", 400)
        await account.verify(code: "123456")
        #expect(account.issue == .invalidCode)
    }

    @Test(arguments: [3600.0, 3601.0, 1_000_000_000.0, Double.greatestFiniteMagnitude])
    func retryAfterCannotBlockVerificationOrResendingBeyondOneHour(seconds: TimeInterval) async {
        let f = Fixture()
        let account = f.account()
        let address = "person@example.invalid"
        f.enqueue("/otp", 202)
        await account.sendCode(to: address)
        f.advance(60)
        let deadline = f.now().addingTimeInterval(3600)
        f.enqueue("/otp", 429, retryAfter: seconds)
        await account.sendCode(to: address)
        #expect(account.resendAfter == deadline)
        f.enqueue("/auth/v1/verify", 429, retryAfter: seconds)
        await account.verify(code: "123456")
        #expect(account.hasVerifyRetryAfter)
        #expect(account.verifyAfter == deadline)
        f.advance(3600)
        f.enqueue("/auth/v1/verify", 400)
        await account.verify(code: "123456")
        #expect(account.issue == .invalidCode)
    }

    @Test func resendKeepsVerificationDeadlineUntilTheRecipientChanges() async {
        let f = Fixture()
        let account = f.account()
        f.enqueue("/otp", 202)
        await account.sendCode(to: "person@example.invalid")
        f.enqueue("/auth/v1/verify", 429, retryAfter: 701)
        await account.verify(code: "123456")
        let deadline = f.now().addingTimeInterval(701)
        f.advance(61)
        f.enqueue("/otp", 202)
        await account.sendCode(to: " PERSON@example.invalid ")
        #expect(account.hasResent && account.hasVerifyRetryAfter)
        #expect(account.verifyAfter == deadline)
        #expect(account.issue == .tooManyAttempts)
        await account.sendCode(to: nil)
        #expect(account.issue == nil)
        await account.sendCode(to: "person@example.invalid")
        #expect(account.issue == .tooManyAttempts)
        await account.sendCode(to: nil)
        f.enqueue("/otp", 202)
        await account.sendCode(to: "other@example.invalid")
        #expect(account.issue == nil)
        #expect(account.verifyAfter == nil)
        #expect(!account.hasVerifyRetryAfter)
        f.enqueue("/auth/v1/verify", 400)
        await account.verify(code: "123456")
        #expect(account.issue == .invalidCode)
    }

    @Test func retryAfterOnResendDoesNotBlockVerification() async {
        let f = Fixture()
        let account = f.account()
        let address = "person@example.invalid"
        f.enqueue("/otp", 202)
        await account.sendCode(to: address)
        f.advance(60)
        f.enqueue("/otp", 429, retryAfter: 125)
        await account.sendCode(to: address)
        #expect(account.resendLimited)
        #expect(account.resendAfter == f.now().addingTimeInterval(125))
        #expect(account.verifyAfter == nil)
        f.enqueue("/auth/v1/verify", 400)
        await account.verify(code: "123456")
        #expect(account.issue == .invalidCode)
        f.advance(124)
        await account.sendCode(to: address)
        #expect(f.requests.count == 3)
        f.advance(1)
        f.enqueue("/otp", 202)
        await account.sendCode(to: address)
        #expect(!account.resendLimited)
        #expect(account.hasResent)
    }

    @Test func offlineBetweenSendAndVerify() async {
        let f = Fixture()
        let account = f.account()
        f.enqueue("/otp", 202)
        await account.sendCode(to: "person@example.invalid")
        f.offline = true
        await account.verify(code: "123456")
        #expect(account.issue == .offlineMode)
        #expect(f.paths == ["/otp"])
        #expect(f.store.writes == 0)
    }

    @Test(.timeLimit(.minutes(1))) func verificationCannotRestoreASignedOutSession() async {
        let f = Fixture()
        let (waiting, signal) = AsyncStream<Void>.makeStream()
        let (resume, release) = AsyncStream<Void>.makeStream()
        let transport = f.http { request in
            if request.url?.path == "/auth/v1/verify" {
                signal.finish()
                for await _ in resume {}
            }
            return try await f.send(request)
        }
        let account = CloudAccount(configuration: f.config, http: transport, store: f.store)
        f.enqueue("/otp", 202)
        f.enqueue("/auth/v1/verify", 200, f.login())
        await account.sendCode(to: "person@example.invalid")
        let verification = Task { await account.verify(code: "123456") }
        for await _ in waiting {}
        await account.signOut()
        release.finish()
        await verification.value
        #expect(f.store.writes == 0)
        #expect(account.email == nil)
        #expect(account.state == .signedOut)
    }
}
