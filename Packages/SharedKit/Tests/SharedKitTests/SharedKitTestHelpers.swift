import AppKit
import CapsoTestSupport
import Foundation
import ImageIO
@testable import SharedKit

/// Creates an isolated, cleared `NSPasteboard` with a unique name.
func makeTestPasteboard(prefix: String = "CapsoSharedKitTests") -> NSPasteboard {
    let pasteboard = NSPasteboard(name: NSPasteboard.Name("\(prefix).\(UUID().uuidString)"))
    pasteboard.clearContents()
    return pasteboard
}

/// Runs `body` with an isolated `AppSettings` backed by a fresh `UserDefaults` suite that is cleaned up on exit.
func withIsolatedAppSettings<T>(
    prefix: String = "capso-appsettings-test",
    _ body: (AppSettings, UserDefaults) throws -> T
) throws -> T {
    try withIsolatedUserDefaults(prefix: prefix) { defaults in
        try body(AppSettings(defaults: defaults), defaults)
    }
}

/// Async variant of `withIsolatedAppSettings`.
func withIsolatedAppSettings<T>(
    isolation: isolated (any Actor)? = #isolation,
    prefix: String = "capso-appsettings-test",
    _ body: (AppSettings, UserDefaults) async throws -> T
) async throws -> T {
    try await withIsolatedUserDefaults(prefix: prefix) { defaults in
        try await body(AppSettings(defaults: defaults), defaults)
    }
}

/// Returns the UTI string of an encoded image container's data, or `nil` if unrecognized.
func encodedFormatUTI(_ data: Data) -> String? {
    guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
    return CGImageSourceGetType(source) as String?
}
