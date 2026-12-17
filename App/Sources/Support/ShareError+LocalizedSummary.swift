import Foundation
import ShareKit

extension ShareError {
    /// Human-readable localized summary used across upload UIs and notifications.
    var localizedSummary: String {
        switch self {
        case .notConfigured:
            return String(localized: "Cloud sharing is not configured.")
        case .invalidCredentials:
            return String(localized: "Invalid credentials. Check your key, secret, and bucket.")
        case .invalidURLPrefix(let reason):
            return String(localized: "Invalid public URL prefix: \(reason)")
        case .network(let underlying):
            return String(localized: "Network error: \(underlying)")
        case .quotaExceeded:
            return String(localized: "Cloud storage quota exceeded.")
        case .publicAccessUnreachable:
            return String(localized: "Upload succeeded, but the public URL could not be reached.")
        case .unknown(let detail):
            return String(localized: "Upload failed: \(detail)")
        }
    }

    /// Two-part headline and guidance detail for the Cloud Share setup wizard.
    var localizedWizardFeedback: (headline: String, detail: String) {
        switch self {
        case .notConfigured:
            return (
                String(localized: "Configuration is incomplete."),
                String(localized: "One or more required values are missing. Go back and double-check the previous step.")
            )
        case .invalidCredentials:
            return (
                String(localized: "Those credentials were rejected."),
                String(localized: "The storage provider returned an authentication error. Verify the access key, secret, and bucket permissions.")
            )
        case .invalidURLPrefix(let reason):
            return (
                String(localized: "That URL prefix doesn't look right."),
                reason
            )
        case .network(let underlying):
            return (
                String(localized: "Network error reaching storage."),
                underlying
            )
        case .quotaExceeded:
            return (
                String(localized: "Storage quota exceeded."),
                String(localized: "Your storage account is at its limit. Free up space or upgrade your provider plan.")
            )
        case .publicAccessUnreachable:
            return (
                String(localized: "The upload worked, but the file isn't publicly reachable."),
                String(localized: "The bucket URL is not publicly readable. Enable public access or use a public custom domain, then re-test.")
            )
        case .unknown(let detail):
            return (
                String(localized: "Something went wrong."),
                detail
            )
        }
    }
}
