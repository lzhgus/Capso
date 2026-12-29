import Foundation
import Testing
@testable import AccountKit

@MainActor
struct PaymentTests {
    private let link = URL(string: "capso://cloud/ignored?paid=1&account=other&token=private")!

    private func signedIn(_ f: Fixture, status: String = Fixture.noAccess,
                          sleep: (@Sendable (TimeInterval) async throws -> Void)? = nil) async throws -> CloudAccount {
        try f.seed()
        f.enqueue("/auth/v1/token", 200, f.login())
        f.enqueue("/status", 200, status)
        let account = f.account(sleep: sleep)
        await account.refreshStatus()
        try #require(account.state == .signedIn)
        return account
    }

    private func finishPolling(_ account: CloudAccount) async {
        let deadline = ContinuousClock.now + .seconds(5)
        while account.state == .confirming && ContinuousClock.now < deadline { await Task.yield() }
        #expect(account.state != .confirming)
    }

    private func openPage(_ account: CloudAccount, _ f: Fixture) async {
        f.enqueue("/checkout", 200, Fixture.checkout)
        await account.startPayment(.monthly) { url in url.absoluteString == "https://checkout.invalid/private" }
        #expect(account.state == .awaitingPayment)
    }

    private let eligible = """
        {"available_until":"2030-02-02T00:00:00Z","auto_renew":true,"plan":"monthly","can_manage":true,
         "offers":[],"refund":{"state":"eligible","until":"2030-01-02T00:00:00.123Z","days":17}}
        """
    private let requested = """
        {"available_until":"2030-02-02T00:00:00Z","auto_renew":false,
         "refund":{"state":"requested","reply_days":4,"arrival_days":16}}
        """

    @Test func unfamiliarPlanKeepsSubscriptionDatesAndRefund() async throws {
        let f = Fixture()
        let account = try await signedIn(f, status: eligible.replacingOccurrences(of: "monthly", with: "future_plan"))
        let snapshot = try #require(account.status)
        let end = try Date.ISO8601FormatStyle().parse("2030-02-02T00:00:00Z")
        #expect(!snapshot.isUnrecognized)
        #expect(snapshot.plan == nil)
        #expect(snapshot.availableUntil == end)
        #expect(snapshot.autoRenew)
        #expect(snapshot.canManage)
        #expect(snapshot.refund.state == .eligible)
    }

    @Test func unfamiliarOffersAreDroppedIndividually() async throws {
        let f = Fixture()
        let account = try await signedIn(f, status: """
            {"auto_renew":false,"plan":"annual","offers":["future_offer","renew_annual","another_offer"]}
            """)
        #expect(account.status?.isUnrecognized == false)
        #expect(account.status?.plan == .annual)
        #expect(account.status?.offers == [.renewAnnual])

        f.enqueue("/status", 200, #"{"auto_renew":false,"offers":["monthly","future_offer","annual"]}"#)
        await account.refreshStatus()
        #expect(account.status?.offers == [.monthly, .annual])

        f.enqueue("/status", 200, #"{"auto_renew":false,"offers":["future_offer"]}"#)
        await account.refreshStatus()
        #expect(account.status?.isUnrecognized == false)
        #expect(account.status?.offers.isEmpty == true)
    }

    @Test(arguments: [
        #""problem":"future_problem""#,
        #""refund":{"state":"future_refund"}"#,
    ])
    func unfamiliarBillingValuesKeepTheSessionWithoutInferringAccess(field: String) async throws {
        let f = Fixture()
        let account = try await signedIn(f, status: eligible)
        f.enqueue("/status", 200, """
            {"available_until":"2030-02-02T00:00:00Z","auto_renew":true,"can_manage":true,\(field)}
            """)
        await account.refreshStatus()
        let snapshot = try #require(account.status)
        #expect(account.state == .signedIn)
        #expect(account.issue == nil)
        #expect(snapshot.isUnrecognized)
        #expect(snapshot.canManage)
        #expect(snapshot.availableUntil == nil)
        #expect(!snapshot.autoRenew)
        #expect(snapshot.offers.isEmpty)
        #expect(snapshot.refund.state == .none)
        await account.startPayment(.monthly) { _ in Issue.record("Unexpected checkout"); return false }
        await account.requestRefund()
        await account.withdrawRefund()
        #expect(f.paths == ["/auth/v1/token", "/status", "/status"])

        f.enqueue("/status", 200, eligible)
        await account.refreshStatus()
        #expect(account.status?.isUnrecognized == false)
        #expect(account.status?.plan == .monthly)
        #expect(account.status?.refund.state == .eligible)
    }

    @Test func missingOptionalFieldsRemainCompatible() async throws {
        let f = Fixture()
        let account = try await signedIn(f, status: Fixture.active)
        #expect(account.status?.isUnrecognized == false)
        #expect(account.status?.autoRenew == true)
        #expect(account.status?.availableUntil != nil)
        f.enqueue("/status", 200, #"{"auto_renew":false,"plan":null,"problem":null,"offers":null,"refund":{"state":"none"}}"#)
        await account.refreshStatus()
        #expect(account.status?.isUnrecognized == false)
        #expect(account.status?.canManage == false)
    }

    @Test(arguments: [200, 409, 503])
    func refreshesAfterRefundEvenIfAcknowledgementFailed(code: Int) async throws {
        let f = Fixture()
        let account = try await signedIn(f, status: eligible)
        #expect(account.status?.refund.until != nil)
        #expect(account.status?.refund.days == 17)
        #expect(account.status?.refund.replyDays == nil)
        f.enqueue("/refund", code)
        f.enqueue("/status", 200, requested)
        await account.requestRefund(reason: " \n")
        #expect(f.paths.suffix(2) == ["/refund", "/status"])
        let req = f.requests[2]
        #expect(req.httpMethod == "POST")
        #expect(req.value(forHTTPHeaderField: "Content-Type") == "application/json")
        #expect(req.httpBody == Data("{}".utf8))
        #expect(account.status?.refund.state == .requested)
        #expect(account.status?.refund.replyDays == 4)
        #expect(account.status?.refund.arrivalDays == 16)
        #expect(account.issue == nil)
        f.enqueue("/refund", 200)
        f.enqueue("/status", 200, eligible)
        await account.withdrawRefund()
        #expect(f.requests[4].httpMethod == "DELETE")
        #expect(f.requests[4].httpBody == nil)
        #expect(account.status?.refund.state == .eligible)
    }

    @Test(arguments: [409, 503])
    func unregisteredRefundFailureShowsRetryOnlyAfterRefresh(code: Int) async throws {
        let f = Fixture()
        let account = try await signedIn(f, status: eligible)
        f.enqueue("/refund", code)
        f.enqueue("/status", 200, eligible)
        await account.requestRefund(reason: "  note  ")
        #expect(f.paths.last == "/status")
        #expect(account.issue == .unavailable)
        let payload = try #require(f.requests[2].httpBody)
        #expect(try JSONDecoder().decode([String: String].self, from: payload) == ["reason": "note"])
    }

    @Test func portalUsesServerPermissionAndRefreshesOnceOnReturn() async throws {
        let f = Fixture()
        let account = try await signedIn(f, status: eligible)
        f.enqueue("/portal", 200, #"{"url":"file:///invalid"}"#)
        await account.manage { _ in Issue.record("Invalid URL"); return false }
        #expect(account.issue == .unavailable)
        f.enqueue("/portal", 200, #"{"url":"https://billing.invalid/account"}"#)
        await account.manage { $0.host == "billing.invalid" }
        #expect(f.requests[3].httpMethod == "POST")
        f.enqueue("/status", 200, #"{"auto_renew":false,"plan":"annual","offers":["renew_annual"]}"#)
        #expect(!account.handlePaymentReturn(.becameActive))
        #expect(!account.handlePaymentReturn(.becameActive))
        let deadline = ContinuousClock.now + .seconds(3)
        while account.status?.plan != .annual && ContinuousClock.now < deadline { await Task.yield() }
        #expect(account.status?.offers == [.renewAnnual])
        await account.manage { _ in Issue.record("No permission"); return false }
        #expect(f.paths == ["/auth/v1/token", "/status", "/portal", "/portal", "/status"])
    }

    @Test func alreadyRefundedWhenWithdrawingTakesPrecedence() async throws {
        let f = Fixture()
        let account = try await signedIn(f, status: requested)
        f.enqueue("/refund", 409)
        f.enqueue("/status", 200, #"{"auto_renew":false,"refund":{"state":"refunded"},"offers":["monthly","annual"]}"#)
        await account.withdrawRefund()
        #expect(account.status?.refund.state == .refunded)
        #expect(account.status?.offers == [.monthly, .annual])
        #expect(account.issue == nil)
        await account.withdrawRefund()
        #expect(f.paths == ["/auth/v1/token", "/status", "/refund", "/status"])
    }

    @Test func heldCheckoutRefreshesAndShowsOnlyManagement() async throws {
        let f = Fixture()
        let account = try await signedIn(f, status: #"{"auto_renew":false,"problem":"payment_failed_grace"}"#)
        #expect(account.status?.problem == .grace)
        f.enqueue("/checkout", 409, #"{"code":"payment_on_hold"}"#)
        f.enqueue("/status", 200, #"{"auto_renew":false,"problem":"payment_on_hold","can_manage":true,"offers":[]}"#)
        await account.startPayment(.annual) { _ in Issue.record("Unexpected payment"); return false }
        #expect(account.status?.canManage == true)
        #expect(account.status?.offers.isEmpty == true)
        #expect(account.status?.problem == .onHold)
    }

    @Test func unknownStatusAfterConflictDoesNotClaimAnActiveSubscription() async throws {
        let f = Fixture()
        let account = try await signedIn(f)
        f.enqueue("/checkout", 409, #"{"code":"subscribed"}"#)
        f.enqueue("/status", 200, #"{"auto_renew":true,"problem":"future","offers":["annual"]}"#)
        await account.startPayment(.monthly) { _ in Issue.record("Unexpected browser action"); return false }
        #expect(account.state == .signedIn)
        #expect(account.issue == nil)
        #expect(account.status?.isUnrecognized == true)
        #expect(account.status?.offers.isEmpty == true)
        #expect(account.status?.canManage == false)
    }

    @Test func subscribedRefreshesStatus() async throws {
        let f = Fixture()
        let account = try await signedIn(f)
        f.enqueue("/checkout", 409, #"{"code":"subscribed"}"#)
        f.enqueue("/status", 200, Fixture.active)
        await account.startPayment(.monthly) { _ in Issue.record("Unexpected browser action"); return false }
        #expect(account.issue == .alreadySubscribed)
        #expect(account.status?.autoRenew == true)
        #expect(f.paths == ["/auth/v1/token", "/status", "/checkout", "/status"])
    }

    @Test(arguments: [true, false])
    func inProgressRetriesOnce(succeeds: Bool) async throws {
        let f = Fixture()
        let account = try await signedIn(f)
        let busy = #"{"code":"in_progress"}"#
        f.enqueue("/checkout", 409, busy)
        f.enqueue("/checkout", succeeds ? 200 : 409, succeeds ? Fixture.checkout : busy)
        await account.startPayment(.annual) { _ in true }
        #expect(f.sleeps == [1])
        #expect(f.paths.suffix(2) == ["/checkout", "/checkout"])
        #expect(account.state == (succeeds ? .awaitingPayment : .signedIn))
        #expect(account.issue == (succeeds ? nil : .unavailable))
        let data = try #require(f.requests.last?.httpBody)
        #expect(try JSONDecoder().decode([String: String].self, from: data) == ["plan": "annual"])
    }

    @Test func pendingWaitsForALaterDate() async throws {
        let f = Fixture()
        let account = try await signedIn(f, status: Fixture.active)
        f.enqueue("/checkout", 409, #"{"code":"payment_pending"}"#)
        f.enqueue("/status", 200, Fixture.noAccess)
        f.enqueue("/status", 200, Fixture.active)
        f.enqueue("/status", 200, Fixture.extended)
        await account.startPayment(.annual) { _ in Issue.record("Unexpected browser action"); return false }
        #expect(!account.handlePaymentReturn(.link(link)))
        await finishPolling(account)
        #expect(f.sleeps == [2, 2])
        #expect(account.state == .signedIn)
        #expect(account.status?.autoRenew == false)
        let expected = try Date.ISO8601FormatStyle().parse("2031-01-01T00:00:00Z")
        #expect(account.status?.availableUntil == expected)
    }

    @Test func pollCadenceAndManualCheck() async throws {
        let f = Fixture()
        let account = try await signedIn(f)
        await openPage(account, f)
        for _ in 0..<30 { f.enqueue("/status", 200, Fixture.noAccess) }
        #expect(account.handlePaymentReturn(.becameActive))
        #expect(!account.handlePaymentReturn(.becameActive))
        // The first link can show settings without starting a second polling task.
        #expect(account.handlePaymentReturn(.link(link)))
        #expect(!account.handlePaymentReturn(.link(link)))
        await finishPolling(account)
        #expect(account.state == .stillConfirming)
        #expect(f.sleeps == Array(repeating: 2.0, count: 10) + Array(repeating: 5.0, count: 20))
        #expect(f.paths.count == 33)
        #expect(!account.handlePaymentReturn(.becameActive))
        f.enqueue("/status", 200, Fixture.extended)
        #expect(account.handlePaymentReturn(.checkAgain))
        await finishPolling(account)
        #expect(account.state == .signedIn)
        #expect(account.paymentPlan == nil)
        #expect(!account.handlePaymentReturn(.link(link)))
    }

    @Test(arguments: ["capso://cloud", "capso://cloud/path?paid=1&token=private&account=other#fragment"])
    func linkOnlyTriggersAnAuthenticatedRead(value: String) async throws {
        let f = Fixture()
        let account = try await signedIn(f)
        let url = try #require(URL(string: value))
        #expect(!account.handlePaymentReturn(.link(url)))
        await openPage(account, f)
        #expect(!account.handlePaymentReturn(.link(URL(string: "capso://other")!)))
        #expect(!account.handlePaymentReturn(.link(URL(string: "https://cloud")!)))
        f.enqueue("/status", 200, Fixture.active)
        #expect(account.handlePaymentReturn(.link(url)))
        #expect(!account.handlePaymentReturn(.link(url)))
        await finishPolling(account)
        #expect(f.requests.last?.url?.absoluteString == "https://worker.invalid/status")
        #expect(account.status?.autoRenew == true)
        #expect(f.logs == "status 200 checkout 200 status 200")
    }

    @Test func onlyARecentSuccessfulBrowserOpenCounts() async throws {
        let f = Fixture()
        let account = try await signedIn(f)
        f.enqueue("/checkout", 200, Fixture.checkout)
        await account.startPayment(.monthly) { _ in false }
        #expect(!account.handlePaymentReturn(.link(link)))
        await openPage(account, f)
        f.advance(1800)
        #expect(!account.handlePaymentReturn(.link(link)))
        #expect(!account.handlePaymentReturn(.becameActive))
        #expect(f.paths.count == 4)
    }

    @Test(.timeLimit(.minutes(1))) func cancelDuringConfirmationIgnoresLateResults() async throws {
        let f = Fixture()
        let (waiting, signal) = AsyncStream<Void>.makeStream()
        let (resume, release) = AsyncStream<Void>.makeStream()
        let account = try await signedIn(f, sleep: { _ in
            signal.finish()
            for await _ in resume {}
        })
        defer { release.finish() }
        await openPage(account, f)
        f.enqueue("/status", 200, Fixture.noAccess)
        #expect(account.handlePaymentReturn(.link(link)))
        for await _ in waiting {}
        f.advance(4)
        #expect(!account.handlePaymentReturn(.link(link)))
        f.advance(1)
        #expect(account.handlePaymentReturn(.link(link)))
        account.handlePaymentReturn(.cancel)
        release.finish()
        #expect(account.state == .signedIn)
        #expect(!account.handlePaymentReturn(.link(link)))
        #expect(f.paths.count == 4)
    }

    @Test func signOutStopsPolling() async throws {
        let f = Fixture()
        let account = try await signedIn(f)
        await openPage(account, f)
        f.enqueue("/auth/v1/logout", 204)
        #expect(account.handlePaymentReturn(.becameActive))
        await account.signOut()
        #expect(account.state == .signedOut)
        #expect(account.status == nil)
        #expect(account.paymentPlan == nil)
        #expect(f.paths == ["/auth/v1/token", "/status", "/checkout", "/auth/v1/logout"])
    }

    @Test func offlineDuringPollingPreventsFurtherTraffic() async throws {
        let f = Fixture()
        let account = try await signedIn(f, sleep: { _ in f.offline = true })
        await openPage(account, f)
        f.enqueue("/status", 200, Fixture.noAccess)
        #expect(account.handlePaymentReturn(.becameActive))
        await finishPolling(account)
        #expect(account.issue == .offlineMode)
        #expect(account.paymentPlan == nil)
        #expect(f.paths.count == 4)
        await account.startPayment(.monthly) { _ in Issue.record("Opened browser offline"); return true }
        await account.signOut()
        #expect(f.paths.count == 4)
    }
}
