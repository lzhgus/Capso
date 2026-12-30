import AppKit
import Observation

@MainActor
@Observable
final class AnnotationToolNumberHints {
    var isVisible = false
}

/// One delay followed by a release check only while the numbers are visible.
/// Nothing here publishes changes to the editor or its canvas.
@MainActor
final class AnnotationToolHintController: NSObject {
    static let holdDelay: TimeInterval = 0.3
    private static let releaseCheckInterval: TimeInterval = 0.25

    struct Input {
        let modifiers: NSEvent.ModifierFlags
        let mouseButtons: Int
        let isKeyWindow: Bool
        let isTextInput: Bool
    }

    private let center: NotificationCenter
    private let hints: AnnotationToolNumberHints
    private weak var host: NSView?
    private let sample: (NSWindow) -> Input
    private let schedule: (Timer) -> Void
    private var timer: Timer?
    private var commandOnly = false
    var isEnabled: Bool {
        didSet {
            if !isEnabled { cancel() }
        }
    }

    init(
        hints: AnnotationToolNumberHints,
        host: NSView,
        isEnabled: Bool,
        center: NotificationCenter = .default,
        sample: @escaping (NSWindow) -> Input = { window in
            Input(modifiers: NSEvent.modifierFlags, mouseButtons: NSEvent.pressedMouseButtons,
                  isKeyWindow: window.isKeyWindow, isTextInput: isTextInputActive(in: window))
        },
        schedule: @escaping (Timer) -> Void = { RunLoop.main.add($0, forMode: .common) }
    ) {
        self.center = center
        self.hints = hints
        self.host = host
        self.isEnabled = isEnabled
        self.sample = sample
        self.schedule = schedule
        super.init()
        for name in [NSWindow.didResignKeyNotification, NSApplication.didResignActiveNotification] {
            center.addObserver(self, selector: #selector(focusLost), name: name, object: nil)
        }
        for name in [NSText.didBeginEditingNotification, NSControl.textDidBeginEditingNotification] {
            center.addObserver(self, selector: #selector(interrupted), name: name, object: nil)
        }
    }

    static func isTextInputActive(in window: NSWindow) -> Bool {
        let responder = window.firstResponder
        return responder is NSText || responder is NSTextField || responder is NSComboBox
    }

    private static func isCommandOnly(_ flags: NSEvent.ModifierFlags) -> Bool {
        flags.intersection(.deviceIndependentFlagsMask).subtracting(.capsLock) == .command
    }

    func handle(
        _ type: NSEvent.EventType, modifiers: NSEvent.ModifierFlags, window: NSWindow?,
        momentumPhase: NSEvent.Phase = []
    ) {
        if type == .scrollWheel, !momentumPhase.isEmpty { return }
        guard type == .flagsChanged else {
            // Injected shortcuts can carry Command without a physical modifier transition.
            cancel()
            return
        }
        let wasCommandOnly = commandOnly
        commandOnly = Self.isCommandOnly(modifiers)
        guard commandOnly else {
            cancel()
            return
        }
        guard !wasCommandOnly, isEnabled, let window, window === host?.window else { return }
        let input = sample(window)
        guard !input.isTextInput, input.mouseButtons == 0 else { return }
        startTimer(after: Self.holdDelay, repeating: false)
    }

    private func startTimer(after delay: TimeInterval, repeating: Bool) {
        let timer = Timer(fire: Date(timeIntervalSinceNow: delay), interval: delay, repeats: repeating) { [weak self] timer in
            guard let self else {
                timer.invalidate()
                return
            }
            MainActor.assumeIsolated { self.checkHold(show: !repeating) }
        }
        self.timer = timer
        schedule(timer)
    }

    private func checkHold(show: Bool) {
        guard isEnabled, let window = host?.window else {
            cancel()
            return
        }
        let input = sample(window)
        commandOnly = input.isKeyWindow && Self.isCommandOnly(input.modifiers)
        guard commandOnly, !input.isTextInput, input.mouseButtons == 0 else {
            cancel()
            return
        }
        if show {
            hints.isVisible = true
            startTimer(after: Self.releaseCheckInterval, repeating: true)
        }
    }

    @objc private func focusLost(_ notification: Notification) {
        if notification.name == NSWindow.didResignKeyNotification {
            guard let window = notification.object as? NSWindow, window === host?.window else { return }
        }
        // Command may be released in another app, after our local monitor stops receiving events.
        commandOnly = false
        cancel()
    }

    @objc private func interrupted(_ notification: Notification) {
        cancel()
    }

    private func cancel() {
        guard let timer else { return }
        timer.invalidate()
        self.timer = nil
        hints.isVisible = false
    }

    func uninstall() {
        center.removeObserver(self)
        cancel()
    }
}
