// Packages/EffectsKit/Sources/EffectsKit/CursorTelemetry.swift

@preconcurrency import Foundation
import CoreGraphics
import AppKit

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

    // MARK: - Private state

    private let recordingRect: CGRect
    private let stateLock = NSLock()
    private var events: [CursorEvent] = []

    private var eventTap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private var runLoop: CFRunLoop?
    private var tapThread: Thread?
    private var tapThreadStarted: Bool = false
    private var isStarting: Bool = false
    private var watchdogTimer: DispatchSourceTimer?
    private var receivedEventCount: Int = 0
    private var isStopped: Bool = false

    // NSEvent monitors — fallback capture path when the HID tap is nil or
    // disabled (e.g. Secure Input mode). Gated on `eventTap` enabled state so
    // active tap events are never duplicated into `events`.
    private var globalNSMonitor: Any?
    private var localNSMonitor: Any?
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
        if FileManager.default.fileExists(atPath: debugLogURL.path) {
            if let handle = try? FileHandle(forWritingTo: debugLogURL) {
                handle.seekToEndOfFile()
                handle.write(data)
                try? handle.close()
            }
        } else {
            try? data.write(to: debugLogURL)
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
    /// - Parameter recordingRect: The region being recorded, in global display coordinates
    ///   (flipped or un-flipped — must match the coordinate system of the CGEvent location
    ///   values that will be reported by the event tap on the target display).
    public init(recordingRect: CGRect) {
        self.recordingRect = recordingRect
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

    /// Starts capturing cursor events via a CGEvent tap on a background thread.
    ///
    /// Captures: `.mouseMoved`, `.leftMouseDragged`, `.rightMouseDragged`,
    /// `.scrollWheel`, `.leftMouseDown`, `.rightMouseDown`.
    /// The tap runs in listen-only mode (`.listenOnly`) at `.cghidEventTap`.
    ///
    /// A `DispatchSemaphore` ensures the background run-loop is up and `runLoop`
    /// is stored before this method returns, eliminating the race window between
    /// `start()` and `stop()`.
    public func start() {
        let canStart: Bool = stateLock.withLock {
            guard !isStarting, eventTap == nil, selfRetainPointer == nil else { return false }
            isStarting = true
            isStopped = false
            tapThreadStarted = false
            receivedEventCount = 0
            nsEventCount = 0
            // Record the reference time for relative timestamps.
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
                // Without this, a single timeout kills all capture for the
                // rest of the recording.
                if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
                    CursorTelemetry.debugLog("CALLBACK: tap disabled (type=\(type.rawValue)); re-enabling")
                    telemetry.stateLock.withLock {
                        if !telemetry.isStopped, let t = telemetry.eventTap {
                            CGEvent.tapEnable(tap: t, enable: true)
                        }
                    }
                    return Unmanaged.passUnretained(event)
                }

                telemetry.handleCGEvent(type: type, event: event)
                return Unmanaged.passUnretained(event)
            },
            userInfo: userInfo
        ) else {
            // tapCreate failed; release the retained self to avoid leak.
            stateLock.withLock { isStarting = false }
            Unmanaged<CursorTelemetry>.fromOpaque(userInfo).release()
            return
        }

        guard let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0) else {
            CGEvent.tapEnable(tap: tap, enable: false)
            CFMachPortInvalidate(tap)
            stateLock.withLock { isStarting = false }
            Unmanaged<CursorTelemetry>.fromOpaque(userInfo).release()
            return
        }

        // Semaphore ensures the background thread has stored `runLoop` in the
        // lock-protected property before `start()` returns, so `stop()` cannot
        // observe a nil runLoop after `start()` has been called.
        let readySemaphore = DispatchSemaphore(value: 0)
        let retainedBits = UInt(bitPattern: userInfo)

        let bgThread = Thread { [weak self] in
            defer {
                if let self {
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
                readySemaphore.signal()
                return
            }

            let rl = CFRunLoopGetCurrent()
            let shouldRun: Bool = self.stateLock.withLock {
                guard !self.isStopped else { return false }
                self.runLoop = rl
                return true
            }
            guard shouldRun else {
                readySemaphore.signal()
                return
            }

            CFRunLoopAddSource(rl, source, .commonModes)
            CGEvent.tapEnable(tap: tap, enable: true)
            readySemaphore.signal()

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
            return
        }

        bgThread.start()

        // Block until the run loop is running and `runLoop` is set.
        readySemaphore.wait()

        guard stateLock.withLock({ !isStopped }) else { return }

        Self.debugLog("tap created and enabled; bg thread running")

        // Watchdog: periodically report the event count and check that the
        // tap is still enabled; re-enable if macOS silently disabled it.
        let timer = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
        timer.schedule(deadline: .now() + 1.0, repeating: 1.0)
        var lastTapCount = 0
        var lastNSCount = 0
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            let (tapCount, nsCount) = self.stateLock.withLock { (self.receivedEventCount, self.nsEventCount) }
            let tapDelta = tapCount - lastTapCount
            let nsDelta = nsCount - lastNSCount
            lastTapCount = tapCount
            lastNSCount = nsCount
            let tapAlive: String = self.stateLock.withLock {
                guard !self.isStopped, let t = self.eventTap else {
                    return "tap=nil"
                }
                let enabled = CGEvent.tapIsEnabled(tap: t)
                if !enabled {
                    CursorTelemetry.debugLog("WATCHDOG: tap disabled; re-enabling")
                    CGEvent.tapEnable(tap: t, enable: true)
                    return "DISABLED"
                }
                return "enabled"
            }
            CursorTelemetry.debugLog(
                "heartbeat: tap=(total=\(tapCount) delta=\(tapDelta) \(tapAlive)) ns=(total=\(nsCount) delta=\(nsDelta))"
            )
        }
        let installedWatchdog: Bool = stateLock.withLock {
            guard !isStopped else { return false }
            watchdogTimer = timer
            return true
        }
        if installedWatchdog {
            timer.resume()
        } else {
            timer.cancel()
            timer.resume()
            return
        }

        // Parallel capture path via NSEvent monitors — NSEvent uses a
        // different delivery mechanism than CGEventTap and is NOT killed
        // by Secure Input or tap-timeout. If the tap dies, these keep the
        // telemetry flowing.
        installNSEventMonitors()
    }

    private func installNSEventMonitors() {
        guard stateLock.withLock({ !isStopped }) else { return }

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

        let g = NSEvent.addGlobalMonitorForEvents(matching: mask, handler: handler)
        // Local monitor so we also see events when Capso is frontmost.
        let l = NSEvent.addLocalMonitorForEvents(matching: mask) { ns in
            handler(ns)
            return ns
        }
        let installed: Bool = stateLock.withLock {
            guard !isStopped else { return false }
            globalNSMonitor = g
            localNSMonitor = l
            return true
        }
        if installed {
            Self.debugLog("NSEvent global+local monitors installed")
        } else {
            Self.removeNSEventMonitors(global: g, local: l)
        }
    }

    private static func removeNSEventMonitors(global: Any?, local: Any?) {
        guard global != nil || local != nil else { return }
        nonisolated(unsafe) let g = global
        nonisolated(unsafe) let l = local
        if Thread.isMainThread {
            if let g { NSEvent.removeMonitor(g) }
            if let l { NSEvent.removeMonitor(l) }
        } else {
            DispatchQueue.main.async {
                if let g { NSEvent.removeMonitor(g) }
                if let l { NSEvent.removeMonitor(l) }
            }
        }
    }

    private func handleNSEvent(_ ns: NSEvent) {
        // Only record via NSEvent when the CGEventTap is missing or disabled
        // (e.g. Secure Input), avoiding duplicate events after normal idle pauses.
        let (tap, stopped, refTime) = stateLock.withLock { (eventTap, isStopped, startTime) }
        guard !stopped else { return }
        if let tap, CGEvent.tapIsEnabled(tap: tap) {
            return
        }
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

        // Cursor was outside the capture region — skip, otherwise clamping
        // to an edge makes the overlay "jump" to a boundary during playback.
        guard isInsideRecordingRect(cgPoint) else { return }

        let eventType: CursorEventType
        switch ns.type {
        case .leftMouseDown:  eventType = .leftClick
        case .rightMouseDown: eventType = .rightClick
        case .leftMouseUp, .rightMouseUp: eventType = .mouseUp
        default:              eventType = .move
        }

        let timestamp = now - refTime
        let (nx, ny) = normalize(globalPoint: cgPoint)
        let cursorEvent = CursorEvent(timestamp: timestamp, x: nx, y: ny, type: eventType)
        stateLock.withLock {
            events.append(cursorEvent)
            nsEventCount &+= 1
        }
    }

    /// Stops the event tap and tears down capture resources.
    public func stop() {
        let (tapTotal, nsTotal) = stateLock.withLock { (receivedEventCount, nsEventCount) }
        Self.debugLog("stop() called; tap_total=\(tapTotal) ns_total=\(nsTotal)")
        teardownResources()
    }

    private func teardownResources() {
        let resources = stateLock.withLock {
            () -> (
                watchdog: DispatchSourceTimer?,
                globalMonitor: Any?,
                localMonitor: Any?,
                tap: CFMachPort?,
                source: CFRunLoopSource?,
                runLoop: CFRunLoop?,
                fallbackRetain: UnsafeMutableRawPointer?
            ) in
            isStopped = true
            let watchdog = watchdogTimer
            let g = globalNSMonitor
            let l = localNSMonitor
            let tap = eventTap
            let source = runLoopSource
            let rl = runLoop

            watchdogTimer = nil
            globalNSMonitor = nil
            localNSMonitor = nil
            eventTap = nil
            runLoopSource = nil
            runLoop = nil
            tapThread = nil

            // Release the retained pointer here only if tapThread was never started;
            // otherwise tapThread's defer releases it after CFRunLoopRun() returns.
            let fallbackRetain: UnsafeMutableRawPointer?
            if !tapThreadStarted, let ptr = selfRetainPointer {
                selfRetainPointer = nil
                fallbackRetain = ptr
            } else {
                fallbackRetain = nil
            }

            return (watchdog, g, l, tap, source, rl, fallbackRetain)
        }

        resources.watchdog?.cancel()
        Self.removeNSEventMonitors(global: resources.globalMonitor, local: resources.localMonitor)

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
        let data = exportData()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let jsonData = try encoder.encode(data)
        try jsonData.write(to: url, options: .atomic)
    }

    /// Reads and decodes `CursorTelemetryData` from a JSON file.
    public static func load(from url: URL) throws -> CursorTelemetryData {
        let jsonData = try Data(contentsOf: url)
        return try JSONDecoder().decode(CursorTelemetryData.self, from: jsonData)
    }

    // MARK: - Private helpers

    private func handleCGEvent(type: CGEventType, event: CGEvent) {
        let now = ProcessInfo.processInfo.systemUptime
        let location = event.location
        let point = CGPoint(x: location.x, y: location.y)

        // Cursor outside the captured region — skip, same rationale as
        // handleNSEvent (avoid edge-clamped positions in telemetry).
        guard isInsideRecordingRect(point) else {
            stateLock.withLock { receivedEventCount &+= 1 }
            return
        }

        // Timestamp is relative to when start() was called, not absolute uptime.
        let refTime = stateLock.withLock { startTime }
        let timestamp = now - refTime

        let eventType: CursorEventType
        switch type {
        case .leftMouseDown:
            eventType = .leftClick
        case .rightMouseDown:
            eventType = .rightClick
        case .keyDown:
            guard event.getIntegerValueField(.keyboardEventAutorepeat) == 0 else { return }
            eventType = .keyDown
        case .leftMouseUp, .rightMouseUp:
            eventType = .mouseUp
        default:
            eventType = .move
        }

        let (nx, ny) = normalize(globalPoint: point)
        let cursorEvent = CursorEvent(timestamp: timestamp, x: nx, y: ny, type: eventType)
        stateLock.withLock {
            events.append(cursorEvent)
            receivedEventCount &+= 1
        }
    }

    // MARK: - Deinit

    deinit {
        teardownResources()
    }
}
