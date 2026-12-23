import AppKit
import CoreGraphics
import Foundation
import os

public struct WindowInfo: Identifiable, Sendable {
    public let id: CGWindowID
    public let title: String
    public let appName: String
    public let appBundleIdentifier: String?
    public let frame: CGRect
    public let isOnScreen: Bool
    public let windowLayer: Int

    public init(
        id: CGWindowID, title: String, appName: String, appBundleIdentifier: String? = nil,
        frame: CGRect, isOnScreen: Bool = true, windowLayer: Int = 0
    ) {
        self.id = id
        self.title = title
        self.appName = appName
        self.appBundleIdentifier = appBundleIdentifier
        self.frame = frame
        self.isOnScreen = isOnScreen
        self.windowLayer = windowLayer
    }
}

public enum ContentEnumerator {
    struct RunningApplicationMetadata: Equatable, Sendable {
        let bundleIdentifier: String?
        let localizedName: String?
        let activationPolicyRawValue: Int?

        init(
            bundleIdentifier: String?,
            localizedName: String?,
            activationPolicyRawValue: Int? = nil
        ) {
            self.bundleIdentifier = bundleIdentifier
            self.localizedName = localizedName
            self.activationPolicyRawValue = activationPolicyRawValue
        }
    }

    /// Cross-snapshot PID -> `NSRunningApplication` metadata cache with short monotonic TTL,
    /// `NSWorkspace` launch/terminate invalidation, and `kCGWindowOwnerName` PID-reuse guard.
    final class RunningApplicationMetadataCache: @unchecked Sendable {
        private struct Entry: Sendable {
            let metadata: RunningApplicationMetadata?
            let observedOwnerName: String?
            let expiresAt: TimeInterval
        }

        private struct State: Sendable {
            var entries: [pid_t: Entry] = [:]
            var invalidationEpoch: UInt64 = 0
            var hits = 0
            var misses = 0
        }

        static let shared = RunningApplicationMetadataCache(
            ttl: 5.0,
            negativeTTL: 2.0,
            maxEntries: 256,
            now: { ProcessInfo.processInfo.systemUptime },
            lookup: { pid in
                guard let app = NSRunningApplication(processIdentifier: pid), !app.isTerminated else {
                    return nil
                }
                return RunningApplicationMetadata(
                    bundleIdentifier: app.bundleIdentifier,
                    localizedName: app.localizedName,
                    activationPolicyRawValue: app.activationPolicy.rawValue
                )
            },
            notificationCenter: NSWorkspace.shared.notificationCenter
        )

        private let ttl: TimeInterval
        private let negativeTTL: TimeInterval
        private let maxEntries: Int
        private let now: @Sendable () -> TimeInterval
        private let lookup: @Sendable (pid_t) -> RunningApplicationMetadata?
        private let state = OSAllocatedUnfairLock<State>(initialState: State())
        private let notificationCenter: NotificationCenter?
        private var observers: [NSObjectProtocol] = []

        var stats: (hits: Int, misses: Int, count: Int) {
            state.withLock { ($0.hits, $0.misses, $0.entries.count) }
        }

        init(
            ttl: TimeInterval = 5.0,
            negativeTTL: TimeInterval = 2.0,
            maxEntries: Int = 256,
            now: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
            lookup: @escaping @Sendable (pid_t) -> RunningApplicationMetadata?,
            notificationCenter: NotificationCenter? = nil
        ) {
            self.ttl = max(0, ttl)
            self.negativeTTL = max(0, negativeTTL)
            self.maxEntries = max(1, maxEntries)
            self.now = now
            self.lookup = lookup
            self.notificationCenter = notificationCenter

            if let notificationCenter {
                let names: [Notification.Name] = [
                    NSWorkspace.didLaunchApplicationNotification,
                    NSWorkspace.didTerminateApplicationNotification,
                ]
                observers = names.map { name in
                    notificationCenter.addObserver(forName: name, object: nil, queue: nil) { [weak self] note in
                        guard let self else { return }
                        if let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication {
                            let pid = app.processIdentifier
                            if pid > 0 {
                                self.invalidate(pid: pid)
                            } else {
                                self.invalidateAll()
                            }
                        } else if let pidNumber = note.userInfo?["pid"] as? NSNumber {
                            let pid = pid_t(pidNumber.int32Value)
                            if pid > 0 {
                                self.invalidate(pid: pid)
                            } else {
                                self.invalidateAll()
                            }
                        } else {
                            self.invalidateAll()
                        }
                    }
                }
            }
        }

        deinit {
            if let notificationCenter {
                for observer in observers {
                    notificationCenter.removeObserver(observer)
                }
            }
        }

        func metadata(for pid: pid_t, observedOwnerName: String? = nil) -> RunningApplicationMetadata? {
            let currentTime = now()
            let normalizedOwner: String? = {
                guard let observedOwnerName, !observedOwnerName.isEmpty else { return nil }
                return observedOwnerName
            }()

            let cached: (hit: Bool, value: RunningApplicationMetadata?, epoch: UInt64) = state.withLock { s in
                guard let entry = s.entries[pid] else {
                    return (false, nil, s.invalidationEpoch)
                }
                if entry.expiresAt <= currentTime {
                    s.entries.removeValue(forKey: pid)
                    return (false, nil, s.invalidationEpoch)
                }
                // Guard against fast PID reuse before NSWorkspace delivers terminate/launch notifications:
                // if WindowServer reports a different owner name for this PID (including when a previously
                // ownerless negative entry now has a real owner name), force an immediate refresh and bump
                // invalidationEpoch so any concurrent in-flight lookup for the old PID cannot write stale data back.
                if let normalizedOwner, entry.observedOwnerName != normalizedOwner {
                    s.entries.removeValue(forKey: pid)
                    s.invalidationEpoch &+= 1
                    return (false, nil, s.invalidationEpoch)
                }
                s.hits &+= 1
                return (true, entry.metadata, s.invalidationEpoch)
            }
            if cached.hit {
                return cached.value
            }

            // Perform AppKit / LaunchServices lookup outside the lock.
            let resolved = lookup(pid)
            let expiry = currentTime + (resolved != nil ? ttl : negativeTTL)
            let recordedOwner = normalizedOwner ?? resolved?.localizedName
            let epochBeforeLookup = cached.epoch

            state.withLock { s in
                s.misses &+= 1
                // Skip write-back if an invalidation arrived while `lookup(pid)` was in flight.
                guard s.invalidationEpoch == epochBeforeLookup else { return }
                if s.entries.count >= maxEntries {
                    // Opportunistically sweep expired entries first; if still full, clear to stay bounded.
                    s.entries = s.entries.filter { $0.value.expiresAt > currentTime }
                    if s.entries.count >= maxEntries {
                        s.entries.removeAll(keepingCapacity: true)
                    }
                }
                s.entries[pid] = Entry(
                    metadata: resolved,
                    observedOwnerName: recordedOwner,
                    expiresAt: expiry
                )
            }
            return resolved
        }

        func invalidate(pid: pid_t) {
            state.withLock { s in
                s.invalidationEpoch &+= 1
                _ = s.entries.removeValue(forKey: pid)
            }
        }

        func invalidateAll() {
            state.withLock { s in
                s.invalidationEpoch &+= 1
                s.entries.removeAll(keepingCapacity: true)
            }
        }
    }

    /// Fast (~1-3ms) front-to-back window discovery backed directly by
    /// `CGWindowListCopyWindowInfo` + cached `NSRunningApplication` metadata, avoiding the
    /// 150-500ms+ `SCShareableContent` XPC round-trip during hover/focus.
    /// `SCShareableContent` is reserved for actual capture after selection.
    public static func windowsSnapshot() -> [WindowInfo] {
        guard let list = CGWindowListCopyWindowInfo(
            [.optionOnScreenOnly, .excludeDesktopElements],
            kCGNullWindowID
        ) as? [[String: Any]] else {
            return []
        }
        return windows(
            from: list,
            runningAppCache: .shared,
            ownBundleIdentifier: Bundle.main.bundleIdentifier,
            ownPID: ProcessInfo.processInfo.processIdentifier
        )
    }

    public static func windows() async throws -> [WindowInfo] {
        windowsSnapshot()
    }

    private static let keyWindowNumber = kCGWindowNumber as String
    private static let keyWindowBounds = kCGWindowBounds as String
    private static let keyWindowAlpha = kCGWindowAlpha as String
    private static let keyWindowSharingState = kCGWindowSharingState as String
    private static let keyWindowIsOnscreen = kCGWindowIsOnscreen as String
    private static let keyWindowLayer = kCGWindowLayer as String
    private static let keyWindowName = kCGWindowName as String
    private static let keyWindowOwnerName = kCGWindowOwnerName as String
    private static let keyWindowOwnerPID = kCGWindowOwnerPID as String
    private static let sharingStateNone = Int(CGWindowSharingType.none.rawValue)
    private static let mainMenuWindowLevel = Int(CGWindowLevelForKey(.mainMenuWindow))
    private static let screenSaverWindowLevel = Int(CGWindowLevelForKey(.screenSaverWindow))

    @inline(__always)
    private static func trimmed(_ string: String?) -> String {
        guard let string, !string.isEmpty else { return "" }
        // Fast path: avoid CharacterSet scan & allocation when ends are non-whitespace ASCII.
        let utf8 = string.utf8
        if let first = utf8.first, let last = utf8.last,
           first > 0x20, first < 0x7F, last > 0x20, last < 0x7F {
            return string
        }
        return string.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func windows(
        from windowList: [[String: Any]],
        runningAppCache: RunningApplicationMetadataCache,
        ownBundleIdentifier: String? = Bundle.main.bundleIdentifier,
        ownPID: pid_t? = ProcessInfo.processInfo.processIdentifier
    ) -> [WindowInfo] {
        windows(
            from: windowList,
            lookupRunningApp: { pid, ownerName in
                runningAppCache.metadata(for: pid, observedOwnerName: ownerName)
            },
            usePerCallCache: false,
            ownBundleIdentifier: ownBundleIdentifier,
            ownPID: ownPID
        )
    }

    static func windows(
        from windowList: [[String: Any]],
        runningAppForPID: (pid_t) -> RunningApplicationMetadata?,
        ownBundleIdentifier: String? = Bundle.main.bundleIdentifier,
        ownPID: pid_t? = ProcessInfo.processInfo.processIdentifier
    ) -> [WindowInfo] {
        windows(
            from: windowList,
            lookupRunningApp: { pid, _ in runningAppForPID(pid) },
            usePerCallCache: true,
            ownBundleIdentifier: ownBundleIdentifier,
            ownPID: ownPID
        )
    }

    private static func windows(
        from windowList: [[String: Any]],
        lookupRunningApp: (pid_t, String) -> RunningApplicationMetadata?,
        usePerCallCache: Bool,
        ownBundleIdentifier: String?,
        ownPID: pid_t?
    ) -> [WindowInfo] {
        var runningAppCache: [pid_t: RunningApplicationMetadata?] = [:]
        if usePerCallCache {
            runningAppCache.reserveCapacity(min(windowList.count, 32))
        }

        var results: [WindowInfo] = []
        results.reserveCapacity(min(windowList.count, 64))

        for entry in windowList {
            let alpha = (entry[keyWindowAlpha] as? NSNumber)?.doubleValue ?? 1.0
            guard alpha > 0 else { continue }

            let isOnScreen = (entry[keyWindowIsOnscreen] as? NSNumber)?.boolValue ?? true
            guard isOnScreen else { continue }

            // Skip protected / non-shareable windows (e.g. password managers, DRM, or
            // privacy-protected overlays) that ScreenCaptureKit refuses to capture.
            if let sharingState = (entry[keyWindowSharingState] as? NSNumber)?.intValue,
               sharingState == sharingStateNone {
                continue
            }

            guard let windowID = (entry[keyWindowNumber] as? NSNumber)?.uint32Value,
                  let boundsDict = entry[keyWindowBounds] as? NSDictionary,
                  let frame = CGRect(dictionaryRepresentation: boundsDict as CFDictionary) else {
                continue
            }

            // Cheap geometric reject before PID/LaunchServices lookup and string trimming.
            guard frame.width > 100, frame.height >= 20 else { continue }
            let windowLayer = (entry[keyWindowLayer] as? NSNumber)?.intValue ?? 0
            if frame.height <= 50 && windowLayer != mainMenuWindowLevel {
                continue
            }

            let rawOwnerName = trimmed(entry[keyWindowOwnerName] as? String)
            let pid = (entry[keyWindowOwnerPID] as? NSNumber)?.int32Value
            let appMeta: RunningApplicationMetadata?
            if let pid {
                if usePerCallCache {
                    if let cached = runningAppCache[pid] {
                        appMeta = cached
                    } else {
                        let resolved = lookupRunningApp(pid, rawOwnerName)
                        runningAppCache[pid] = resolved
                        appMeta = resolved
                    }
                } else {
                    appMeta = lookupRunningApp(pid, rawOwnerName)
                }
            } else {
                appMeta = nil
            }

            let bundleIdentifier = appMeta?.bundleIdentifier
            if let bundleIdentifier, excludedSystemOverlayBundleIDs.contains(bundleIdentifier) {
                continue
            }

            let trimmedTitle = trimmed(entry[keyWindowName] as? String)

            let hasOwningApplication = appMeta != nil
            let appName: String
            if let appMeta {
                appName = rawOwnerName.isEmpty ? (appMeta.localizedName ?? "") : rawOwnerName
            } else {
                appName = ""
            }

            let isOwnAppWindow: Bool = {
                if let ownPID, let pid, pid == ownPID { return true }
                if let ownBundleIdentifier, let bundleIdentifier, bundleIdentifier == ownBundleIdentifier {
                    return true
                }
                return false
            }()

            guard isCaptureCandidate(
                frame: frame,
                isOnScreen: isOnScreen,
                title: trimmedTitle,
                appName: appName,
                appBundleIdentifier: bundleIdentifier,
                hasOwningApplication: hasOwningApplication,
                windowLayer: windowLayer,
                isOwnAppWindow: isOwnAppWindow
            ) else {
                continue
            }

            let resolvedTitle = trimmedTitle.isEmpty
                ? (appName.isEmpty ? "Untitled Window" : appName)
                : trimmedTitle

            results.append(WindowInfo(
                id: windowID,
                title: resolvedTitle,
                appName: appName,
                appBundleIdentifier: bundleIdentifier,
                frame: frame,
                isOnScreen: isOnScreen,
                windowLayer: windowLayer
            ))
        }

        return results
    }

    /// System overlays that sit above app windows and steal hit testing.
    /// `com.apple.dock` owns a transparent display-sized window at layer 20.
    private static let excludedSystemOverlayBundleIDs: Set<String> = [
        "com.apple.dock",
        "com.apple.notificationcenterui",
        "com.apple.WindowManager",
        "com.apple.wallpaper",
    ]

    static func isCaptureCandidate(
        frame: CGRect,
        isOnScreen: Bool,
        title: String,
        appName: String,
        appBundleIdentifier: String?,
        hasOwningApplication: Bool,
        windowLayer: Int,
        isOwnAppWindow: Bool
    ) -> Bool {
        if let bundleID = appBundleIdentifier,
           excludedSystemOverlayBundleIDs.contains(bundleID) {
            return false
        }

        let hasUsableLabel = !title.isEmpty || !appName.isEmpty
        let hasIdentifiedOwningApplication = !appName.isEmpty
            || !(appBundleIdentifier?.isEmpty ?? true)
        let isSystemMenuBar = !hasIdentifiedOwningApplication
            && windowLayer == mainMenuWindowLevel
        let isElevatedApplicationWindow = hasOwningApplication
            && windowLayer > 0
            && windowLayer < screenSaverWindowLevel
        let hasUsableSize = frame.width > 100
            && (frame.height > 50 || (isSystemMenuBar && frame.height >= 20))

        return hasUsableSize
            && isOnScreen
            && (hasOwningApplication || isSystemMenuBar)
            && (hasUsableLabel || isSystemMenuBar)
            && (windowLayer == 0
                || isOwnAppWindow
                || isElevatedApplicationWindow
                || isSystemMenuBar)
    }
}
