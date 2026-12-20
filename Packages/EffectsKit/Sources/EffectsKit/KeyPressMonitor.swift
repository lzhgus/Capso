import AppKit
@preconcurrency import CoreGraphics
import Foundation

/// Reusable main-RunLoop `CGEventTap` lifecycle wrapper providing:
/// - deterministic teardown order (deactivate -> disable -> `CFMachPortInvalidate` -> invalidate/remove source)
/// - session `generation` tagging to drop stale cross-session callbacks
/// - automatic recovery from `.tapDisabledByTimeout` / `.tapDisabledByUserInput`
@MainActor
public final class MainRunLoopEventTap {
    public typealias EventHandler = @MainActor (CGEventType, CGEvent, UInt64) -> Unmanaged<CGEvent>?

    private final class CallbackContext: @unchecked Sendable {
        let generation: UInt64
        private let lock = NSLock()
        private var isActive: Bool = true
        private var tap: CFMachPort?
        private var handler: EventHandler?

        init(generation: UInt64, handler: @escaping EventHandler) {
            self.generation = generation
            self.handler = handler
        }

        func attachTap(_ tap: CFMachPort) {
            lock.lock()
            defer { lock.unlock() }
            guard isActive else { return }
            self.tap = tap
        }

        func deactivate() {
            lock.lock()
            defer { lock.unlock() }
            isActive = false
            tap = nil
            handler = nil
        }

        func activeTap() -> CFMachPort? {
            lock.lock()
            defer { lock.unlock() }
            return isActive ? tap : nil
        }

        func activeHandler() -> EventHandler? {
            lock.lock()
            defer { lock.unlock() }
            return isActive ? handler : nil
        }
    }

    private struct UncheckedResult: @unchecked Sendable {
        let event: Unmanaged<CGEvent>?
    }

    private nonisolated(unsafe) var eventTap: CFMachPort?
    private nonisolated(unsafe) var runLoopSource: CFRunLoopSource?
    private nonisolated(unsafe) var callbackContextPointer: UnsafeMutableRawPointer?
    private nonisolated(unsafe) var callbackContext: CallbackContext?
    private nonisolated(unsafe) var onMainTeardownForTesting: (@Sendable () -> Void)?
    private(set) public var generation: UInt64 = 0

    public var isInstalled: Bool {
        eventTap != nil
    }

    public init() {}

    internal func installSyntheticContextForTesting(
        onMainTeardown: @escaping @Sendable () -> Void
    ) -> (@Sendable () -> Bool) {
        stop()
        generation &+= 1
        let context = CallbackContext(generation: generation) { _, event, _ in
            Unmanaged.passUnretained(event)
        }
        let refcon = Unmanaged.passRetained(context).toOpaque()
        self.callbackContext = context
        self.callbackContextPointer = refcon
        self.onMainTeardownForTesting = onMainTeardown
        return { [weak context] in
            context?.activeHandler() != nil
        }
    }

    /// Installs a `CGEventTap` on the main RunLoop. Returns `true` on success.
    @discardableResult
    public func start(
        tap location: CGEventTapLocation = .cgSessionEventTap,
        place: CGEventTapPlacement = .headInsertEventTap,
        options: CGEventTapOptions,
        eventsOfInterest: CGEventMask,
        handler: @escaping EventHandler
    ) -> Bool {
        stop()
        generation &+= 1
        let activeGeneration = generation

        let context = CallbackContext(generation: activeGeneration, handler: handler)
        let refcon = Unmanaged.passRetained(context).toOpaque()

        let callback: CGEventTapCallBack = { _, type, event, userInfo in
            guard let userInfo else { return Unmanaged.passUnretained(event) }
            let ctx = Unmanaged<CallbackContext>.fromOpaque(userInfo).takeUnretainedValue()

            if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
                if let tap = ctx.activeTap() {
                    CGEvent.tapEnable(tap: tap, enable: true)
                }
                return Unmanaged.passUnretained(event)
            }

            guard let activeHandler = ctx.activeHandler() else {
                return Unmanaged.passUnretained(event)
            }

            nonisolated(unsafe) let incomingEvent = event
            let result = MainActor.assumeIsolated {
                UncheckedResult(event: activeHandler(type, incomingEvent, ctx.generation))
            }
            return result.event
        }

        guard let tap = CGEvent.tapCreate(
            tap: location,
            place: place,
            options: options,
            eventsOfInterest: eventsOfInterest,
            callback: callback,
            userInfo: refcon
        ) else {
            context.deactivate()
            Unmanaged<CallbackContext>.fromOpaque(refcon).release()
            return false
        }

        guard let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0) else {
            context.deactivate()
            CGEvent.tapEnable(tap: tap, enable: false)
            CFMachPortInvalidate(tap)
            Unmanaged<CallbackContext>.fromOpaque(refcon).release()
            return false
        }

        context.attachTap(tap)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)

        self.callbackContext = context
        self.callbackContextPointer = refcon
        self.eventTap = tap
        self.runLoopSource = source
        return true
    }

    /// Stops and invalidates the active tap in deterministic order:
    /// deactivate -> disable tap -> `CFMachPortInvalidate` -> invalidate & remove source -> release context.
    public func stop() {
        generation &+= 1
        Self.teardown(
            context: &callbackContext,
            contextPointer: &callbackContextPointer,
            tap: &eventTap,
            source: &runLoopSource,
            onMainTeardown: &onMainTeardownForTesting
        )
    }

    deinit {
        Self.teardown(
            context: &callbackContext,
            contextPointer: &callbackContextPointer,
            tap: &eventTap,
            source: &runLoopSource,
            onMainTeardown: &onMainTeardownForTesting
        )
    }

    private nonisolated static func teardown(
        context: inout CallbackContext?,
        contextPointer: inout UnsafeMutableRawPointer?,
        tap: inout CFMachPort?,
        source: inout CFRunLoopSource?,
        onMainTeardown: inout (@Sendable () -> Void)?
    ) {
        // Synchronously deactivate the callback context first so any concurrent
        // main-RunLoop invocation immediately sees an inactive context.
        context?.deactivate()
        context = nil

        let activeTap = tap
        tap = nil
        let activeSource = source
        source = nil
        let ptr = contextPointer
        contextPointer = nil
        let teardownHook = onMainTeardown
        onMainTeardown = nil

        guard activeTap != nil || activeSource != nil || ptr != nil || teardownHook != nil else {
            return
        }

        nonisolated(unsafe) let capturedTap = activeTap
        nonisolated(unsafe) let capturedSource = activeSource
        nonisolated(unsafe) let capturedPtr = ptr
        let performMainThreadTeardown: @Sendable () -> Void = {
            if let capturedTap {
                CGEvent.tapEnable(tap: capturedTap, enable: false)
                CFMachPortInvalidate(capturedTap)
            }
            if let capturedSource {
                CFRunLoopSourceInvalidate(capturedSource)
                CFRunLoopRemoveSource(CFRunLoopGetMain(), capturedSource, .commonModes)
            }
            if let capturedPtr {
                Unmanaged<CallbackContext>.fromOpaque(capturedPtr).release()
            }
            teardownHook?()
        }

        if Thread.isMainThread {
            performMainThreadTeardown()
        } else {
            DispatchQueue.main.async(execute: performMainThreadTeardown)
        }
    }
}

/// Monitors global keyboard events during screen recording and emits
/// KeyCastr-style display strings for each key-down.
///
/// Capture strategy (KeyCastr `KCEventTap` + Capso click-monitor lessons):
/// 1. Prefer a **listen-only** `CGEventTap` at the session level (same as KeyCastr)
/// 2. Re-enable the tap if macOS disables it (`tapDisabledByTimeout` / user input)
/// 3. Fall back to `NSEvent` global+local monitors if the tap cannot be created
///
/// KeyCastr is BSD-3-Clause; see `KeystrokeFormatter` and `THIRD_PARTY_NOTICES.md`.
@MainActor
public final class KeyPressMonitor {
    public var onKeyDisplay: (@Sendable (String) -> Void)?
    /// Emits `true` for command-ish keystrokes (⌘/⌃) so the UI can break bezel lines.
    public var onKeyDisplayDetailed: (@Sendable (_ label: String, _ isCommand: Bool) -> Void)?

    private let eventTap = MainRunLoopEventTap()
    private nonisolated(unsafe) var globalMonitor: Any?
    private nonisolated(unsafe) var localMonitor: Any?
    private var sessionGeneration: UInt64 = 0
    private var isRunning = false

    public var currentGeneration: UInt64 { sessionGeneration }

    public init() {}

    public func start() {
        guard !isRunning else { return }
        isRunning = true
        sessionGeneration &+= 1
        let expectedGeneration = sessionGeneration

        let mask = CGEventMask(1 << CGEventType.keyDown.rawValue)
        let installed = eventTap.start(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .listenOnly,
            eventsOfInterest: mask
        ) { [weak self] type, event, _ in
            if let self, self.isRunning, self.sessionGeneration == expectedGeneration, type == .keyDown {
                if let nsEvent = NSEvent(cgEvent: event) {
                    self.emit(from: nsEvent, generation: expectedGeneration)
                }
            }
            return Unmanaged.passUnretained(event)
        }

        if installed {
            return
        }
        installNSEventMonitors(expectedGeneration: expectedGeneration)
    }

    public func stop() {
        guard isRunning || eventTap.isInstalled || globalMonitor != nil || localMonitor != nil else { return }
        isRunning = false
        sessionGeneration &+= 1
        eventTap.stop()
        if let m = globalMonitor {
            NSEvent.removeMonitor(m)
            globalMonitor = nil
        }
        if let m = localMonitor {
            NSEvent.removeMonitor(m)
            localMonitor = nil
        }
    }

    deinit {
        nonisolated(unsafe) let gm = globalMonitor
        nonisolated(unsafe) let lm = localMonitor
        guard gm != nil || lm != nil else { return }
        if Thread.isMainThread {
            if let gm { NSEvent.removeMonitor(gm) }
            if let lm { NSEvent.removeMonitor(lm) }
        } else {
            DispatchQueue.main.async {
                if let gm { NSEvent.removeMonitor(gm) }
                if let lm { NSEvent.removeMonitor(lm) }
            }
        }
    }

    // MARK: - NSEvent fallback

    private func installNSEventMonitors(expectedGeneration: UInt64) {
        let mask: NSEvent.EventTypeMask = [.keyDown]
        globalMonitor = NSEvent.addGlobalMonitorForEvents(matching: mask) { [weak self] event in
            MainActor.assumeIsolated {
                self?.emit(from: event, generation: expectedGeneration)
            }
        }
        localMonitor = NSEvent.addLocalMonitorForEvents(matching: mask) { [weak self] event in
            MainActor.assumeIsolated {
                self?.emit(from: event, generation: expectedGeneration)
            }
            return event
        }
    }

    internal func emit(from event: NSEvent, generation: UInt64) {
        guard isRunning, generation == sessionGeneration else { return }
        // Drop autorepeats (`isARepeat`) and build `Keystroke` once per event.
        guard event.type == .keyDown, !event.isARepeat else { return }
        let keystroke = KeystrokeFormatter.Keystroke(event: event)
        guard let label = KeystrokeFormatter.displayString(for: keystroke) else { return }
        onKeyDisplayDetailed?(label, keystroke.isCommand)
        onKeyDisplay?(label)
    }
}
