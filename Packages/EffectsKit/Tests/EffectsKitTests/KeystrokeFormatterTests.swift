import AppKit
import CapsoTestSupport
import Carbon.HIToolbox
import os
import Testing
@testable import EffectsKit

@Suite("KeystrokeFormatter")
struct KeystrokeFormatterTests {
    private func makeKeyEvent(
        keyCode: Int,
        characters: String,
        modifiers: NSEvent.ModifierFlags = []
    ) throws -> NSEvent {
        try #require(NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: modifiers,
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            characters: characters,
            charactersIgnoringModifiers: characters,
            isARepeat: false,
            keyCode: UInt16(keyCode)
        ))
    }

    @Test("Formats command-letter shortcuts")
    func formatsCommandLetterShortcuts() throws {
        let event = try makeKeyEvent(keyCode: kVK_ANSI_C, characters: "c", modifiers: [.command])
        let label = try #require(KeystrokeFormatter.displayString(for: KeystrokeFormatter.Keystroke(event: event)))
        #expect(label.contains("⌘"))
        #expect(label.uppercased().contains("C"))
    }

    @Test("Formats special keys")
    func formatsSpecialKeys() throws {
        let space = try makeKeyEvent(keyCode: kVK_Space, characters: " ")
        // KeyCastr uses U+2423 OPEN BOX, not the word "Space".
        #expect(KeystrokeFormatter.displayString(for: KeystrokeFormatter.Keystroke(event: space)) == "␣")

        let esc = try makeKeyEvent(keyCode: kVK_Escape, characters: "\u{1B}")
        #expect(KeystrokeFormatter.displayString(for: KeystrokeFormatter.Keystroke(event: esc)) == "⎋")
    }

    @Test("Skips pure modifier keys")
    func skipsModifiers() throws {
        let shiftOnly = try makeKeyEvent(keyCode: kVK_Shift, characters: "", modifiers: [.shift])
        #expect(KeystrokeFormatter.displayString(for: KeystrokeFormatter.Keystroke(event: shiftOnly)) == nil)
    }

    @Test("Keystroke isCommand matches KeyCastr Control-or-Command rule")
    func isCommandRule() {
        let cmd = KeystrokeFormatter.Keystroke(
            keyCode: UInt16(kVK_ANSI_C),
            characters: "c",
            charactersIgnoringModifiers: "c",
            modifierFlags: [.command]
        )
        #expect(cmd.isCommand)

        let ctrl = KeystrokeFormatter.Keystroke(
            keyCode: UInt16(kVK_ANSI_C),
            characters: "c",
            charactersIgnoringModifiers: "c",
            modifierFlags: [.control]
        )
        #expect(ctrl.isCommand)

        let plain = KeystrokeFormatter.Keystroke(
            keyCode: UInt16(kVK_ANSI_C),
            characters: "c",
            charactersIgnoringModifiers: "c",
            modifierFlags: []
        )
        #expect(!plain.isCommand)
    }

    @Test("MainRunLoopEventTap off-main deinit deactivates synchronously and dispatches teardown to main thread")
    func eventTapOffMainDeinitDeactivatesAndDispatchesToMain() async throws {
        final class UncheckedBox<T>: @unchecked Sendable {
            var value: T?
            init(_ value: T) { self.value = value }
        }

        let teardownState = OSAllocatedUnfairLock<(called: Bool, onMainThread: Bool)>(
            initialState: (false, false)
        )
        let teardownCompleted = AsyncSignal()

        let (box, isActive): (UncheckedBox<MainRunLoopEventTap>, @Sendable () -> Bool) = await MainActor.run {
            let tap = MainRunLoopEventTap()
            let checkActive = tap.installSyntheticContextForTesting {
                teardownState.withLock {
                    $0.called = true
                    $0.onMainThread = Thread.isMainThread
                }
                teardownCompleted.signal()
            }
            #expect(checkActive() == true)
            return (UncheckedBox(tap), checkActive)
        }

        // Release the sole remaining strong reference on a background queue so `deinit` executes off-main.
        let deinitCompleted = AsyncSignal()
        DispatchQueue.global(qos: .userInitiated).async {
            #expect(!Thread.isMainThread)
            box.value = nil
            // Context must already be deactivated synchronously inside `deinit` before main teardown runs.
            #expect(isActive() == false)
            deinitCompleted.signal()
        }
        try #require(await deinitCompleted.wait(timeout: .seconds(2)))
        try #require(await teardownCompleted.wait(timeout: .seconds(2)))

        let snapshot = teardownState.withLock { $0 }
        #expect(snapshot.called == true)
        #expect(snapshot.onMainThread == true)
        #expect(isActive() == false)
    }
}
