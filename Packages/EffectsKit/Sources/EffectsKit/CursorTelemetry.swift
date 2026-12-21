// Packages/EffectsKit/Sources/EffectsKit/CursorTelemetry.swift

@preconcurrency import Foundation
import CoreGraphics
import AppKit
import Synchronization

/// Records cursor movement and click events during a screen recording session.
///
/// Events are captured via a CGEvent tap on a dedicated background thread and
/// stored as normalized coordinates relative to the recording area. The data can
/// be exported and serialized to JSON for post-processing in the recording editor.
///
/// - Note: `CursorTelemetry` is separate from `ClickMonitor` by design.
///   `ClickMonitor` drives real-time visual effects during recording; `CursorTelemetry`
///   accumulates data for offline editor use.
public final class CursorTelemetry: @unchecked Sendable {

    // MARK: - Constants & Internal Types

    /// Minimum interval between consecutive throttled `.move` events (~125Hz cap).
    /// Click, mouse-up, scroll-wheel, and key-down events bypass throttling.
    public static let defaultMoveThrottleInterval: TimeInterval = 0.008

    enum CaptureSource {
        case eventTap
        case nsEventFallback
    }

    final class MonitorHandle: @unchecked Sendable {
        let raw: Any
        init(_ raw: Any) {
            self.raw = raw
        }
    }

    struct FallbackMonitorHooks: Sendable {
        let install: @Sendable () -> (global: MonitorHandle?, local: MonitorHandle?)
        let remove: @Sendable (MonitorHandle?, MonitorHandle?) -> Void
    }

    // MARK: - Private state

    private static let persistenceQueue = DispatchQueue(
        label: "com.capso.cursortelemetry.io",
        qos: .utility
    )

    private let recordingRect: CGRect
    private let moveThrottleInterval: TimeInterval
    private let fallbackHooks: FallbackMonitorHooks?
    private let stateLock = NSLock()
    private let tapActiveFlag = Atomic<Bool>(false)
    private var events: [CursorEvent] = []
    private var lastMoveTimestamp: TimeInterval?

    private var eventTap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private var runLoop: CFRunLoop?
    private var tapThread: Thread?
    private var tapThreadStarted: Bool = false
    private var isStarting: Bool = false
    private var isTapActive: Bool = false
    private var isStartReady: Bool = false
    private var readyContinuations: [CheckedContinuation<Void, Never>] = []
    private var watchdogTimer: DispatchSourceTimer?
    private var receivedEventCount: Int = 0
    private var isStopped: Bool = false
    private var _isPaused: Bool = false
    private var pauseStartUptime: TimeInterval?
    private var accumulatedPauseDuration: TimeInterval = 0

    // NSEvent monitors — installed ON DEMAND only when CGEventTap fails to
    // create or becomes disabled (e.g. Secure Input mode), and removed once
    // the tap recovers.
    private var globalNSMonitor: MonitorHandle?
    private var localNSMonitor: MonitorHandle?
    private var nsMonitorsInstallPending: Bool = false
    private var nsEventCount: Int = 0

    // MARK: - Debug log file

    #if DEBUG
    private static let debugLogURL: URL = URL(fileURLWithPath: "/tmp/capso-telemetry.log")
    #endif

    private static func debugLog(_ message: String) {
        #if DEBUG
        let ts = Date().ISO8601Format()
        let line = "[\(ts)] \(message)\n"
        guard let data = line.data(using: .utf8) else { return }
        persistenceQueue.async {
            if FileManager.default.fileExists(atPath: debugLogURL.path) {
                if let handle = try? FileHandle(forWritingTo: debugLogURL) {
                    handle.seekToEndOfFile()
                    handle.write(data)
                    try? handle.close()
                }
            } else {
                try? data.write(to: debugLogURL)
            }
        }
        #endif
    }

    /// Opaque pointer produced by `Unmanaged.passRetained(self)` in `start()`.
    /// Synchronized by `stateLock` and released on `tapThread` after `CFRunLoopRun()`
    /// exits (with fallback release in `teardownResources()` only if `tapThread` never started).
    private var selfRetainPointer: UnsafeMutableRawPointer?

    /// System uptime at the moment `start()` was called; used to produce
    /// recording-relative timestamps.
    private var startTime: TimeInterval = 0

    // MARK: - Init

    /// Creates a new telemetry recorder for the given recording area.
    /// - Parameters:
    ///   - recordingRect: The region being recorded, in global display coordinates
    ///     (flipped or un-flipped — must match the coordinate system of the CGEvent location
    ///     values that will be reported by the event tap on the target display).
    ///   - moveThrottleInterval: Minimum time interval between consecutive recorded move/drag
    ///     samples. Click, scroll, mouse-up, and key-down events are never throttled.
    public init(
        recordingRect: CGRect,
        moveThrottleInterval: TimeInterval = CursorTelemetry.defaultMoveThrottleInterval
    ) {
        self.recordingRect = recordingRect
        self.moveThrottleInterval = max(0, moveThrottleInterval)
        self.fallbackHooks = nil
    }

    init(
        recordingRect: CGRect,
        moveThrottleInterval: TimeInterval = CursorTelemetry.defaultMoveThrottleInterval,
        fallbackHooks: FallbackMonitorHooks?,
        initialStartTime: TimeInterval = 0
    ) {
        self.recordingRect = recordingRect
        self.moveThrottleInterval = max(0, moveThrottleInterval)
        self.fallbackHooks = fallbackHooks
        self.startTime = initialStartTime
    }

    // MARK: - Internal Diagnostics (for unit tests)

    var debugIsTapActive: Bool {
        stateLock.withLock { isTapActive }
    }

    var debugIsNSEventFallbackInstalled: Bool {
        stateLock.withLock { globalNSMonitor != nil || localNSMonitor != nil }
    }

    var debugReceivedEventCount: Int {
        stateLock.withLock { receivedEventCount }
    }

    var debugNSEventCount: Int {
        stateLock.withLock { nsEventCount }
    }

    public var isPaused: Bool {
        stateLock.withLock { _isPaused }
    }

    var debugAccumulatedPauseDuration: TimeInterval {
        stateLock.withLock { accumulatedPauseDuration }
    }

    // MARK: - Coordinate normalization

    /// Returns true when `globalPoint` falls within `recordingRect` (inclusive
    /// of the edges). Used to skip recording events when the cursor leaves
    /// the captured region — otherwise we'd clamp to an edge and the overlay
    /// at playback would appear pinned to the boundary even when the real
    /// cursor had clearly moved away to a different app/screen.
    public func isInsideRecordingRect(_ globalPoint: CGPoint) -> Bool {
        let x = Double(globalPoint.x)
        let y = Double(globalPoint.y)
        return x >= recordingRect.minX && x <= recordingRect.maxX
            && y >= recordingRect.minY && y <= recordingRect.maxY
    }

    /// Converts a global display point to normalized coordinates [0, 1] clamped to the
    /// recording area.
    ///
    /// - Parameter globalPoint: A point in global display coordinates.
    /// - Returns: `(x, y)` in [0, 1] × [0, 1], clamped if the point is outside the rect.
    public func normalize(globalPoint: CGPoint) -> (x: Double, y: Double) {
        let w = recordingRect.width
        let h = recordingRect.height

        guard w > 0, h > 0 else { return (0, 0) }

        let rawX = (globalPoint.x - recordingRect.minX) / w
        let rawY = (globalPoint.y - recordingRect.minY) / h

        let clampedX = min(max(Double(rawX), 0.0), 1.0)
        let clampedY = min(max(Double(rawY), 0.0), 1.0)
        return (clampedX, clampedY)
    }

    // MARK: - Manual event injection (primarily for testing)

    /// Appends an event directly. Use this for testing or synthetic event injection.
    /// The coordinates are normalized and clamped relative to the recording area.
    public func addEvent(timestamp: TimeInterval, globalPoint: CGPoint, type: CursorEventType) {
        let (nx, ny) = normalize(globalPoint: globalPoint)
        let event = CursorEvent(timestamp: timestamp, x: nx, y: ny, type: type)
        stateLock.withLock { events.append(event) }
    }

    // MARK: - CGEvent tap lifecycle

    /// Starts capturing cursor events via a CGEvent tap on a background thread without
    /// blocking the caller. Race safety between `start()` and `stop()` is guaranteed
    /// by lock-synchronized `isStopped` / `runLoop` handoff on the tap thread.
    ///
    /// Captures: `.mouseMoved`, `.leftMouseDragged`, `.rightMouseDragged`,
    /// `.scrollWheel`, `.leftMouseDown`, `.rightMouseDown`.
    /// The tap runs in listen-only mode (`.listenOnly`) at `.cghidEventTap`.
    public func start() {
        beginStart()
    }

    /// Starts capturing cursor events and asynchronously awaits tap run-loop readiness
    /// without blocking the calling executor.
    public func startAsync() async {
        beginStart()
        await waitUntilReady()
    }

    private func waitUntilReady() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let resumeImmediately: Bool = stateLock.withLock {
                if isStartReady || isStopped {
                    return true
                }
                readyContinuations.append(continuation)
                return false
            }
            if resumeImmediately {
                continuation.resume()
            }
        }
    }

    private func signalStartReady() {
        let waiters: [CheckedContinuation<Void, Never>] = stateLock.withLock {
            isStartReady = true
            let copy = readyContinuations
            readyContinuations.removeAll()
            return copy
        }
        for waiter in waiters {
            waiter.resume()
        }
    }

    private func beginStart() {
        let canStart: Bool = stateLock.withLock {
            guard !isStarting,
                  eventTap == nil,
                  selfRetainPointer == nil,
                  globalNSMonitor == nil,
                  localNSMonitor == nil,
                  !nsMonitorsInstallPending else {
                return false
            }
            isStarting = true
            isStopped = false
            isStartReady = false
            _isPaused = false
            pauseStartUptime = nil
            accumulatedPauseDuration = 0
            isTapActive = false
            tapActiveFlag.store(false, ordering: .releasing)
            tapThreadStarted = false
            receivedEventCount = 0
            nsEventCount = 0
            lastMoveTimestamp = nil
            // Record the reference time for relative timestamps (immutable for this session).
            startTime = ProcessInfo.processInfo.systemUptime
            return true
        }
        guard canStart else { return }

        #if DEBUG
        // Reset the debug log at the start of each recording so the file
        // reflects the current session.
        try? FileManager.default.removeItem(at: Self.debugLogURL)
        #endif
        Self.debugLog("start() called; recordingRect=\(recordingRect)")

        var mask: CGEventMask =
            (1 << CGEventType.mouseMoved.rawValue)
            | (1 << CGEventType.leftMouseDragged.rawValue)
            | (1 << CGEventType.rightMouseDragged.rawValue)
            | (1 << CGEventType.scrollWheel.rawValue)
            | (1 << CGEventType.leftMouseDown.rawValue)
            | (1 << CGEventType.rightMouseDown.rawValue)
            | (1 << CGEventType.leftMouseUp.rawValue)
            | (1 << CGEventType.rightMouseUp.rawValue)
        // Listening to keys needs Input Monitoring; without it the whole tap could fail.
        if CGPreflightListenEventAccess() {
            mask |= 1 << CGEventType.keyDown.rawValue
        }

        // Retain self so the C callback can reach it while tapThread's run loop is active.
        // Ownership transfers to `tapThread` once started and is released on `tapThread`
        // after `CFRunLoopRun()` returns (or released immediately on failure / early stop).
        let userInfo = Unmanaged.passRetained(self).toOpaque()

        guard let tap = CGEvent.tapCreate(
            tap: .cghidEventTap,
            place: .headInsertEventTap,
            options: .listenOnly,
            eventsOfInterest: mask,
            callback: { _, type, event, userInfo -> Unmanaged<CGEvent>? in
                guard let userInfo else { return Unmanaged.passUnretained(event) }
                let telemetry = Unmanaged<CursorTelemetry>.fromOpaque(userInfo).takeUnretainedValue()

                // If the system disabled the tap (callback took too long, or
                // a user-input issue), re-enable it so subsequent events flow.
                // If re-enabling fails (e.g. Secure Input), install on-demand
                // NSEvent fallback monitors until the tap recovers.
                if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
                    telemetry.handleTapDisabled(type: type)
                    return Unmanaged.passUnretained(event)
                }

                telemetry.handleCGEvent(type: type, event: event)
                return Unmanaged.passUnretained(event)
            },
            userInfo: userInfo
        ) else {
            // tapCreate failed; release the retained self and activate on-demand
            // NSEvent fallback so cursor telemetry is still captured.
            let shouldActivateFallback: Bool = stateLock.withLock {
                isStarting = false
                isTapActive = false
                tapActiveFlag.store(false, ordering: .releasing)
                return !isStopped
            }
            Unmanaged<CursorTelemetry>.fromOpaque(userInfo).release()
            if shouldActivateFallback {
                Self.debugLog("tapCreate failed; activating on-demand NSEvent fallback")
                activateNSEventFallback()
            }
            signalStartReady()
            return
        }

        guard let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0) else {
            CGEvent.tapEnable(tap: tap, enable: false)
            CFMachPortInvalidate(tap)
            let shouldActivateFallback: Bool = stateLock.withLock {
                isStarting = false
                isTapActive = false
                tapActiveFlag.store(false, ordering: .releasing)
                return !isStopped
            }
            Unmanaged<CursorTelemetry>.fromOpaque(userInfo).release()
            if shouldActivateFallback {
                Self.debugLog("CFMachPortCreateRunLoopSource failed; activating on-demand NSEvent fallback")
                activateNSEventFallback()
            }
            signalStartReady()
            return
        }

        let retainedBits = UInt(bitPattern: userInfo)

        let bgThread = Thread { [weak self] in
            defer {
                if let self {
                    self.signalStartReady()
                    let ptrToRelease: UnsafeMutableRawPointer? = self.stateLock.withLock {
                        guard let current = self.selfRetainPointer,
                              UInt(bitPattern: current) == retainedBits else {
                            return nil
                        }
                        self.selfRetainPointer = nil
                        self.tapThreadStarted = false
                        return current
                    }
                    if let ptrToRelease {
                        Unmanaged<CursorTelemetry>.fromOpaque(ptrToRelease).release()
                    }
                } else if let ptr = UnsafeMutableRawPointer(bitPattern: retainedBits) {
                    Unmanaged<CursorTelemetry>.fromOpaque(ptr).release()
                }
            }

            guard let self else {
                return
            }

            let rl = CFRunLoopGetCurrent()
            let shouldRun: Bool = self.stateLock.withLock {
                guard !self.isStopped else { return false }
                self.runLoop = rl
                return true
            }
            guard shouldRun else {
                CGEvent.tapEnable(tap: tap, enable: false)
                CFMachPortInvalidate(tap)
                CFRunLoopSourceInvalidate(source)
                return
            }

            CFRunLoopAddSource(rl, source, .commonModes)
            CGEvent.tapEnable(tap: tap, enable: true)

            if !self.stateLock.withLock({ self.isStopped }) {
                // Check initial tap health once after enabling. When healthy (the normal
                // path), NSEvent monitors stay completely uninstalled — zero main-thread
                // wakeups or lock contention during recording.
                let initialTapEnabled = CGEvent.tapIsEnabled(tap: tap)
                self.applyTapHealthUpdate(isHealthy: initialTapEnabled)
                Self.debugLog("tap created; bg thread running (initialEnabled=\(initialTapEnabled))")
                self.installWatchdogTimer()
            }

            self.signalStartReady()

            if !self.stateLock.withLock({ self.isStopped }) {
                CFRunLoopRun()
            }

            CGEvent.tapEnable(tap: tap, enable: false)
            CFMachPortInvalidate(tap)
            CFRunLoopSourceInvalidate(source)
            CFRunLoopRemoveSource(rl, source, .commonModes)
            self.stateLock.withLock {
                if self.runLoop === rl {
                    self.runLoop = nil
                }
            }
        }
        bgThread.name = "com.capso.cursortelemetry"
        bgThread.qualityOfService = .userInteractive

        let shouldStartThread: Bool = stateLock.withLock {
            isStarting = false
            guard !isStopped else { return false }
            self.selfRetainPointer = userInfo
            self.eventTap = tap
            self.runLoopSource = source
            self.tapThread = bgThread
            self.tapThreadStarted = true
            return true
        }
        guard shouldStartThread else {
            CGEvent.tapEnable(tap: tap, enable: false)
            CFMachPortInvalidate(tap)
            CFRunLoopSourceInvalidate(source)
            Unmanaged<CursorTelemetry>.fromOpaque(userInfo).release()
            signalStartReady()
            return
        }

        bgThread.start()
    }

    private func installWatchdogTimer() {
        // Watchdog: periodically check tap health at 1Hz (outside stateLock),
        // re-enable if macOS silently disabled it, and toggle on-demand NSEvent
        // fallback monitors only when the tap cannot be re-enabled.
        let timer = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
        timer.schedule(deadline: .now() + 1.0, repeating: 1.0, leeway: .milliseconds(100))
        var lastTapCount = 0
        var lastNSCount = 0
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            let (tapCount, nsCount, currentTap, stopped) = self.stateLock.withLock {
                (self.receivedEventCount, self.nsEventCount, self.eventTap, self.isStopped)
            }
            guard !stopped else { return }
            let tapDelta = tapCount - lastTapCount
            let nsDelta = nsCount - lastNSCount
            lastTapCount = tapCount
            lastNSCount = nsCount

            let tapAlive: String
            if let t = currentTap {
                let enabled = CGEvent.tapIsEnabled(tap: t)
                if !enabled {
                    CursorTelemetry.debugLog("WATCHDOG: tap disabled; re-enabling")
                    CGEvent.tapEnable(tap: t, enable: true)
                    let recovered = CGEvent.tapIsEnabled(tap: t)
                    self.applyTapHealthUpdate(isHealthy: recovered)
                    tapAlive = recovered ? "recovered" : "DISABLED"
                } else {
                    self.applyTapHealthUpdate(isHealthy: true)
                    tapAlive = "enabled"
                }
            } else {
                self.applyTapHealthUpdate(isHealthy: false)
                tapAlive = "tap=nil"
            }
            CursorTelemetry.debugLog(
                "heartbeat: tap=(total=\(tapCount) delta=\(tapDelta) \(tapAlive)) ns=(total=\(nsCount) delta=\(nsDelta))"
            )
        }
        let installedWatchdog: Bool = stateLock.withLock {
            guard !isStopped, watchdogTimer == nil else { return false }
            watchdogTimer = timer
            return true
        }
        if installedWatchdog {
            timer.resume()
        } else {
            timer.cancel()
            timer.resume()
        }
    }

    private func handleTapDisabled(type: CGEventType) {
        Self.debugLog("CALLBACK: tap disabled (type=\(type.rawValue)); re-enabling")
        let tap: CFMachPort? = stateLock.withLock {
            guard !isStopped else { return nil }
            return eventTap
        }
        guard let tap else { return }
        CGEvent.tapEnable(tap: tap, enable: true)
        let reenabled = CGEvent.tapIsEnabled(tap: tap)
        applyTapHealthUpdate(isHealthy: reenabled)
    }

    /// Updates tap health state and installs/removes on-demand NSEvent fallback monitors.
    func applyTapHealthUpdate(isHealthy: Bool) {
        let transition: (activateFallback: Bool, deactivateFallback: Bool) = stateLock.withLock {
            guard !isStopped else { return (false, false) }
            isTapActive = isHealthy
            tapActiveFlag.store(isHealthy, ordering: .releasing)
            if isHealthy {
                let hasFallback = globalNSMonitor != nil || localNSMonitor != nil || nsMonitorsInstallPending
                return (false, hasFallback)
            } else {
                let needsFallback = globalNSMonitor == nil && localNSMonitor == nil && !nsMonitorsInstallPending
                return (needsFallback, false)
            }
        }
        if transition.activateFallback {
            activateNSEventFallback()
        } else if transition.deactivateFallback {
            deactivateNSEventFallback()
        }
    }

    private func activateNSEventFallback() {
        let shouldDispatch: Bool = stateLock.withLock {
            guard !isStopped, !isTapActive,
                  globalNSMonitor == nil, localNSMonitor == nil,
                  !nsMonitorsInstallPending else {
                return false
            }
            nsMonitorsInstallPending = true
            return true
        }
        guard shouldDispatch else { return }

        let installWork: @Sendable () -> Void = { [weak self] in
            self?.installNSEventMonitorsIfNeeded()
        }
        if fallbackHooks != nil || Thread.isMainThread {
            installWork()
        } else {
            DispatchQueue.main.async(execute: installWork)
        }
    }

    private func deactivateNSEventFallback() {
        let monitors: (global: MonitorHandle?, local: MonitorHandle?) = stateLock.withLock {
            nsMonitorsInstallPending = false
            let g = globalNSMonitor
            let l = localNSMonitor
            globalNSMonitor = nil
            localNSMonitor = nil
            return (g, l)
        }
        removeNSEventMonitors(global: monitors.global, local: monitors.local)
    }

    private func installNSEventMonitorsIfNeeded() {
        let shouldInstall: Bool = stateLock.withLock {
            guard !isStopped, !isTapActive, globalNSMonitor == nil, localNSMonitor == nil else {
                nsMonitorsInstallPending = false
                return false
            }
            return true
        }
        guard shouldInstall else { return }

        let handles: (global: MonitorHandle?, local: MonitorHandle?)
        if let hooks = fallbackHooks {
            handles = hooks.install()
        } else {
            let mask: NSEvent.EventTypeMask = [
                .mouseMoved,
                .leftMouseDragged, .rightMouseDragged, .otherMouseDragged,
                .leftMouseDown, .rightMouseDown,
                .leftMouseUp, .rightMouseUp,
                .scrollWheel,
            ]

            let handler: (NSEvent) -> Void = { [weak self] ns in
                guard let self else { return }
                self.handleNSEvent(ns)
            }

            let g = NSEvent.addGlobalMonitorForEvents(matching: mask, handler: handler).map(MonitorHandle.init)
            // Local monitor so we also see events when Capso is frontmost.
            let l = NSEvent.addLocalMonitorForEvents(matching: mask) { ns in
                handler(ns)
                return ns
            }.map(MonitorHandle.init)
            handles = (g, l)
        }

        let installed: Bool = stateLock.withLock {
            nsMonitorsInstallPending = false
            guard !isStopped, !isTapActive, globalNSMonitor == nil, localNSMonitor == nil else {
                return false
            }
            globalNSMonitor = handles.global
            localNSMonitor = handles.local
            return true
        }
        if installed {
            Self.debugLog("NSEvent global+local fallback monitors installed on demand")
        } else {
            removeNSEventMonitors(global: handles.global, local: handles.local)
        }
    }

    private func removeNSEventMonitors(global: MonitorHandle?, local: MonitorHandle?) {
        guard global != nil || local != nil else { return }
        if let hooks = fallbackHooks {
            hooks.remove(global, local)
            return
        }
        if Thread.isMainThread {
            if let g = global?.raw { NSEvent.removeMonitor(g) }
            if let l = local?.raw { NSEvent.removeMonitor(l) }
        } else {
            DispatchQueue.main.async {
                if let g = global?.raw { NSEvent.removeMonitor(g) }
                if let l = local?.raw { NSEvent.removeMonitor(l) }
            }
        }
    }

    private func handleNSEvent(_ ns: NSEvent) {
        // Fast lock-free atomic check — avoids both stateLock contention and
        // synchronous WindowServer Mach IPC (`CGEvent.tapIsEnabled`).
        guard !tapActiveFlag.load(ordering: .acquiring) else { return }

        let now = ProcessInfo.processInfo.systemUptime

        // Prefer the event's own cgEvent.location — that's already in global
        // CG top-left coords (matching recordingRect) and reflects the cursor
        // position AT THE TIME of the event, not the current cursor position.
        // Fall back to a manual AppKit→CG conversion if somehow unavailable.
        let cgPoint: CGPoint
        if let cge = ns.cgEvent {
            cgPoint = cge.location
        } else {
            let ap = NSEvent.mouseLocation
            let primaryHeight = CGDisplayBounds(CGMainDisplayID()).height
            cgPoint = CGPoint(x: ap.x, y: primaryHeight - ap.y)
        }

        let eventType: CursorEventType
        let throttleMove: Bool
        switch ns.type {
        case .leftMouseDown:
            eventType = .leftClick
            throttleMove = false
        case .rightMouseDown:
            eventType = .rightClick
            throttleMove = false
        case .leftMouseUp, .rightMouseUp:
            eventType = .mouseUp
            throttleMove = false
        case .scrollWheel:
            eventType = .move
            throttleMove = false
        case .mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged:
            eventType = .move
            throttleMove = true
        default:
            eventType = .move
            throttleMove = false
        }

        recordCapturedEvent(
            uptime: now,
            globalPoint: cgPoint,
            type: eventType,
            throttleMove: throttleMove,
            source: .nsEventFallback
        )
    }

    /// Pauses telemetry collection while the recording is paused.
    /// Incoming mouse, click, scroll, and key events are dropped until `resume()` is called.
    public func pause() {
        pause(at: ProcessInfo.processInfo.systemUptime)
    }

    /// Resumes telemetry collection after a pause, shifting all subsequent event timestamps
    /// backward by the elapsed paused duration so they stay aligned with the retimed media clock.
    public func resume() {
        resume(at: ProcessInfo.processInfo.systemUptime)
    }

    func pause(at uptime: TimeInterval) {
        let didPause: Bool = stateLock.withLock {
            guard !isStopped, !_isPaused else { return false }
            _isPaused = true
            pauseStartUptime = uptime
            return true
        }
        if didPause {
            Self.debugLog("pause() called at uptime=\(uptime)")
        }
    }

    func resume(at uptime: TimeInterval) {
        let pauseSummary: (resumed: Bool, delta: TimeInterval, total: TimeInterval) = stateLock.withLock {
            guard !isStopped, _isPaused else { return (false, 0, accumulatedPauseDuration) }
            let delta: TimeInterval
            if let pausedAt = pauseStartUptime {
                delta = max(0, uptime - pausedAt)
                accumulatedPauseDuration += delta
            } else {
                delta = 0
            }
            pauseStartUptime = nil
            _isPaused = false
            return (true, delta, accumulatedPauseDuration)
        }
        if pauseSummary.resumed {
            Self.debugLog(
                "resume() called; pauseDelta=\(pauseSummary.delta)s totalPauseOffset=\(pauseSummary.total)s"
            )
        }
    }

    /// Stops the event tap and tears down capture resources.
    public func stop() {
        let (tapTotal, nsTotal) = stateLock.withLock { (receivedEventCount, nsEventCount) }
        Self.debugLog("stop() called; tap_total=\(tapTotal) ns_total=\(nsTotal)")
        teardownResources()
    }

    /// Synchronously stops capture and returns an immutable `Sendable` snapshot
    /// of collected cursor events without performing any disk I/O.
    public func stopAndExportData() -> CursorTelemetryData {
        stop()
        return exportData()
    }

    private func teardownResources() {
        let resources = stateLock.withLock {
            () -> (
                watchdog: DispatchSourceTimer?,
                globalMonitor: MonitorHandle?,
                localMonitor: MonitorHandle?,
                tap: CFMachPort?,
                source: CFRunLoopSource?,
                runLoop: CFRunLoop?,
                fallbackRetain: UnsafeMutableRawPointer?,
                readyWaiters: [CheckedContinuation<Void, Never>]
            ) in
            isStopped = true
            isStartReady = true
            _isPaused = false
            pauseStartUptime = nil
            isTapActive = false
            tapActiveFlag.store(false, ordering: .releasing)
            nsMonitorsInstallPending = false
            let watchdog = watchdogTimer
            let g = globalNSMonitor
            let l = localNSMonitor
            let tap = eventTap
            let source = runLoopSource
            let rl = runLoop
            let waiters = readyContinuations

            watchdogTimer = nil
            globalNSMonitor = nil
            localNSMonitor = nil
            eventTap = nil
            runLoopSource = nil
            runLoop = nil
            tapThread = nil
            readyContinuations.removeAll()

            // Release the retained pointer here only if tapThread was never started;
            // otherwise tapThread's defer releases it after CFRunLoopRun() returns.
            let fallbackRetain: UnsafeMutableRawPointer?
            if !tapThreadStarted, let ptr = selfRetainPointer {
                selfRetainPointer = nil
                fallbackRetain = ptr
            } else {
                fallbackRetain = nil
            }

            return (watchdog, g, l, tap, source, rl, fallbackRetain, waiters)
        }

        for waiter in resources.readyWaiters {
            waiter.resume()
        }
        resources.watchdog?.cancel()
        removeNSEventMonitors(global: resources.globalMonitor, local: resources.localMonitor)

        if let tap = resources.tap {
            CGEvent.tapEnable(tap: tap, enable: false)
            CFMachPortInvalidate(tap)
        }
        if let source = resources.source {
            CFRunLoopSourceInvalidate(source)
        }
        if let rl = resources.runLoop {
            CFRunLoopStop(rl)
        }
        if let ptr = resources.fallbackRetain {
            Unmanaged<CursorTelemetry>.fromOpaque(ptr).release()
        }
    }

    // MARK: - Export & persistence

    /// Returns a snapshot of all events collected so far, thread-safely.
    public func exportData() -> CursorTelemetryData {
        let snapshot = stateLock.withLock { events }
        return CursorTelemetryData(
            recordingAreaWidth: Double(recordingRect.width),
            recordingAreaHeight: Double(recordingRect.height),
            events: snapshot
        )
    }

    /// Encodes the telemetry data as compact JSON and writes it to the given URL.
    public func save(to url: URL) throws {
        try Self.save(exportData(), to: url)
    }

    /// Encodes an immutable telemetry snapshot as compact JSON and writes it atomically to `url`.
    public static func save(_ data: CursorTelemetryData, to url: URL) throws {
        let directory = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let jsonData = try encoder.encode(data)
        try jsonData.write(to: url, options: .atomic)
    }

    /// Encodes and persists an immutable telemetry snapshot asynchronously on a dedicated
    /// serial I/O queue so callers on `@MainActor` never block on large JSON encoding or disk writes.
    public static func saveAsync(_ data: CursorTelemetryData, to url: URL) async throws {
        try await withCheckedThrowingContinuation { continuation in
            persistenceQueue.async {
                do {
                    try Self.save(data, to: url)
                    continuation.resume()
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    /// Reads and decodes `CursorTelemetryData` from a JSON file.
    public static func load(from url: URL) throws -> CursorTelemetryData {
        let jsonData = try Data(contentsOf: url)
        return try JSONDecoder().decode(CursorTelemetryData.self, from: jsonData)
    }

    // MARK: - Private helpers

    private func handleCGEvent(type: CGEventType, event: CGEvent) {
        if type == .keyDown, event.getIntegerValueField(.keyboardEventAutorepeat) != 0 {
            return
        }

        let now = ProcessInfo.processInfo.systemUptime
        let location = event.location
        let point = CGPoint(x: location.x, y: location.y)

        let eventType: CursorEventType
        let throttleMove: Bool
        switch type {
        case .leftMouseDown:
            eventType = .leftClick
            throttleMove = false
        case .rightMouseDown:
            eventType = .rightClick
            throttleMove = false
        case .keyDown:
            eventType = .keyDown
            throttleMove = false
        case .leftMouseUp, .rightMouseUp:
            eventType = .mouseUp
            throttleMove = false
        case .scrollWheel:
            eventType = .move
            throttleMove = false
        case .mouseMoved, .leftMouseDragged, .rightMouseDragged:
            eventType = .move
            throttleMove = true
        default:
            eventType = .move
            throttleMove = false
        }

        recordCapturedEvent(
            uptime: now,
            globalPoint: point,
            type: eventType,
            throttleMove: throttleMove,
            source: .eventTap
        )
    }

    @discardableResult
    func recordCapturedEvent(
        uptime: TimeInterval,
        globalPoint: CGPoint,
        type: CursorEventType,
        throttleMove: Bool,
        source: CaptureSource
    ) -> Bool {
        if source == .nsEventFallback, tapActiveFlag.load(ordering: .acquiring) {
            return false
        }

        let isInside = isInsideRecordingRect(globalPoint)
        let normalized = isInside ? normalize(globalPoint: globalPoint) : (x: 0.0, y: 0.0)

        // Single lock acquisition per event: updates counters, tap-recovery state,
        // move throttling, and appends the normalized event.
        let outcome: (recorded: Bool, shouldDeactivateFallback: Bool) = stateLock.withLock {
            guard !isStopped else { return (false, false) }

            var shouldDeactivateFallback = false
            switch source {
            case .eventTap:
                receivedEventCount &+= 1
                if !isTapActive {
                    isTapActive = true
                    tapActiveFlag.store(true, ordering: .releasing)
                    shouldDeactivateFallback = globalNSMonitor != nil || localNSMonitor != nil || nsMonitorsInstallPending
                }
            case .nsEventFallback:
                guard !isTapActive else { return (false, false) }
            }

            guard !_isPaused else { return (false, shouldDeactivateFallback) }
            guard isInside else { return (false, shouldDeactivateFallback) }

            let timestamp = max(0, uptime - startTime - accumulatedPauseDuration)
            if throttleMove,
               moveThrottleInterval > 0,
               let lastMove = lastMoveTimestamp,
               timestamp >= lastMove,
               (timestamp - lastMove) < moveThrottleInterval {
                return (false, shouldDeactivateFallback)
            }

            if throttleMove {
                lastMoveTimestamp = timestamp
            }

            events.append(CursorEvent(timestamp: timestamp, x: normalized.x, y: normalized.y, type: type))
            if source == .nsEventFallback {
                nsEventCount &+= 1
            }
            return (true, shouldDeactivateFallback)
        }

        if outcome.shouldDeactivateFallback {
            deactivateNSEventFallback()
        }
        return outcome.recorded
    }

    // MARK: - Deinit

    deinit {
        teardownResources()
    }
}
