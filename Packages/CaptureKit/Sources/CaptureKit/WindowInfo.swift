import AppKit
import Foundation
import CoreGraphics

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
    struct RunningApplicationMetadata: Sendable {
        let bundleIdentifier: String?
        let localizedName: String?
    }

    /// Fast (~1-3ms) front-to-back window discovery backed directly by
    /// `CGWindowListCopyWindowInfo` + `NSRunningApplication`, avoiding the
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
            runningAppForPID: { pid in
                guard let app = NSRunningApplication(processIdentifier: pid) else { return nil }
                return RunningApplicationMetadata(
                    bundleIdentifier: app.bundleIdentifier,
                    localizedName: app.localizedName
                )
            },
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
        runningAppForPID: (pid_t) -> RunningApplicationMetadata?,
        ownBundleIdentifier: String? = Bundle.main.bundleIdentifier,
        ownPID: pid_t? = ProcessInfo.processInfo.processIdentifier
    ) -> [WindowInfo] {
        var runningAppCache: [pid_t: RunningApplicationMetadata?] = [:]
        runningAppCache.reserveCapacity(min(windowList.count, 32))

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

            let pid = (entry[keyWindowOwnerPID] as? NSNumber)?.int32Value
            let appMeta: RunningApplicationMetadata?
            if let pid {
                if let cached = runningAppCache[pid] {
                    appMeta = cached
                } else {
                    let resolved = runningAppForPID(pid)
                    runningAppCache[pid] = resolved
                    appMeta = resolved
                }
            } else {
                appMeta = nil
            }

            let bundleIdentifier = appMeta?.bundleIdentifier
            if let bundleIdentifier, excludedSystemOverlayBundleIDs.contains(bundleIdentifier) {
                continue
            }

            let trimmedTitle = trimmed(entry[keyWindowName] as? String)
            let rawOwnerName = trimmed(entry[keyWindowOwnerName] as? String)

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
