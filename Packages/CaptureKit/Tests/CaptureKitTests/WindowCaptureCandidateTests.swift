import AppKit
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

    @Test("RunningApplicationMetadataCache reuses entries across snapshots, honors TTL, invalidates on workspace notifications, and guards against PID reuse")
    func metadataCacheLifecycleAndPIDReuseSafety() {
        func makeEntry(id: CGWindowID, owner: String, pid: pid_t) -> [String: Any] {
            [
                kCGWindowNumber as String: NSNumber(value: id),
                kCGWindowName as String: "Window \(id)",
                kCGWindowOwnerName as String: owner,
                kCGWindowOwnerPID as String: NSNumber(value: pid),
                kCGWindowBounds as String: CGRect(x: 100, y: 100, width: 800, height: 600).dictionaryRepresentation,
                kCGWindowLayer as String: NSNumber(value: 0),
                kCGWindowAlpha as String: NSNumber(value: 1.0),
                kCGWindowIsOnscreen as String: NSNumber(value: true),
                kCGWindowSharingState as String: NSNumber(value: CGWindowSharingType.readOnly.rawValue),
            ]
        }

        final class ClockBox: @unchecked Sendable {
            var now: TimeInterval = 100.0
        }
        final class LookupState: @unchecked Sendable {
            var counts: [pid_t: Int] = [:]
            var table: [pid_t: ContentEnumerator.RunningApplicationMetadata] = [
                20: .init(bundleIdentifier: "com.apple.Safari", localizedName: "Safari", activationPolicyRawValue: 0),
                30: .init(bundleIdentifier: "com.apple.finder", localizedName: "Finder", activationPolicyRawValue: 0),
            ]
        }

        let clock = ClockBox()
        let lookupState = LookupState()
        let nc = NotificationCenter()
        let cache = ContentEnumerator.RunningApplicationMetadataCache(
            ttl: 5.0,
            negativeTTL: 2.0,
            maxEntries: 8,
            now: { clock.now },
            lookup: { pid in
                lookupState.counts[pid, default: 0] += 1
                return lookupState.table[pid]
            },
            notificationCenter: nc
        )

        let snapshot1 = [
            makeEntry(id: 1, owner: "Safari", pid: 20),
            makeEntry(id: 2, owner: "Safari", pid: 20),
            makeEntry(id: 3, owner: "Finder", pid: 30),
            makeEntry(id: 4, owner: "Window Server", pid: 99), // nil metadata (negative cache)
        ]

        // Snapshot 1 populates the cache once per unique PID.
        let w1 = ContentEnumerator.windows(from: snapshot1, runningAppCache: cache, ownBundleIdentifier: "com.capso.app", ownPID: 1)
        #expect(w1.map(\.id) == [1, 2, 3])
        #expect(lookupState.counts[20] == 1)
        #expect(lookupState.counts[30] == 1)
        #expect(lookupState.counts[99] == 1)

        // Snapshot 2 within TTL hits cache with zero new lookups.
        clock.now = 101.0
        let w2 = ContentEnumerator.windows(from: snapshot1, runningAppCache: cache, ownBundleIdentifier: "com.capso.app", ownPID: 1)
        #expect(w2.map(\.id) == [1, 2, 3])
        #expect(lookupState.counts[20] == 1)
        #expect(lookupState.counts[30] == 1)
        #expect(lookupState.counts[99] == 1)

        // After negativeTTL (2s) but before positive TTL (5s), only nil entry (pid 99) refreshes.
        clock.now = 102.5
        _ = ContentEnumerator.windows(from: snapshot1, runningAppCache: cache, ownBundleIdentifier: "com.capso.app", ownPID: 1)
        #expect(lookupState.counts[20] == 1)
        #expect(lookupState.counts[30] == 1)
        #expect(lookupState.counts[99] == 2)

        // PID reuse guard: PID 20 recycled by Terminal BEFORE TTL or workspace notification arrives!
        lookupState.table[20] = .init(bundleIdentifier: "com.apple.Terminal", localizedName: "Terminal", activationPolicyRawValue: 0)
        let recycledSnapshot = [makeEntry(id: 10, owner: "Terminal", pid: 20)]
        let wRecycled = ContentEnumerator.windows(from: recycledSnapshot, runningAppCache: cache, ownBundleIdentifier: "com.capso.app", ownPID: 1)
        #expect(wRecycled.count == 1)
        #expect(wRecycled[0].appName == "Terminal")
        #expect(wRecycled[0].appBundleIdentifier == "com.apple.Terminal")
        #expect(lookupState.counts[20] == 2)

        // Workspace terminate notification invalidates target PID immediately.
        nc.post(name: NSWorkspace.didTerminateApplicationNotification, object: nil, userInfo: ["pid": NSNumber(value: 30)])
        _ = ContentEnumerator.windows(from: [makeEntry(id: 11, owner: "Finder", pid: 30)], runningAppCache: cache, ownBundleIdentifier: "com.capso.app", ownPID: 1)
        #expect(lookupState.counts[30] == 2)

        // Positive TTL expiration refreshes entries.
        clock.now = 110.0
        _ = ContentEnumerator.windows(from: recycledSnapshot, runningAppCache: cache, ownBundleIdentifier: "com.capso.app", ownPID: 1)
        #expect(lookupState.counts[20] == 3)

        // Bounded maxEntries prevents unbounded growth.
        for pid in pid_t(1000)..<pid_t(1030) {
            _ = cache.metadata(for: pid, observedOwnerName: "App\(pid)")
        }
        #expect(cache.stats.count <= 8)

        // Ownerless negative cache entry is immediately invalidated when a non-empty owner name arrives on the same PID.
        cache.invalidateAll()
        let ownerlessPID: pid_t = 555
        #expect(cache.metadata(for: ownerlessPID, observedOwnerName: "") == nil)
        let missesAfterOwnerless = lookupState.counts[ownerlessPID] ?? 0
        #expect(missesAfterOwnerless == 1)
        // Repeat ownerless query hits negative cache.
        #expect(cache.metadata(for: ownerlessPID, observedOwnerName: "") == nil)
        #expect(lookupState.counts[ownerlessPID] == 1)
        // Recycled PID now appears with a real owner name -> must invalidate negative entry immediately.
        lookupState.table[ownerlessPID] = .init(bundleIdentifier: "com.example.Recycled", localizedName: "Recycled")
        let recycledMeta = cache.metadata(for: ownerlessPID, observedOwnerName: "Recycled")
        #expect(recycledMeta?.bundleIdentifier == "com.example.Recycled")
        #expect(lookupState.counts[ownerlessPID] == 2)

        // In-flight lookup race: if invalidate(pid:) fires during lookup(pid), stale result is NOT written back to cache.
        final class RaceState: @unchecked Sendable {
            var cache: ContentEnumerator.RunningApplicationMetadataCache?
            var callCount = 0
        }
        let race = RaceState()
        let raceCache = ContentEnumerator.RunningApplicationMetadataCache(
            ttl: 5.0,
            negativeTTL: 2.0,
            now: { 200.0 },
            lookup: { pid in
                race.callCount += 1
                if race.callCount == 1 {
                    // Simulate terminate notification arriving while lookup #1 is in flight.
                    race.cache?.invalidate(pid: pid)
                    return .init(bundleIdentifier: "com.example.OldApp", localizedName: "OldApp")
                }
                return .init(bundleIdentifier: "com.example.NewApp", localizedName: "NewApp")
            }
        )
        race.cache = raceCache
        let firstResult = raceCache.metadata(for: 777, observedOwnerName: "OldApp")
        #expect(firstResult?.bundleIdentifier == "com.example.OldApp")
        // Because invalidate(pid:) bumped invalidationEpoch mid-lookup, cache must NOT retain OldApp.
        #expect(raceCache.stats.count == 0)
        let secondResult = raceCache.metadata(for: 777, observedOwnerName: "OldApp")
        #expect(secondResult?.bundleIdentifier == "com.example.NewApp")
        #expect(race.callCount == 2)
    }

    @Test("Non-positive PID in terminate notification invalidates entire cache and owner-mismatch eviction bumps epoch")
    func nonPositiveTerminatePIDAndOwnerMismatchEpochRace() {
        let nc = NotificationCenter()
        final class LookupTracker: @unchecked Sendable {
            var calls: [pid_t: Int] = [:]
        }
        let tracker = LookupTracker()
        let cache = ContentEnumerator.RunningApplicationMetadataCache(
            ttl: 5.0,
            negativeTTL: 2.0,
            now: { 100.0 },
            lookup: { pid in
                tracker.calls[pid, default: 0] += 1
                return .init(bundleIdentifier: "com.example.App\(pid)", localizedName: "App\(pid)")
            },
            notificationCenter: nc
        )

        _ = cache.metadata(for: 101, observedOwnerName: "App101")
        _ = cache.metadata(for: 102, observedOwnerName: "App102")
        #expect(cache.stats.count == 2)

        // Terminated app reporting processIdentifier == -1 (or 0) must call invalidateAll().
        nc.post(name: NSWorkspace.didTerminateApplicationNotification, object: nil, userInfo: ["pid": NSNumber(value: -1)])
        #expect(cache.stats.count == 0)

        _ = cache.metadata(for: 101, observedOwnerName: "App101")
        #expect(cache.stats.count == 1)
        nc.post(name: NSWorkspace.didTerminateApplicationNotification, object: nil, userInfo: ["pid": NSNumber(value: 0)])
        #expect(cache.stats.count == 0)

        // Concurrent PID reuse eviction race:
        // Lookup #1 for OldApp is in flight (captured epoch 0). While it is in flight,
        // OldApp gets cached (call #2) and then evicted by a NewApp owner-mismatch (call #3),
        // which bumps invalidationEpoch to 1 and writes NewApp. When lookup #1 returns OldApp,
        // its stale epoch (0 != 1) must prevent overwriting NewApp!
        final class OwnerRaceState: @unchecked Sendable {
            var cache: ContentEnumerator.RunningApplicationMetadataCache?
            var step = 0
        }
        let ownerRace = OwnerRaceState()
        let ownerRaceCache = ContentEnumerator.RunningApplicationMetadataCache(
            ttl: 5.0,
            negativeTTL: 2.0,
            now: { 300.0 },
            lookup: { pid in
                ownerRace.step += 1
                switch ownerRace.step {
                case 1:
                    // Seed OldApp via nested call #2, then trigger owner-mismatch eviction via nested call #3.
                    _ = ownerRace.cache?.metadata(for: pid, observedOwnerName: "OldApp")
                    _ = ownerRace.cache?.metadata(for: pid, observedOwnerName: "NewApp")
                    // Now return stale OldApp from call #1 (captured pre-eviction epoch).
                    return .init(bundleIdentifier: "com.example.OldApp", localizedName: "OldApp")
                case 2:
                    return .init(bundleIdentifier: "com.example.OldApp", localizedName: "OldApp")
                default:
                    return .init(bundleIdentifier: "com.example.NewApp", localizedName: "NewApp")
                }
            }
        )
        ownerRace.cache = ownerRaceCache

        _ = ownerRaceCache.metadata(for: 888, observedOwnerName: "OldApp")
        #expect(ownerRace.step == 3)
        // Cache must hold NewApp (NOT stale OldApp) and serve it as a cache hit without another lookup.
        let cachedAfterRace = ownerRaceCache.metadata(for: 888, observedOwnerName: "NewApp")
        #expect(cachedAfterRace?.bundleIdentifier == "com.example.NewApp")
        #expect(ownerRace.step == 3)
    }
}
