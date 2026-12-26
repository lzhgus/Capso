import Foundation
import Synchronization

/// User recordings and exports never wait for a background encoder.
public final class ForegroundMedia: Sendable {
    public static let changed = Notification.Name("capsoForegroundMediaChanged")
    @TaskLocal public static var backgroundExport = false
    private static let count = Mutex(0)
    public static var active: Bool { count.withLock { $0 > 0 } }

    public init() {
        if Self.count.withLock({ $0 += 1; return $0 == 1 }) {
            NotificationCenter.default.post(name: Self.changed, object: nil)
        }
    }

    deinit {
        if Self.count.withLock({ $0 -= 1; return $0 == 0 }) {
            NotificationCenter.default.post(name: Self.changed, object: nil)
        }
    }
}
