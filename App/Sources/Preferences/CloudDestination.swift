import AccountKit
import AppKit
import ShareKit
import SharedKit
import SwiftUI
import UniformTypeIdentifiers

extension ShareCoordinator {
    func automaticallyUploads(_ settings: AppSettings) -> Bool {
        if let cloud = destination as? CloudDestination { return cloud.access.automatic }
        return settings.cloudShareAutoUploadEnabled
    }
}

/// Each transfer retains its original destination even if the selection changes.
@MainActor
final class CloudDestination: ShareDestination {
    let access: CloudAccess
    private let account: CloudAccount
    private weak var history: HistoryCoordinator?

    init(access: CloudAccess, account: CloudAccount, history: HistoryCoordinator?) {
        self.access = access
        self.account = account
        self.history = history
    }

    // History predates destination metadata. Share IDs are 22 URL-safe characters
    // under /s/, disjoint from the seven-character keys generated for own storage.
    nonisolated static func isShareLink(_ link: URL) -> Bool {
        link.scheme == "https" && link.host != nil &&
            link.path().wholeMatch(of: /\/s\/[A-Za-z0-9_-]{22}/) != nil
    }

    nonisolated func publicURL(for key: String) -> URL? { nil }

    func validateConfig() async throws {
        try await account.restoreUploadSession()
    }

    func upload(file: URL, key: String, contentType: String, events: UploadEvents) async throws -> URL {
        let activity = UploadActivity.current
        let automatic = activity?.automatic == true
        let notices = access.notices
        if !automatic { notices.reset() }
        do {
            try await account.restoreUploadSession()
            let reviews = access.reviews(for: account)
            let png: Conversion?
            switch contentType {
            case "image/heic", "image/heif": png = try await Self.convertHEIC(file)
            case "image/png", "image/jpeg", "image/gif", "video/mp4", "video/quicktime": png = nil
            default: throw UploadError.invalidFile
            }
            defer { withExtendedLifetime(png) {} }
            func transfer() async throws -> UploadResult {
                try await account.upload(file: png?.file ?? file, contentType: png == nil ? contentType : "image/png",
                                         history: activity?.history, editedImage: activity?.editedImage,
                                         progress: { events.report(sent: $0, total: $1) },
                                         linkReady: { await events.linkReady($0) }, waiting: { waiting in
                    await activity?.networkWait(waiting)
                })
            }
            let result: UploadResult
            do { result = try await transfer() }
            catch UploadError.tooManyUploads {
                let confirmed = await access.recoverPending(account: account, history: history)
                try Task.checkCancellation()
                let released = await account.cancelAbandonedUploads { [weak history] item in
                    history?.uploadIsObsolete(item) == true
                }
                guard released || confirmed else { throw UploadError.tooManyUploads }
                result = try await transfer()
            }
            notices.reset()
            if let owner = account.accountID { activity?.cloudFile = (owner, result.id) }
            events.published(cancellationRequested: result.cancellationRequested, onLateCancel: { [account, weak history] in
                activity?.publishedAfterCancel = true
                notices.published(result, account: account, history: history, reviews: reviews)
            }, discard: { [account] in try? await account.deleteFile(result.id) })
            return result.link
        } catch let error as UploadError {
            if error == .completionPending { access.checkPending() }
            let show = notices.shouldShow(error, automatic: automatic)
            if error == .offlineMode { throw ShareError.offline }
            var problem: CloudUploadProblem
            if !show, error == .accessRequired, let previous = notices.accessProblem {
                // Reuse the explanation without another status request for every capture.
                problem = previous
            } else {
                var status = account.status
                var disabled = false
                if show, access.selected, error == .fileTooLarge || error == .accessRequired {
                    do { status = try await account.uploadStatus() }
                    catch CloudAccount.Issue.disabled { disabled = true }
                    catch { status = nil }
                }
                try Task.checkCancellation()
                problem = CloudUploadProblem(error, status: status, disabled: disabled)
                if automatic, show, error == .accessRequired { notices.accessProblem = problem }
            }
            problem.markerOnly = !show && activity?.backgroundNotices == nil
            activity?.cloudProblem = problem
            throw ShareError.unknown(problem.message)
        }
    }

    // AccountKit owns cancellation and identifies completed files by ID.
    // Never interpret a random coordinator key as a file ID.
    func delete(key: String) async throws {}

    func delete(links: Set<URL>, onMissing: () throws -> Void = { throw UploadError.invalidFile }) async throws {
        guard !links.isEmpty else { return }
        guard links.allSatisfy(Self.isShareLink) else { throw UploadError.invalidFile }
        try await account.restoreUploadSession()
        let reviews = access.reviews(for: account)
        try await account.deleteFiles(matching: links, onMissing: onMissing) { reviews?.resolve($0) }
    }

    struct Conversion: Sendable {
        let staging: UploadStaging
        var file: URL { staging.directory.appending(path: "converted.png") }
    }

    nonisolated static func convertHEIC(_ url: URL) async throws -> Conversion {
        try Task.checkCancellation()
        let result = Conversion(staging: try UploadStaging())
        guard let input = CGImageSourceCreateWithURL(url as CFURL, nil),
              let image = CGImageSourceCreateImageAtIndex(input, 0, nil),
              let output = CGImageDestinationCreateWithURL(result.file as CFURL, UTType.png.identifier as CFString, 1, nil)
        else { throw UploadError.invalidFile }
        try Task.checkCancellation()
        CGImageDestinationAddImage(output, image, nil)
        guard CGImageDestinationFinalize(output) else { throw UploadError.localStorage }
        try Task.checkCancellation()
        return result
    }
}

struct CloudUploadProblem: Equatable {
    enum Action: Equatable {
        case signIn, subscribe, renew, files, manage

        var title: String {
            switch self {
            case .signIn: String(localized: "Sign In…")
            case .subscribe: String(localized: "Subscribe…")
            case .renew: String(localized: "Subscribe Again")
            case .manage: String(localized: "Manage…")
            case .files: String(localized: "Manage Files…")
            }
        }

        @MainActor func open() {
            CloudAccess.shared.showingFiles = self == .files
            NotificationCenter.default.post(name: .openScreenshotSettings, object: PreferencesTab.cloud)
        }
    }

    let message: String
    var markerOnly = false
    private(set) var action: Action?

    static func ended(_ until: Date?, deleteAfter: Date? = nil, now: Date = .now) -> String {
        if let until, !CloudFileList.linksActive(until: until, now: now) {
            let date = until.formatted(date: .abbreviated, time: .omitted)
            let stopped = String(localized: "Links stopped working on \(date).")
            let next: String
            if let deleteAfter, deleteAfter > now {
                let start = deleteAfter.formatted(date: .abbreviated, time: .omitted)
                next = String(localized: "File cleanup starts no earlier than \(start). Renew to restore your links and keep your files.")
            } else if deleteAfter != nil {
                next = String(localized: "Files may already have been removed. Renew to restore links to any that remain.")
            } else {
                next = String(localized: "Files will be removed later. Renew to restore links to files that are still stored.")
            }
            return stopped + " " + next
        }

        let cleanup: String
        if let deleteAfter {
            let date = deleteAfter.formatted(date: .abbreviated, time: .omitted)
            cleanup = String(localized: "File cleanup starts no earlier than \(date). Renew to keep your files.")
        } else {
            cleanup = String(localized: "Files will be removed later. Renew to keep them.")
        }
        guard let until else { return cleanup }
        let date = until.formatted(date: .abbreviated, time: .omitted)
        return String(localized: "Links work until \(date).") + " " + cleanup
    }

    init(_ error: UploadError, status: CloudAccount.Status?, disabled: Bool = false) {
        if disabled {
            message = String(localized: "This account is disabled.")
            return
        }
        switch error {
        case .notSignedIn:
            message = String(localized: "Sign in to upload to Capso Cloud.")
            action = .signIn
        case .quotaExceeded:
            message = String(localized: "Capso Cloud is full.")
            action = .files
        case .fileTooLarge:
            if let limit = status?.storage?.maxFileBytes {
                message = String(localized: "This file exceeds the upload limit of \(cloudSize(limit)).")
            } else {
                message = String(localized: "This file exceeds the upload limit.")
            }
        case .accessRequired:
            if CloudPage(state: .signedIn, status: status).ended {
                message = String(localized: "Subscription ended") + "\n" + Self.ended(status?.storage?.linksUntil, deleteAfter: status?.storage?.deleteAfter)
                action = .renew
            } else if status?.problem == .onHold {
                message = String(localized: "Your subscription is on hold.")
                action = .manage
            } else if status?.isUnrecognized == true {
                message = String(localized: "Update Capso to see your subscription.")
            } else {
                message = String(localized: "Subscribe to upload to Capso Cloud.")
                action = .subscribe
            }
        case .tooManyUploads, .busy:
            message = String(localized: "Too many uploads in progress. Try again later.")
        case .dailyUploadLimit:
            message = String(localized: "Daily upload limit reached. Try again tomorrow.")
        case .rateLimited(let seconds):
            let now = Date()
            message = CloudCodeDeadlines.retryMessage(until: seconds.map { now.addingTimeInterval($0) }, now: now)
                ?? String(localized: "Too many attempts. Try again in a few minutes.")
        case .completionPending:
            message = String(localized: "Upload not confirmed yet. Check Cloud Files.")
            action = .files
        case .offlineMode: message = String(localized: "Cloud Share is disabled in Offline Mode.")
        case .invalidFile: message = String(localized: "This file can’t be uploaded.")
        case .diskFull: message = String(localized: "Free up space on this Mac and try again.")
        case .sourceChanged, .sourceUnavailable: message = String(localized: "The original file changed or is missing.")
        case .localStorage: message = String(localized: "Couldn’t save upload progress on this Mac.")
        case .maintenance, .unavailable, .invalidResponse, .expired:
            message = String(localized: "The server couldn’t complete the request. Try again.")
        }
    }
}

extension CloudAccess {
    // History has no owner metadata. Describe only the account already open in memory.
    nonisolated static func shouldWarnOnCopy(_ link: String, state: CloudAccount.State?,
                                             status: CloudAccount.Status?, now: Date = .now) -> Bool {
        guard let url = URL(string: link), CloudDestination.isShareLink(url), let state else { return false }
        return CloudFileList.linksOff(status, state: state, now: now)
    }

    func copyHistoryLink(_ link: String, to board: NSPasteboard) {
        board.clearContents()
        guard board.setString(link, forType: .string),
              Self.shouldWarnOnCopy(link, state: openedAccount?.state, status: openedAccount?.status) else { return }
        let action = CloudUploadProblem.Action.renew
        notices.present(String(localized: "Link copied. Links from your current Capso Cloud account are off right now."),
                        actions: [(action.title, { @MainActor in action.open() })])
    }
}

extension UploadActivity {
    func networkWait(_ waiting: Bool) {
        waitingCount += waiting ? 1 : -1
        if !self.waiting { dismissedWait = false }
    }
}

struct UploadWaitBadge: View {
    let dismiss: () -> Void

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            Text("Waiting for network. The upload will continue.")
            Button(action: dismiss) { Image(systemName: "xmark") }.buttonStyle(.plain)
        }
        .font(.system(size: 12))
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(.regularMaterial, in: Capsule())
    }
}

extension UploadResult.Kind {
    var label: String {
        switch self {
        case .originalRecording: String(localized: "Original recording")
        case .editedRecording: String(localized: "Edited recording")
        case .recording: String(localized: "Recording")
        case .originalScreenshot: String(localized: "Original screenshot")
        case .editedScreenshot: String(localized: "Edited screenshot")
        case .screenshot: String(localized: "Screenshot")
        case .gif: "GIF"
        }
    }
}

@MainActor
final class CloudUploadNotices {
    private enum Reason: Hashable { case signIn, access, storage, pending, rate, maintenance }
    private var shown = Set<Reason>()
    private var dailyLimitDay: Int?
    fileprivate var accessProblem: CloudUploadProblem?
    typealias Action = (String, @MainActor () -> Void)
    private var toast: ToastWindow?
    private let show: ((String, [Action]) -> Void)?

    init(show: ((String, [Action]) -> Void)? = nil) {
        self.show = show
    }

    func reset() {
        shown.removeAll()
        dailyLimitDay = nil
        accessProblem = nil
    }

    func spaceFreed() { shown.remove(.storage) }

    func statusChanged(_ status: CloudAccount.Status?) {
        guard let status else { return }
        shown.remove(.signIn)
        shown.remove(.maintenance)
        if status.availableUntil != nil {
            shown.remove(.access)
            accessProblem = nil
        }
        if let usage = status.storage {
            if usage.usedBytes < usage.quotaBytes - usage.reservedBytes { spaceFreed() }
            if usage.reservedBytes == 0 { shown.remove(.pending) }
        }
    }

    func shouldShow(_ error: UploadError, automatic: Bool, now: Date = .now) -> Bool {
        guard automatic else { reset(); return true }
        let reason: Reason
        switch error {
        case .notSignedIn: reason = .signIn
        case .accessRequired: reason = .access
        case .quotaExceeded: reason = .storage
        case .tooManyUploads: reason = .pending
        case .rateLimited: reason = .rate  // Retry-After changes throughout the same restriction.
        case .maintenance: reason = .maintenance
        case .dailyUploadLimit:
            // Upload reservations reset at UTC midnight, independent of the Mac's time zone.
            let day = Int(now.timeIntervalSince1970 / 86_400)
            guard dailyLimitDay != day else { return false }
            dailyLimitDay = day
            return true
        default: return true
        }
        return shown.insert(reason).inserted
    }

    func published(_ result: UploadResult, account: CloudAccount, history: HistoryCoordinator?,
                   reviews: UploadReviews? = nil, unattached: Bool = false) {
        reviews?.add(result.id, kind: result.kind)
        let owner = account.accountID
        let message = !unattached
            ? String(localized: "The upload finished before it could be cancelled.")
            : String(localized: "The file is public, but its link couldn’t be added to history.")
        present("\(result.kind.label) · \(cloudSize(result.bytes)) — \(message)", actions: [
            (String(localized: "Keep"), { @MainActor [weak self] in
                self?.toast?.close()
                reviews?.resolve(result.id)
            }),
            (String(localized: "Delete"), { @MainActor [weak self, weak history] in
                self?.toast?.close()
                Task {
                    do {
                        guard let owner, account.accountID == owner else { throw UploadError.notSignedIn }
                        try await account.deleteFile(result.id)
                        reviews?.resolve(result.id)
                        history?.removeUploadedLink(result.link)
                        self?.spaceFreed()
                    } catch {
                        self?.present(String(localized: "File not deleted. Try again in Cloud Files."), actions: [
                            (String(localized: "Manage Files…"), { @MainActor in
                                CloudUploadProblem.Action.files.open()
                            })
                        ])
                    }
                }
            })
        ])
    }

    func present(_ message: String, actions: [Action]) {
        if let show { show(message, actions); return }
        toast?.close()
        toast = ToastWindow(message: message, icon: "exclamationmark.triangle.fill", iconColor: .systemOrange,
                            actions: actions)
        toast?.show(autoDismissAfter: 15, withoutActivation: true)
    }
}
