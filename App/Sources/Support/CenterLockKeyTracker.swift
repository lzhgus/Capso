// App/Sources/Support/CenterLockKeyTracker.swift
import AppKit
import SharedKit

/// Shared state machine for tracking the user's configured square-center-lock key
/// across `CaptureOverlayView`, `AllInOneSelectionOverlayView`, and `AnnotationCanvasNSView`.
struct CenterLockKeyTracker: Equatable {
    private(set) var isHeld = false

    struct HandleResult: Equatable {
        /// `true` when the key event should be consumed rather than propagated.
        let consumed: Bool
        /// `true` when `isHeld` changed or the caller should refresh constrained geometry.
        let shouldUpdateGeometry: Bool
    }

    mutating func reset() {
        isHeld = false
    }

    /// Seeds `isHeld` at mouse-down time from the current hardware key state,
    /// ignoring modified chords (⌘/⌥/⌃).
    mutating func syncOnMouseDown(modifiers: NSEvent.ModifierFlags, shortcut: SquareCenterLockShortcut) {
        isHeld = modifiers.intersection([.command, .option, .control]).isEmpty
            && shortcut.isHardwareKeyPressed
    }

    mutating func handle(
        _ event: NSEvent,
        shortcut: SquareCenterLockShortcut,
        requireShiftOrDrag: Bool = false,
        isActiveDrag: Bool = false
    ) -> HandleResult {
        handle(
            keyCode: event.keyCode,
            isKeyUp: event.type == .keyUp,
            isRepeat: event.isARepeat,
            modifiers: event.modifierFlags,
            shortcut: shortcut,
            requireShiftOrDrag: requireShiftOrDrag,
            isActiveDrag: isActiveDrag
        )
    }

    mutating func handle(
        keyCode: UInt16,
        isKeyUp: Bool,
        isRepeat: Bool,
        modifiers: NSEvent.ModifierFlags,
        shortcut: SquareCenterLockShortcut,
        requireShiftOrDrag: Bool = false,
        isActiveDrag: Bool = false
    ) -> HandleResult {
        guard keyCode == shortcut.keyCode, !isRepeat else {
            return HandleResult(consumed: false, shouldUpdateGeometry: false)
        }

        if isKeyUp {
            isHeld = false
            let consumed = requireShiftOrDrag
                ? (modifiers.contains(.shift) || isActiveDrag)
                : true
            return HandleResult(consumed: consumed, shouldUpdateGeometry: true)
        }

        guard modifiers.intersection([.command, .option, .control]).isEmpty else {
            return HandleResult(consumed: false, shouldUpdateGeometry: false)
        }

        if requireShiftOrDrag, !(modifiers.contains(.shift) || isActiveDrag) {
            return HandleResult(consumed: false, shouldUpdateGeometry: false)
        }

        isHeld = true
        return HandleResult(consumed: true, shouldUpdateGeometry: true)
    }
}
