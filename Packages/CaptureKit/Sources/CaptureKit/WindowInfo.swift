import AppKit
import Foundation
import CoreGraphics
@preconcurrency import ScreenCaptureKit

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

    public init(from scWindow: SCWindow) {
        let title = scWindow.title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let app = scWindow.owningApplication
        self.init(
            id: scWindow.windowID, title: title.isEmpty ? (app?.applicationName ?? "Untitled Window") : title,
            appName: app?.applicationName ?? "", appBundleIdentifier: app?.bundleIdentifier,
            frame: scWindow.frame, isOnScreen: scWindow.isOnScreen, windowLayer: scWindow.windowLayer
        )
    }
}

public struct DisplayInfo: Identifiable, Sendable {
    public let id: CGDirectDisplayID
    public let width: Int
    public let height: Int
    public let frame: CGRect

    public init(from scDisplay: SCDisplay) {
        self.id = scDisplay.displayID
        self.width = scDisplay.width
        self.height = scDisplay.height
        self.frame = scDisplay.frame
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

    static func windows(
        from windowList: [[String: Any]],
        runningAppForPID: (pid_t) -> RunningApplicationMetadata?,
        ownBundleIdentifier: String? = Bundle.main.bundleIdentifier,
        ownPID: pid_t? = ProcessInfo.processInfo.processIdentifier
    ) -> [WindowInfo] {
        var runningAppCache: [pid_t: RunningApplicationMetadata?] = [:]
        runningAppCache.reserveCapacity(min(windowList.count, 32))

        var results: [WindowInfo] = []
        results.reserveCapacity(windowList.count)

        for entry in windowList {
            guard let windowID = (entry[kCGWindowNumber as String] as? NSNumber)?.uint32Value,
                  let boundsDict = entry[kCGWindowBounds as String] as? NSDictionary,
                  let frame = CGRect(dictionaryRepresentation: boundsDict as CFDictionary) else {
                continue
            }

            let alpha = (entry[kCGWindowAlpha as String] as? NSNumber)?.doubleValue ?? 1.0
            guard alpha > 0 else { continue }

            // Skip protected / non-shareable windows (e.g. password managers, DRM, or
            // privacy-protected overlays) that ScreenCaptureKit refuses to capture.
            if let sharingState = (entry[kCGWindowSharingState as String] as? NSNumber)?.intValue,
               sharingState == Int(CGWindowSharingType.none.rawValue) {
                continue
            }

            let isOnScreen = (entry[kCGWindowIsOnscreen as String] as? NSNumber)?.boolValue ?? true
            let windowLayer = (entry[kCGWindowLayer as String] as? NSNumber)?.intValue ?? 0
            let trimmedTitle = (entry[kCGWindowName as String] as? String)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let rawOwnerName = (entry[kCGWindowOwnerName as String] as? String)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let pid = (entry[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value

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

            let hasOwningApplication = appMeta != nil
            let appName: String
            if let appMeta {
                appName = rawOwnerName.isEmpty ? (appMeta.localizedName ?? "") : rawOwnerName
            } else {
                appName = ""
            }
            let bundleIdentifier = appMeta?.bundleIdentifier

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

    /// Sorts windows to match `zOrder` (front-to-back). Windows missing from
    /// `zOrder` keep their relative order and go after the known ones.
    static func orderedFrontToBack<Window>(
        _ windows: [Window],
        id: (Window) -> CGWindowID,
        zOrder: [CGWindowID]
    ) -> [Window] {
        guard !zOrder.isEmpty else { return windows }
        let rank = Dictionary(zOrder.enumerated().map { ($1, $0) }, uniquingKeysWith: { first, _ in first })
        return windows.enumerated()
            .sorted { lhs, rhs in
                let l = rank[id(lhs.element)] ?? Int.max
                let r = rank[id(rhs.element)] ?? Int.max
                return l != r ? l < r : lhs.offset < rhs.offset
            }
            .map(\.element)
    }

    /// System overlays that sit above app windows and steal hit testing.
    /// `com.apple.dock` owns a transparent display-sized window at layer 20.
    private static let excludedSystemOverlayBundleIDs: Set<String> = [
        "com.apple.dock",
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
            && windowLayer == Int(CGWindowLevelForKey(.mainMenuWindow))
        let isElevatedApplicationWindow = hasOwningApplication
            && windowLayer > 0
            && windowLayer < Int(CGWindowLevelForKey(.screenSaverWindow))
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

    public static func displays() async throws -> [DisplayInfo] {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        return content.displays.map { DisplayInfo(from: $0) }
    }

    public static func scWindow(for windowID: CGWindowID) async throws -> SCWindow? {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        return content.windows.first { $0.windowID == windowID }
    }

    public static func scDisplay(for displayID: CGDirectDisplayID) async throws -> SCDisplay? {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        return content.displays.first { $0.displayID == displayID }
    }

    public static func mainDisplay() async throws -> SCDisplay? {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        return content.displays.first { $0.displayID == CGMainDisplayID() }
    }
}
