// Packages/EffectsKit/Sources/EffectsKit/CursorTelemetry.swift

@preconcurrency import Foundation
import CoreGraphics
import AppKit
import os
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

    /// The channel an event came in on. Both normally report the same physical input.
    enum EventSource {
        case tap
        case ns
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
    private static let journalGenerationCounter = Atomic<UInt64>(UInt64.random(in: 1...(1 << 48)))

    internal static func nextJournalGeneration(after previous: UInt64? = nil) -> UInt64 {
        while true {
            let current = journalGenerationCounter.load(ordering: .relaxed)
            let floor = previous.map { $0 &+ 1 } ?? 1
            let candidate = max(current &+ 1, floor)
            let (exchanged, _) = journalGenerationCounter.compareExchange(
                expected: current,
                desired: candidate,
                ordering: .relaxed
            )
            if exchanged {
                return candidate
            }
        }
    }

    private let recordingRect: CGRect
    private let rectMinX: Double
    private let rectMaxX: Double
    private let rectMinY: Double
    private let rectMaxY: Double
    private let invWidth: Double
    private let invHeight: Double
    private let moveThrottleInterval: TimeInterval
    private let fallbackHooks: FallbackMonitorHooks?
    /// Thin non-ObjC unfair lock wrapper supporting non-Sendable CF/pointer captures inside `withLock`.
    private final class UnfairLock: @unchecked Sendable {
        private let raw = UnsafeMutablePointer<os_unfair_lock_s>.allocate(capacity: 1)

        init() {
            raw.initialize(to: os_unfair_lock_s())
        }

        deinit {
            raw.deinitialize(count: 1)
            raw.deallocate()
        }

        @inline(__always)
        func withLock<T>(_ body: () throws -> T) rethrows -> T {
            os_unfair_lock_lock(raw)
            defer { os_unfair_lock_unlock(raw) }
            return try body()
        }
    }

    private let stateLock = UnfairLock()
    private let tapActiveFlag = Atomic<Bool>(false)

    /// Fixed 5-slot inline cache replacing `[CursorEventType: CursorEvent]` to avoid
    /// Dictionary hashing and heap allocations on 1000Hz HID tap callbacks.
    private struct EventSlotTable {
        var move: CursorEvent?
        var leftClick: CursorEvent?
        var rightClick: CursorEvent?
        var keyDown: CursorEvent?
        var mouseUp: CursorEvent?

        @inline(__always)
        subscript(_ type: CursorEventType) -> CursorEvent? {
            get {
                switch type {
                case .move: move
                case .leftClick: leftClick
                case .rightClick: rightClick
                case .keyDown: keyDown
                case .mouseUp: mouseUp
                }
            }
            set {
                switch type {
                case .move: move = newValue
                case .leftClick: leftClick = newValue
                case .rightClick: rightClick = newValue
                case .keyDown: keyDown = newValue
                case .mouseUp: mouseUp = newValue
                }
            }
        }

        @inline(__always)
        mutating func removeAll() {
            move = nil
            leftClick = nil
            rightClick = nil
            keyDown = nil
            mouseUp = nil
        }

        @inline(__always)
        func hasAnyWithin(window: TimeInterval, of timestamp: TimeInterval) -> Bool {
            if let e = move, abs(timestamp - e.timestamp) <= window { return true }
            if let e = leftClick, abs(timestamp - e.timestamp) <= window { return true }
            if let e = rightClick, abs(timestamp - e.timestamp) <= window { return true }
            if let e = keyDown, abs(timestamp - e.timestamp) <= window { return true }
            if let e = mouseUp, abs(timestamp - e.timestamp) <= window { return true }
            return false
        }
    }

    /// Events stamped with the host time they happened at, in seconds.
    private var events: [CursorEvent] = []
    /// Stamped like `events`. Empty unless the user shows keystrokes.
    private var keystrokes: [KeystrokeEvent] = []
    private var lastMoveTimestamp: TimeInterval?

    /// How far apart in time, and in normalized distance, the two reports of one click can be.
    private static let mirrorWindow: TimeInterval = 0.05
    private static let mirrorDistance = 0.005
    private static let mirrorDistanceSquared = mirrorDistance * mirrorDistance
    /// NSEvent moves are left out while the tap has reported anything this recently.
    private static let tapActiveWindow: TimeInterval = 0.25
    private var lastTapEvents = EventSlotTable()
    private var lastNSEvents = EventSlotTable()

    /// The shape last seen on the main thread; the tap's thread can't ask AppKit for it.
    private var currentShape = CursorShape.arrow
    private var lastRecordedShape: CursorShape?
    private var pauses: [(start: TimeInterval, end: TimeInterval?)] = []
    /// Host time the recording starts at; `exportData()` makes timestamps relative to it.
    private var origin: TimeInterval = 0

    static let incrementalSaveInterval: TimeInterval = 5
    private let saveQueue = DispatchQueue(label: "com.capso.cursortelemetry.save", qos: .utility)
    private let journalIOLock = NSLock()
    private var saveTimer: DispatchSourceTimer?
    /// Counts keystrokes too. -1 forces the next save, even with no events.
    private var lastSavedEventCount = -1
    /// Incremental append-only journal tracking (synchronized by `stateLock`).
    private var journalBaseURL: URL?
    private var flushedEventCount = 0
    private var flushedKeystrokeCount = 0
    private var flushedExportedEventCount = 0
    private var flushedExportedKeystrokeCount = 0
    private var flushedOrigin: TimeInterval = 0
    private var flushedSkippedShape: CursorShape?
    private var flushedMaxEventTimestamp: TimeInterval = -Double.infinity
    private var flushedMaxKeystrokeTimestamp: TimeInterval = -Double.infinity
    private var journalGeneration: UInt64 = 0
    private var needsBaseRewrite = true
    private var hasWrittenJournalEntries = false

    private static let shapeSampleInterval: TimeInterval = 0.05
    /// Mouse events can arrive far more often than the cursor is worth checking.
    private static let minimumShapeSampleGap: TimeInterval = 0.015
    private var shapeTimer: DispatchSourceTimer?
    /// Main thread only.
    private var lastShapeSampleTime: TimeInterval = 0

    private var isStarted = false
    private var isStopping = false
    private var hasStartSample = false
    /// Replaceable so tests can simulate a tap that can't be created.
    var makeEventTap: (CGEventMask, UnsafeMutableRawPointer) -> CFMachPort? = CursorTelemetry.createEventTap
    private var eventTap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private var runLoop: CFRunLoop?
    private var tapThread: Thread?
    private var tapThreadStarted: Bool = false
    private var isStarting: Bool = false
    private var isTapActive: Bool = false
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

    static let debugLogURL: URL = URL(fileURLWithPath: "/tmp/capso-telemetry.log")

    static func debugLog(_ message: @autoclosure () -> String) {
        #if DEBUG
        let ts = Date().ISO8601Format()
        let line = "[\(ts)] \(message())\n"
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

    // MARK: - Init

    /// Creates a new telemetry recorder for the given recording area.
    public init(
        recordingRect: CGRect,
        moveThrottleInterval: TimeInterval = CursorTelemetry.defaultMoveThrottleInterval
    ) {
        self.recordingRect = recordingRect
        self.rectMinX = Double(recordingRect.minX)
        self.rectMaxX = Double(recordingRect.maxX)
        self.rectMinY = Double(recordingRect.minY)
        self.rectMaxY = Double(recordingRect.maxY)
        self.invWidth = recordingRect.width > 0 ? 1.0 / Double(recordingRect.width) : 0
        self.invHeight = recordingRect.height > 0 ? 1.0 / Double(recordingRect.height) : 0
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
        self.rectMinX = Double(recordingRect.minX)
        self.rectMaxX = Double(recordingRect.maxX)
        self.rectMinY = Double(recordingRect.minY)
        self.rectMaxY = Double(recordingRect.maxY)
        self.invWidth = recordingRect.width > 0 ? 1.0 / Double(recordingRect.width) : 0
        self.invHeight = recordingRect.height > 0 ? 1.0 / Double(recordingRect.height) : 0
        self.moveThrottleInterval = max(0, moveThrottleInterval)
        self.fallbackHooks = fallbackHooks
        self.origin = initialStartTime
    }

    // MARK: - Internal Diagnostics (for unit tests)

    var debugIsTapActive: Bool {
        stateLock.withLock { isTapActive }
    }

    var debugIsNSEventFallbackInstalled: Bool {
        stateLock.withLock { globalNSMonitor != nil || localNSMonitor != nil }
    }

    var isMonitoringNSEvents: Bool {
        debugIsNSEventFallbackInstalled
    }

    var debugNSEventCount: Int {
        stateLock.withLock { nsEventCount }
    }

    var debugIsPaused: Bool {
        stateLock.withLock { _isPaused }
    }

    var debugAccumulatedPauseDuration: TimeInterval {
        stateLock.withLock { accumulatedPauseDuration }
    }

    // MARK: - Coordinate normalization

    @inline(__always)
    public func isInsideRecordingRect(_ globalPoint: CGPoint) -> Bool {
        let x = Double(globalPoint.x)
        let y = Double(globalPoint.y)
        return x >= rectMinX && x <= rectMaxX && y >= rectMinY && y <= rectMaxY
    }

    @inline(__always)
    public func normalize(globalPoint: CGPoint) -> (x: Double, y: Double) {
        guard invWidth > 0, invHeight > 0 else { return (0, 0) }

        let rawX = (Double(globalPoint.x) - rectMinX) * invWidth
        let rawY = (Double(globalPoint.y) - rectMinY) * invHeight

        let clampedX = min(max(rawX, 0.0), 1.0)
        let clampedY = min(max(rawY, 0.0), 1.0)
        return (clampedX, clampedY)
    }

    // MARK: - Manual event injection (primarily for testing)

    /// Appends an event directly. Use this for testing or synthetic event injection.
    /// `timestamp` is a host time in seconds. Events during a pause are dropped.
    /// The coordinates are normalized and clamped relative to the recording area.
    public func addEvent(timestamp: TimeInterval, globalPoint: CGPoint, type: CursorEventType) {
        addEvent(timestamp: timestamp, globalPoint: globalPoint, type: type, source: nil)
    }

    /// As above, but keeps one event when both channels report the same input.
    /// Events without a source are always kept.
    func addEvent(timestamp: TimeInterval, globalPoint: CGPoint, type: CursorEventType, source: EventSource?) {
        let (nx, ny) = normalize(globalPoint: globalPoint)
        stateLock.withLock {
            let shape = type != .keyDown && currentShape != lastRecordedShape ? currentShape : nil
            let event = CursorEvent(timestamp: timestamp, x: nx, y: ny, type: type, shape: shape)
            let isDuplicate = source.map { isMirrored(event, from: $0) } ?? false
            if source == .tap { lastTapEvents[type] = event }
            if isDuplicate { return }
            if let pause = pauses.last, pause.end == nil, timestamp >= pause.start { return }
            if source == .ns { lastNSEvents[type] = event }
            events.append(event)
            if let shape { lastRecordedShape = shape }
        }
    }

    /// Whether the other channel already reported `event`. Call with `stateLock` held.
    @inline(__always)
    private func isMirrored(_ event: CursorEvent, from source: EventSource) -> Bool {
        if event.type == .move {
            return source == .ns && lastTapEvents.hasAnyWithin(window: Self.tapActiveWindow, of: event.timestamp)
        }
        let other = source == .ns ? lastTapEvents[event.type] : lastNSEvents[event.type]
        guard let other else { return false }
        guard abs(event.timestamp - other.timestamp) <= Self.mirrorWindow else { return false }
        let dx = event.x - other.x
        let dy = event.y - other.y
        return (dx * dx + dy * dy) <= Self.mirrorDistanceSquared
    }

    // MARK: - Keystrokes

    /// Records a key press happening now. Ignored unless telemetry is running and not paused.
    public func recordKeystroke(label: String, isCommand: Bool) {
        guard stateLock.withLock({ isStarted && !isStopping && !isStopped }) else { return }
        addKeystroke(timestamp: ProcessInfo.processInfo.systemUptime, label: label, isCommand: isCommand)
    }

    /// `timestamp` is a host time in seconds. Keys pressed during a pause are dropped.
    func addKeystroke(timestamp: TimeInterval, label: String, isCommand: Bool) {
        guard !label.isEmpty else { return }
        stateLock.withLock {
            if let pause = pauses.last, pause.end == nil, timestamp >= pause.start { return }
            keystrokes.append(KeystrokeEvent(timestamp: timestamp, label: label, isCommand: isCommand))
        }
    }

    // MARK: - Cursor shape

    private func startShapeSampling() {
        let startWork: @Sendable () -> Void = { [weak self] in
            guard let self else { return }
            guard !self.stateLock.withLock({ self.isStopping || self.isStopped }) else { return }
            self.sampleShape()
            let timer = DispatchSource.makeTimerSource(queue: .main)
            timer.schedule(
                deadline: .now(), repeating: Self.shapeSampleInterval, leeway: .milliseconds(10)
            )
            timer.setEventHandler { [weak self] in self?.sampleShape() }
            let installed = self.stateLock.withLock { () -> Bool in
                guard !self.isStopping, !self.isStopped, self.shapeTimer == nil else { return false }
                self.shapeTimer = timer
                return true
            }
            if installed {
                timer.resume()
            } else {
                timer.cancel()
                timer.resume()
            }
        }
        if Thread.isMainThread {
            startWork()
        } else {
            DispatchQueue.main.async(execute: startWork)
        }
    }

    private func sampleShape() {
        guard Thread.isMainThread, !stateLock.withLock({ isStopping || isStopped }) else { return }
        let now = ProcessInfo.processInfo.systemUptime
        guard now - lastShapeSampleTime >= Self.minimumShapeSampleGap else { return }
        lastShapeSampleTime = now
        guard let shape = MainActor.assumeIsolated({ CursorShapeDetector.currentShape() }) else { return }
        updateShape(
            shape, at: ProcessInfo.processInfo.systemUptime, globalPoint: CGEvent(source: nil)?.location
        )
    }

    /// A shape that isn't in the data yet gets its own event, so a change under a still cursor isn't lost.
    func updateShape(_ shape: CursorShape, at hostTime: TimeInterval, globalPoint: CGPoint?) {
        let isRecorded = stateLock.withLock {
            currentShape = shape
            return shape == lastRecordedShape
        }
        guard !isRecorded, let globalPoint, isInsideRecordingRect(globalPoint) else { return }
        addEvent(timestamp: hostTime, globalPoint: globalPoint, type: .move)
    }

    var isSamplingShape: Bool {
        stateLock.withLock { shapeTimer != nil }
    }

    // MARK: - Recording clock

    /// Moves the zero point to the first video frame. Earlier events are left out of the export,
    /// except that a recording with a start sample opens at the last position known by then.
    public func alignOrigin(toHostTime hostTime: TimeInterval) {
        stateLock.withLock {
            origin = hostTime
            lastSavedEventCount = -1
            needsBaseRewrite = true
            guard hasStartSample,
                  let index = events.lastIndex(where: { $0.timestamp < hostTime }) else { return }
            let last = events[index]
            events[index] = CursorEvent(timestamp: hostTime, x: last.x, y: last.y, type: .move, shape: last.shape)
        }
    }

    /// Records where the cursor is as capture starts, so a still cursor is in the data too.
    func recordStartSample(at hostTime: TimeInterval, globalPoint: CGPoint) {
        guard isInsideRecordingRect(globalPoint) else { return }
        addEvent(timestamp: hostTime, globalPoint: globalPoint, type: .move)
        stateLock.withLock { hasStartSample = true }
    }

    /// Stops collecting events until `resume(at:)`. Does nothing while already paused.
    public func pause(at hostTime: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        let didPause: Bool = stateLock.withLock {
            guard !isStopped, !_isPaused else { return false }
            if let last = pauses.last, last.end == nil { return false }
            _isPaused = true
            pauseStartUptime = hostTime
            pauses.append((hostTime, nil))
            // Only force a base rewrite if this pause retroactively invalidates already-flushed events.
            if hostTime <= flushedMaxEventTimestamp || hostTime <= flushedMaxKeystrokeTimestamp {
                needsBaseRewrite = true
                lastSavedEventCount = -1
            }
            return true
        }
        if didPause {
            Self.debugLog("pause() called at uptime=\(hostTime)")
        }
    }

    /// Resumes telemetry collection after a pause, shifting subsequent timestamps backward
    /// by the elapsed paused duration so they stay aligned with the retimed media clock.
    public func resume(at hostTime: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        let pauseSummary: (resumed: Bool, delta: TimeInterval, total: TimeInterval) = stateLock.withLock {
            guard !isStopped, _isPaused else { return (false, 0, accumulatedPauseDuration) }
            let delta: TimeInterval
            if let last = pauses.last, last.end == nil {
                let end = max(last.start, hostTime)
                pauses[pauses.count - 1].end = end
                delta = max(0, end - last.start)
                accumulatedPauseDuration += delta
                if last.start <= flushedMaxEventTimestamp || last.start <= flushedMaxKeystrokeTimestamp {
                    needsBaseRewrite = true
                    lastSavedEventCount = -1
                }
            } else if let pausedAt = pauseStartUptime {
                delta = max(0, hostTime - pausedAt)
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

    // MARK: - CGEvent tap lifecycle

    /// Starts capturing cursor events via a CGEvent tap on a background thread without
    /// blocking the caller, falling back to NSEvent monitors on demand if the tap is unavailable.
    ///
    /// - Parameter incrementalSaveURL: Where to save the events every few seconds,
    ///   so that a crash loses no more than the last of them.
    public func start(incrementalSaveURL: URL? = nil) {
        beginStart(incrementalSaveURL: incrementalSaveURL)
    }

    private func beginStart(incrementalSaveURL: URL?) {
        let canStart: Bool = stateLock.withLock {
            guard !isStarted,
                  !isStarting,
                  eventTap == nil,
                  selfRetainPointer == nil,
                  globalNSMonitor == nil,
                  localNSMonitor == nil,
                  !nsMonitorsInstallPending else {
                return false
            }
            isStarted = true
            isStarting = true
            isStopped = false
            isStopping = false
            hasStartSample = false
            _isPaused = false
            pauseStartUptime = nil
            pauses.removeAll()
            accumulatedPauseDuration = 0
            isTapActive = false
            tapActiveFlag.store(false, ordering: .releasing)
            tapThreadStarted = false
            receivedEventCount = 0
            nsEventCount = 0
            lastMoveTimestamp = nil
            lastTapEvents.removeAll()
            lastNSEvents.removeAll()
            lastSavedEventCount = -1
            journalBaseURL = nil
            flushedEventCount = 0
            flushedKeystrokeCount = 0
            flushedExportedEventCount = 0
            flushedExportedKeystrokeCount = 0
            flushedOrigin = 0
            flushedSkippedShape = nil
            flushedMaxEventTimestamp = -Double.infinity
            flushedMaxKeystrokeTimestamp = -Double.infinity
            journalGeneration = 0
            needsBaseRewrite = true
            hasWrittenJournalEntries = false
            return true
        }
        guard canStart else { return }

        #if DEBUG
        // Reset the debug log at the start of each recording so the file
        // reflects the current session.
        try? FileManager.default.removeItem(at: Self.debugLogURL)
        #endif
        Self.debugLog("start() called; recordingRect=\(recordingRect)")

        let now = ProcessInfo.processInfo.systemUptime
        alignOrigin(toHostTime: now)
        if let location = CGEvent(source: nil)?.location {
            recordStartSample(at: now, globalPoint: location)
        }
        startShapeSampling()
        if let incrementalSaveURL {
            startIncrementalSave(to: incrementalSaveURL)
        }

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

        let userInfo = Unmanaged.passRetained(self).toOpaque()

        guard let tap = makeEventTap(mask, userInfo) else {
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
            return
        }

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
                let initialTapEnabled = CGEvent.tapIsEnabled(tap: tap)
                self.applyTapHealthUpdate(isHealthy: initialTapEnabled)
                Self.debugLog("tap created; bg thread running (initialEnabled=\(initialTapEnabled))")
                self.installWatchdogTimer()
            }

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
    }

    private static func createEventTap(mask: CGEventMask, userInfo: UnsafeMutableRawPointer) -> CFMachPort? {
        CGEvent.tapCreate(
            tap: .cghidEventTap,
            place: .headInsertEventTap,
            options: .listenOnly,
            eventsOfInterest: mask,
            callback: { _, type, event, userInfo -> Unmanaged<CGEvent>? in
                guard let userInfo else { return Unmanaged.passUnretained(event) }
                let telemetry = Unmanaged<CursorTelemetry>.fromOpaque(userInfo).takeUnretainedValue()

                if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
                    telemetry.handleTapDisabled(type: type)
                    return Unmanaged.passUnretained(event)
                }

                telemetry.handleCGEvent(type: type, event: event)
                return Unmanaged.passUnretained(event)
            },
            userInfo: userInfo
        )
    }

    /// Returns false, leaving the tap off, once `stop()` has begun: disabling the tap there
    /// is itself reported as `.tapDisabledByUserInput`. Enables under the lock so it can't
    /// land after the disable in `stop()`.
    @discardableResult
    func reenableTap() -> Bool {
        stateLock.withLock {
            guard !isStopping, !isStopped else { return false }
            if let eventTap { CGEvent.tapEnable(tap: eventTap, enable: true) }
            return true
        }
    }

    private func installWatchdogTimer() {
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
                    let allowed = self.reenableTap()
                    let recovered = allowed && CGEvent.tapIsEnabled(tap: t)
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
        let allowed = reenableTap()
        Self.debugLog("CALLBACK: tap disabled (type=\(type.rawValue)); re-enabled=\(allowed)")
        guard allowed else { return }
        let tap: CFMachPort? = stateLock.withLock {
            guard !isStopped else { return nil }
            return eventTap
        }
        guard let tap else { return }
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

        sampleShape()
        let now = ProcessInfo.processInfo.systemUptime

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

    /// Stops the event tap and tears down capture resources.
    /// Compacts any active incremental journal into its canonical `.cursor.json` file
    /// and removes the `.journal` sidecar before returning.
    public func stop() {
        stopCaptureOnly()
        compactActiveJournalIfNeeded()
    }

    /// Synchronously stops capture and returns an immutable `Sendable` snapshot
    /// of collected cursor events without performing any disk I/O.
    public func stopAndExportData() -> CursorTelemetryData {
        stopCaptureOnly()
        return exportData()
    }

    private func stopCaptureOnly() {
        let (tapTotal, nsTotal) = stateLock.withLock { (receivedEventCount, nsEventCount) }
        Self.debugLog("stop() called; tap_total=\(tapTotal) ns_total=\(nsTotal)")
        teardownResources()
        // Waits for a save in progress, so the file can be removed once this returns.
        saveQueue.sync {}
    }

    private func teardownResources() {
        let resources = stateLock.withLock {
            () -> (
                watchdog: DispatchSourceTimer?,
                shape: DispatchSourceTimer?,
                save: DispatchSourceTimer?,
                globalMonitor: MonitorHandle?,
                localMonitor: MonitorHandle?,
                tap: CFMachPort?,
                source: CFRunLoopSource?,
                runLoop: CFRunLoop?,
                fallbackRetain: UnsafeMutableRawPointer?
            ) in
            isStopping = true
            isStarted = false
            isStopped = true
            _isPaused = false
            pauseStartUptime = nil
            isTapActive = false
            tapActiveFlag.store(false, ordering: .releasing)
            nsMonitorsInstallPending = false
            let watchdog = watchdogTimer
            let shape = shapeTimer
            let save = saveTimer
            let g = globalNSMonitor
            let l = localNSMonitor
            let tap = eventTap
            let source = runLoopSource
            let rl = runLoop

            watchdogTimer = nil
            shapeTimer = nil
            saveTimer = nil
            globalNSMonitor = nil
            localNSMonitor = nil
            eventTap = nil
            runLoopSource = nil
            runLoop = nil
            tapThread = nil

            let fallbackRetain: UnsafeMutableRawPointer?
            if !tapThreadStarted, let ptr = selfRetainPointer {
                selfRetainPointer = nil
                fallbackRetain = ptr
            } else {
                fallbackRetain = nil
            }

            return (watchdog, shape, save, g, l, tap, source, rl, fallbackRetain)
        }

        resources.watchdog?.cancel()
        resources.shape?.cancel()
        resources.save?.cancel()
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

    // MARK: - Incremental save (O(Δ) append-only crash-recovery journal)

    /// Returns the sidecar journal URL (`<url>.journal`) associated with a telemetry file.
    public static func journalURL(for url: URL) -> URL {
        URL(fileURLWithPath: url.path + ".journal")
    }

    /// Removes both the canonical `.cursor.json` file at `url` and its associated `.journal`
    /// sidecar (if present) so incremental journals containing keystroke labels are never orphaned.
    public static func removeTelemetryFiles(at url: URL) {
        let fm = FileManager.default
        try? fm.removeItem(at: url)
        try? fm.removeItem(at: journalURL(for: url))
    }

    func startIncrementalSave(to url: URL, interval: TimeInterval = incrementalSaveInterval) {
        let timer = DispatchSource.makeTimerSource(queue: saveQueue)
        timer.schedule(deadline: .now(), repeating: interval)
        timer.setEventHandler { [weak self] in self?.saveIfChanged(to: url) }
        let installed = stateLock.withLock { () -> Bool in
            guard !isStopping, !isStopped else { return false }
            saveTimer?.cancel()
            saveTimer = timer
            return true
        }
        if installed {
            timer.resume()
        } else {
            timer.cancel()
            timer.resume()
        }
    }

    /// Returns whether there was anything new to save.
    ///
    /// On the initial save (or after a structural change such as `alignOrigin` or a
    /// retroactive pause), writes a canonical `.cursor.json` base file atomically.
    /// All subsequent periodic ticks append strictly the new delta records (`O(Δevents)`)
    /// to `<url>.journal` via POSIX `open(O_APPEND)` + a single batched `write`.
    @discardableResult
    func saveIfChanged(to url: URL) -> Bool {
        journalIOLock.withLock {
            saveIfChangedLocked(to: url)
        }
    }

    private func saveIfChangedLocked(to url: URL) -> Bool {
        enum SavePlan {
            case unchanged
            case rewriteBase(
                events: [CursorEvent],
                keystrokes: [KeystrokeEvent],
                pauses: [(start: TimeInterval, end: TimeInterval?)],
                origin: TimeInterval,
                previousGeneration: UInt64
            )
            case appendDelta(
                deltaEvents: [CursorEvent],
                deltaKeystrokes: [KeystrokeEvent],
                newEventEnd: Int,
                newKeystrokeEnd: Int,
                eventStartIndex: Int,
                keystrokeStartIndex: Int,
                generation: UInt64,
                pauses: [(start: TimeInterval, end: TimeInterval?)],
                origin: TimeInterval,
                initialSkippedShape: CursorShape?
            )
        }

        let plan: SavePlan = stateLock.withLock {
            if needsBaseRewrite || journalBaseURL != url {
                return .rewriteBase(
                    events: events,
                    keystrokes: keystrokes,
                    pauses: pauses,
                    origin: origin,
                    previousGeneration: journalGeneration
                )
            }

            guard events.count != flushedEventCount || keystrokes.count != flushedKeystrokeCount else {
                return .unchanged
            }

            let deltaEvents = events.count > flushedEventCount
                ? Array(events[flushedEventCount..<events.count])
                : []
            let deltaKeystrokes = keystrokes.count > flushedKeystrokeCount
                ? Array(keystrokes[flushedKeystrokeCount..<keystrokes.count])
                : []
            return .appendDelta(
                deltaEvents: deltaEvents,
                deltaKeystrokes: deltaKeystrokes,
                newEventEnd: events.count,
                newKeystrokeEnd: keystrokes.count,
                eventStartIndex: flushedExportedEventCount,
                keystrokeStartIndex: flushedExportedKeystrokeCount,
                generation: journalGeneration,
                pauses: pauses,
                origin: origin,
                initialSkippedShape: flushedSkippedShape
            )
        }

        switch plan {
        case .unchanged:
            return false

        case .rewriteBase(let snapEvents, let snapKeystrokes, let snapPauses, let snapOrigin, let prevGeneration):
            let built = Self.buildExportResult(
                recordingRect: recordingRect,
                events: snapEvents,
                keystrokes: snapKeystrokes,
                pauses: snapPauses,
                origin: snapOrigin,
                initialSkippedShape: nil
            )
            let newGeneration = Self.nextJournalGeneration(after: prevGeneration > 0 ? prevGeneration : nil)
            let baseSnapshot = CursorTelemetryData(
                recordingAreaWidth: built.data.recordingAreaWidth,
                recordingAreaHeight: built.data.recordingAreaHeight,
                events: built.data.events,
                keystrokes: built.data.keystrokes,
                journalGeneration: newGeneration
            )
            do {
                let encoded = try CursorTelemetryCodec.encode(baseSnapshot)
                try encoded.write(to: url, options: .atomic)
                Self.removeOrTruncateJournal(at: Self.journalURL(for: url))
                stateLock.withLock {
                    journalBaseURL = url
                    journalGeneration = newGeneration
                    let pausesChanged = pauses.count != snapPauses.count || pauses.last?.end != snapPauses.last?.end
                    if origin == snapOrigin && !pausesChanged {
                        flushedEventCount = snapEvents.count
                        flushedKeystrokeCount = snapKeystrokes.count
                        flushedExportedEventCount = built.data.events.count
                        flushedExportedKeystrokeCount = built.data.keystrokes?.count ?? 0
                        flushedOrigin = snapOrigin
                        flushedSkippedShape = built.trailingSkippedShape
                        flushedMaxEventTimestamp = built.maxRawEventTimestamp
                        flushedMaxKeystrokeTimestamp = built.maxRawKeystrokeTimestamp
                        needsBaseRewrite = false
                        hasWrittenJournalEntries = false
                        lastSavedEventCount = snapEvents.count + snapKeystrokes.count
                    } else {
                        needsBaseRewrite = true
                        lastSavedEventCount = -1
                    }
                }
                return true
            } catch {
                stateLock.withLock {
                    needsBaseRewrite = true
                    lastSavedEventCount = -1
                }
                return false
            }

        case .appendDelta(
            let deltaEvents,
            let deltaKeystrokes,
            let newEventEnd,
            let newKeystrokeEnd,
            let eventStartIndex,
            let keystrokeStartIndex,
            let generation,
            let snapPauses,
            let snapOrigin,
            let initialSkippedShape
        ):
            let built = Self.buildExportResult(
                recordingRect: recordingRect,
                events: deltaEvents,
                keystrokes: deltaKeystrokes,
                pauses: snapPauses,
                origin: snapOrigin,
                initialSkippedShape: initialSkippedShape
            )
            let exportedEvents = built.data.events
            let exportedKeystrokes = built.data.keystrokes ?? []
            do {
                if !exportedEvents.isEmpty || !exportedKeystrokes.isEmpty {
                    let bytes = try CursorTelemetryCodec.encodeJournalDelta(
                        events: exportedEvents,
                        keystrokes: exportedKeystrokes,
                        eventStartIndex: eventStartIndex,
                        keystrokeStartIndex: keystrokeStartIndex,
                        generation: generation > 0 ? generation : nil
                    )
                    try CursorTelemetryCodec.appendBytes(bytes, to: Self.journalURL(for: url))
                }
                stateLock.withLock {
                    let pausesChanged = pauses.count != snapPauses.count || pauses.last?.end != snapPauses.last?.end
                    if journalBaseURL == url && !needsBaseRewrite && origin == snapOrigin && !pausesChanged {
                        flushedEventCount = newEventEnd
                        flushedKeystrokeCount = newKeystrokeEnd
                        flushedExportedEventCount = eventStartIndex + exportedEvents.count
                        flushedExportedKeystrokeCount = keystrokeStartIndex + exportedKeystrokes.count
                        flushedSkippedShape = built.trailingSkippedShape
                        if built.maxRawEventTimestamp > flushedMaxEventTimestamp {
                            flushedMaxEventTimestamp = built.maxRawEventTimestamp
                        }
                        if built.maxRawKeystrokeTimestamp > flushedMaxKeystrokeTimestamp {
                            flushedMaxKeystrokeTimestamp = built.maxRawKeystrokeTimestamp
                        }
                        if !exportedEvents.isEmpty || !exportedKeystrokes.isEmpty {
                            hasWrittenJournalEntries = true
                        }
                        lastSavedEventCount = newEventEnd + newKeystrokeEnd
                    } else {
                        needsBaseRewrite = true
                        lastSavedEventCount = -1
                    }
                }
                return true
            } catch {
                stateLock.withLock {
                    needsBaseRewrite = true
                    lastSavedEventCount = -1
                }
                return false
            }
        }
    }

    private func compactActiveJournalIfNeeded() {
        journalIOLock.withLock {
            let compactionTarget: (url: URL, hasDirtyState: Bool)? = stateLock.withLock {
                guard let url = journalBaseURL else { return nil }
                let dirty = hasWrittenJournalEntries
                    || needsBaseRewrite
                    || events.count != flushedEventCount
                    || keystrokes.count != flushedKeystrokeCount
                return (url, dirty)
            }
            guard let target = compactionTarget else { return }

            let jURL = Self.journalURL(for: target.url)
            let journalExists = Darwin.access(jURL.path, F_OK) == 0
            let baseExists = Darwin.access(target.url.path, F_OK) == 0
            guard journalExists || (baseExists && target.hasDirtyState) else { return }

            let snapshot = exportData()
            let prevGen = stateLock.withLock { journalGeneration }
            let nextGen = Self.nextJournalGeneration(after: prevGen > 0 ? prevGen : nil)
            let stamped = CursorTelemetryData(
                recordingAreaWidth: snapshot.recordingAreaWidth,
                recordingAreaHeight: snapshot.recordingAreaHeight,
                events: snapshot.events,
                keystrokes: snapshot.keystrokes,
                journalGeneration: nextGen
            )
            do {
                try Self.saveWithExactGeneration(stamped, to: target.url)
                stateLock.withLock {
                    journalGeneration = nextGen
                    flushedEventCount = events.count
                    flushedKeystrokeCount = keystrokes.count
                    flushedExportedEventCount = snapshot.events.count
                    flushedExportedKeystrokeCount = snapshot.keystrokes?.count ?? 0
                    flushedOrigin = origin
                    needsBaseRewrite = false
                    hasWrittenJournalEntries = false
                    lastSavedEventCount = events.count + keystrokes.count
                }
            } catch {
                // Best-effort compaction on stop; journal remains intact for crash recovery.
            }
        }
    }

    // MARK: - Export & persistence

    private struct ExportBuildResult {
        let data: CursorTelemetryData
        let trailingSkippedShape: CursorShape?
        let maxRawEventTimestamp: TimeInterval
        let maxRawKeystrokeTimestamp: TimeInterval
    }

    /// Returns a snapshot of all events collected so far, thread-safely, with
    /// timestamps relative to the start of the video and paused time removed.
    public func exportData() -> CursorTelemetryData {
        let (events, keystrokes, pauses, origin) = stateLock.withLock {
            (self.events, self.keystrokes, self.pauses, self.origin)
        }
        return Self.buildExportResult(
            recordingRect: recordingRect,
            events: events,
            keystrokes: keystrokes,
            pauses: pauses,
            origin: origin,
            initialSkippedShape: nil
        ).data
    }

    private static func buildExportResult(
        recordingRect: CGRect,
        events: [CursorEvent],
        keystrokes: [KeystrokeEvent],
        pauses: [(start: TimeInterval, end: TimeInterval?)],
        origin: TimeInterval,
        initialSkippedShape: CursorShape?
    ) -> ExportBuildResult {
        var maxEvTs = -Double.infinity
        var maxKsTs = -Double.infinity

        // Fast path when there are no pauses at all (most recordings).
        if pauses.isEmpty {
            var exportedEvents: [CursorEvent] = []
            exportedEvents.reserveCapacity(events.count)
            var skippedShape = initialSkippedShape
            for event in events {
                if event.timestamp > maxEvTs { maxEvTs = event.timestamp }
                let shape = event.shape ?? skippedShape
                if event.timestamp < origin {
                    skippedShape = shape
                    continue
                }
                skippedShape = nil
                exportedEvents.append(CursorEvent(
                    timestamp: event.timestamp - origin,
                    x: event.x,
                    y: event.y,
                    type: event.type,
                    shape: shape
                ))
            }

            var exportedKeystrokes: [KeystrokeEvent]?
            if !keystrokes.isEmpty {
                var ks: [KeystrokeEvent] = []
                ks.reserveCapacity(keystrokes.count)
                for key in keystrokes {
                    if key.timestamp > maxKsTs { maxKsTs = key.timestamp }
                    if key.timestamp >= origin {
                        ks.append(KeystrokeEvent(timestamp: key.timestamp - origin, label: key.label, isCommand: key.isCommand))
                    }
                }
                if !ks.isEmpty {
                    exportedKeystrokes = ks
                }
            }

            return ExportBuildResult(
                data: CursorTelemetryData(
                    recordingAreaWidth: Double(recordingRect.width),
                    recordingAreaHeight: Double(recordingRect.height),
                    events: exportedEvents,
                    keystrokes: exportedKeystrokes
                ),
                trailingSkippedShape: skippedShape,
                maxRawEventTimestamp: maxEvTs,
                maxRawKeystrokeTimestamp: maxKsTs
            )
        }

        // Precompute prefix sums over pauses in O(P) so mapping each event is O(1) amortized (O(log P) out-of-order).
        struct PauseSpan {
            let start: TimeInterval
            let end: TimeInterval?
            let cumulativePausedAfter: TimeInterval
        }

        var spans: [PauseSpan] = []
        spans.reserveCapacity(pauses.count)
        var runningPaused: TimeInterval = 0
        var isMonotonicStarts = true
        var prevStart = -Double.infinity
        for pause in pauses {
            if pause.start < prevStart {
                isMonotonicStarts = false
            }
            prevStart = pause.start
            if let end = pause.end {
                runningPaused += max(0, end - max(pause.start, origin))
            }
            spans.append(PauseSpan(start: pause.start, end: pause.end, cumulativePausedAfter: runningPaused))
        }

        let spanCount = spans.count

        @inline(__always)
        func videoTimeSlow(_ hostTime: TimeInterval) -> TimeInterval? {
            guard hostTime >= origin else { return nil }
            var paused: TimeInterval = 0
            for pause in pauses where pause.start < hostTime {
                guard let end = pause.end, end <= hostTime else { return nil }
                paused += max(0, end - max(pause.start, origin))
            }
            return hostTime - origin - paused
        }

        @inline(__always)
        func videoTimeFast(_ hostTime: TimeInterval, cursor: inout Int) -> TimeInterval? {
            guard hostTime >= origin else { return nil }
            guard isMonotonicStarts else { return videoTimeSlow(hostTime) }

            // If an event arrives earlier than the previous pause boundary, binary-search for its position.
            if cursor > 0 && hostTime <= spans[cursor - 1].start {
                var lo = 0
                var hi = cursor
                while lo < hi {
                    let mid = (lo + hi) >> 1
                    if spans[mid].start < hostTime {
                        lo = mid + 1
                    } else {
                        hi = mid
                    }
                }
                cursor = lo
                if cursor > 0 {
                    let prev = spans[cursor - 1]
                    guard let end = prev.end, end <= hostTime else { return nil }
                }
            } else {
                // Advance monotonic cursor across pauses starting strictly before hostTime.
                while cursor < spanCount && spans[cursor].start < hostTime {
                    guard let end = spans[cursor].end, end <= hostTime else {
                        return nil
                    }
                    cursor += 1
                }
                if cursor > 0 {
                    // Check if hostTime fell back inside the immediately preceding pause.
                    let prev = spans[cursor - 1]
                    guard let end = prev.end, end <= hostTime else { return nil }
                }
            }

            let paused = cursor > 0 ? spans[cursor - 1].cumulativePausedAfter : 0
            return hostTime - origin - paused
        }

        var exportedKeystrokes: [KeystrokeEvent]?
        if !keystrokes.isEmpty {
            var ks: [KeystrokeEvent] = []
            ks.reserveCapacity(keystrokes.count)
            var ksCursor = 0
            for key in keystrokes {
                if key.timestamp > maxKsTs { maxKsTs = key.timestamp }
                if let time = videoTimeFast(key.timestamp, cursor: &ksCursor) {
                    ks.append(KeystrokeEvent(timestamp: time, label: key.label, isCommand: key.isCommand))
                }
            }
            if !ks.isEmpty {
                exportedKeystrokes = ks
            }
        }

        // Shapes are only recorded when they change, so one on an event left out here moves to the next.
        var exportedEvents: [CursorEvent] = []
        exportedEvents.reserveCapacity(events.count)
        var skippedShape = initialSkippedShape
        var evCursor = 0
        for event in events {
            if event.timestamp > maxEvTs { maxEvTs = event.timestamp }
            let shape = event.shape ?? skippedShape
            guard let time = videoTimeFast(event.timestamp, cursor: &evCursor) else {
                skippedShape = shape
                continue
            }
            skippedShape = nil
            exportedEvents.append(CursorEvent(timestamp: time, x: event.x, y: event.y, type: event.type, shape: shape))
        }

        return ExportBuildResult(
            data: CursorTelemetryData(
                recordingAreaWidth: Double(recordingRect.width),
                recordingAreaHeight: Double(recordingRect.height),
                events: exportedEvents,
                keystrokes: exportedKeystrokes
            ),
            trailingSkippedShape: skippedShape,
            maxRawEventTimestamp: maxEvTs,
            maxRawKeystrokeTimestamp: maxKsTs
        )
    }

    /// Encodes an immutable telemetry snapshot as compact JSON, writes it atomically to `url`
    /// with a fresh `journalGeneration`, and removes any stale `.journal` sidecar.
    public static func save(_ data: CursorTelemetryData, to url: URL) throws {
        let stamped = CursorTelemetryData(
            recordingAreaWidth: data.recordingAreaWidth,
            recordingAreaHeight: data.recordingAreaHeight,
            events: data.events,
            keystrokes: data.keystrokes,
            journalGeneration: nextJournalGeneration(after: data.journalGeneration)
        )
        try saveWithExactGeneration(stamped, to: url)
    }

    private static func saveWithExactGeneration(_ data: CursorTelemetryData, to url: URL) throws {
        let directory = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let jsonData = try CursorTelemetryCodec.encode(data)
        try jsonData.write(to: url, options: .atomic)
        removeOrTruncateJournal(at: journalURL(for: url))
    }

    private static func removeOrTruncateJournal(at jURL: URL) {
        let exists = jURL.withUnsafeFileSystemRepresentation { path -> Bool in
            guard let path else { return false }
            return Darwin.access(path, F_OK) == 0
        }
        guard exists else { return }
        do {
            try FileManager.default.removeItem(at: jURL)
        } catch {
            // If unlinking fails, truncate the obsolete journal to 0 bytes so stale records
            // do not linger alongside subsequent generation deltas.
            _ = jURL.withUnsafeFileSystemRepresentation { path in
                guard let path else { return Int32(-1) }
                return Darwin.truncate(path, 0)
            }
        }
    }

    /// Compacts a base `.cursor.json` file together with any surviving `.journal` sidecar
    /// into a single canonical `.cursor.json` file and removes the `.journal` sidecar.
    public static func compactJournal(at url: URL) throws {
        let merged = try load(from: url)
        try save(merged, to: url)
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

    /// Reads and decodes `CursorTelemetryData` from a JSON file, transparently replaying
    /// any surviving incremental `.journal` sidecar after a crash.
    public static func load(from url: URL) throws -> CursorTelemetryData {
        let jsonData = try Data(contentsOf: url)
        let base = try CursorTelemetryCodec.decode(from: jsonData)
        let jURL = journalURL(for: url)
        if Darwin.access(jURL.path, F_OK) == 0,
           let journalData = try? Data(contentsOf: jURL) {
            return CursorTelemetryCodec.replayJournal(journalData, onto: base)
        }
        return base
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

        let outcome: (recorded: Bool, shouldDeactivateFallback: Bool) = stateLock.withLock {
            guard !isStopped else { return (false, false) }

            var shouldDeactivateFallback = false
            let mirrorSource: EventSource
            switch source {
            case .eventTap:
                mirrorSource = .tap
                receivedEventCount &+= 1
                if !isTapActive {
                    isTapActive = true
                    tapActiveFlag.store(true, ordering: .releasing)
                    shouldDeactivateFallback = globalNSMonitor != nil || localNSMonitor != nil || nsMonitorsInstallPending
                }
            case .nsEventFallback:
                mirrorSource = .ns
                guard !isTapActive else { return (false, false) }
            }

            if let pause = pauses.last, pause.end == nil, uptime >= pause.start {
                return (false, shouldDeactivateFallback)
            }
            guard !_isPaused else { return (false, shouldDeactivateFallback) }
            guard isInside else { return (false, shouldDeactivateFallback) }

            let relativeTimestamp = max(0, uptime - origin - accumulatedPauseDuration)
            if throttleMove,
               moveThrottleInterval > 0,
               let lastMove = lastMoveTimestamp,
               relativeTimestamp >= lastMove,
               (relativeTimestamp - lastMove) < moveThrottleInterval {
                return (false, shouldDeactivateFallback)
            }

            let normalized = normalize(globalPoint: globalPoint)
            let shape = type != .keyDown && currentShape != lastRecordedShape ? currentShape : nil
            let candidate = CursorEvent(timestamp: uptime, x: normalized.x, y: normalized.y, type: type, shape: shape)
            let isDuplicate = isMirrored(candidate, from: mirrorSource)
            if mirrorSource == .tap { lastTapEvents[type] = candidate }
            if isDuplicate { return (false, shouldDeactivateFallback) }
            if mirrorSource == .ns { lastNSEvents[type] = candidate }

            if throttleMove {
                lastMoveTimestamp = relativeTimestamp
            }

            events.append(candidate)
            if let shape { lastRecordedShape = shape }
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
