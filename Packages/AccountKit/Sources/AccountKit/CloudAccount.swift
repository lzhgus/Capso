import Foundation
import Observation

@Observable @MainActor
public final class CloudAccount {
    public enum State: Equatable, Sendable {
        case signedOut, sending, awaitingCode, verifying, loading, signedIn, disabled, signingOut
        case startingPayment, awaitingPayment, confirming, stillConfirming
    }

    public enum Issue: Error, Equatable, Sendable {
        case invalidEmail, dailyLimit, invalidCode, tooManyAttempts, noConnection, unavailable, offlineMode
        case deviceRemoved, selectionChanged, sessionExpired, disabled, storage, alreadySubscribed
    }

    /// Display the response as supplied. No local entitlement decisions.
    public struct Status: Equatable, Sendable {
        public let availableUntil: Date?
        public let autoRenew: Bool
        public let plan: Plan?
        public let problem: Problem?
        public let canManage: Bool
        public let offers: [Offer]
        public let refund: Refund
        public let storage: Storage?
        public let deviceLimit: Int?
        public private(set) var isUnrecognized = false

        public init(unrecognizedWithManagement canManage: Bool) {
            self.init(availableUntil: nil, autoRenew: false, canManage: canManage)
            isUnrecognized = true
        }

        public init(availableUntil: Date?, autoRenew: Bool, plan: Plan? = nil, problem: Problem? = nil,
                    canManage: Bool = false, offers: [Offer] = [], refund: Refund = .init(),
                    storage: Storage? = nil, deviceLimit: Int? = nil) {
            self.availableUntil = availableUntil
            self.autoRenew = autoRenew
            self.plan = plan
            self.problem = problem
            self.canManage = canManage
            self.offers = offers
            self.refund = refund
            self.storage = storage
            self.deviceLimit = deviceLimit
        }
    }

    public enum Problem: String, Decodable, Sendable {
        case grace = "payment_failed_grace"
        case onHold = "payment_on_hold"
    }

    public enum Offer: String, Decodable, Sendable {
        case monthly, annual
        case renewAnnual = "renew_annual"
    }

    public struct Refund: Equatable, Sendable {
        public enum State: String, Decodable, Sendable { case none, eligible, requested, refunded, closed }
        public let state: State
        public let until: Date?
        public let days: Int?
        public let replyDays: Int?
        public let arrivalDays: Int?

        public init(state: State = .none, until: Date? = nil, days: Int? = nil,
                    replyDays: Int? = nil, arrivalDays: Int? = nil) {
            self.state = state
            self.until = until
            self.days = days.flatMap { $0 > 0 ? $0 : nil }
            self.replyDays = replyDays.flatMap { $0 > 0 ? $0 : nil }
            self.arrivalDays = arrivalDays.flatMap { $0 > 0 ? $0 : nil }
        }
    }

    public enum Plan: String, Decodable, Sendable { case monthly, annual }
    public enum PaymentEvent: Sendable {
        case link(URL), becameActive, checkAgain, cancel
    }

    public private(set) var state = State.signedOut
    public private(set) var issue: Issue?
    private var identity: (id: UUID, email: String)?
    public var email: String? { identity?.email }
    public var accountID: UUID? { identity?.id }
    public private(set) var status: Status?
    private var hasCheckedStatus = false
    public private(set) var devices: DeviceList?
    public private(set) var deviceListFailed = false
    private var deviceRequest: UUID?
    public var isLoadingDevices: Bool { deviceRequest != nil }
    public private(set) var selection: DeviceList?
    public private(set) var pendingEmail: String?
    public private(set) var resendAfter: Date?
    public private(set) var verifyAfter: Date?
    public private(set) var hasVerifyRetryAfter = false
    public private(set) var resendLimited = false
    public private(set) var hasResent = false
    public private(set) var paymentPlan: Plan?

    // A cursor is only a hint. Publication is always read from a fresh response.
    @ObservationIgnored var transcriptCursors: [URL: (owner: UUID, file: UUID, cursor: UUID)] = [:]
    let uploads: CloudUploader
    let session: AccountSession
    let cloud: CloudClient
    private let now: @Sendable () -> Date
    private let sleep: @Sendable (TimeInterval) async throws -> Void
    @ObservationIgnored private var action = 0
    @ObservationIgnored private var polling: Task<Void, Never>?
    @ObservationIgnored private var deadline: Task<Void, Never>?
    @ObservationIgnored private var lastRecipient: String?
    @ObservationIgnored private var openedAt: Date?
    @ObservationIgnored private var lastReturn: Date?
    @ObservationIgnored private var portalOpenedAt: Date?
    @ObservationIgnored private var previousEnd: Date?

    public convenience init?(configuration: CloudConfiguration?, bundle: Bundle = .main) {
        guard let configuration, let id = bundle.bundleIdentifier, !id.isEmpty else { return nil }
        self.init(configuration: configuration, http: .live(), store: AccountKeychain(bundleIdentifier: id), bundleID: id)
    }

    init(configuration: CloudConfiguration, http: CloudHTTP, store: any CredentialStore, bundleID: String = "AccountKitTests",
         uploadRoot: URL? = nil, transport: UploadTransport = .live(),
         now: @escaping @Sendable () -> Date = { Date() },
         sleep: @escaping @Sendable (TimeInterval) async throws -> Void = { try await Task.sleep(for: .seconds($0)) }) {
        self.now = now
        self.sleep = sleep
        let client = CloudClient(config: configuration, http: http)
        cloud = client
        let observer = RemovalObserver()
        session = AccountSession(auth: AuthClient(config: configuration, http: http),
                                 cloud: client, store: store, now: now, onRemoval: { await observer.removed() })
        uploads = CloudUploader(session: session, client: client,
                                root: uploadRoot ?? UploadFiles.location(bundleID: bundleID, server: configuration.server),
                                transport: transport,
                                now: now, sleep: sleep)
        observer.account = self
    }

    @MainActor private final class RemovalObserver {
        weak var account: CloudAccount?

        func removed() async {
            guard let account else { return }
            account.reset()
            account.issue = .deviceRemoved
            await account.uploads.cancelAll()
        }
    }

    /// Restoring a session can reveal an email before the first status response.
    public enum UploadAvailability: Sendable { case checking, signedOut, unavailable, inactive, active }

    public var uploadAvailability: UploadAvailability {
        if state == .loading || state == .signingOut { return .checking }
        if state == .disabled || issue == .storage || issue == .offlineMode ||
            issue == .noConnection || issue == .unavailable { return .unavailable }
        guard email != nil else { return .signedOut }
        // A cancelled first check can leave a valid identity without an error or a snapshot.
        guard let status else { return hasCheckedStatus || issue != nil ? .unavailable : .checking }
        guard !status.isUnrecognized else { return .unavailable }
        return status.availableUntil == nil ? .inactive : .active
    }

    /// Restore the local session only after this destination has been selected.
    /// Leave all remote work to an actual transfer or a pending confirmation.
    public func restoreUploadSession() async throws {
        guard !cloud.http.offline() else { throw UploadError.offlineMode }
        guard let saved = try await session.identity() else { throw UploadError.notSignedIn }
        if state == .signedOut { identity = saved; state = .signedIn }
    }

    private func begin(_ next: State) -> Int {
        action += 1
        issue = nil
        state = next
        return action
    }

    private func fail(_ error: Error, fallback: State) {
        if error is CancellationError {
            state = fallback
            return
        }
        let problem = error as? Issue ?? .unavailable
        switch problem {
        case .deviceRemoved, .sessionExpired:
            reset()
        case .disabled:
            stopPayment()
            status = nil
            clearDevices()
            if identity == nil { clearCode() }
            state = identity == nil ? .signedOut : .disabled
        case .offlineMode:
            stopPayment()
            state = email == nil ? fallback : .signedIn
        default:
            state = fallback
        }
        issue = problem
    }

    private func clearCode() {
        pendingEmail = nil
        lastRecipient = nil
        resendAfter = nil
        verifyAfter = nil
        hasVerifyRetryAfter = false
        resendLimited = false
        hasResent = false
    }

    /// Pass nil to return to email entry. The view owns the code field.
    public func sendCode(to address: String?) async {
        guard selection == nil, state == .signedOut || state == .awaitingCode else { return }
        guard let address else {
            pendingEmail = nil
            hasResent = false
            state = .signedOut
            issue = nil
            return
        }
        guard !cloud.http.offline() else { issue = .offlineMode; return }
        let value = address.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard value.utf8.count <= 254,
              value.range(of: #"^[^@\s\p{Cc}]+@[^@\s\p{Cc}]+\.[^@\s\p{Cc}]+$"#, options: .regularExpression) != nil
        else { issue = .invalidEmail; return }
        let resend = lastRecipient == value
        if resend, let resendAfter, now() < resendAfter {
            pendingEmail = value
            issue = verificationWait
            state = .awaitingCode
            return
        }
        let fallback = state
        let id = begin(.sending)
        do {
            _ = try await session.installationID()
            guard id == action else { return }
            try await cloud.sendCode(to: value)
            guard id == action else { return }
            if !resend { clearCode() }
            lastRecipient = value
            pendingEmail = value
            resendLimited = false
            issue = verificationWait
            hasResent = resend
            resendAfter = now().addingTimeInterval(60)
            state = .awaitingCode
        } catch let limit as CloudHTTP.RateLimit {
            guard id == action else { return }
            if resend {
                resendAfter = now().addingTimeInterval(limit.seconds)
                resendLimited = true
                issue = verificationWait
                state = .awaitingCode
            } else {
                fail(Issue.dailyLimit, fallback: fallback)
            }
        } catch {
            if id == action { fail(error, fallback: fallback) }
        }
    }

    private var verificationWait: Issue? {
        if let verifyAfter, now() < verifyAfter { return .tooManyAttempts }
        return nil
    }

    public func verify(code: String) async {
        guard state == .awaitingCode, selection == nil, let pendingEmail else { return }
        guard !cloud.http.offline() else { issue = .offlineMode; return }
        if let verificationWait { issue = verificationWait; return }
        guard code.utf8.count == 6, code.utf8.allSatisfy({ (48...57).contains($0) }) else {
            issue = .invalidCode
            return
        }
        let id = begin(.verifying)
        do {
            let verified = try await session.verify(email: pendingEmail, code: code)
            guard id == action else { return }
            identity = verified
            clearCode()
            state = .signedIn
            await refreshStatus()
        } catch {
            guard id == action else { return }
            if let choice = error as? DeviceChoice {
                selection = choice.list
                state = .awaitingCode
            } else if let limit = error as? CloudHTTP.RateLimit {
                verifyAfter = now().addingTimeInterval(limit.seconds)
                hasVerifyRetryAfter = limit.retryAfter != nil
                fail(Issue.tooManyAttempts, fallback: .awaitingCode)
            } else {
                fail(error, fallback: .awaitingCode)
            }
        }
    }

    public func replaceDevice(_ device: CloudDevice?, in list: DeviceList) async {
        guard state == .awaitingCode, selection == list else { return }
        let id = begin(.verifying)
        do {
            let verified = try await session.replace(device, in: list)
            guard id == action else { return }
            identity = verified
            selection = nil
            clearCode()
            state = .signedIn
            await refreshStatus()
        } catch let choice as DeviceChoice {
            guard id == action else { return }
            selection = choice.list
            fail(Issue.selectionChanged, fallback: .awaitingCode)
        } catch {
            guard id == action else { return }
            if let problem = error as? Issue, [.storage, .deviceRemoved, .sessionExpired].contains(problem) {
                await signOut()
                issue = problem
            } else {
                fail(error, fallback: .awaitingCode)
            }
        }
    }

    private func clearDevices() {
        deviceRequest = nil
        deviceListFailed = false
        devices = nil
    }

    /// Retrying the device card must not reload billing or invalidate a concurrent payment action.
    public func refreshDevices() async {
        guard state == .signedIn, status?.deviceLimit != nil, !isLoadingDevices else { return }
        let request = UUID()
        deviceRequest = request
        defer { if deviceRequest == request { deviceRequest = nil } }
        do {
            let list = try await session.devices(.list)
            guard deviceRequest == request else { return }
            devices = list
            deviceListFailed = false
        } catch {
            guard deviceRequest == request, !(error is CancellationError) else { return }
            switch error as? Issue {
            case .deviceRemoved, .sessionExpired, .disabled, .storage, .offlineMode:
                fail(error, fallback: state)
            default:
                if error as? Issue != .noConnection { devices = nil }
                deviceListFailed = true
            }
        }
    }

    public func renameDevice(_ device: CloudDevice, to name: String) async {
        await updateDevices(.rename(device, name))
    }

    public func removeDevice(_ device: CloudDevice) async {
        await updateDevices(.remove(device))
    }

    private func updateDevices(_ change: DeviceChange) async {
        guard state == .signedIn, !isLoadingDevices else { return }
        let id = begin(.loading)
        do {
            let list = try await session.devices(change)
            guard id == action else { return }
            devices = list
            state = .signedIn
        } catch {
            guard id == action else { return }
            fail(error, fallback: .signedIn)
            if issue == .selectionChanged { await refreshDevices() }
        }
    }

    /// Invoke on opening the account page. Reopening it must not restart checkout or verification.
    public func refreshStatus(waitForDevices: Bool = true) async {
        if state == .signedOut, issue == .deviceRemoved { return }
        if cloud.http.offline(), paymentPlan != nil {
            fail(Issue.offlineMode, fallback: .signedIn)
            return
        }
        guard [.signedOut, .signedIn, .disabled].contains(state) else { return }
        let id = begin(.loading)
        hasCheckedStatus = true
        do {
            let saved = try await session.identity()
            guard id == action else { return }
            identity = saved
            guard !cloud.http.offline() else { throw Issue.offlineMode }
            guard saved != nil else { state = .signedOut; return }
            let snapshot = try await session.status()
            guard id == action else { return }
            let updatedIdentity = try await session.identity()
            guard id == action else { return }
            status = snapshot
            identity = updatedIdentity
            state = .signedIn
            guard snapshot.deviceLimit != nil else { clearDevices(); return }
            if waitForDevices {
                await refreshDevices()
            } else {
                Task { [weak self] in
                    guard let self, id == self.action else { return }
                    await self.refreshDevices()
                }
            }
        } catch {
            if id == action { fail(error, fallback: email == nil ? .signedOut : .signedIn) }
        }
    }

    public func manage(open: @MainActor (URL) -> Bool) async {
        guard state == .signedIn, status?.canManage == true else { return }
        let id = begin(.loading)
        do {
            let url = try await session.portal()
            guard id == action else { return }
            guard !cloud.http.offline() else { throw Issue.offlineMode }
            guard open(url) else { throw Issue.unavailable }
            portalOpenedAt = now()
            state = .signedIn
        } catch {
            if id == action { fail(error, fallback: .signedIn) }
        }
    }

    public func requestRefund(reason: String = "") async {
        await changeRefund(withdraw: false, reason: reason)
    }

    public func withdrawRefund() async {
        await changeRefund(withdraw: true, reason: "")
    }

    private func changeRefund(withdraw: Bool, reason: String) async {
        let expected: Refund.State = withdraw ? .requested : .eligible
        guard state == .signedIn, status?.refund.state == expected else { return }
        let id = begin(.loading)
        do {
            let accepted = try await session.refund(withdraw: withdraw, reason: reason)
            guard id == action else { return }
            let updated = try await session.status()
            guard id == action else { return }
            status = updated
            state = .signedIn
            if !accepted && updated.refund.state == expected { issue = .unavailable }
        } catch {
            if id == action { fail(error, fallback: .signedIn) }
        }
    }

    /// Reopening a payment page also asks the server for a usable session.
    public func startPayment(_ plan: Plan, open: @MainActor (URL) -> Bool) async {
        guard [.signedIn, .awaitingPayment, .stillConfirming].contains(state), email != nil,
              let status, !status.isUnrecognized else { return }
        guard !cloud.http.offline() else { fail(Issue.offlineMode, fallback: .signedIn); return }
        let fallback = state
        portalOpenedAt = nil
        let id = begin(.startingPayment)
        do {
            var checkout = try await session.checkout(plan)
            guard id == action else { return }
            if checkout == .inProgress {
                try await sleep(1)
                guard id == action else { return }
                checkout = try await session.checkout(plan)
            }
            guard id == action else { return }
            switch checkout {
            case .inProgress:
                throw Issue.unavailable
            case .onHold:
                stopPayment()
                state = .signedIn
                await refreshStatus()
            case .subscribed:
                stopPayment()
                state = .signedIn
                await refreshStatus()
                if state == .signedIn, issue == nil, self.status?.isUnrecognized == false {
                    issue = .alreadySubscribed
                }
            case .pending:
                paymentPlan = plan
                previousEnd = status.availableUntil
                startPolling()
            case .page(let url):
                guard !cloud.http.offline() else { throw Issue.offlineMode }
                guard open(url) else { throw Issue.unavailable }
                paymentPlan = plan
                previousEnd = status.availableUntil
                openedAt = now()
                lastReturn = nil
                state = .awaitingPayment
            }
        } catch {
            if id == action { fail(error, fallback: fallback) }
        }
    }

    /// True means the caller can bring the page forward. A link supplies no payment information.
    @discardableResult
    public func handlePaymentReturn(_ event: PaymentEvent) -> Bool {
        guard email != nil, paymentPlan != nil || portalOpenedAt != nil else { return false }
        switch event {
        case .cancel:
            guard paymentPlan != nil else { return false }
            stopPayment()
            state = .signedIn
            issue = nil
            return false
        case .checkAgain:
            guard state == .stillConfirming else { return false }
        case .link, .becameActive:
            if case .link(let url) = event {
                guard url.scheme?.lowercased() == "capso", url.host?.lowercased() == "cloud" else { return false }
            }
            if let opened = portalOpenedAt, state == .signedIn {
                portalOpenedAt = nil
                guard (0..<1800).contains(now().timeIntervalSince(opened)) else { return false }
                Task { [weak self, action] in
                    guard let self, action == self.action else { return }
                    await self.refreshStatus()
                }
                if case .link = event { return true }
                return false
            }
            guard state == .awaitingPayment || state == .confirming else { return false }
            guard let openedAt, (0..<1800).contains(now().timeIntervalSince(openedAt)) else { return false }
            // Activation may arrive just before the URL. It starts the same poll,
            // but only a link consumes the right to bring settings forward.
            if case .link = event {
                if let lastReturn, now().timeIntervalSince(lastReturn) < 5 { return false }
                lastReturn = now()
            } else if state != .awaitingPayment {
                return false
            }
        }
        guard !cloud.http.offline() else {
            fail(Issue.offlineMode, fallback: .signedIn)
            return false
        }
        if state == .awaitingPayment || state == .stillConfirming { startPolling() }
        return state == .confirming
    }

    private func startPolling() {
        let id = begin(.confirming)
        let start = now()
        let limit: TimeInterval = 120
        // The deadline also bounds a request still in flight at the last poll.
        deadline = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(limit)) }
            catch { return }
            self?.timeOut(id)
        }
        // The account owns polling even after the settings view closes.
        polling = Task { [weak self, session, now, sleep] in
            while !Task.isCancelled, self?.action == id, now().timeIntervalSince(start) < limit {
                do {
                    let snapshot = try await session.status()
                    guard let self, self.action == id else { return }
                    guard !self.cloud.http.offline() else { throw Issue.offlineMode }
                    self.status = snapshot
                    self.issue = nil
                    if let end = snapshot.availableUntil, end > (self.previousEnd ?? .distantPast) {
                        self.stopPayment()
                        self.state = .signedIn
                        return
                    }
                } catch {
                    guard let self, self.action == id else { return }
                    self.fail(error, fallback: .confirming)
                    if self.state != .confirming { return }
                }
                let elapsed = now().timeIntervalSince(start)
                guard elapsed < limit else { break }
                do { try await sleep(min(elapsed < 20 ? 2 : 5, limit - elapsed)) }
                catch { return }
            }
            self?.timeOut(id)
        }
    }

    private func timeOut(_ id: Int) {
        guard id == action else { return }
        stopPolling()
        state = .stillConfirming
    }

    private func stopPolling() {
        action += 1
        deadline?.cancel()
        deadline = nil
        polling?.cancel()
        polling = nil
    }

    private func stopPayment() {
        stopPolling()
        portalOpenedAt = nil
        previousEnd = nil
        paymentPlan = nil
        openedAt = nil
        lastReturn = nil
    }

    private func reset() {
        transcriptCursors.removeAll()
        stopPayment()
        clearCode()
        status = nil
        hasCheckedStatus = false
        identity = nil
        clearDevices()
        selection = nil
        issue = nil
        state = .signedOut
    }

    public func signOut() async {
        guard state != .signingOut else { return }
        stopPayment()
        _ = begin(.signingOut)
        do {
            await uploads.cancelAll()
            try await session.signOut()
            reset()
        } catch {
            reset()
            issue = .storage
        }
    }
}
