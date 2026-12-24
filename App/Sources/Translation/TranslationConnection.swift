import Foundation
import SharedKit

extension TranslationProviderKind {
    var captureDisplayName: String {
        switch self {
        case .apple: String(localized: "Apple Translation")
        case .custom: String(localized: "Custom Endpoint")
        default: displayName
        }
    }
}

/// Resolved translation provider route. Only the host is safe to display.
struct TranslationConnection: Equatable {
    let provider: TranslationProviderKind
    let endpoint: String

    init(_ provider: TranslationProviderKind, endpoint: String) {
        self.provider = provider
        self.endpoint = provider.resolvedEndpoint(endpoint)
    }

    var usesCustomEndpoint: Bool {
        provider == .custom || endpoint != provider.defaultEndpoint
    }

    var displayName: String {
        guard usesCustomEndpoint else { return provider.captureDisplayName }
        var parts = [provider.captureDisplayName]
        if provider != .custom { parts.append(TranslationProviderKind.custom.captureDisplayName) }
        if let url = URL(string: endpoint), let host = url.host, !host.isEmpty {
            parts.append(host)
        }
        return parts.joined(separator: " · ")
    }

    var summary: String {
        guard usesCustomEndpoint else { return provider.connectionSummary }
        return provider.supportsStreaming ? "Configured endpoint · Streaming" : TranslationProviderKind.custom.connectionSummary
    }
}
