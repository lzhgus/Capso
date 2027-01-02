import Foundation

struct Login: Decodable, Sendable {
    struct User: Decodable, Sendable {
        let id: UUID
        let email: String
    }
    let user: User
    let accessToken: String
    let refreshToken: String
    let expiresIn: TimeInterval
}

func decode<T: Decodable>(_ data: Data) throws -> T {
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .custom { decoder in
        let value = try decoder.singleValueContainer().decode(String.self)
        if let date = try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(value) { return date }
        return try Date.ISO8601FormatStyle().parse(value)
    }
    decoder.keyDecodingStrategy = .convertFromSnakeCase
    guard let value = try? decoder.decode(T.self, from: data) else { throw CloudAccount.Issue.unavailable }
    return value
}

struct AuthClient: Sendable {
    let config: CloudConfiguration
    let http: CloudHTTP

    func verify(email: String, code: String, installation: UUID) async throws -> (Login, DeviceList?) {
        let (data, status) = try await http.request(.verify, url: config.server.appending(path: "auth/v1/verify"),
            body: ["email": email, "token": code, "installation_id": installation.uuidString, "name": Installation.name])
        switch status {
        case 200: return (try decode(data), nil)
        case 409:
            struct Reason: Decodable { let code: String }
            let reason: Reason = try decode(data)
            let list: DeviceList = try decode(data)
            guard reason.code == "device_limit_reached", list.challenge != nil else { throw CloudAccount.Issue.unavailable }
            return try (decode(data), list)
        case 403:
            struct Denial: Decodable { let code: String }
            if (try? decode(data) as Denial)?.code == "disabled" { throw CloudAccount.Issue.disabled }
            throw CloudAccount.Issue.invalidCode
        case 400, 422: throw CloudAccount.Issue.invalidCode
        default: throw CloudAccount.Issue.unavailable
        }
    }

    func refresh(_ token: String) async throws -> Login {
        let url = config.server.appending(path: "auth/v1/token")
        let (data, status) = try await http.request(.refresh, url: url, body: ["refresh_token": token])
        if status == 200 { return try decode(data) }
        struct Failure: Decodable { let code: String?; let maintenance: Bool? }
        let failure: Failure? = try? decode(data)
        if status == 503, failure?.maintenance == true { throw UploadError.maintenance }
        if status == 401, failure?.code == "session_expired" {
            throw CloudAccount.Issue.sessionExpired
        }
        throw CloudAccount.Issue.unavailable
    }

    func logout(_ token: String) async throws {
        let url = config.server.appending(path: "auth/v1/logout")
        let (_, status) = try await http.request(.logout, url: url, token: token)
        guard (200..<300).contains(status) else { throw CloudAccount.Issue.unavailable }
    }
}

struct CloudClient: Sendable {
    enum Checkout: Sendable, Equatable {
        case page(URL), subscribed, pending, inProgress, onHold
    }

    let config: CloudConfiguration
    let http: CloudHTTP

    func sendCode(to email: String) async throws {
        let (data, status) = try await http.request(.sendCode, url: config.server.appending(path: "otp"),
                                                body: ["email": email])
        if status == 400 { throw CloudAccount.Issue.invalidEmail }
        if status == 429 {
            struct Limit: Decodable { let code: String }
            let limit: Limit = try decode(data)
            if limit.code == "daily_limit" { throw CloudAccount.Issue.dailyLimit }
        }
        guard status == 202 else { throw CloudAccount.Issue.unavailable }
    }

    func status(token: String) async throws -> CloudAccount.Status {
        let (data, status) = try await http.request(.status, url: config.server.appending(path: "status"), token: token)
        try validate(status)
        struct Snapshot: Decodable {
            let availableUntil: String?
            let autoRenew: Bool
            let deviceLimit: Int?
            let plan: String?
            let problem: String?
            let canManage: Bool?
            let offers: [String]?
            struct Refund: Decodable {
                let state: String?
                let until: String?
                let days: Int?
                let replyDays: Int?
                let arrivalDays: Int?
            }
            let refund: Refund?
            struct Storage: Decodable {
                let supportsTranscript: Bool?
                let usedBytes, reservedBytes, quotaBytes, maxFileBytes: Int64
                let linksUntil, deleteAfter: String?
                let deviceLimit: Int?
            }
            struct Usage: Decodable { let storage: Storage? }
        }
        let snapshot: Snapshot = try decode(data)
        func parse(_ value: String) throws -> Date {
            if let date = try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(value) { return date }
            guard let date = try? Date.ISO8601FormatStyle().parse(value) else { throw CloudAccount.Issue.unavailable }
            return date
        }
        let plan = snapshot.plan.flatMap(CloudAccount.Plan.init(rawValue:))
        let problem = snapshot.problem.flatMap(CloudAccount.Problem.init(rawValue:))
        let refund = snapshot.refund
        let refundState = refund?.state.flatMap(CloudAccount.Refund.State.init(rawValue:))
        let offers = (snapshot.offers ?? []).compactMap(CloudAccount.Offer.init(rawValue:))
        let canManage = snapshot.canManage ?? false
        // Only unknown problems and refund states can change how we present
        // the rest of the subscription. Ignore unfamiliar plans and offers individually.
        guard snapshot.problem == nil || problem != nil,
              refund == nil || refundState != nil else {
            return .init(unrecognizedWithManagement: canManage)
        }
        // A malformed usage report must not hide subscription or refund actions.
        let usage: Snapshot.Usage? = try? decode(data)
        let storage = usage?.storage.flatMap { value -> CloudAccount.Storage? in
            guard value.usedBytes >= 0, value.reservedBytes >= 0, value.quotaBytes > 0,
                  value.maxFileBytes > 0 else { return nil }
            return .init(supportsTranscript: value.supportsTranscript == true,
                         usedBytes: value.usedBytes, reservedBytes: value.reservedBytes,
                         quotaBytes: value.quotaBytes, maxFileBytes: value.maxFileBytes,
                         linksUntil: value.linksUntil.flatMap { try? parse($0) },
                         deleteAfter: value.deleteAfter.flatMap { try? parse($0) })
        }
        return try .init(availableUntil: snapshot.availableUntil.map(parse), autoRenew: snapshot.autoRenew,
                         plan: plan, problem: problem, canManage: canManage, offers: offers,
                         refund: .init(state: refundState ?? .none, until: refund?.until.map(parse),
                                       days: refund?.days, replyDays: refund?.replyDays, arrivalDays: refund?.arrivalDays),
                         storage: storage, deviceLimit: snapshot.deviceLimit ?? usage?.storage?.deviceLimit)
    }

    func files(cursor: UUID?, token: String, reportMissingCursor: Bool = false) async throws -> CloudFilePage {
        var url = config.server.appending(path: "files")
        if let cursor { url.append(queryItems: [.init(name: "cursor", value: cursor.uuidString)]) }
        let (data, status) = try await http.request(.files, url: url, token: token)
        if reportMissingCursor, cursor != nil, status == 404 { throw UploadError.invalidFile }
        try validate(status)
        let page: CloudFilePage = try decode(data)
        for file in page.items {
            if let link = file.link {
                guard link.scheme == "https", link.host != nil, link.user == nil, link.password == nil else {
                    throw CloudAccount.Issue.unavailable
                }
            }
        }
        return page
    }

    func deleteFile(_ id: UUID, token: String) async throws {
        let url = config.server.appending(path: "files").appending(path: id.uuidString)
        let (data, status) = try await http.request(.deleteFile, url: url, token: token)
        try validate(status)
        struct Result: Decodable { let deleted: Bool }
        guard try (decode(data) as Result).deleted else { throw CloudAccount.Issue.unavailable }
    }

    func checkout(_ plan: CloudAccount.Plan, token: String) async throws -> Checkout {
        let (data, status) = try await http.request(.checkout, url: config.server.appending(path: "checkout"),
                                                    body: ["plan": plan.rawValue], token: token)
        if status == 409 {
            struct Conflict: Decodable { let code: String }
            let conflict: Conflict = try decode(data)
            switch conflict.code {
            case "subscribed": return .subscribed
            case "payment_on_hold": return .onHold
            case "payment_pending": return .pending
            case "in_progress": return .inProgress
            default: throw CloudAccount.Issue.unavailable
            }
        }
        try validate(status)
        return .page(try pageURL(data))
    }

    func portal(token: String) async throws -> URL {
        let (data, status) = try await http.request(.portal, url: config.server.appending(path: "portal"), token: token)
        try validate(status)
        return try pageURL(data)
    }

    func refund(withdraw: Bool, reason: String, token: String) async throws -> Bool {
        let note = reason.trimmingCharacters(in: .whitespacesAndNewlines)
        let body = note.isEmpty ? [:] : ["reason": String(note.prefix(500))]
        let (_, status) = try await http.request(withdraw ? .withdrawRefund : .requestRefund,
            url: config.server.appending(path: "refund"), body: withdraw ? nil : body, token: token)
        // A provider update can fail after the database has already accepted the request.
        if status == 409 || status == 503 { return false }
        try validate(status)
        return true
    }

    private func pageURL(_ data: Data) throws -> URL {
        struct Page: Decodable { let url: URL }
        let page: Page = try decode(data)
        guard page.url.scheme == "https", page.url.host != nil, page.url.user == nil,
              page.url.password == nil else { throw CloudAccount.Issue.unavailable }
        return page.url
    }

    private func validate(_ status: Int) throws {
        switch status {
        case 200: break
        case 401: throw Unauthorized()
        case 403: throw CloudAccount.Issue.disabled
        default: throw CloudAccount.Issue.unavailable
        }
    }
}

struct Unauthorized: Error {}
