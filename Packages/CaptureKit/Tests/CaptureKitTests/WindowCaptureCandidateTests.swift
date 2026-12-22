import CoreGraphics
import Foundation
import Testing
@testable import CaptureKit

@Suite("Window capture candidates")
struct WindowCaptureCandidateTests {
    @Test("Includes an unlabeled system menu bar without an owning application")
    func includesUnlabeledSystemMenuBar() {
        #expect(ContentEnumerator.isCaptureCandidate(
            frame: CGRect(x: 0, y: 0, width: 1920, height: 30),
            isOnScreen: true,
            title: "",
            appName: "",
            appBundleIdentifier: nil,
            hasOwningApplication: false,
            windowLayer: Int(CGWindowLevelForKey(.mainMenuWindow)),
            isOwnAppWindow: false
        ))
    }

    @Test("Includes a system menu bar with an unidentified owning application")
    func includesSystemMenuBarWithPlaceholderOwner() {
        #expect(ContentEnumerator.isCaptureCandidate(
            frame: CGRect(x: 0, y: 0, width: 1728, height: 33),
            isOnScreen: true,
            title: "Menubar",
            appName: "",
            appBundleIdentifier: "",
            hasOwningApplication: true,
            windowLayer: Int(CGWindowLevelForKey(.mainMenuWindow)),
            isOwnAppWindow: false
        ))
    }

    @Test("Includes elevated application popovers")
    func includesElevatedApplicationPopover() {
        #expect(ContentEnumerator.isCaptureCandidate(
            frame: CGRect(x: 840, y: 30, width: 240, height: 160),
            isOnScreen: true,
            title: "",
            appName: "Control Center",
            appBundleIdentifier: "com.apple.controlcenter",
            hasOwningApplication: true,
            windowLayer: 27,
            isOwnAppWindow: false
        ))
    }

    @Test("Excludes tiny ownerless status windows")
    func excludesTinyOwnerlessStatusWindow() {
        #expect(!ContentEnumerator.isCaptureCandidate(
            frame: CGRect(x: 1896, y: 1, width: 28, height: 28),
            isOnScreen: true,
            title: "StatusIndicator",
            appName: "",
            appBundleIdentifier: nil,
            hasOwningApplication: false,
            windowLayer: Int(CGWindowLevelForKey(.cursorWindow)),
            isOwnAppWindow: false
        ))
    }

    @Test("Includes a normal application window")
    func includesNormalApplicationWindow() {
        #expect(ContentEnumerator.isCaptureCandidate(
            frame: CGRect(x: 120, y: 80, width: 800, height: 600),
            isOnScreen: true,
            title: "Documents",
            appName: "Finder",
            appBundleIdentifier: "com.apple.finder",
            hasOwningApplication: true,
            windowLayer: 0,
            isOwnAppWindow: false
        ))
    }

    @Test(
        "Excludes full-screen system overlay windows",
        arguments: [
            ("Dock", "com.apple.dock"),
            ("Notification Center", "com.apple.notificationcenterui"),
            ("Window Manager", "com.apple.WindowManager"),
            ("Wallpaper", "com.apple.wallpaper"),
        ]
    )
    func excludesFullScreenSystemOverlay(appName: String, bundleID: String) {
        #expect(ContentEnumerator.isCaptureCandidate(
            frame: CGRect(x: 0, y: 0, width: 1728, height: 1117),
            isOnScreen: true,
            title: appName,
            appName: appName,
            appBundleIdentifier: bundleID,
            hasOwningApplication: true,
            windowLayer: 20,
            isOwnAppWindow: false
        ) == false)
    }

    @Test("Builds z-ordered WindowInfo directly from CGWindowList dictionaries and caches PID lookups")
    func buildsWindowsFromCGWindowListPreservingZOrderAndCachingPID() {
        func makeEntry(
            id: CGWindowID,
            title: String = "",
            owner: String = "",
            pid: pid_t,
            frame: CGRect,
            layer: Int = 0,
            alpha: Double = 1.0,
            isOnScreen: Bool = true,
            sharingState: CGWindowSharingType = .readOnly
        ) -> [String: Any] {
            [
                kCGWindowNumber as String: NSNumber(value: id),
                kCGWindowName as String: title,
                kCGWindowOwnerName as String: owner,
                kCGWindowOwnerPID as String: NSNumber(value: pid),
                kCGWindowBounds as String: frame.dictionaryRepresentation,
                kCGWindowLayer as String: NSNumber(value: layer),
                kCGWindowAlpha as String: NSNumber(value: alpha),
                kCGWindowIsOnscreen as String: NSNumber(value: isOnScreen),
                kCGWindowSharingState as String: NSNumber(value: sharingState.rawValue),
            ]
        }

        let entries: [[String: Any]] = [
            // Dock overlay at layer 20 -> must be excluded
            makeEntry(id: 1, title: "Dock", owner: "Dock", pid: 10, frame: CGRect(x: 0, y: 0, width: 1920, height: 1080), layer: 20),
            // System menubar owned by Window Server (no NSRunningApplication) -> must be included
            makeEntry(id: 2, title: "Menubar", owner: "Window Server", pid: 11, frame: CGRect(x: 0, y: 0, width: 1920, height: 30), layer: Int(CGWindowLevelForKey(.mainMenuWindow))),
            // Invisible alpha=0 helper window -> must be excluded
            makeEntry(id: 3, title: "Hidden", owner: "Safari", pid: 20, frame: CGRect(x: 0, y: 0, width: 900, height: 700), layer: 0, alpha: 0.0),
            // Protected non-shareable window (sharingType == .none) -> must be excluded before PID lookup
            makeEntry(id: 8, title: "1Password", owner: "1Password", pid: 40, frame: CGRect(x: 120, y: 120, width: 500, height: 400), layer: 0, sharingState: .none),
            // Frontmost app window
            makeEntry(id: 4, title: "Docs", owner: "Safari", pid: 20, frame: CGRect(x: 100, y: 80, width: 1000, height: 700), layer: 0),
            // Second window from same PID (should hit PID lookup cache)
            makeEntry(id: 5, title: "", owner: "Safari", pid: 20, frame: CGRect(x: 200, y: 120, width: 800, height: 600), layer: 0),
            // Offscreen window -> must be excluded
            makeEntry(id: 6, title: "Offscreen", owner: "Finder", pid: 30, frame: CGRect(x: 50, y: 50, width: 600, height: 400), isOnScreen: false),
            // Own app elevated window -> must be included via ownPID
            makeEntry(id: 7, title: "Pinned", owner: "Capso", pid: 99, frame: CGRect(x: 300, y: 200, width: 400, height: 300), layer: 1000),
        ]

        var lookupCounts: [pid_t: Int] = [:]
        let apps: [pid_t: ContentEnumerator.RunningApplicationMetadata] = [
            10: .init(bundleIdentifier: "com.apple.dock", localizedName: "Dock"),
            20: .init(bundleIdentifier: "com.apple.Safari", localizedName: "Safari"),
            30: .init(bundleIdentifier: "com.apple.finder", localizedName: "Finder"),
            99: .init(bundleIdentifier: "com.capso.app", localizedName: "Capso"),
        ]

        let windows = ContentEnumerator.windows(
            from: entries,
            runningAppForPID: { pid in
                lookupCounts[pid, default: 0] += 1
                return apps[pid]
            },
            ownBundleIdentifier: "com.capso.app",
            ownPID: 99
        )

        #expect(windows.map(\.id) == [2, 4, 5, 7])
        #expect(windows[0].title == "Menubar")
        #expect(windows[0].appName == "")
        #expect(windows[1].title == "Docs")
        #expect(windows[1].appBundleIdentifier == "com.apple.Safari")
        #expect(windows[2].title == "Safari")
        #expect(windows[3].title == "Pinned")
        // PID 20 appeared 3 times (id=3 was skipped by alpha==0 before lookup, id=4 and id=5 share one lookup).
        #expect(lookupCounts[20] == 1)
    }
}
