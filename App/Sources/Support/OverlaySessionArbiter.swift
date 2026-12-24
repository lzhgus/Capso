import AppKit

/// Identifies the category of an interactive fullscreen or pre-flight overlay session.
/// Active screen recordings (`.recording` / `.paused`) intentionally do NOT hold an
/// arbiter slot so users can still capture screenshots, OCR, or translations while recording.
enum OverlaySessionKind: Equatable, Sendable {
    case capture
    case recordingPreFlight
    case ocrSelection
    case translationSelection
}

/// Token representing ownership of the single active overlay session slot.
@MainActor
final class OverlaySessionHandle {
    let id = UUID()
    let kind: OverlaySessionKind
    private let canYieldHandler: () -> Bool
    private let preemptHandler: () -> Void

    init(
        kind: OverlaySessionKind,
        canYield: @escaping () -> Bool,
        onPreempt: @escaping () -> Void
    ) {
        self.kind = kind
        self.canYieldHandler = canYield
        self.preemptHandler = onPreempt
    }

    var canYield: Bool { canYieldHandler() }

    func preempt() {
        preemptHandler()
    }
}

/// Global arbiter owned by `AppDelegate` enforcing at most one active fullscreen
/// overlay / staging session across `CaptureCoordinator`, `RecordingCoordinator`
/// (pre-flight only), `OCRCoordinator`, and `TranslationCoordinator`.
@MainActor
final class OverlaySessionArbiter {
    private(set) var activeHandle: OverlaySessionHandle?

    /// Injectable modal guard so unit tests can simulate open alerts or save panels.
    var isModalBlocked: () -> Bool = {
        NSApp?.modalWindow != nil || SavePanelPresentation.isPresenting
    }

    var hasActiveSession: Bool { activeHandle != nil }
    var activeKind: OverlaySessionKind? { activeHandle?.kind }

    /// Attempts to claim (or retain, when `keeping` is already the active handle)
    /// the single active overlay session slot for `kind`.
    /// Always checks `isModalBlocked()` first—even on same-owner re-entry—so modal
    /// alerts and save panels can never be disrupted by global shortcuts.
    @discardableResult
    func acquire(
        keeping existing: OverlaySessionHandle? = nil,
        kind: OverlaySessionKind,
        canYield: @escaping () -> Bool = { true },
        onPreempt: @escaping () -> Void
    ) -> OverlaySessionHandle? {
        guard !isModalBlocked() else { return nil }

        if let existing, activeHandle === existing {
            return existing
        }

        if let current = activeHandle {
            guard current.canYield else { return nil }
            activeHandle = nil
            current.preempt()
        }

        let handle = OverlaySessionHandle(
            kind: kind,
            canYield: canYield,
            onPreempt: onPreempt
        )
        activeHandle = handle
        return handle
    }

    /// Releases `handle` if it is still the active session owner.
    func release(_ handle: OverlaySessionHandle?) {
        guard let handle, activeHandle === handle else { return }
        activeHandle = nil
    }
}
