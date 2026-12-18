import Foundation

/// Process-wide network policy governing Offline Mode.
///
/// Evaluated once at launch (`NetworkPolicy.process`) so Sparkle, Cloud Share,
/// and online translation never initialize network subsystems or open outbound
/// connections while Offline Mode is active. Uses the `"OfflineMode"`
/// `UserDefaults` key so MDM Configuration Profiles can enforce it.
public struct NetworkPolicy: Equatable, Sendable {
    public static let defaultsKey = "OfflineMode"

    public let isOffline: Bool
    public let isManaged: Bool

    public init(isOffline: Bool, isManaged: Bool = false) {
        self.isOffline = isOffline
        self.isManaged = isManaged
    }

    public init(defaults: UserDefaults = .standard) {
        self.isOffline = defaults.bool(forKey: Self.defaultsKey)
        self.isManaged = defaults.objectIsForced(forKey: Self.defaultsKey)
    }

    public static let process = NetworkPolicy(defaults: .standard)

    public static var isOffline: Bool { process.isOffline }
    public static var isManaged: Bool { process.isManaged }
}
