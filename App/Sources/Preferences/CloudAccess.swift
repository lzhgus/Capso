import AccountKit
import Foundation
import Observation
import SharedKit
import ShareKit

/// Keep one session across settings windows and uploads.
@Observable @MainActor
final class CloudAccess {
    static let shared = CloudAccess(configuration: buildConfiguration, enabled: true)

    nonisolated private static var buildConfiguration: CloudConfiguration? {
        #if DEBUG || CAPSO_DEV_PREVIEW
        configuration(in: .main, development: true,
                      previewEnabled: UserDefaults.standard.bool(forKey: "CloudPreviewEnabled"))
        #else
        configuration(in: .main, development: false, previewEnabled: false)
        #endif
    }

    // Development builds must never fall back to the release origin.
    nonisolated static func configuration(in bundle: Bundle, development: Bool,
                                          previewEnabled: Bool) -> CloudConfiguration? {
        guard let origin = bundle.infoDictionary?["CapsoCloudURL"] as? String else { return nil }
        let production = origin == "https://api.awesomemacapp.com"
        let allowed = development ? previewEnabled && !production : production
        guard allowed else { return nil }
        return CloudConfiguration(bundle: bundle)
    }

    nonisolated static func cleanLocalFiles() {
        guard let config = buildConfiguration, let id = Bundle.main.bundleIdentifier else { return }
        CloudAccount.cleanupUploads(configuration: config, bundleID: id)
    }

    private let defaults: UserDefaults
    @ObservationIgnored lazy var transcripts = TranscriptAccess(cloud: self, defaults: defaults)
    private(set) var selected: Bool
    var automatic: Bool {
        didSet { defaults.set(automatic, forKey: "CapsoCloudAutoUpload") }
    }
    private(set) var hasLocalAccount: Bool
    var showingFiles = false
    @ObservationIgnored private var reviewStore: UploadReviews?
    private var pending: Task<Void, Never>?
    @ObservationIgnored private var pageCheck: Task<Void, Never>?
    @ObservationIgnored private var lastPageCheck: ContinuousClock.Instant?
    let notices: CloudUploadNotices
    private let configuration: CloudConfiguration?
    private(set) var openedAccount: CloudAccount?

    init(configuration: CloudConfiguration?, enabled: Bool, defaults: UserDefaults = .standard,
         notices: CloudUploadNotices = CloudUploadNotices(), account: CloudAccount? = nil) {
        self.openedAccount = account
        hasLocalAccount = defaults.bool(forKey: "CapsoCloudHasAccount")
        self.notices = notices
        self.defaults = defaults
        self.configuration = enabled ? configuration : nil
        selected = enabled && configuration != nil && defaults.bool(forKey: "UploadToCapsoCloud")
        automatic = defaults.bool(forKey: "CapsoCloudAutoUpload")
        if let account { transcripts.observe(account) }
    }

    var isAvailable: Bool { configuration != nil }

    // Keep the entry available after remote sign-out. Only explicit sign-out removes it.
    func rememberAccount(_ present: Bool) {
        guard present != hasLocalAccount else { return }
        hasLocalAccount = present
        if present { defaults.set(true, forKey: "CapsoCloudHasAccount") }
        else { defaults.removeObject(forKey: "CapsoCloudHasAccount") }
    }

    var showsAccountEntry: Bool {
        isAvailable && !selected && (hasLocalAccount || openedAccount?.email != nil)
    }

    @discardableResult
    func visitSettings(_ tab: PreferencesTab, offline: Bool) -> Task<Void, Never>? {
        guard !offline, isAvailable else { return nil }
        if tab == .cloudShare {
            guard selected, hasLocalAccount || openedAccount?.email != nil else { return nil }
        } else if tab != .cloud { return nil }
        return refreshAccountPage()
    }

    func openPage() -> CloudAccount? {
        if openedAccount == nil, let account = CloudAccount(configuration: configuration) {
            openedAccount = account
            transcripts.observe(account)
        }
        return openedAccount
    }

    // Let a check finish even if SwiftUI removes the page during a quick tab switch.
    @discardableResult
    func refreshAccountPage(now: ContinuousClock.Instant = .now) -> Task<Void, Never>? {
        if let pageCheck { return pageCheck }
        guard isAvailable, let account = openPage() else { return nil }
        if let lastPageCheck, now - lastPageCheck < .seconds(3) { return nil }
        lastPageCheck = now
        let check = Task {
            defer { pageCheck = nil }
            await account.refreshStatus(waitForDevices: false)
        }
        pageCheck = check
        return check
    }

    func select(_ enabled: Bool) {
        guard isAvailable, selected != enabled else { return }
        selected = enabled
        defaults.set(enabled, forKey: "UploadToCapsoCloud")
        if !enabled { pending?.cancel(); pending = nil }
        notices.reset()
    }

    func destination(offline: Bool, history: HistoryCoordinator?) -> CloudDestination? {
        guard selected, !offline, let account = openPage() else { return nil }
        return CloudDestination(access: self, account: account, history: history)
    }

    // Session restoration is owned by the caller. Looking up the badge never
    // reads credentials, starts a network request or reads another user's IDs.
    func reviews(for account: CloudAccount) -> UploadReviews? {
        guard selected else { return nil }
        return settingsReviews(for: account)
    }

    func settingsReviews(for account: CloudAccount) -> UploadReviews? {
        guard let id = account.accountID else { return nil }
        if reviewStore?.owner != id {
            reviewStore = UploadReviews(owner: id, defaults: defaults)
        }
        return reviewStore
    }

    @discardableResult
    func recoverPending(account: CloudAccount, history: HistoryCoordinator?) async -> Bool {
        guard let reviews = reviews(for: account) else { return false }
        let results = await account.confirmPendingUploads()
        for result in results {
            let attached = await history?.recoverUpload(result) == true
            if attached { history?.recoverTranscript(result, access: self) }
            if !attached || result.cancellationRequested {
                notices.published(result, account: account, history: history, reviews: reviews,
                                  unattached: !result.cancellationRequested)
            }
        }
        return !results.isEmpty
    }

    func checkPending() {
        guard selected, let account = openedAccount, !NetworkPolicy.process.isOffline,
              !NetworkPolicy().isOffline else { return }
        pending?.cancel()
        pending = Task(priority: .utility) {
            guard selected, !Task.isCancelled, (try? await account.restoreUploadSession()) != nil,
                  selected, !Task.isCancelled else { return }
            await transcripts.restore(account)
            guard selected, !Task.isCancelled else { return }
            await recoverPending(account: account, history: AppDelegate.shared?.historyCoordinator)
        }
    }

    /// Always consume cloud URLs before automation, even when Cloud is disabled.
    func route(_ urls: [URL], showSettings: () -> Void) -> [URL] {
        urls.filter { url in
            guard url.scheme?.lowercased() == "capso", url.host?.lowercased() == "cloud" else { return true }
            if openedAccount?.handlePaymentReturn(.link(url)) == true { showSettings() }
            return false
        }
    }

    func becameActive() {
        openedAccount?.handlePaymentReturn(.becameActive)
    }
}

/// Store only file IDs and version labels. Unseen pages and uploads published during pagination
/// must survive until the user acts or a complete listing confirms their absence.
@MainActor @Observable
final class UploadReviews {
    let owner: UUID
    private let defaults: UserDefaults
    private let key: String
    private(set) var kinds: [UUID: UploadResult.Kind] {
        didSet {
            guard oldValue != kinds else { return }
            let values = Dictionary(uniqueKeysWithValues: kinds.map { ($0.key.uuidString, $0.value.rawValue) })
            if values.isEmpty { defaults.removeObject(forKey: key + ".kinds") }
            else { defaults.set(values, forKey: key + ".kinds") }
        }
    }
    private(set) var ids: Set<UUID> {
        didSet {
            guard oldValue != ids else { return }
            kinds = kinds.filter { ids.contains($0.key) }
            if ids.isEmpty { defaults.removeObject(forKey: key) }
            else { defaults.set(ids.map(\.uuidString), forKey: key) }
        }
    }

    init(owner: UUID, defaults: UserDefaults) {
        self.owner = owner
        self.defaults = defaults
        key = "UploadsToReview." + owner.uuidString
        let pending = Set((defaults.stringArray(forKey: key) ?? []).compactMap(UUID.init(uuidString:)))
        ids = pending
        let saved = defaults.dictionary(forKey: key + ".kinds") as? [String: String] ?? [:]
        kinds = pending.reduce(into: [:]) { result, id in
            result[id] = saved[id.uuidString].flatMap(UploadResult.Kind.init(rawValue:))
        }
    }

    func add(_ id: UUID, kind: UploadResult.Kind? = nil) {
        ids.insert(id)
        if let kind { kinds[id] = kind }
    }
    func resolve(_ id: UUID) { ids.remove(id) }
    func reconcile(snapshot: Set<UUID>, present: Set<UUID>) {
        ids.subtract(snapshot.subtracting(present))
    }
}
