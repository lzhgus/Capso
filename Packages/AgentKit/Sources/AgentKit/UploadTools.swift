import Foundation
import Synchronization

public struct UploadConsent: Sendable {
    public let agent: String
    public let file: URL
    public let duration: Double?
    let expires: ContinuousClock.Instant?
}

public enum AgentUploadFailure: String, Error, Sendable {
    case destination = "Select Capso Cloud in Cloud Share before requesting an upload."
    case signedOut = "Sign in to Capso Cloud before requesting an upload."
    case subscription = "An active subscription is required. Ask the user to check Cloud Share in Settings."
    case offline = "Uploads are disabled in Offline Mode. Ask the user to check settings."
    case unconfirmed = "The previous upload could not be verified in time. Ask the user to check Cloud Files. Do not upload another copy."
    case unavailable = "Upload unavailable. Ask the user to check Cloud Files before retrying."
    case analyzingBlur = "Blur analysis is still in progress. Try again later."
    case restricted = "Use an unedited screenshot or a reviewed recording created by this connection."
    case review = "Turn on Hide Credentials and finish recording. Only a checked, ready video can be uploaded."
    case changed = "The file or permission changed. Ask the user to review the capture."
    case recognition = "Credential detection failed. Ask the user to review the screenshot."
}

public protocol AgentUploadStaging: Sendable {
    var directory: URL { get }
}

/// Confirm the same submission without retaining the staged file. Only a
/// definitive negative from the server permits a new upload.
public struct PendingAgentUpload: Error {
    public let confirm: @MainActor @Sendable () async throws -> URL?
    public init(confirm: @escaping @MainActor @Sendable () async throws -> URL?) {
        self.confirm = confirm
    }
}

/// Only the published link is returned to the client.
public struct AgentUploadHost: Sendable {
    public typealias Progress = @Sendable (Int64, Int64) -> Void
    let stage: @Sendable () throws -> any AgentUploadStaging
    let enabled: @MainActor @Sendable () -> Bool
    let prepare: @MainActor @Sendable () async throws -> UUID
    public typealias Transfer = @MainActor @Sendable (
        _ owner: UUID, _ entry: UUID, _ file: URL, _ agent: String,
        _ cancelled: @escaping @Sendable () -> Void, _ progress: @escaping Progress
    ) async throws -> URL
    let upload: Transfer

    public init(stage: @escaping @Sendable () throws -> any AgentUploadStaging,
                enabled: @escaping @MainActor @Sendable () -> Bool,
                prepare: @escaping @MainActor @Sendable () async throws -> UUID,
                upload: @escaping Transfer) {
        self.stage = stage
        self.enabled = enabled
        self.prepare = prepare
        self.upload = upload
    }
}

/// Pin the exported inode before returning its path to a client. Do not follow
/// symlinks or rely on a modification date a caller could set back.
struct UploadFingerprint: Equatable, Sendable {
    private let device: dev_t
    private let inode: ino_t
    let size: off_t
    private let seconds: Int
    private let nanos: Int

    init(_ file: URL) throws {
        var info = stat()
        guard lstat(file.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size > 0
        else { throw AgentUploadFailure.changed }
        device = info.st_dev
        inode = info.st_ino
        size = info.st_size
        seconds = info.st_ctimespec.tv_sec
        nanos = info.st_ctimespec.tv_nsec
    }
}

struct ReviewedMovie: Sendable {
    let file: URL
    let fingerprint: UploadFingerprint
    let duration: Double
    let expires: ContinuousClock.Instant
}

/// A connection owns at most one live job per item. An approved transfer owns its snapshot even after disconnect.
actor UploadTools {
    let host: AgentUploadHost
    private var states: [UUID: State] = [:]
    private var closed = false
    private var denials = 0
    private var timeouts: [UUID: Int] = [:]
    private var awaitingConsent: UUID?

    init(_ host: AgentUploadHost) { self.host = host }

    // The main-thread cancel action and a late network response can race.
    // Set the intent synchronously before cancelling the request.
    private final class Transfer: Sendable {
        let values: Mutex<(sent: Int64, total: Int64, cancelled: Bool)>
        init(size: Int64) { values = Mutex((0, size, false)) }
    }

    private enum State {
        case waiting, uploading(Transfer), completed(URL), denied, blocked, cancelled
        case timeout(retry: ContinuousClock.Instant?), failed(AgentUploadFailure)
        case pending(PendingAgentUpload, AgentUploadFailure? = nil, retryAt: ContinuousClock.Instant? = nil)
        case confirming, unconfirmed

        var wasCancelled: Bool {
            if case .uploading(let transfer) = self { return transfer.values.withLock { $0.cancelled } }
            return false
        }

        func response() throws -> JSON {
            switch self {
            case .waiting:
                return try CaptureTools.content(["status": "waiting_for_confirmation"])
            case .uploading(let transfer):
                let (sent, total, cancelled) = transfer.values.withLock { $0 }
                if cancelled { return try State.cancelled.response() }
                return try CaptureTools.content(["status": "uploading", "sent_bytes": .integer(Int(sent)),
                                                 "total_bytes": .integer(Int(total))])
            case .completed(let url):
                return try CaptureTools.content(["status": "completed", "link": .string(url.absoluteString)])
            case .denied:
                return try CaptureTools.content(["status": "denied", "message": "The user declined. Ask the user before requesting another upload."], error: true)
            case .blocked:
                return try CaptureTools.content(["status": "denied", "message": "The user declined two uploads. Upload requests are blocked for this connection. Ask the user before reconnecting."], error: true)
            case .cancelled:
                return try CaptureTools.content(["status": "cancelled", "message": "The user cancelled this upload. Do not retry. The user will review any file already published."], error: true)
            case .unconfirmed:
                return try State.failed(.unconfirmed).response()
            case .pending(_, let failure?, _):
                return try State.failed(failure).response()
            case .pending, .confirming:
                return try CaptureTools.content(["status": "confirming", "message": "Checking the previous upload. Poll this id again in 2 seconds."])
            case .timeout(let retry):
                let next = retry == nil ? "This capture cannot be requested again on this connection."
                    : "Wait at least 60 seconds before retrying once."
                return try CaptureTools.content(["status": "timeout", "message": .string("Approval timed out. Nothing was uploaded. Ask the user if they are present first. " + next)], error: true)
            case .failed(let failure):
                return try CaptureTools.content(["status": "failed", "message": .string(failure.rawValue)], error: true)
            }
        }
    }

    func disconnect() { closed = true }

    private func poll(_ id: UUID, now: ContinuousClock.Instant) throws -> JSON? {
        if let state = states[id] {
            switch state {
            case .failed:
                // Deliver an asynchronous failure once. The next request starts fresh.
                states[id] = nil
            case .timeout(let retry?) where now >= retry:
                states[id] = nil
                return denials >= 2 ? try State.blocked.response() : nil
            case .pending(let receipt, let failure, let retryAt):
                if failure != nil {
                    states[id] = .pending(receipt, retryAt: retryAt)
                    break
                }
                if let retryAt, now < retryAt { break }
                states[id] = .confirming
                Task {
                    do {
                        if let url = try await receipt.confirm() { states[id] = .completed(url) }
                        else { states[id] = .failed(.unavailable) }
                    } catch AgentUploadFailure.unconfirmed { states[id] = .unconfirmed }
                    catch {
                        states[id] = .pending(receipt, error as? AgentUploadFailure,
                                              retryAt: now + .seconds(10))
                    }
                }
            default: break
            }
            return try state.response()
        }
        return denials >= 2 ? try State.blocked.response() : nil
    }

    func request(id: UUID, session: UUID, agent: String, identity: AgentIdentity,
                 approvals: ApprovalCenter, captures: CaptureTools, windows: WindowTools?,
                 recordings: RecordingTools?, connected: @escaping @Sendable () -> Bool) async throws -> JSON {
        if let response = try poll(id, now: approvals.now()) { return response }
        let screenshot = await windows?.created.contains(id) == true
        let movie: ReviewedMovie?
        do {
            if screenshot {
                movie = nil
            } else {
                guard let recordings else { throw AgentUploadFailure.restricted }
                movie = try await recordings.reviewedMovie(entry: id, session: session)
                guard try await captures.policy().hideCredentials else { throw AgentUploadFailure.review }
            }
        } catch let failure as AgentUploadFailure { return try State.failed(failure).response() }
        guard !closed, connected() else { throw AgentFailure.parentExited }
        if let response = try poll(id, now: approvals.now()) { return response }
        guard awaitingConsent == nil else {
            return try CaptureTools.content(["status": "failed", "message": "Another upload is awaiting approval. Wait for it before trying again."], error: true)
        }

        awaitingConsent = id
        states[id] = .waiting
        Task(priority: .utility) {
            defer { if awaitingConsent == id { awaitingConsent = nil } }
            do {
                let url = try await publish(id: id, movie: movie, session: session, agent: agent,
                                            identity: identity, approvals: approvals, captures: captures,
                                            recordings: recordings, connected: connected)
                if states[id]?.wasCancelled == true { states[id] = .cancelled; return }
                states[id] = .completed(url)
            } catch {
                if states[id]?.wasCancelled == true { states[id] = .cancelled; return }
                switch error {
                case AgentFailure.timeout:
                    timeouts[id, default: 0] += 1
                    states[id] = .timeout(retry: timeouts[id] == 1 ? approvals.now() + .seconds(60) : nil)
                case AgentFailure.userDenied:
                    denials += 1
                    states[id] = denials >= 2 ? .blocked : .denied
                case AgentFailure.recognition: states[id] = .failed(.recognition)
                case let receipt as PendingAgentUpload: states[id] = .pending(receipt)
                case let failure as AgentUploadFailure: states[id] = .failed(failure)
                default: states[id] = .failed(.unavailable)
                }
            }
        }
        return try State.waiting.response()
    }

    private func publish(id: UUID, movie: ReviewedMovie?, session: UUID, agent: String,
                         identity: AgentIdentity, approvals: ApprovalCenter, captures: CaptureTools,
                         recordings: RecordingTools?, connected: @escaping @Sendable () -> Bool) async throws -> URL {
        let policy = try await captures.policy()
        guard !closed, connected(), await host.enabled() else { throw AgentFailure.disabled }
        let account = try await host.prepare()
        let staging = try host.stage()
        defer { withExtendedLifetime(staging) {} }
        let file = staging.directory.appending(path: movie == nil ? "capture.png" : "video.mp4")
        let validate: @Sendable () async throws -> Void
        if let movie {
            guard policy.hideCredentials else { throw AgentUploadFailure.review }
            try FileManager.default.copyItem(at: movie.file, to: file)
            guard try UploadFingerprint(movie.file) == movie.fingerprint else { throw AgentUploadFailure.changed }
            validate = { [self] in
                if await closed || !connected() { return }
                guard let current = try await recordings?.reviewedMovie(entry: id, session: session),
                      current.fingerprint == movie.fingerprint else { throw AgentUploadFailure.changed }
            }
        } else {
            let (png, digest) = try await captures.uploadPNG(id, policy: policy)
            try png.write(to: file)
            validate = { try await captures.verifyOriginal(id, digest: digest) }
        }
        let fingerprint = try UploadFingerprint(file)
        guard !closed, connected(), await host.enabled(), try await captures.policy() == policy,
              try await approvals.stillApproved(session: session, identity: identity) else { throw AgentFailure.denied }
        let consent = UploadConsent(agent: agent, file: file, duration: movie?.duration, expires: movie?.expires)
        try await approvals.approveUpload(consent, session: session, identity: identity, connected: connected)

        // Never reopen a caller-supplied path. The private copy shown in the
        // panel stays pinned through completion, including after a disconnect.
        try await validate()
        guard try await captures.policy() == policy, await host.enabled(),
              try UploadFingerprint(file) == fingerprint else { throw AgentUploadFailure.changed }
        awaitingConsent = nil
        let transfer = Transfer(size: fingerprint.size)
        states[id] = .uploading(transfer)
        return try await host.upload(account, id, file, agent, {
            transfer.values.withLock { $0.cancelled = true }
        }) { sent, total in
            transfer.values.withLock {
                guard sent > $0.sent else { return }
                $0.sent = sent
                $0.total = total
            }
        }
    }
}
