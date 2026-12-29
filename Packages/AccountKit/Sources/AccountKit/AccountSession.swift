import Foundation
import SharedKit

struct Credentials: Codable, Sendable, Equatable {
    let accountID: UUID
    let email: String
    let refreshToken: String
}

protocol CredentialStore: Sendable {
    func installationID() throws -> UUID
    func load() throws -> Credentials?
    func save(_ credentials: Credentials) throws
    func delete() throws
}

struct AccountKeychain: CredentialStore {
    let helper: KeychainHelper
    private let item = "session"

    init(bundleIdentifier: String) {
        helper = KeychainHelper(service: bundleIdentifier + ".account")
    }

    func load() throws -> Credentials? {
        guard let string = try helper.get(account: item) else { return nil }
        return try JSONDecoder().decode(Credentials.self, from: Data(string.utf8))
    }

    func save(_ credentials: Credentials) throws {
        let data = try JSONEncoder().encode(credentials)
        try helper.set(String(decoding: data, as: UTF8.self), account: item)
    }

    func delete() throws {
        try helper.delete(account: item)
    }
}

/// The rotation task owns both the network request and the keychain write.
/// Waiters cannot observe a token before its replacement credentials are durable.
actor AccountSession {
    private struct Access: Sendable {
        let id = UUID()
        let token: String
        let expires: Date
    }

    private let auth: AuthClient
    private let cloud: CloudClient
    private let store: any CredentialStore
    private let now: @Sendable () -> Date
    private var credentials: Credentials?
    private var loaded = false
    private var access: Access?
    private var rotation: Task<Access, Error>?
    private var generation = 0
    private var signingOut = false
    private var refreshAfter: Date?
    private var pending: (login: Login, expiry: Date, list: DeviceList)?
    private let onRemoval: @Sendable () async -> Void

    init(auth: AuthClient, cloud: CloudClient, store: any CredentialStore, now: @escaping @Sendable () -> Date,
         onRemoval: @escaping @Sendable () async -> Void = {}) {
        self.onRemoval = onRemoval
        self.auth = auth
        self.cloud = cloud
        self.store = store
        self.now = now
    }

    func identity() throws -> (id: UUID, email: String)? {
        if !loaded {
            do { credentials = try store.load() }
            catch { throw CloudAccount.Issue.storage }
            loaded = true
        }
        return credentials.map { ($0.accountID, $0.email) }
    }

    func installationID() throws -> UUID {
        do { return try store.installationID() }
        catch { throw CloudAccount.Issue.storage }
    }

    func verify(email: String, code: String) async throws -> (id: UUID, email: String) {
        guard !signingOut, credentials == nil, pending == nil else { throw CancellationError() }
        let version = generation
        let installation = try Installation.scopedID(seed: installationID(), email: email)
        let (login, selection) = try await auth.verify(email: email, code: code, installation: installation)
        if let selection, version == generation, !signingOut {
            pending = (login, now().addingTimeInterval(login.expiresIn), selection)
            throw DeviceChoice(list: selection)
        }
        return try await finishLogin(login, version: version)
    }

    func replace(_ device: CloudDevice?, in list: DeviceList) async throws -> (id: UUID, email: String) {
        guard !signingOut, var candidate = pending, list == candidate.list, let challenge = list.challenge,
              list.full ? device.map(list.devices.contains) == true : device == nil else { throw CancellationError() }
        let version = generation
        if candidate.expiry.timeIntervalSince(now()) <= 60 {
            let updated = try await auth.refresh(candidate.login.refreshToken)
            guard generation == version, !signingOut else { throw CancellationError() }
            guard updated.user.id == candidate.login.user.id else { throw CloudAccount.Issue.sessionExpired }
            candidate.login = updated
            candidate.expiry = now().addingTimeInterval(updated.expiresIn)
            pending = candidate
        }
        if let next = try await auth.replace(device, challenge: challenge, token: candidate.login.accessToken) {
            guard generation == version, !signingOut else { throw CancellationError() }
            pending?.list = next
            throw DeviceChoice(list: next)
        }
        return try await finishLogin(candidate.login, version: version)
    }

    private func finishLogin(_ login: Login, version: Int) async throws -> (id: UUID, email: String) {
        do {
            guard version == generation, !signingOut else { throw CancellationError() }
            pending = nil
            _ = try install(login)
            generation += 1
            return (login.user.id, login.user.email)
        } catch {
            // Release a registration that couldn't be saved locally.
            await Task { [auth] in try? await auth.logout(login.accessToken) }.value
            throw error
        }
    }

    func devices(_ change: DeviceChange) async throws -> DeviceList {
        try await authorized { [cloud] in try await cloud.devices(change, token: $0) }
    }

    private func install(_ login: Login) throws -> Access {
        guard !login.user.email.isEmpty, !login.accessToken.isEmpty, !login.refreshToken.isEmpty,
              login.expiresIn > 0 else { throw CloudAccount.Issue.unavailable }
        let item = Credentials(accountID: login.user.id, email: login.user.email, refreshToken: login.refreshToken)
        do { try store.save(item) }
        catch {
            // Never replay an old refresh token after a successful rotation.
            try clear()
            throw CloudAccount.Issue.storage
        }
        let expiry = now().addingTimeInterval(login.expiresIn)
        let current = Access(token: login.accessToken, expires: expiry)
        credentials = item
        loaded = true
        access = current
        return current
    }

    private func clear() throws {
        generation += 1
        pending = nil
        credentials = nil
        access = nil
        refreshAfter = nil
        loaded = true
        do { try store.delete() }
        catch { throw CloudAccount.Issue.storage }
    }

    private func rotate(_ item: Credentials, version: Int) async throws -> Access {
        defer { rotation = nil }
        do {
            let login = try await auth.refresh(item.refreshToken)
            guard version == generation else { throw CancellationError() }
            guard login.user.id == item.accountID else { throw CloudAccount.Issue.sessionExpired }
            return try install(login)
        } catch let limit as CloudHTTP.RateLimit {
            if version == generation { refreshAfter = now().addingTimeInterval(limit.seconds) }
            throw CloudAccount.Issue.unavailable
        } catch CloudAccount.Issue.sessionExpired {
            if version == generation { try clear() }
            throw CloudAccount.Issue.sessionExpired
        }
    }

    private func current(rejecting rejected: UUID? = nil) async throws -> Access {
        if let rotation { return try await rotation.value }
        if let access, access.id != rejected, access.expires.timeIntervalSince(now()) > 60 { return access }
        guard try identity() != nil, let item = credentials else { throw CloudAccount.Issue.sessionExpired }
        let version = generation
        if let refreshAfter, refreshAfter > now() { throw CloudAccount.Issue.unavailable }
        refreshAfter = nil
        let task = Task { try await rotate(item, version: version) }
        rotation = task
        return try await task.value
    }

    struct UploadOwner: Equatable, Sendable {
        let id: UUID
        let generation: Int
    }

    // Uploads must never initiate a keychain lookup.
    func uploadOwner() throws -> UploadOwner {
        guard !signingOut, let credentials else { throw UploadError.notSignedIn }
        return UploadOwner(id: credentials.accountID, generation: generation)
    }

    func forUpload<T: Sendable>(_ owner: UploadOwner, perform: @Sendable (String) async throws -> T) async throws -> T {
        guard try uploadOwner() == owner else { throw UploadError.notSignedIn }
        do {
            let result = try await authorized(perform)
            guard try uploadOwner() == owner else { throw UploadError.notSignedIn }
            return result
        } catch CloudAccount.Issue.deviceRemoved {
            throw UploadError.notSignedIn
        } catch CloudAccount.Issue.unavailable {
            if let refreshAfter, refreshAfter > now() {
                throw UploadError.rateLimited(retryAfter: refreshAfter.timeIntervalSince(now()))
            }
            throw UploadError.unavailable
        }
    }

    private func isCurrent(_ version: Int) -> Bool {
        generation == version && !signingOut && credentials != nil
    }

    private func authorized<T: Sendable>(_ perform: @Sendable (String) async throws -> T) async throws -> T {
        let version = generation
        do {
            return try await CloudHTTP.$isCurrentAccount.withValue({ await self.isCurrent(version) }) {
                try await performAuthorized(perform)
            }
        } catch CloudAccount.Issue.deviceRemoved {
            guard generation == version, !signingOut else { throw CancellationError() }
            try? clear()
            await onRemoval()
            throw CloudAccount.Issue.deviceRemoved
        }
    }

    private func performAuthorized<T: Sendable>(_ perform: @Sendable (String) async throws -> T) async throws -> T {
        guard !signingOut else { throw CancellationError() }
        let version = generation
        let first = try await current()
        guard version == generation, !signingOut else { throw CancellationError() }
        do {
            return try await perform(first.token)
        } catch is Unauthorized {
            try Task.checkCancellation()
            guard version == generation, !signingOut else { throw CancellationError() }
            // A late 401 for an older access token can use the already rotated one.
            let retry = try await current(rejecting: first.id)
            guard version == generation, !signingOut else { throw CancellationError() }
            do { return try await perform(retry.token) }
            catch is Unauthorized { throw CloudAccount.Issue.unavailable }
        }
    }

    func status() async throws -> CloudAccount.Status {
        try await authorized { [cloud] token in try await cloud.status(token: token) }
    }

    func checkout(_ plan: CloudAccount.Plan) async throws -> CloudClient.Checkout {
        try await authorized { [cloud] token in try await cloud.checkout(plan, token: token) }
    }

    func portal() async throws -> URL {
        try await authorized { [cloud] token in try await cloud.portal(token: token) }
    }

    func refund(withdraw: Bool, reason: String) async throws -> Bool {
        try await authorized { [cloud] token in try await cloud.refund(withdraw: withdraw, reason: reason, token: token) }
    }

    func signOut() async throws {
        guard !signingOut else { return }
        signingOut = true
        defer { signingOut = false }
        if let pending {
            self.pending = nil
            generation += 1
            if !auth.http.offline() {
                var token = pending.login.accessToken
                if pending.expiry <= now(), let refreshed = try? await auth.refresh(pending.login.refreshToken),
                   refreshed.user.id == pending.login.user.id {
                    token = refreshed.accessToken
                }
                try? await auth.logout(token)
            }
            return
        }
        if !auth.http.offline(), let token = try? await current() {
            try? await auth.logout(token.token)
        }
        try clear()
    }
}
