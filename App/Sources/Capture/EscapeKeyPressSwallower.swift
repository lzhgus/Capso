// App/Sources/Capture/EscapeKeyPressSwallower.swift
import AppKit
import Carbon.HIToolbox

/// Decides which key events belong to a consumed key press that has already been
/// handled, so the rest of that press can be dropped.
struct EscapeKeyPressFilter: Equatable {
    static let escapeKeyCode = UInt16(kVK_Escape)
    static let phaseTransitionKeyCodes: Set<UInt16> = [
        UInt16(kVK_Escape),
        UInt16(kVK_Return),
        UInt16(kVK_ANSI_KeypadEnter),
    ]

    private(set) var armedKeyCode: UInt16?
    var isArmed: Bool { armedKeyCode != nil }

    /// Starts swallowing the press whose first keyDown was just handled.
    mutating func arm(keyCode: UInt16 = Self.escapeKeyCode) {
        armedKeyCode = keyCode
    }

    mutating func disarm() {
        armedKeyCode = nil
    }

    /// Returns `true` when the event is an autorepeat or the release of the
    /// handled press. A fresh press of the same key ends swallowing and is let
    /// through; other keys are never touched.
    mutating func shouldSwallow(isKeyDown: Bool, keyCode: UInt16, isRepeat: Bool) -> Bool {
        guard let armedKeyCode, keyCode == armedKeyCode else { return false }
        if isKeyDown {
            guard isRepeat else {
                self.armedKeyCode = nil
                return false
            }
            return true
        }
        self.armedKeyCode = nil
        return true
    }
}

/// Drops the rest of a consumed phase-transition key press (Escape, Return, Enter)
/// after a capture overlay closes on it.
///
/// The autorepeats and the keyUp of that press keep coming to Capso after the
/// overlay is gone. With no Capso window key (or with an unrelated one, such
/// as Settings), AppKit answers each unhandled keyDown with the system alert
/// sound, so holding Escape beeped repeatedly (#356).
@MainActor
final class EscapeKeyPressSwallower {
    static let shared = EscapeKeyPressSwallower()

    /// How often to check whether the swallowed key is still held, in case the
    /// keyUp is delivered somewhere else and never reaches Capso.
    private static let releaseCheckInterval: TimeInterval = 1

    private var filter = EscapeKeyPressFilter()
    private var monitor: Any?
    private var releaseCheck: DispatchWorkItem?
    private let isKeyDown: (UInt16) -> Bool

    init(isEscapeKeyDown: @escaping () -> Bool = {
        CGEventSource.keyState(.combinedSessionState, key: CGKeyCode(kVK_Escape))
    }) {
        self.isKeyDown = { keyCode in
            if keyCode == EscapeKeyPressFilter.escapeKeyCode {
                return isEscapeKeyDown()
            }
            return CGEventSource.keyState(.combinedSessionState, key: CGKeyCode(keyCode))
        }
    }

    var isSwallowing: Bool { filter.isArmed }

    /// Call when `event` is the Escape keyDown that closed an overlay.
    /// Anything else is ignored.
    func swallowRemainder(of event: NSEvent?) {
        swallowRemainder(of: event, matching: [EscapeKeyPressFilter.escapeKeyCode])
    }

    /// Call when `event` is a phase-transition keyDown (`Escape`, `Return`, or
    /// `Enter`) that closed or transitioned an overlay.
    func swallowPhaseTransitionRemainder(of event: NSEvent?) {
        swallowRemainder(of: event, matching: EscapeKeyPressFilter.phaseTransitionKeyCodes)
    }

    private func swallowRemainder(of event: NSEvent?, matching keyCodes: Set<UInt16>) {
        guard let event,
              event.type == .keyDown,
              keyCodes.contains(event.keyCode) else { return }
        filter.arm(keyCode: event.keyCode)
        if monitor == nil {
            monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp]) { [weak self] event in
                guard let self else { return event }
                return self.handle(event)
            }
        }
        scheduleReleaseCheck()
    }

    /// Returns `nil` for events that belong to the swallowed press.
    func handle(_ event: NSEvent) -> NSEvent? {
        let swallow = filter.shouldSwallow(
            isKeyDown: event.type == .keyDown,
            keyCode: event.keyCode,
            isRepeat: event.type == .keyDown && event.isARepeat
        )
        if !filter.isArmed {
            // Don't remove the monitor from inside its own callback.
            DispatchQueue.main.async { [weak self] in self?.stopIfDisarmed() }
        }
        return swallow ? nil : event
    }

    private func scheduleReleaseCheck() {
        releaseCheck?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            if let keyCode = self.filter.armedKeyCode, self.isKeyDown(keyCode) {
                self.scheduleReleaseCheck()
            } else {
                self.filter.disarm()
                self.stopIfDisarmed()
            }
        }
        releaseCheck = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.releaseCheckInterval, execute: work)
    }

    private func stopIfDisarmed() {
        guard !filter.isArmed else { return }
        releaseCheck?.cancel()
        releaseCheck = nil
        if let monitor {
            NSEvent.removeMonitor(monitor)
            self.monitor = nil
        }
    }
}
