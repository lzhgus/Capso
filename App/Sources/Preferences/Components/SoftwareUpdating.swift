// App/Sources/Preferences/Components/SoftwareUpdating.swift
import Foundation
import SharedKit
import Sparkle

/// The slice of Sparkle's updater that Capso drives.
///
/// `UpdateManager` talks to this instead of `SPUUpdater` directly so its behaviour
/// can be unit tested without starting a real updater. `SPUUpdater` is already
/// main-actor isolated (`NS_SWIFT_UI_ACTOR`), matching this protocol's isolation.
@MainActor
protocol SoftwareUpdating: AnyObject {
    /// Whether the user can start an update check right now.
    var canCheckForUpdates: Bool { get }
    /// Whether Sparkle checks for updates in the background.
    var automaticallyChecksForUpdates: Bool { get set }
    /// The stored "install updates automatically" preference.
    ///
    /// Deliberately not `SPUUpdater.automaticallyDownloadsUpdates`: that getter
    /// reports `false` whenever automatic checks are off, which would drag the
    /// two settings around together.
    var storedAutomaticallyDownloadsUpdates: Bool { get set }
    /// How often background checks run, in seconds.
    var updateCheckInterval: TimeInterval { get set }

    /// Silently fetches update information without showing Sparkle's UI.
    func checkForUpdateInformation()
    /// Runs a user-initiated check, showing Sparkle's UI.
    func checkForUpdates()
}

/// Reads and writes Sparkle's persisted "install updates automatically"
/// preference, bypassing `SPUUpdater`'s accessors for it.
///
/// Both of Sparkle's accessors are gated on `allowsAutomaticUpdates`, which is
/// itself tied to `automaticallyChecksForUpdates`: the getter reports `false`
/// and the setter silently drops the write while background checks are off
/// (`SPUUpdaterSettings.setAutomaticallyDownloadsUpdates:`). Capso keeps the two
/// settings independent, so it goes to the stored value directly. Sparkle
/// observes this key and picks the change up on its own.
enum AutomaticInstallPreference {
    static let key = "SUAutomaticallyUpdate"

    /// - Parameter fallback: The bundle's `SUAutomaticallyUpdate` value, used
    ///   until the user has made a choice.
    static func value(in defaults: UserDefaults, fallback: Bool?) -> Bool {
        defaults.object(forKey: key) as? Bool ?? fallback ?? false
    }

    static func setValue(_ newValue: Bool, in defaults: UserDefaults) {
        defaults.set(newValue, forKey: key)
    }
}

extension SPUUpdater: SoftwareUpdating {
    var storedAutomaticallyDownloadsUpdates: Bool {
        get {
            AutomaticInstallPreference.value(
                in: .standard,
                fallback: Bundle.main.object(forInfoDictionaryKey: AutomaticInstallPreference.key) as? Bool
            )
        }
        set { AutomaticInstallPreference.setValue(newValue, in: .standard) }
    }
}

/// Stand-in updater used in Offline Mode so Sparkle's `SPUStandardUpdaterController`
/// is never instantiated. Reads Sparkle's stored `UserDefaults` values read-only
/// without writing anything back, and turns all update checks into no-ops.
@MainActor
final class OfflineSoftwareUpdater: SoftwareUpdating {
    private let defaults: UserDefaults
    private let bundle: Bundle

    init(defaults: UserDefaults = .standard, bundle: Bundle = .main) {
        self.defaults = defaults
        self.bundle = bundle
    }

    var canCheckForUpdates: Bool { false }

    var automaticallyChecksForUpdates: Bool {
        get {
            if let stored = defaults.object(forKey: "SUEnableAutomaticChecks") as? Bool {
                return stored
            }
            return bundle.object(forInfoDictionaryKey: "SUEnableAutomaticChecks") as? Bool ?? true
        }
        set {}
    }

    var storedAutomaticallyDownloadsUpdates: Bool {
        get {
            AutomaticInstallPreference.value(
                in: defaults,
                fallback: bundle.object(forInfoDictionaryKey: AutomaticInstallPreference.key) as? Bool
            )
        }
        set {}
    }

    var updateCheckInterval: TimeInterval {
        get {
            if let stored = defaults.object(forKey: "SUScheduledCheckInterval") as? TimeInterval {
                return stored
            }
            if let fallback = bundle.object(forInfoDictionaryKey: "SUScheduledCheckInterval") as? TimeInterval {
                return fallback
            }
            return UpdateCheckFrequency.daily.timeInterval
        }
        set {}
    }

    func checkForUpdateInformation() {}

    func checkForUpdates() {}
}
