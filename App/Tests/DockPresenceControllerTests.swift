import AppKit
import XCTest
@testable import Capso

@MainActor
final class DockPresenceControllerTests: XCTestCase {
    private func makeWindow(tagged: Bool = true) -> NSWindow {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 200, height: 100),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        if tagged {
            window.identifier = DockPresenceController.windowIdentifier
        }
        return window
    }

    func testVisibleTaggedWindowShowsInDock() {
        let window = makeWindow()
        window.orderFront(nil)
        defer { window.orderOut(nil) }
        XCTAssertTrue(DockPresenceController.shouldShowInDock(windows: [window]))
    }

    func testOrderedOutTaggedWindowDoesNotCount() {
        let window = makeWindow()
        window.orderFront(nil)
        window.orderOut(nil)
        XCTAssertFalse(DockPresenceController.shouldShowInDock(windows: [window]))
    }

    func testHidingTheAppKeepsTheDockTile() {
        let window = makeWindow()
        XCTAssertFalse(window.isVisible)
        XCTAssertEqual(
            DockPresenceController.policy(
                windows: [window],
                appIsHidden: true,
                current: .regular,
                resolveActiveSpace: { .normal }
            ),
            .regular
        )
        XCTAssertEqual(
            DockPresenceController.policy(
                windows: [window],
                appIsHidden: false,
                current: .regular,
                resolveActiveSpace: { .normal }
            ),
            .accessory
        )
    }

    func testOtherAppFullScreenSpaceKeepsMenusVisible() {
        let window = makeWindow()
        window.orderFront(nil)
        defer { window.orderOut(nil) }
        let policy = { (space: DockPresenceController.ActiveSpace, current: NSApplication.ActivationPolicy) in
            DockPresenceController.policy(
                windows: [window],
                appIsHidden: false,
                current: current,
                resolveActiveSpace: { space }
            )
        }
        XCTAssertEqual(policy(.normal, .accessory), .regular)
        XCTAssertEqual(policy(.otherAppFullScreen, .regular), .accessory)
        XCTAssertEqual(policy(.elsewhere, .accessory), .accessory)
        XCTAssertEqual(policy(.elsewhere, .regular), .regular)
    }

    func testUntaggedTitledWindowsDoNotCount() {
        let window = makeWindow(tagged: false)
        window.orderFront(nil)
        let colorPanel = NSColorPanel.shared
        colorPanel.orderFront(nil)
        defer {
            window.orderOut(nil)
            colorPanel.orderOut(nil)
        }
        XCTAssertFalse(DockPresenceController.shouldShowInDock(windows: [window, colorPanel]))
    }

    func testShouldActivateOnPolicyTransitionAvoidsBackgroundFocusHijack() {
        let taggedWindow = makeWindow(tagged: true)
        taggedWindow.orderFront(nil)
        defer { taggedWindow.orderOut(nil) }

        XCTAssertFalse(
            DockPresenceController.shouldActivateOnPolicyTransition(
                from: .accessory,
                to: .regular,
                windows: [taggedWindow],
                appIsActive: false
            ),
            "Returning from another app's full-screen Space or occlusion change must not steal focus"
        )
        XCTAssertTrue(
            DockPresenceController.shouldActivateOnPolicyTransition(
                from: .accessory,
                to: .regular,
                windows: [taggedWindow],
                appIsActive: true
            ),
            "Actively presenting an editor window while transitioning to .regular keeps Capso forward"
        )
        XCTAssertFalse(
            DockPresenceController.shouldActivateOnPolicyTransition(
                from: .regular,
                to: .regular,
                windows: [taggedWindow],
                appIsActive: true
            )
        )
        XCTAssertFalse(
            DockPresenceController.shouldActivateOnPolicyTransition(
                from: .regular,
                to: .accessory,
                windows: [taggedWindow],
                appIsActive: true
            )
        )

        final class KeyStubWindow: NSWindow {
            private let stubIsKey: Bool
            init(tagged: Bool, isKey: Bool) {
                self.stubIsKey = isKey
                super.init(
                    contentRect: NSRect(x: 0, y: 0, width: 100, height: 100),
                    styleMask: [.titled],
                    backing: .buffered,
                    defer: false
                )
                isReleasedWhenClosed = false
                if tagged {
                    identifier = DockPresenceController.windowIdentifier
                }
            }
            override var isKeyWindow: Bool { stubIsKey }
        }

        let keyTagged = KeyStubWindow(tagged: true, isKey: true)
        let keyUntagged = KeyStubWindow(tagged: false, isKey: true)
        XCTAssertTrue(
            DockPresenceController.shouldActivateOnPolicyTransition(
                from: .accessory,
                to: .regular,
                windows: [keyTagged],
                appIsActive: false
            )
        )
        XCTAssertFalse(
            DockPresenceController.shouldActivateOnPolicyTransition(
                from: .accessory,
                to: .regular,
                windows: [keyUntagged],
                appIsActive: false
            )
        )
    }

    func testPolicyShortCircuitsActiveSpaceQueryWhenHiddenOrWithoutTaggedWindows() {
        let taggedWindow = makeWindow(tagged: true)
        taggedWindow.orderFront(nil)
        defer { taggedWindow.orderOut(nil) }

        var activeSpaceQueries = 0
        let hiddenPolicy = DockPresenceController.policy(
            windows: [taggedWindow],
            appIsHidden: true,
            current: .regular,
            resolveActiveSpace: {
                activeSpaceQueries += 1
                return .normal
            }
        )
        XCTAssertEqual(hiddenPolicy, .regular)
        XCTAssertEqual(activeSpaceQueries, 0, "Hidden app must short-circuit before querying active Space")

        let untaggedWindow = makeWindow(tagged: false)
        untaggedWindow.orderFront(nil)
        defer { untaggedWindow.orderOut(nil) }
        let noTargetPolicy = DockPresenceController.policy(
            windows: [untaggedWindow],
            appIsHidden: false,
            current: .regular,
            resolveActiveSpace: {
                activeSpaceQueries += 1
                return .normal
            }
        )
        XCTAssertEqual(noTargetPolicy, .accessory)
        XCTAssertEqual(activeSpaceQueries, 0, "Absence of tagged windows must short-circuit before querying active Space")

        let activePolicy = DockPresenceController.policy(
            windows: [taggedWindow],
            appIsHidden: false,
            current: .accessory,
            resolveActiveSpace: {
                activeSpaceQueries += 1
                return .normal
            }
        )
        XCTAssertEqual(activePolicy, .regular)
        XCTAssertEqual(activeSpaceQueries, 1)
    }

    func testActiveSpaceSkipsWindowEnumerationWhenNoVisibleTaggedWindowOnActiveSpace() {
        let hiddenTagged = makeWindow(tagged: true)
        var enumerationCount = 0
        let space = DockPresenceController.activeSpace(
            of: [hiddenTagged],
            isOtherAppFullScreen: { _ in
                enumerationCount += 1
                return false
            }
        )
        XCTAssertEqual(space, .elsewhere)
        XCTAssertEqual(enumerationCount, 0)
    }

    func testShouldScheduleUpdateFiltersUntaggedAuxiliaryWindows() {
        let tagged = makeWindow(tagged: true)
        let untagged = makeWindow(tagged: false)
        XCTAssertTrue(DockPresenceController.shouldScheduleUpdate(for: tagged))
        XCTAssertFalse(DockPresenceController.shouldScheduleUpdate(for: untagged))
        XCTAssertTrue(DockPresenceController.shouldScheduleUpdate(for: nil))
    }
}

@MainActor
final class DockPresenceControllerIntegrationTests: XCTestCase {
    private func drainMainQueue() {
        let deadline = Date().addingTimeInterval(0.3)
        while Date() < deadline {
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.02))
        }
    }

    private static var isScreenLocked: Bool {
        guard let session = CGSessionCopyCurrentDictionary() as? [String: Any] else { return false }
        return (session["CGSSessionScreenIsLocked"] as? Bool) == true
    }

    private func requireDesktopSpace(for window: NSWindow) throws {
        try XCTSkipIf(
            Self.isScreenLocked || DockPresenceController.activeSpace(of: [window]) != .normal,
            "Run from an unlocked desktop Space; locked screens and full-screen Spaces keep Capso out of the Dock"
        )
    }

    func testPolicyFollowsEditorLifecycle() throws {
        let originalPolicy = NSApp.activationPolicy()
        defer {
            NSApp.setActivationPolicy(originalPolicy)
            NSApp.activate(ignoringOtherApps: true)
        }
        NSApp.setActivationPolicy(.accessory)
        let controller = DockPresenceController()
        _ = controller

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 200, height: 100),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.identifier = DockPresenceController.windowIdentifier

        window.makeKeyAndOrderFront(nil)
        drainMainQueue()
        try requireDesktopSpace(for: window)
        XCTAssertEqual(NSApp.activationPolicy(), .regular)

        window.close()
        drainMainQueue()
        XCTAssertEqual(NSApp.activationPolicy(), .accessory)
    }

    private func assertTransitionToRegular(
        isAppActive: @escaping @MainActor () -> Bool,
        setActivationPolicy: @escaping @MainActor (NSApplication.ActivationPolicy) -> Void = { _ = NSApp.setActivationPolicy($0) },
        onActivate: @escaping @MainActor () -> Void = {},
        presentWindow: (NSWindow) -> Void,
        expectedActivateCount: Int,
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws {
        let originalPolicy = NSApp.activationPolicy()
        defer {
            NSApp.setActivationPolicy(originalPolicy)
            NSApp.activate(ignoringOtherApps: true)
        }
        NSApp.setActivationPolicy(.accessory)
        var activateCount = 0
        let controller = DockPresenceController(
            isAppActive: isAppActive,
            setActivationPolicy: setActivationPolicy,
            activateApp: {
                activateCount += 1
                onActivate()
            }
        )
        _ = controller

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 200, height: 100),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.identifier = DockPresenceController.windowIdentifier
        defer { window.close() }

        presentWindow(window)
        drainMainQueue()
        try requireDesktopSpace(for: window)
        XCTAssertEqual(NSApp.activationPolicy(), .regular, file: file, line: line)
        XCTAssertEqual(activateCount, expectedActivateCount, file: file, line: line)
    }

    func testBackgroundTransitionToRegularDoesNotCallActivate() throws {
        try assertTransitionToRegular(
            isAppActive: { false },
            presentWindow: { $0.orderFront(nil) },
            expectedActivateCount: 0
        )
    }

    func testActiveTransitionToRegularCallsActivate() throws {
        try assertTransitionToRegular(
            isAppActive: { true },
            presentWindow: { $0.makeKeyAndOrderFront(nil) },
            expectedActivateCount: 1
        )
    }

    func testTransitionToRegularSamplesPreTransitionActiveStateBeforePolicyChange() throws {
        var active = true
        var events: [String] = []
        try assertTransitionToRegular(
            isAppActive: {
                events.append("isAppActive")
                return active
            },
            setActivationPolicy: { policy in
                events.append("setActivationPolicy:\(policy == .regular ? "regular" : "other")")
                // Simulate macOS transiently dropping NSApp.isActive during `.accessory -> .regular`.
                active = false
                _ = NSApp.setActivationPolicy(policy)
            },
            onActivate: {
                events.append("activateApp")
            },
            presentWindow: { $0.orderFront(nil) },
            expectedActivateCount: 1
        )
        XCTAssertEqual(events, ["isAppActive", "setActivationPolicy:regular", "activateApp"])
    }
}
