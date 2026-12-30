import AccountKit
import SwiftUI

struct CloudPolicyLinks: View {
    static let terms = URL(string: "https://capso.app/terms")!
    static let privacy = URL(string: "https://capso.app/privacy")!
    static let refund = URL(string: "https://capso.app/refund")!

    var body: some View {
        HStack(spacing: 12) {
            Link("Terms", destination: Self.terms)
            Link("Privacy", destination: Self.privacy)
            Link("Refund Policy", destination: Self.refund)
        }
        .buttonStyle(.plain)
        .font(.system(size: 11))
        .foregroundStyle(.secondary)
    }
}

struct CloudSettingsView: View {
    @Bindable var access: CloudAccess
    let account: CloudAccount
    let offline: Bool
    var openAccount: (() -> Void)?
    var back: (() -> Void)?

    var body: some View {
        CloudSettingsContent(page: CloudPage(account, offline: offline),
                             needsReview: access.settingsReviews(for: account)?.ids.isEmpty == false,
                             openAccount: openAccount, back: back) { action in
            switch action {
            case .send(let address): Task { await account.sendCode(to: address) }
            case .verify(let code): Task {
                await account.verify(code: code)
                if account.email != nil { access.rememberAccount(true) }
            }
            case .refresh: Task { await account.refreshStatus() }
            case .refreshDevices: Task { await account.refreshDevices() }
            case .checkout(let plan):
                Task { await account.startPayment(plan) { NSWorkspace.shared.open($0) } }
            case .check: account.handlePaymentReturn(.checkAgain)
            case .cancel: account.handlePaymentReturn(.cancel)
            case .signOut: Task {
                await account.signOut()
                access.rememberAccount(false)
            }
            case .manage: Task { await account.manage { NSWorkspace.shared.open($0) } }
            case .refund(let reason): Task { await account.requestRefund(reason: reason) }
            case .withdraw: Task { await account.withdrawRefund() }
            case .files: access.showingFiles = true
            case .general: NotificationCenter.default.post(name: .preferencesSwitchTab, object: PreferencesTab.general)
            case .replace(let device, let list): Task {
                await account.replaceDevice(device, in: list)
                if account.email != nil { access.rememberAccount(true) }
            }
            case .remove(let device): Task { await account.removeDevice(device) }
            case .rename(let device, let name): Task { await account.renameDevice(device, to: name) }
            }
        }
        .sheet(isPresented: $access.showingFiles) {
            CloudFilesView(account: account, reviews: access.settingsReviews(for: account))
        }
        .onChange(of: account.email, initial: true) { previous, email in
            if email != nil { access.rememberAccount(true) }
            guard previous != email else { return }
            access.notices.reset()
            if email != nil { access.checkPending() }
        }
        .onChange(of: account.status) { _, status in access.notices.statusChanged(status) }
    }
}

/// A snapshot for the page and its offline previews. No entitlement decisions use the local clock.
struct CloudPage {
    var state: CloudAccount.State
    var issue: CloudAccount.Issue?
    var email: String?
    var recipient: String?
    var resent = false
    var resendAfter: Date?
    var verifyAfter: Date?
    var hasVerifyRetryAfter = false
    var resendLimited = false
    var plan: CloudAccount.Plan?
    var status: CloudAccount.Status?
    var offline = false
    var devices: DeviceList?
    var deviceListFailed = false
    var isLoadingDevices = false
    var selection: DeviceList?

    // Keep the last snapshot visible without relaxing the account's action guards.
    var checkingAccount: Bool { state == .loading && status == nil }
    var deviceActionsDisabled: Bool { state != .signedIn || isLoadingDevices }

    var showOffers: Bool {
        guard state == .signedIn || state == .loading, let status, status.refund.state != .requested else { return false }
        return status.offers.contains(.monthly) || status.offers.contains(.annual)
    }

    var ended: Bool {
        guard let status, status.availableUntil == nil, status.problem == nil,
              status.refund.state == .none || status.refund.state == .closed,
              let storage = status.storage else { return false }
        return storage.linksUntil != nil || storage.deleteAfter != nil || storage.usedBytes > 0
    }

    var activeSummary: Bool {
        guard email != nil, let status, status.availableUntil != nil, status.problem == nil,
              !status.isUnrecognized, status.refund.state != .requested,
              status.refund.state != .refunded, !offline else { return false }
        return state == .signedIn || state == .loading
    }

    var inlineStatus: Bool {
        email != nil && !offline && !activeSummary && showStatus &&
            state != .disabled && state != .signingOut && (status != nil || state == .loading)
    }

    var showStatus: Bool {
        guard showOffers, let status else { return true }
        return ended || status.availableUntil != nil || status.problem != nil
            || [.eligible, .refunded].contains(status.refund.state)
    }
}

extension CloudPage {
    @MainActor
    init(_ account: CloudAccount, offline: Bool) {
        self.init(state: account.state, issue: account.issue, email: account.email, recipient: account.pendingEmail,
                  resent: account.hasResent, resendAfter: account.resendAfter, verifyAfter: account.verifyAfter,
                  hasVerifyRetryAfter: account.hasVerifyRetryAfter, resendLimited: account.resendLimited,
                  plan: account.paymentPlan, offline: offline || account.issue == .offlineMode)
        status = account.status
        devices = account.devices
        deviceListFailed = account.deviceListFailed
        isLoadingDevices = account.isLoadingDevices
        selection = account.selection
    }
}

struct CloudAccountRow: View {
    let page: CloudPage?
    let ownStorage: Bool
    let needsReview: Bool
    let open: () -> Void

    var detail: String {
        guard let page, page.email != nil, let status = page.status, !page.offline else { return "" }
        var parts: [String] = []
        if page.activeSummary, let end = status.availableUntil {
            if ownStorage { return String(localized: "Subscribed. Uploads go to your own storage.") }
            let date = end.formatted(date: .abbreviated, time: .omitted)
            parts = status.autoRenew
                ? [String(localized: "Active"), String(localized: "Renews on \(date)")]
                : [String(localized: "Active until \(date)"), String(localized: "Won't renew")]
        }
        if !ownStorage, let usage = status.storage, !status.isUnrecognized {
            let used = cloudSize(usage.usedBytes).replacingOccurrences(of: " ", with: "\u{00A0}")
            let quota = cloudSize(usage.quotaBytes).replacingOccurrences(of: " ", with: "\u{00A0}")
            parts.append(parts.isEmpty
                ? String(localized: "\(used) of \(quota) used")
                : "\(used)\u{00A0}/\u{00A0}\(quota)")
        }
        return parts.joined(separator: " · ")
    }

    var body: some View {
        HStack(spacing: 10) {
            if page?.activeSummary == true {
                Circle().fill(.green).frame(width: 7, height: 7).accessibilityHidden(true)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(page?.email ?? "Capso Cloud").font(.system(size: 13))
                    .lineLimit(1).truncationMode(.middle)
                let summary = detail
                if !summary.isEmpty {
                    Text(summary).font(.system(size: 11)).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer()
            Button("Account…", action: open)
                .controlSize(.small).fixedSize()
                .overlay(alignment: .topTrailing) {
                    if needsReview { ReviewDot().offset(x: 2, y: -2) }
                }
                .accessibilityHint(needsReview ? Text("Review public files") : Text(""))
                .help(needsReview ? Text("Review public files") : Text("Capso Cloud Account"))
        }
        .padding(.horizontal, 14).padding(.vertical, 10)
    }
}

struct CloudCodeDeadlines: Equatable {
    let resend: Date?
    let verify: Date?

    static func retryMessage(until deadline: Date?, now: Date) -> String? {
        guard let remaining = deadline?.timeIntervalSince(now), remaining > 0 else { return nil }
        if remaining > 60 {
            let minutes = Int(ceil(remaining / 60))
            return String(localized: "Try again in \(minutes) minutes.")
        }
        let seconds = Int(ceil(remaining))
        return String(localized: "Try again in \(seconds) seconds.")
    }

    // Always publish a final tick at or after each deadline, even if the view was idle.
    @MainActor
    func run(now: () -> Date = Date.init,
             sleep: (TimeInterval) async throws -> Void = { try await Task.sleep(for: .seconds($0)) },
             update: (Date) -> Void) async {
        while !Task.isCancelled {
            let date = now()
            update(date)
            let remaining = [resend, verify].compactMap { $0?.timeIntervalSince(date) }.filter { $0 > 0 }
            guard let next = remaining.min() else { return }
            do { try await sleep(min(1, next)) } catch { return }
        }
    }
}

struct CloudSettingsContent: View {
    enum Action {
        case send(String?), verify(String), refresh, checkout(CloudAccount.Plan), check, cancel, signOut, general
        case manage, refund(String), withdraw, files
        case refreshDevices, replace(CloudDevice?, DeviceList), remove(CloudDevice), rename(CloudDevice, String)
    }
    private enum Field { case email, code }
    private static let sectionSpacing: CGFloat = 20

    let page: CloudPage
    let needsReview: Bool
    let openAccount: (() -> Void)?
    let back: (() -> Void)?
    let action: (Action) -> Void
    @State private var email = ""
    @State private var code = ""
    @State private var clock = Date()
    @State private var showRenewal = false
    @State private var confirmRefund = false
    @State private var confirmSignOut = false
    @FocusState private var focus: Field?

    init(page: CloudPage, needsReview: Bool = false, email: String = "", code: String = "", confirmSignOut: Bool = false,
         openAccount: (() -> Void)? = nil, back: (() -> Void)? = nil,
         action: @escaping (Action) -> Void) {
        self.page = page
        self.needsReview = needsReview
        self.openAccount = openAccount
        self.back = back
        self.action = action
        _email = State(initialValue: email)
        _code = State(initialValue: code)
        _confirmSignOut = State(initialValue: confirmSignOut)
    }

    private var showsSubscription: Bool {
        page.email != nil && !page.offline && page.state != .disabled && page.state != .signingOut
            && (page.state == .loading || page.status != nil)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Self.sectionSpacing) {
            if openAccount == nil {
                HStack(spacing: 8) {
                    if let back {
                        Button(action: back) {
                            Label("Back", systemImage: "chevron.left").labelStyle(.iconOnly)
                        }
                        .buttonStyle(.plain)
                    }
                    Text("Capso Cloud Account").font(.system(size: 20, weight: .bold))
                }
                SettingGroup(title: "Account") { identitySection }
            } else {
                SettingGroup(title: "Capso Cloud") { identitySection }
            }
            if let selection = page.selection {
                CloudDevicePicker(list: selection, offline: page.offline, action: action)
                    .id(selection)
                    .disabled(page.state != .awaitingCode)
            }
            if openAccount != nil {
                if showsSubscription && !page.activeSummary { subscriptionSection }
            } else if showsSubscription {
                SettingGroup(title: "Subscription") { subscriptionSection }
                if let status = page.status, let storage = status.storage,
                   status.availableUntil != nil || storage.usedBytes > 0 || page.ended || needsReview {
                    CloudStorageCard(usage: storage, active: status.availableUntil != nil, needsReview: needsReview) { action(.files) }
                        .disabled(confirmSignOut)
                }
                if page.deviceListFailed, page.devices == nil {
                    SettingGroup(title: "Devices") {
                        SettingCard {
                            SettingRow(label: "Couldn’t load devices.") {
                                if page.isLoadingDevices {
                                    ProgressView().controlSize(.small)
                                } else {
                                    Button("Try Again") { action(.refreshDevices) }
                                }
                            }
                        }
                    }
                    .disabled(confirmSignOut || page.state != .signedIn)
                } else if let devices = page.devices {
                    CloudDeviceCard(list: devices, actionsDisabled: confirmSignOut || page.deviceActionsDisabled, action: action)
                    if page.deviceListFailed {
                        message("Couldn’t load devices.") {
                            Button("Try Again") { action(.refreshDevices) }
                                .disabled(confirmSignOut || page.deviceActionsDisabled)
                        }
                    }
                }
            }
            if openAccount == nil { Spacer(minLength: 0) }
        }
        .controlSize(.small)
        .frame(minHeight: openAccount == nil ? 432 : nil, alignment: .topLeading)
        .sheet(isPresented: $confirmRefund) {
            CloudRefundSheet(cancel: { confirmRefund = false }) { reason in
                confirmRefund = false
                action(.refund(reason))
            }
        }
        .onChange(of: page.status?.refund.state) { _, state in
            if state != .eligible { confirmRefund = false }
        }
        .onChange(of: page.issue) { _, issue in
            if issue == .invalidCode { code = "" }
        }
        .onChange(of: page.state, initial: true) { previous, current in
            switch current {
            case .awaitingCode:
                if previous == .sending { code = "" }
                focus = .code
            case .signedOut:
                if previous == .signingOut { email = "" }
                code = ""
                confirmSignOut = false
                showRenewal = false
                focus = .email
            case .signedIn, .disabled:
                code = ""
                email = ""
            default: break
            }
        }
    }

    @ViewBuilder
    private var subscriptionSection: some View {
        if openAccount == nil && page.showStatus {
            SettingCard { subscription }
                .disabled(confirmSignOut || page.state == .loading)
        }
        if page.showOffers, !page.ended || showRenewal, let snapshot = page.status {
            SettingCard { plans(snapshot) }
                .disabled(confirmSignOut || page.state == .loading)
            Text(CloudRefundCopy.promise(snapshot.refund.days))
                .font(.system(size: 11)).foregroundStyle(.secondary)
        }
        CloudPolicyLinks()
    }

    @ViewBuilder
    private var identitySection: some View {
        SettingCard {
            if let openAccount, page.email != nil {
                if page.inlineStatus {
                    subscription.disabled(page.state == .loading)
                    Divider()
                } else if page.state == .signedIn && page.status == nil && page.issue == nil && !page.offline {
                    HStack {
                        Text("Status unknown")
                        Spacer()
                        Button("Try Again") { action(.refresh) }
                    }.padding(14)
                    Divider()
                }
                CloudAccountRow(page: page, ownStorage: false, needsReview: needsReview, open: openAccount)
            } else {
                identity
            }
        }
        if page.offline {
            message("Capso Cloud is unavailable in Offline Mode.") {
                Button("Open General Settings") { action(.general) }
            }
        } else if let issue = page.issue, issue != .invalidCode, issue != .deviceRemoved,
                  (issue != .storage || page.email != nil),
                  issue != .tooManyAttempts || waitingToVerify {
            notice(issue)
        }
        if !showsSubscription { CloudPolicyLinks() }
    }

    @ViewBuilder
    private var identity: some View {
        if let recipient = page.recipient, page.selection != nil {
            let label: LocalizedStringKey = "\(recipient)"
            SettingRow(label: label, sublabel: "Signing in on this Mac") { EmptyView() }
        } else if page.issue == .storage && page.email == nil {
            DeviceNotice.keychain
            Divider()
            HStack {
                Spacer()
                Button("Try Again") {
                    if page.recipient != nil, code.count == 6 { action(.verify(code)) }
                    else if let recipient = page.recipient { action(.send(recipient)) }
                    else if email.isEmpty { action(.refresh) }
                    else { action(.send(email)) }
                }
            }.padding(12).disabled(page.offline)
        } else if let address = page.email {
            signedIn(address)
        } else if page.checkingAccount {
            progress("Checking your account…")
        } else if let recipient = page.recipient {
            verification(recipient).disabled(page.offline)
        } else {
            if page.issue == .deviceRemoved {
                DeviceNotice.removed
                Divider()
            }
            signIn.disabled(page.offline)
        }
    }

    private var signIn: some View {
        Group {
            SettingRow(label: "Sign in to use Capso Cloud", sublabel: "We'll email you a 6-digit code.") {
                EmptyView()
            }
            Divider()
            HStack {
                TextField("Email", text: $email)
                    .textFieldStyle(.roundedBorder)
                    .textContentType(.emailAddress)
                    .autocorrectionDisabled()
                    .focused($focus, equals: .email)
                    .onSubmit { action(.send(email)) }
                Button(page.state == .sending ? LocalizedStringKey("Sending…") : "Send Code") { action(.send(email)) }
                    .buttonStyle(.borderedProminent)
                    .disabled(email.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            .controlSize(.regular)
            .disabled(page.state != .signedOut)
            .padding(.horizontal, 14).padding(.vertical, 12)
        }
    }

    private var waitingToVerify: Bool {
        (page.verifyAfter ?? .distantPast) > clock
    }

    @ViewBuilder
    private func verification(_ address: String) -> some View {
        let prompt: LocalizedStringKey = "Enter the code sent to \(address)"
        SettingRow(label: prompt, sublabel: "It expires in 10 minutes.") { EmptyView() }
        Divider()
        let deadlines = CloudCodeDeadlines(resend: page.resendAfter, verify: page.verifyAfter)
        let canVerify = code.count == 6 && !waitingToVerify
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                TextField("6-digit code", text: $code, prompt: Text(verbatim: ""))
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 14, design: .monospaced))
                    .tracking(4)
                    .frame(width: 136)
                    .textContentType(.oneTimeCode)
                    .focused($focus, equals: .code)
                    .onChange(of: code) { _, value in
                        code = String(value.filter { $0.isASCII && $0.isNumber }.prefix(6))
                    }
                    .onSubmit { if canVerify { action(.verify(code)) } }
                Button(page.state == .verifying ? LocalizedStringKey("Verifying…") : "Verify") { action(.verify(code)) }
                    .buttonStyle(.borderedProminent)
                    .disabled(!canVerify)
            }
            .controlSize(.regular)
            Divider()
            if page.issue == .invalidCode {
                Text("That code is incorrect or has expired.").foregroundStyle(.red)
            }
            HStack {
                Button("Use a different email") { action(.send(nil)) }
                Spacer()
                if page.resendLimited, let retry = CloudCodeDeadlines.retryMessage(until: page.resendAfter, now: clock) {
                    Text(retry).monospacedDigit().foregroundStyle(.secondary)
                } else if let after = page.resendAfter, after > clock {
                    let seconds = Int(ceil(after.timeIntervalSince(clock)))
                    Text("Resend code in \(String(format: "%d:%02d", seconds / 60, seconds % 60))")
                        .monospacedDigit().foregroundStyle(.secondary)
                } else {
                    Button("Resend Code") { action(.send(address)) }
                }
            }
            .buttonStyle(.link)
            if page.resent {
                Text("Didn't get it? Check your spam folder, or try again in a few minutes.")
                    .foregroundStyle(.secondary)
            }
        }
        .font(.system(size: 12))
        .padding(.horizontal, 14).padding(.vertical, 12)
        .disabled(page.state != .awaitingCode)
        .task(id: deadlines) {
            await deadlines.run { clock = $0 }
        }
    }

    @ViewBuilder
    private func signedIn(_ address: String) -> some View {
        if confirmSignOut {
            SettingRow(label: "Sign out of Capso Cloud on this Mac?") {
                Button("Cancel") { confirmSignOut = false }.keyboardShortcut(.cancelAction)
                Button("Sign Out", role: .destructive) {
                    confirmSignOut = false
                    action(.signOut)
                }
            }
        } else {
            let label: LocalizedStringKey = "\(address)"
            SettingRow(label: label, sublabel: "Signed in on this Mac") {
                Button(page.state == .signingOut ? LocalizedStringKey("Signing Out…") : "Sign Out") { confirmSignOut = true }
                    .disabled(page.state == .signingOut)
            }
        }
    }

    @ViewBuilder
    private var subscription: some View {
        switch page.state {
        case .loading where page.checkingAccount: progress("Checking your account…")
        case .startingPayment: progress("Opening payment page…")
        case .awaitingPayment, .confirming, .stillConfirming:
            if page.state == .awaitingPayment {
                progress("Finish payment in your browser, then come back here.")
            } else if page.state == .confirming {
                progress("Confirming your payment…")
            } else {
                SettingRow(label: "Still confirming. This can take a minute.") { EmptyView() }
            }
            Divider()
            HStack {
                Spacer()
                Button("Cancel") { action(.cancel) }
                if page.state == .awaitingPayment, let plan = page.plan {
                    Button("Open Payment Page Again") { action(.checkout(plan)) }
                } else if page.state == .stillConfirming {
                    Button("Check Again") { action(.check) }
                }
            }
            .padding(.horizontal, 14).padding(.vertical, 10)
        default:
            if let status = page.status {
                subscriptionRows(status)
            }
        }
    }

    @ViewBuilder
    private func subscriptionRows(_ snapshot: CloudAccount.Status) -> some View {
        let refund = snapshot.refund
        if snapshot.isUnrecognized {
            status("Status unknown", detail: "Update Capso to see your subscription.", manage: snapshot.canManage)
        } else if refund.state == .requested {
            status("Refund requested", detail: CloudRefundCopy.reply(refund.replyDays), color: .orange)
            SettingRow(label: "Changed your mind?", showDivider: true) {
                Button("Cancel Request") { action(.withdraw) }
            }
        } else {
            if let problem = snapshot.problem {
                if problem == .grace, let end = snapshot.availableUntil {
                    status("Payment failed.", detail: "Update your payment method by \(date(end)).",
                           color: .orange, manage: snapshot.canManage)
                } else {
                    status("Payment failed.", detail: "Your subscription is on hold.",
                           color: .orange, manage: snapshot.canManage)
                }
            } else if let end = snapshot.availableUntil {
                if snapshot.autoRenew {
                    status("Active", detail: "Renews on \(date(end))", color: .green, manage: snapshot.canManage)
                } else {
                    status("Active until \(date(end))", detail: "Won't renew", color: .green,
                           manage: snapshot.canManage, renew: snapshot.offers.contains(.renewAnnual))
                }
            } else if refund.state == .refunded {
                status("Refunded", detail: CloudRefundCopy.arrival(refund.arrivalDays),
                       note: "Links are off. Subscribing again restores links to files that are still stored.")
            } else if page.ended {
                HStack(spacing: 10) {
                    Circle().fill(.orange).frame(width: 7, height: 7)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Subscription ended").font(.system(size: 13))
                        Text(CloudUploadProblem.ended(snapshot.storage?.linksUntil, deleteAfter: snapshot.storage?.deleteAfter))
                            .font(.system(size: 11)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer()
                    if page.showOffers && !showRenewal {
                        Button("Subscribe Again") { showRenewal = true }.buttonStyle(.borderedProminent)
                    }
                }.padding(.horizontal, 14).padding(.vertical, 12)
            } else if snapshot.offers.isEmpty || refund.state == .eligible {
                status("No active subscription", manage: snapshot.canManage)
            }

            if openAccount == nil && refund.state == .eligible && snapshot.problem != .onHold {
                SettingRow(label: "Not happy with it?", sublabel: refundDetail(refund.until), showDivider: true) {
                    Button("Request a Refund…") { confirmRefund = true }
                }
            } else if openAccount == nil && snapshot.availableUntil != nil && snapshot.problem == nil {
                SettingRow(label: "Problem with a payment?", showDivider: true) {
                    Link("Contact Us…", destination: URL(string: "mailto:hello@awesomemacapp.com")!)
                        .buttonStyle(.bordered)
                }
            }
        }
    }

    @ViewBuilder
    private func plans(_ snapshot: CloudAccount.Status) -> some View {
        if snapshot.offers.contains(.monthly) {
            SettingRow(label: "Monthly", sublabel: "Renews every month. Cancel anytime.",
                       showDivider: false) {
                Button("Subscribe Monthly") { action(.checkout(.monthly)) }.buttonStyle(.borderedProminent)
            }
        }
        if snapshot.offers.contains(.annual) {
            SettingRow(label: "One year", sublabel: "Pay once. Does not renew.", showDivider: snapshot.offers.contains(.monthly)) {
                Button("Subscribe for One Year") { action(.checkout(.annual)) }
            }
        }
    }

    private func refundDetail(_ until: Date?) -> LocalizedStringKey {
        guard let until else { return "Full refund. No reason needed." }
        return "Full refund until \(date(until)). No reason needed."
    }

    private func date(_ value: Date) -> String {
        value.formatted(date: .abbreviated, time: .omitted)
    }

    private func status(_ label: LocalizedStringKey, detail: LocalizedStringKey? = nil, note: LocalizedStringKey? = nil,
                        color: Color = .gray, manage: Bool = false, renew: Bool = false) -> some View {
        HStack(spacing: 10) {
            Circle().fill(color).frame(width: 7, height: 7).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(label).font(.system(size: 13))
                if let detail {
                    Text(detail).font(.system(size: 11)).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let note {
                    Text(note).font(.system(size: 11)).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer()
            if manage {
                if openAccount != nil {
                    Button("Manage…") { action(.manage) }.buttonStyle(.borderedProminent)
                } else {
                    Button("Manage…") { action(.manage) }
                }
            }
            if openAccount != nil, !manage, page.status?.isUnrecognized == true {
                Button("Try Again") { action(.refresh) }
            }
            if renew { Button("Renew for One Year") { action(.checkout(.annual)) } }
        }
        .padding(.horizontal, 14).padding(.vertical, 12)
    }

    private func progress(_ title: LocalizedStringKey) -> some View {
        HStack(spacing: 10) {
            ProgressView().controlSize(.small).accessibilityHidden(true)
            Text(title).font(.system(size: 13))
            Spacer()
        }
        .padding(.horizontal, 14).padding(.vertical, 12)
    }

    private func message<T: View>(_ text: LocalizedStringKey, @ViewBuilder control: () -> T) -> some View {
        HStack {
            Text(text)
            Spacer()
            control()
        }
        .buttonStyle(.link)
        .font(.system(size: 12))
        .foregroundStyle(.secondary)
    }

    @ViewBuilder
    private func notice(_ issue: CloudAccount.Issue) -> some View {
        switch issue {
        case .invalidEmail: Text("Enter a valid email address.").foregroundStyle(.red)
        case .dailyLimit: Text("The daily email limit has been reached. Try again later.")
        case .tooManyAttempts:
            if page.hasVerifyRetryAfter, let retry = CloudCodeDeadlines.retryMessage(until: page.verifyAfter, now: clock) {
                Text(retry).monospacedDigit()
            } else {
                Text("Too many attempts. Try again in a few minutes.")
            }
        case .noConnection: retry("No internet connection.")
        case .unavailable: retry("Capso Cloud is unavailable right now. Try again later.")
        case .selectionChanged: Text("The device list changed or your selection expired. Please check again.")
        case .deviceRemoved: EmptyView()
        case .sessionExpired: Text("You've been signed out. Sign in again to continue.")
        case .storage: retry("Couldn’t access the keychain on this Mac.")
        case .alreadySubscribed: Text("You're already subscribed.")
        case .disabled:
            message("This account is disabled.") {
                Link("Contact support", destination: URL(string: "mailto:hello@awesomemacapp.com")!)
            }
        case .offlineMode, .invalidCode: EmptyView()
        }
    }

    private func retry(_ title: LocalizedStringKey) -> some View {
        message(title) {
            if page.state != .confirming && page.selection == nil {
                Button("Try Again") {
                    if page.state == .awaitingPayment, let plan = page.plan { action(.checkout(plan)) }
                    else if page.state == .stillConfirming { action(.check) }
                    else if page.state == .awaitingCode, code.count == 6 { action(.verify(code)) }
                    else if page.state == .signedOut, !email.isEmpty { action(.send(email)) }
                    else if page.state == .awaitingCode { action(.send(page.recipient)) }
                    else { action(.refresh) }
                }
            }
        }
    }
}

enum CloudRefundCopy {
    static func reply(_ days: Int?) -> LocalizedStringKey {
        guard let days else { return "We'll email you. Capso Cloud keeps working until then." }
        return "We'll email you within \(days) business days. Capso Cloud keeps working until then."
    }

    static func arrival(_ days: Int?) -> LocalizedStringKey {
        guard let days else { return "It may take some time to appear." }
        return "It can take up to \(days) business days to appear."
    }

    static func promise(_ days: Int?) -> LocalizedStringKey {
        guard let days else { return "Full refund. No reason needed." }
        return "\(days)-day full refund. No reason needed."
    }
}

struct CloudRefundSheet: View {
    let cancel: () -> Void
    let submit: (String) -> Void
    @State private var reason = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Request a full refund?").font(.headline)
            Text("We'll refund your last payment in full and end your subscription.")
            Text("Your shared links stop working once the refund is issued. Files on this Mac stay where they are.")
                .foregroundStyle(.secondary)
            TextField("What could we do better? (optional)", text: $reason, axis: .vertical)
                .textFieldStyle(.roundedBorder)
                .lineLimit(3...5)
                .onChange(of: reason) { _, value in
                    if value.count > 500 { reason = String(value.prefix(500)) }
                }
            HStack {
                Spacer()
                Button("Keep Subscription", action: cancel).keyboardShortcut(.cancelAction)
                Button("Request Refund") { submit(reason) }.buttonStyle(.borderedProminent)
            }
            .padding(.top, 4)
        }
        .controlSize(.regular)
        .padding(22)
        .frame(width: 386)
        .fixedSize(horizontal: false, vertical: true)
    }
}
