#if DEBUG
import AccountKit
import SwiftUI

enum CloudSettingsPreview: String, CaseIterable {
    case requested, refunded, refundedWithOffers, grace, onHold, renewAnnual, cancelled, noDeadline, closed, unknown
    case signIn, invalidEmail, sending, dailyLimit, enterCode, resend, resent, verifying, incorrectCode, rateLimited
    case disconnected, unavailable, offline, offlineSignedIn, loading, signedIn, opening, payment, confirming
    case stillConfirming, alreadySubscribed, monthly, prepaid, signedOut, disabled, storage, signOut, signingOut

    @MainActor
    var content: CloudSettingsContent { sample() }

    @MainActor
    func sample(days: Int? = nil, replyDays: Int? = nil, arrivalDays: Int? = nil) -> CloudSettingsContent {
        let address = "name@example.com"
        let date = Date(timeIntervalSince1970: 1_801_051_200)
        var page = CloudPage(state: .signedOut)
        var code = ""
        var email = ""
        switch self {
        case .signIn: break
        case .invalidEmail: email = "name"; page.issue = .invalidEmail
        case .sending: email = address; page.state = .sending
        case .dailyLimit: email = address; page.issue = .dailyLimit
        case .disconnected: email = address; page.issue = .noConnection
        case .unavailable: page.issue = .unavailable
        case .offline: page.offline = true
        case .signedOut: page.issue = .sessionExpired
        case .storage: page.issue = .storage
        case .loading: page.state = .loading
        case .enterCode, .resend, .resent, .verifying, .incorrectCode, .rateLimited:
            page.state = self == .verifying ? .verifying : .awaitingCode
            page.recipient = address
            if self == .enterCode { code = "4827" }
            if self == .verifying { code = "482715" }
            if self == .incorrectCode { page.issue = .invalidCode }
            if self == .rateLimited { page.issue = .tooManyAttempts; page.verifyAfter = .now.addingTimeInterval(60) }
            if self == .resent { page.resent = true }
            if self == .enterCode || self == .resent { page.resendAfter = .now.addingTimeInterval(42) }
        default:
            page.email = address
            page.state = .signedIn
            let until = Date(timeIntervalSince1970: 1_799_604_000)
            let offers: [CloudAccount.Offer] = [.monthly, .annual]
            let demo = CloudAccount.Refund(state: .eligible, until: until)
            page.status = .init(availableUntil: nil, autoRenew: false, offers: offers, refund: .init(days: days))
            switch self {
            case .unknown: page.status = .init(unrecognizedWithManagement: true)
            case .offlineSignedIn: page.offline = true
            case .disabled: page.state = .disabled; page.issue = .disabled
            case .opening: page.state = .startingPayment
            case .payment: page.state = .awaitingPayment; page.plan = .monthly
            case .confirming: page.state = .confirming
            case .stillConfirming: page.state = .stillConfirming
            case .alreadySubscribed, .monthly, .closed, .noDeadline:
                if self == .alreadySubscribed { page.issue = .alreadySubscribed }
                page.status = .init(availableUntil: date, autoRenew: true, plan: .monthly, canManage: true,
                                    refund: self == .closed ? .init(state: .closed) :
                                        self == .noDeadline ? .init(state: .eligible) : demo)
            case .prepaid, .renewAnnual:
                page.status = .init(availableUntil: date, autoRenew: false, plan: .annual,
                                    offers: self == .renewAnnual ? [.renewAnnual] : [])
            case .cancelled:
                page.status = .init(availableUntil: date, autoRenew: false, plan: .monthly, canManage: true,
                                    offers: [.annual])
            case .requested:
                page.status = .init(availableUntil: date, autoRenew: false, refund: .init(state: .requested, replyDays: replyDays))
            case .refunded, .refundedWithOffers:
                page.status = .init(availableUntil: nil, autoRenew: false,
                                    offers: self == .refunded ? [] : offers,
                                    refund: .init(state: .refunded, days: days, arrivalDays: arrivalDays))
            case .grace, .onHold:
                page.status = .init(availableUntil: self == .grace ? date : nil, autoRenew: false,
                                    problem: self == .grace ? .grace : .onHold, canManage: true)
            case .signingOut: page.state = .signingOut
            default: break
            }
        }
        return CloudSettingsContent(page: page, email: email, code: code, confirmSignOut: self == .signOut) { _ in }
    }
}

#Preview("Capso Cloud") {
    @Previewable @State var sample = CloudSettingsPreview.signIn
    VStack {
        Picker("State", selection: $sample) {
            ForEach(CloudSettingsPreview.allCases, id: \.self) { Text(verbatim: $0.rawValue) }
        }
        sample.content.id(sample).padding(.horizontal, 28).padding(.vertical, 24)
    }
    .frame(width: 500)
}

#Preview("Refund confirmation") {
    CloudRefundSheet(cancel: {}, submit: { _ in })
}
#endif
