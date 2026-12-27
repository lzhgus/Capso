// Packages/ShareKit/Sources/ShareKit/ShareError.swift

import Foundation

public enum ShareError: Error, Equatable, Sendable {
    case notConfigured
    case invalidCredentials
    case invalidURLPrefix(reason: String)
    case network(underlying: String)
    case quotaExceeded
    case publicAccessUnreachable  // upload succeeded but public URL fetch failed
    case offline
    case unknown(String)
}

extension ShareError {
    // Response bodies can echo signed request URLs and credentials.
    static var serverFailure: Self {
        .unknown(String(localized: "The server couldn’t complete the request. Try again."))
    }
}
