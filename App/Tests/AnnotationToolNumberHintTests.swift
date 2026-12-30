import AnnotationKit
import AppKit
import SwiftUI
import XCTest
@testable import Capso

@MainActor
final class AnnotationToolNumberHintTests: XCTestCase {
    /// No timers enter the run loop. Tests fire the delay and the release check independently.
    @MainActor
    private final class Fixture {
        let hints = AnnotationToolNumberHints()
        let window = NSPanel()
        let other = NSPanel()
        let host = NSView()
        let center = NotificationCenter()
        var flags: NSEvent.ModifierFlags = .command
        var mouseButtons = 0
        var isKeyWindow = true
        var isTextInput = false
        var timers: [Timer] = []
        lazy var controller = AnnotationToolHintController(
            hints: hints, host: host, isEnabled: true, center: center,
            sample: { [unowned self] _ in
                .init(modifiers: flags, mouseButtons: mouseButtons, isKeyWindow: isKeyWindow, isTextInput: isTextInput)
            },
            schedule: { [unowned self] in timers.append($0) }
        )

        init() {
            window.contentView = host
        }

        func changeFlags(_ value: NSEvent.ModifierFlags, external: Bool = false) {
            flags = value
            controller.handle(.flagsChanged, modifiers: value, window: external ? other : window)
        }

        func assertStopped(file: StaticString = #filePath, line: UInt = #line) {
            XCTAssertFalse(hints.isVisible, file: file, line: line)
            XCTAssertFalse(timers.contains(where: \.isValid), file: file, line: line)
        }
    }

    func testHoldThenPollUntilAMissedRelease() throws {
        let fixture = Fixture()
        fixture.changeFlags([.command, .capsLock])
        XCTAssertFalse(fixture.hints.isVisible)
        XCTAssertEqual(fixture.timers.count, 1)
        let delay = try XCTUnwrap(fixture.timers.first)
        delay.fire()
        XCTAssertTrue(fixture.hints.isVisible)
        XCTAssertFalse(delay.isValid)
        let poll = try XCTUnwrap(fixture.timers.last)
        XCTAssertEqual(poll.timeInterval, 0.25)
        poll.fire()
        XCTAssertTrue(fixture.hints.isVisible)
        XCTAssertEqual(fixture.timers.count, 2)
        fixture.flags = .capsLock
        poll.fire()
        fixture.assertStopped()
        fixture.changeFlags(.command)
        XCTAssertEqual(fixture.timers.count, 3)
    }

    func testOnlyCommandAloneInTheHostCanStartADelay() {
        let fixture = Fixture()
        for extra: NSEvent.ModifierFlags in [.shift, .option, .control, .function, .numericPad] {
            fixture.changeFlags([.command, extra])
            fixture.changeFlags(extra)
        }
        fixture.changeFlags(.command, external: true)
        fixture.changeFlags([])
        fixture.controller.handle(.flagsChanged, modifiers: .command, window: nil)
        fixture.changeFlags([])
        fixture.controller.isEnabled = false
        fixture.changeFlags(.command)
        fixture.changeFlags([])
        fixture.controller.isEnabled = true
        fixture.mouseButtons = 2
        fixture.changeFlags(.command)
        fixture.changeFlags([])
        fixture.mouseButtons = 0
        fixture.isTextInput = true
        fixture.changeFlags(.command)
        XCTAssertTrue(fixture.timers.isEmpty)
    }

    func testDeadlineRechecksTheCurrentInputAndWindow() throws {
        let changes: [(Fixture) -> Void] = [
            { $0.flags = [] }, { $0.flags = [.command, .shift] }, { $0.isKeyWindow = false },
            { $0.mouseButtons = 1 }, { $0.isTextInput = true }, { $0.controller.isEnabled = false },
            { $0.window.contentView = nil },
        ]
        for change in changes {
            let fixture = Fixture()
            fixture.changeFlags(.command)
            let timer = try XCTUnwrap(fixture.timers.first)
            change(fixture)
            timer.fire()
            fixture.assertStopped()
            XCTAssertEqual(fixture.timers.count, 1)
        }
    }

    func testInterruptionsCancelPendingAndVisibleHintsImmediately() throws {
        var interruptions: [(Fixture) -> Void] = [
            { $0.changeFlags([], external: true) },
            { $0.changeFlags([.command, .option], external: true) },
            { $0.controller.isEnabled = false },
            { $0.controller.uninstall() },
            { $0.center.post(name: NSWindow.didResignKeyNotification, object: $0.window) },
            { $0.center.post(name: NSApplication.didResignActiveNotification, object: NSApp) },
            { $0.center.post(name: NSText.didBeginEditingNotification, object: nil) },
            { $0.center.post(name: NSControl.textDidBeginEditingNotification, object: nil) },
        ]
        for type: NSEvent.EventType in [.keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown, .scrollWheel] {
            interruptions.append { $0.controller.handle(type, modifiers: .command, window: $0.other) }
        }
        for interrupt in interruptions {
            for visible in [false, true] {
                let fixture = Fixture()
                fixture.changeFlags(.command)
                if visible { try XCTUnwrap(fixture.timers.first).fire() }
                XCTAssertEqual(fixture.hints.isVisible, visible)
                let timer = try XCTUnwrap(fixture.timers.last)
                XCTAssertTrue(timer.isValid)
                interrupt(fixture)
                fixture.assertStopped()
                timer.fire()
                fixture.assertStopped()
            }
        }
    }

    func testFirstCommandAfterFocusReturnsStartsANewDelayWithoutAReleaseEvent() throws {
        for switchingApps in [true, false] {
            let fixture = Fixture()
            fixture.changeFlags(.command)
            if switchingApps {
                // Tab already cancelled the timer before the app lost focus.
                fixture.controller.handle(.keyDown, modifiers: .command, window: fixture.window)
                fixture.center.post(name: NSApplication.didResignActiveNotification, object: NSApp)
                fixture.center.post(name: NSApplication.didBecomeActiveNotification, object: NSApp)
            } else {
                fixture.center.post(name: NSWindow.didResignKeyNotification, object: fixture.window)
                fixture.center.post(name: NSWindow.didBecomeKeyNotification, object: fixture.window)
            }
            fixture.assertStopped()
            fixture.changeFlags(.command)
            XCTAssertEqual(fixture.timers.count, 2)
            try XCTUnwrap(fixture.timers.last).fire()
            XCTAssertTrue(fixture.hints.isVisible)
        }
    }

    func testTextEditingDoesNotRearmHeldCommand() {
        for name in [NSText.didBeginEditingNotification, NSControl.textDidBeginEditingNotification] {
            let fixture = Fixture()
            fixture.changeFlags(.command)
            fixture.center.post(name: name, object: nil)
            fixture.changeFlags([.command, .capsLock])
            fixture.assertStopped()
            XCTAssertEqual(fixture.timers.count, 1)
        }
    }

    func testInjectedCommandKeyDownDoesNotBlockTheNextPhysicalPress() throws {
        let fixture = Fixture()
        fixture.controller.handle(.keyDown, modifiers: .command, window: fixture.window)
        XCTAssertTrue(fixture.timers.isEmpty)
        fixture.changeFlags(.command)
        XCTAssertEqual(fixture.timers.count, 1)
        try XCTUnwrap(fixture.timers.first).fire()
        XCTAssertTrue(fixture.hints.isVisible)
    }

    func testMomentumPreservesPendingAndVisibleHintsButActiveScrollingCancelsBoth() throws {
        for visible in [false, true] {
            let fixture = Fixture()
            fixture.changeFlags(.command)
            if visible { try XCTUnwrap(fixture.timers.first).fire() }
            let timer = try XCTUnwrap(fixture.timers.last)
            for phase: NSEvent.Phase in [.began, .changed, .ended] {
                fixture.controller.handle(
                    .scrollWheel, modifiers: .command, window: fixture.window, momentumPhase: phase
                )
                XCTAssertTrue(timer.isValid)
                XCTAssertEqual(fixture.hints.isVisible, visible)
            }
            fixture.controller.handle(.scrollWheel, modifiers: .command, window: fixture.window)
            fixture.assertStopped()
        }
    }

    func testRepeatedCommandShortcutsWaitForANewModifierTransition() throws {
        let fixture = Fixture()
        fixture.changeFlags(.command)
        fixture.center.post(name: NSWindow.didResignKeyNotification, object: fixture.other)
        fixture.changeFlags([.command, .capsLock])
        try XCTUnwrap(fixture.timers.first).fire()
        XCTAssertTrue(fixture.hints.isVisible)
        for _ in 0..<3 {
            fixture.controller.handle(.keyDown, modifiers: .command, window: fixture.window)
            fixture.assertStopped()
        }
        fixture.changeFlags(.command)
        fixture.assertStopped()
        XCTAssertEqual(fixture.timers.count, 2)
        fixture.changeFlags([.command, .shift])
        fixture.changeFlags(.command)
        XCTAssertEqual(fixture.timers.count, 3)
        try XCTUnwrap(fixture.timers.last).fire()
        XCTAssertTrue(fixture.hints.isVisible)
        fixture.controller.uninstall()
        fixture.assertStopped()
    }

    func testNumberOverlayDoesNotResizeButtonsAndStopsAtNine() {
        let hints = AnnotationToolNumberHints()
        let tools = AnnotationTool.allCases
        for visible in [false, true] {
            hints.isVisible = visible
            for (index, tool) in tools.enumerated() {
                let button = AnnotationToolbarToolButton(
                    tool: tool, isActive: true, tools: tools, numberHints: hints, action: {}
                )
                XCTAssertEqual(NSHostingView(rootView: button).fittingSize, CGSize(width: 29, height: 38))
                let overlay = AnnotationToolNumberHint(tool: tool, tools: tools, hints: hints)
                let size = NSHostingView(rootView: overlay).fittingSize
                XCTAssertEqual(size, visible && index < 9 ? CGSize(width: 12, height: 11) : .zero)
            }
        }
    }
}
