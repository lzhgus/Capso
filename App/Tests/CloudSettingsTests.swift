@testable import AccountKit
import Foundation
import Testing
@testable import Capso

@MainActor
struct CloudSettingsTests {
    @Test(arguments: [true, false])
    func idleVerificationReachesBothDeadlines(resendFirst: Bool) async {
        let start = Date(timeIntervalSince1970: 100)
        let first = start.addingTimeInterval(0.75)
        let last = start.addingTimeInterval(2.25)
        let deadlines = CloudCodeDeadlines(resend: resendFirst ? first : last, verify: resendFirst ? last : first)
        var date = start
        var ticks: [Date] = []
        await deadlines.run(now: { date }, sleep: { date.addTimeInterval($0) }) { ticks.append($0) }
        #expect(ticks == [start, first, first.addingTimeInterval(1), last])
    }

    @Test func delayedTickFinishesWithoutAnotherKeystroke() async {
        var date = Date(timeIntervalSince1970: 100)
        let deadline = date.addingTimeInterval(60)
        var seconds: [Int] = []
        await CloudCodeDeadlines(resend: deadline, verify: nil).run(now: { date }, sleep: { interval in
            date.addTimeInterval(date < deadline.addingTimeInterval(-1) ? interval : 20)
        }) { seconds.append(max(0, Int(ceil(deadline.timeIntervalSince($0))))) }
        #expect(seconds == Array((0...60).reversed()))
    }

    @Test func retryCopyRoundsUpAndExpiresOnTheLastTick() async {
        var now = Date(timeIntervalSince1970: 100)
        let deadline = now.addingTimeInterval(661)
        var messages: [String?] = []
        await CloudCodeDeadlines(resend: nil, verify: deadline).run(now: { now }, sleep: { now.addTimeInterval($0) }) {
            messages.append(CloudCodeDeadlines.retryMessage(until: deadline, now: $0))
        }
        #expect(messages.count == 662)
        #expect(messages[0] == "Try again in 12 minutes.")
        #expect(messages[600] == "Try again in 2 minutes.")
        #expect(messages[601] == "Try again in 60 seconds.")
        #expect(messages[659] == "Try again in 2 seconds.")
        #expect(messages[660] == "Try again in 1 second.")
        #expect(messages[661] == nil)
        #expect(CloudCodeDeadlines.retryMessage(until: nil, now: now) == nil)
    }

    @Test func onlyTheFirstStatusLoadReplacesSubscriptionContent() {
        var page = CloudPage(state: .loading)
        #expect(page.checkingAccount && page.deviceActionsDisabled)
        page.status = .init(availableUntil: nil, autoRenew: false, offers: [.monthly, .annual])
        #expect(!page.checkingAccount && page.showOffers && !page.showStatus)
        #expect(page.deviceActionsDisabled)
        page.state = .signedIn
        page.isLoadingDevices = true
        #expect(!page.checkingAccount && page.showOffers && page.deviceActionsDisabled)
        page.isLoadingDevices = false
        #expect(!page.deviceActionsDisabled)
    }

    @Test func purchaseChoicesOnlyComeFromServer() {
        var page = CloudPage(state: .signedIn)
        page.status = .init(availableUntil: nil, autoRenew: false, refund: .init(state: .refunded))
        #expect(page.showStatus && !page.showOffers)
        page.status = .init(availableUntil: nil, autoRenew: false, offers: [.monthly, .annual],
                            refund: .init(state: .refunded))
        #expect(page.showStatus && page.showOffers)
        page.status = .init(availableUntil: nil, autoRenew: false, offers: [.monthly, .annual])
        #expect(!page.showStatus && page.showOffers)
        page.status = .init(availableUntil: nil, autoRenew: false, problem: .onHold, canManage: true)
        #expect(page.showStatus && !page.showOffers)
        page.status = .init(availableUntil: Date(), autoRenew: false, plan: .monthly, canManage: true,
                            offers: [.annual])
        #expect(page.showStatus && page.showOffers)
        page.status = .init(availableUntil: Date(), autoRenew: false, plan: .annual, offers: [.renewAnnual])
        #expect(page.showStatus && !page.showOffers)
        page.status = .init(unrecognizedWithManagement: true)
        #expect(page.showStatus && !page.showOffers)
    }

    @Test func deviceCopyIsLocalized() throws {
        for language in InterfaceLanguage.options {
            let url = try #require(Bundle.main.resourceURL).appendingPathComponent("\(language.code).lproj/Localizable.strings")
            let strings = try PropertyListDecoder().decode([String: String].self, from: Data(contentsOf: url))
            for key in ["Account…", "Capso Cloud Account", "Subscribed. Uploads go to your own storage.",
                        "Devices", "Couldn’t load devices.", "Devices · %lld of %lld", "Added %@ · Last used %@", "Choose a Mac to sign out",
                        "Sign Out and Continue", "This Mac was signed out", "Capso can’t access your keychain",
                        "File cleanup starts no earlier than %@. Renew to keep your files."] {
                #expect(strings[key]?.isEmpty == false, "\(language.code) \(key)")
            }
        }
    }

    @Test func unknownSubscriptionCopyIsLocalized() throws {
        let languages = InterfaceLanguage.options.map(\.code)
        #expect(languages.count == 12)
        for code in languages {
            let url = try #require(Bundle.main.resourceURL).appendingPathComponent("\(code).lproj/Localizable.strings")
            let strings = try PropertyListDecoder().decode([String: String].self, from: Data(contentsOf: url))
            for key in ["Status unknown", "Update Capso to see your subscription."] {
                let text = try #require(strings[key], "\(code): \(key)")
                #expect(!text.isEmpty)
                #expect(code == "en" ? text == key : text != key)
            }
        }
    }

    @Test func noMissingNumbersInCopy() {
        #expect(CloudRefundCopy.arrival(nil) == "It may take some time to appear.")
        #expect(CloudRefundCopy.reply(nil) == "We'll email you. Capso Cloud keeps working until then.")
        #expect(CloudRefundCopy.promise(nil) == "Full refund. No reason needed.")
    }

    @Test func noPreviewWithoutConfiguration() throws {
        let access = CloudAccess(configuration: nil, enabled: true)
        #expect(!access.isAvailable)
        #expect(access.openPage() == nil)
        #expect(SettingsSearch.matches("Capso Cloud", includeUpdates: true).isEmpty)
        let tabs = PreferencesTab.visibleTabs
        let share = try #require(tabs.firstIndex(of: .cloudShare))
        #expect(!tabs.contains(.cloud))
        #expect(tabs[share + 1] == .agents)
        #expect(PreferencesTab.cloud.sidebarTab == .cloudShare)
        for term in ["Capso Cloud", "Send Code", "Subscribe Monthly", "Request a Refund", "Renew for One Year"] {
            let results = SettingsSearch.matches(term, includeUpdates: true, includeCloud: true)
            #expect(results.contains { $0.tab == .cloud })
        }
    }

    @Test func accountLinksFollowTheDestinationWithoutAddingASidebarItem() {
        for selected in [false, true] {
            let destination = PreferencesTab.cloud.destination(cloudSelected: selected)
            #expect(destination == (selected ? .cloudShare : .cloud))
            #expect(destination.sidebarTab == .cloudShare)
            #expect(PreferencesTab.cloudShare.destination(cloudSelected: selected) == .cloudShare)
            #expect(PreferencesTab.general.destination(cloudSelected: selected) == .general)
            for query in ["Capso Cloud", "subscription", "refund", "device", "login"] {
                let entries = SettingsSearch.matches(query, includeUpdates: true, includeCloud: true)
                #expect(entries.contains { $0.tab == .cloud && $0.tab.destination(cloudSelected: selected) == destination })
            }
        }
    }

    @Test func accountRowKeepsUsageTogether() {
        let storage = CloudAccount.Storage(usedBytes: 23 * 1024 * 1024, reservedBytes: 0,
                                           quotaBytes: 42 * 1024 * 1024, maxFileBytes: 123, linksUntil: nil)
        func detail(_ status: CloudAccount.Status) -> String {
            let page = CloudPage(state: .signedIn, email: "person@example.invalid", status: status)
            return CloudAccountRow(page: page, ownStorage: false, needsReview: false, open: {}).detail
        }
        for renew in [true, false] {
            let text = detail(.init(availableUntil: .distantFuture, autoRenew: renew, storage: storage))
            #expect(text.hasSuffix(" · 23\u{00A0}MB\u{00A0}/\u{00A0}42\u{00A0}MB"))
        }
        let standalone = detail(.init(availableUntil: nil, autoRenew: false, storage: storage))
        #expect(standalone == "23\u{00A0}MB of 42\u{00A0}MB used")
    }

    @Test func sharingKeepsActionableStatesInline() {
        let end = Date.distantFuture
        var page = CloudPage(state: .signedIn, email: "person@example.invalid")
        for renew in [true, false] {
            page.status = .init(availableUntil: end, autoRenew: renew, refund: .init(state: .eligible))
            #expect(page.activeSummary && !page.inlineStatus)
        }
        page.status = .init(availableUntil: nil, autoRenew: false, offers: [.monthly, .annual])
        #expect(!page.activeSummary && page.showOffers && !page.inlineStatus)
        for state in [CloudAccount.State.startingPayment, .awaitingPayment, .confirming, .stillConfirming] {
            page.state = state
            #expect(page.inlineStatus && !page.showOffers)
        }
        page.state = .signedIn
        let used = CloudAccount.Storage(usedBytes: 42, reservedBytes: 0, quotaBytes: 99,
                                        maxFileBytes: 23, linksUntil: end)
        for status in [
            CloudAccount.Status(availableUntil: end, autoRenew: true, problem: .grace, canManage: true),
            .init(availableUntil: nil, autoRenew: false, problem: .onHold, canManage: true),
            .init(availableUntil: end, autoRenew: false, refund: .init(state: .requested)),
            .init(availableUntil: nil, autoRenew: false, offers: [.annual], refund: .init(state: .refunded)),
            .init(availableUntil: nil, autoRenew: false, offers: [.monthly], storage: used),
            .init(unrecognizedWithManagement: false)
        ] {
            page.status = status
            #expect(page.inlineStatus && !page.activeSummary)
        }
        page.offline = true
        #expect(!page.inlineStatus && !page.activeSummary)
    }

    @Test func cloudPolicyDestinations() {
        #expect(CloudPolicyLinks.terms.absoluteString == "https://capso.app/terms")
        #expect(CloudPolicyLinks.privacy.absoluteString == "https://capso.app/privacy")
        #expect(CloudPolicyLinks.refund.absoluteString == "https://capso.app/refund")
    }

    private func withCloudBundle(origin: String?, check: (Bundle) throws -> Void) throws {
        let id = UUID().uuidString
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(id + ".bundle")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        var values = ["CFBundleIdentifier": "invalid.fixture." + id]
        values["CapsoCloudURL"] = origin
        let data = try PropertyListSerialization.data(fromPropertyList: values, format: .xml, options: 0)
        try data.write(to: root.appendingPathComponent("Info.plist"))
        let bundle = try #require(Bundle(url: root))
        try check(bundle)
    }

    @Test func releaseUsesOnlyTheExactProductionOrigin() throws {
        let production = "https://api.awesomemacapp.com"
        let cases: [(origin: String?, release: Bool, devWithPreview: Bool)] = [
            (nil, false, false),
            (production, true, false),
            ("https://worker.invalid", false, true),
            ("http://api.awesomemacapp.com", false, false),
            (production + ".invalid", false, true),
            ("https://worker.invalid/path", false, false),
            ("https://worker.invalid?preview", false, false)
        ]
        for sample in cases {
            try withCloudBundle(origin: sample.origin) { bundle in
                for enabled in [false, true] {
                    let release = CloudAccess.configuration(in: bundle, development: false, previewEnabled: enabled)
                    let dev = CloudAccess.configuration(in: bundle, development: true, previewEnabled: enabled)
                    let context = "origin=\(sample.origin ?? "nil"), previewEnabled=\(enabled)"
                    #expect((release != nil) == sample.release, "\(context)")
                    #expect((dev != nil) == (enabled && sample.devWithPreview), "\(context)")
                }
            }
        }
    }

    @Test func cloudLinksNeverReachAutomationOrOpenAnUnusedAccount() throws {
        try withCloudBundle(origin: "https://worker.invalid") { bundle in
            let configuration = try #require(CloudConfiguration(bundle: bundle))
            let other = try #require(URL(string: "capso://capture"))
            let link = try #require(URL(string: "CAPSO://Cloud/path?paid=true#fragment"))
            for enabled in [false, true] {
                let access = CloudAccess(configuration: configuration, enabled: enabled)
                #expect(access.isAvailable == enabled)
                access.becameActive()
                let remainder = access.route([link, other]) { Issue.record("Unexpected settings window") }
                #expect(remainder == [other])
                #expect(access.openedAccount == nil)
                if !enabled { #expect(access.openPage() == nil) }
            }
        }
    }
}
