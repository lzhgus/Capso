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
    private let lock = NSLock()
    private let reportsOnly: Bool
    private var reportOrigin: TimeInterval?
    /// Host seconds for monitored input, video seconds for reports.
    private var events: [CursorEvent] = []
    /// Stamped like `events`. Empty unless the user shows keystrokes.
    private var keystrokes: [KeystrokeEvent] = []

    /// The channel an event came in on. Both normally report the same physical input.
    enum EventSource {
        case tap
        case ns
    }

    /// How far apart in time, and in normalized distance, the two reports of one click can be.
    private static let mirrorWindow: TimeInterval = 0.05
    private static let mirrorDistance = 0.005
    /// NSEvent moves are left out while the tap has reported anything this recently.
    private static let tapActiveWindow: TimeInterval = 0.25
    private var lastTapEvents: [CursorEventType: CursorEvent] = [:]
    private var lastNSEvents: [CursorEventType: CursorEvent] = [:]
    /// The shape last seen on the main thread; the tap's thread can't ask AppKit for it.
    private var currentShape = CursorShape.arrow
    private var lastRecordedShape: CursorShape?
    private var pauses: [(start: TimeInterval, end: TimeInterval?)] = []
    /// Host time the recording starts at; `exportData()` makes timestamps relative to it.
    private var origin: TimeInterval = 0

    static let incrementalSaveInterval: TimeInterval = 5
    private let saveQueue = DispatchQueue(label: "com.capso.cursortelemetry.save", qos: .utility)
    private var saveTimer: DispatchSourceTimer?
    /// Counts keystrokes too. -1 forces the next save, even with no events.
    private var lastSavedEventCount = -1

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
    private var watchdogTimer: DispatchSourceTimer?
    private var receivedEventCount: Int = 0

    // NSEvent monitors — captured separately from the CGEventTap so we still
    // get telemetry when the HID tap is disabled (e.g. by Secure Input mode
    // which macOS enables when a Terminal password prompt is focused).
    private var globalNSMonitor: Any?
    private var localNSMonitor: Any?
    private var nsEventCount: Int = 0

    // MARK: - Debug log file

    static let debugLogURL: URL = URL(fileURLWithPath: "/tmp/capso-telemetry.log")

    static func debugLog(_ message: @autoclosure () -> String) {
        #if DEBUG
        let ts = Date().ISO8601Format()
        let line = "[\(ts)] \(message())\n"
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
    /// Stored here so both `stop()` and `deinit` can release it exactly once.
    private var selfRetainPointer: UnsafeMutableRawPointer?

    // MARK: - Init

    /// Creates a new telemetry recorder for the given recording area.
    /// - Parameter recordingRect: The region being recorded, in global display coordinates
    ///   (flipped or un-flipped — must match the coordinate system of the CGEvent location
    ///   values that will be reported by the event tap on the target display).
    /// - Parameter reportsOnly: Accept only explicit reports, without sampling any local input.
    public init(recordingRect: CGRect, reportsOnly: Bool = false) {
        self.reportsOnly = reportsOnly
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

    /// Coordinates are fractions of the recorded window, measured from its top left.
    /// Store the pair together in video time so reports before the first frame survive at zero.
    @discardableResult
    public func report(x: Double, y: Double, type: CursorEventType,
                       at hostTime: TimeInterval = ProcessInfo.processInfo.systemUptime) -> TimeInterval? {
        guard (0...1).contains(x), (0...1).contains(y), hostTime.isFinite,
              type == .leftClick || type == .rightClick || type == .keyDown else { return nil }
        return lock.withLock {
            guard reportsOnly, isStarted, !isStopping else { return nil }
            let time = max(0, hostTime - (reportOrigin ?? hostTime))
            events.append(CursorEvent(timestamp: time, x: x, y: y, type: .move))
            events.append(CursorEvent(timestamp: time, x: x, y: y, type: type))
            return time
        }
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
        lock.withLock {
            guard !reportsOnly else { return }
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

    /// Whether the other channel already reported `event`. The channels run on different
    /// threads, so either can be first. Call with `lock` held.
    private func isMirrored(_ event: CursorEvent, from source: EventSource) -> Bool {
        if event.type == .move {
            return source == .ns && lastTapEvents.values.contains {
                abs(event.timestamp - $0.timestamp) <= Self.tapActiveWindow
            }
        }
        let others = source == .ns ? lastTapEvents : lastNSEvents
        guard let other = others[event.type] else { return false }
        return abs(event.timestamp - other.timestamp) <= Self.mirrorWindow
            && hypot(event.x - other.x, event.y - other.y) <= Self.mirrorDistance
    }

    // MARK: - Keystrokes

    /// Records a key press happening now. Ignored unless telemetry is running and not paused.
    public func recordKeystroke(label: String, isCommand: Bool) {
        guard lock.withLock({ isStarted && !isStopping && !reportsOnly }) else { return }
        addKeystroke(timestamp: ProcessInfo.processInfo.systemUptime, label: label, isCommand: isCommand)
    }

    /// `timestamp` is a host time in seconds. Keys pressed during a pause are dropped.
    func addKeystroke(timestamp: TimeInterval, label: String, isCommand: Bool) {
        guard !label.isEmpty else { return }
        lock.withLock {
            if let pause = pauses.last, pause.end == nil, timestamp >= pause.start { return }
            keystrokes.append(KeystrokeEvent(timestamp: timestamp, label: label, isCommand: isCommand))
        }
    }

    // MARK: - Cursor shape

    private func startShapeSampling() {
        sampleShape()
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(
            deadline: .now(), repeating: Self.shapeSampleInterval, leeway: .milliseconds(10)
        )
        timer.setEventHandler { [weak self] in self?.sampleShape() }
        timer.resume()
        shapeTimer = timer
    }

    private func sampleShape() {
        guard Thread.isMainThread, !lock.withLock({ isStopping }) else { return }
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
        let isRecorded = lock.withLock {
            currentShape = shape
            return shape == lastRecordedShape
        }
        guard !isRecorded, let globalPoint, isInsideRecordingRect(globalPoint) else { return }
        addEvent(timestamp: hostTime, globalPoint: globalPoint, type: .move)
    }

    var isSamplingShape: Bool { shapeTimer != nil }

    // MARK: - Recording clock

    /// Moves the zero point to the first video frame. Earlier reports stay at zero.
    /// Earlier monitored events are left out of the export,
    /// except that a recording with a start sample opens at the last position known by then.
    public func alignOrigin(toHostTime hostTime: TimeInterval) {
        lock.withLock {
            if reportsOnly {
                reportOrigin = hostTime
                return
            }
            origin = hostTime
            lastSavedEventCount = -1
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
        lock.withLock { hasStartSample = true }
    }

    /// Stops collecting events until `resume(at:)`. Does nothing while already paused.
    public func pause(at hostTime: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        lock.withLock {
            if let last = pauses.last, last.end == nil { return }
            pauses.append((hostTime, nil))
        }
    }

    public func resume(at hostTime: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        lock.withLock {
            guard let last = pauses.last, last.end == nil else { return }
            pauses[pauses.count - 1].end = max(last.start, hostTime)
        }
    }

    // MARK: - CGEvent tap lifecycle

    /// Starts capturing cursor events via NSEvent monitors and, when it can be created,
    /// a CGEvent tap on a background thread.
    ///
    /// Captures: `.mouseMoved`, `.leftMouseDragged`, `.rightMouseDragged`,
    /// `.scrollWheel`, `.leftMouseDown`, `.rightMouseDown`.
    /// The tap runs in listen-only mode (`.listenOnly`) at `.cghidEventTap`.
    ///
    /// A `DispatchSemaphore` ensures the background run-loop is up and `runLoop`
    /// is stored before this method returns, eliminating the race window between
    /// `start()` and `stop()`.
    ///
    /// - Parameter incrementalSaveURL: Where to save the events every few seconds,
    ///   so that a crash loses no more than the last of them.
    public func start(incrementalSaveURL: URL? = nil) {
        guard !isStarted else { return }
        lock.withLock {
            isStarted = true
            isStopping = false
            hasStartSample = false
            reportOrigin = nil
        }
        if reportsOnly {
            if let incrementalSaveURL { startIncrementalSave(to: incrementalSaveURL) }
            return
        }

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
        receivedEventCount = 0
        if let incrementalSaveURL {
            startIncrementalSave(to: incrementalSaveURL)
        }

        // NSEvent uses a different delivery mechanism than CGEventTap: it needs no
        // Input Monitoring and is NOT killed by Secure Input or tap-timeout. Installed
        // first so telemetry flows even when the tap can't be created or dies.
        installNSEventMonitors()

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

        // Retain self so the C callback can reach it. Store the opaque pointer
        // so we can release it exactly once from stop() or deinit.
        let userInfo = Unmanaged.passRetained(self).toOpaque()
        selfRetainPointer = userInfo

        guard let tap = makeEventTap(mask, userInfo) else {
            // Release the retained self to avoid a leak; the NSEvent monitors carry on alone.
            Unmanaged<CursorTelemetry>.fromOpaque(userInfo).release()
            selfRetainPointer = nil
            Self.debugLog("tapCreate failed; using NSEvent monitors only")
            return
        }

        lock.withLock { eventTap = tap }

        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        self.runLoopSource = source

        // Semaphore ensures the background thread has stored `runLoop` in the
        // lock-protected property before `start()` returns, so `stop()` cannot
        // observe a nil runLoop after `start()` has been called.
        let readySemaphore = DispatchSemaphore(value: 0)

        let bgThread = Thread { [weak self] in
            guard let source, let self else { return }
            let rl = CFRunLoopGetCurrent()
            self.lock.withLock { self.runLoop = rl }
            CFRunLoopAddSource(rl, source, .commonModes)
            CGEvent.tapEnable(tap: tap, enable: true)
            readySemaphore.signal()
            CFRunLoopRun()
        }
        bgThread.name = "com.capso.cursortelemetry"
        bgThread.qualityOfService = .userInteractive
        bgThread.start()
        tapThread = bgThread

        // Block until the run loop is running and `runLoop` is set.
        readySemaphore.wait()

        Self.debugLog("tap created and enabled; bg thread running")

        // Watchdog: periodically report the event count and check that the
        // tap is still enabled; re-enable if macOS silently disabled it.
        let timer = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
        timer.schedule(deadline: .now() + 1.0, repeating: 1.0)
        var lastTapCount = 0
        var lastNSCount = 0
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            let tapCount = self.receivedEventCount
            let nsCount = self.nsEventCount
            let tapDelta = tapCount - lastTapCount
            let nsDelta = nsCount - lastNSCount
            lastTapCount = tapCount
            lastNSCount = nsCount
            let tapAlive: String
            if let t = self.eventTap {
                let enabled = CGEvent.tapIsEnabled(tap: t)
                tapAlive = enabled ? "enabled" : "DISABLED"
                if !enabled {
                    CursorTelemetry.debugLog("WATCHDOG: tap disabled; re-enabling")
                    self.reenableTap()
                }
            } else {
                tapAlive = "tap=nil"
            }
            CursorTelemetry.debugLog(
                "heartbeat: tap=(total=\(tapCount) delta=\(tapDelta) \(tapAlive)) ns=(total=\(nsCount) delta=\(nsDelta))"
            )
        }
        timer.resume()
        watchdogTimer = timer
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

                // If the system disabled the tap (callback took too long, or
                // a user-input issue), re-enable it so subsequent events flow.
                // Without this, a single timeout kills all capture for the
                // rest of the recording.
                if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
                    let reenabled = telemetry.reenableTap()
                    CursorTelemetry.debugLog("CALLBACK: tap disabled (type=\(type.rawValue)); re-enabled=\(reenabled)")
                    return Unmanaged.passUnretained(event)
                }

                telemetry.handleCGEvent(type: type, event: event)
                telemetry.receivedEventCount &+= 1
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
        lock.withLock {
            guard !isStopping else { return false }
            if let eventTap { CGEvent.tapEnable(tap: eventTap, enable: true) }
            return true
        }
    }

    var isMonitoringNSEvents: Bool { globalNSMonitor != nil || localNSMonitor != nil }

    private func installNSEventMonitors() {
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

        globalNSMonitor = NSEvent.addGlobalMonitorForEvents(matching: mask, handler: handler)
        // Local monitor so we also see events when Capso is frontmost.
        localNSMonitor = NSEvent.addLocalMonitorForEvents(matching: mask) { ns in
            handler(ns)
            return ns
        }
        Self.debugLog("NSEvent global+local monitors installed")
    }

    private func handleNSEvent(_ ns: NSEvent) {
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

        sampleShape()
        addEvent(timestamp: ProcessInfo.processInfo.systemUptime, globalPoint: cgPoint, type: eventType, source: .ns)
        nsEventCount &+= 1
    }

    /// Stops the event tap and releases the retained self reference taken in `start()`.
    public func stop() {
        lock.withLock {
            isStopping = true
            isStarted = false
        }
        Self.debugLog("stop() called; tap_total=\(receivedEventCount) ns_total=\(nsEventCount)")
        watchdogTimer?.cancel()
        watchdogTimer = nil
        shapeTimer?.cancel()
        shapeTimer = nil
        saveTimer?.cancel()
        saveTimer = nil
        // Waits for a save in progress, so the file can be removed once this returns.
        saveQueue.sync {}

        if let g = globalNSMonitor { NSEvent.removeMonitor(g) }
        if let l = localNSMonitor { NSEvent.removeMonitor(l) }
        globalNSMonitor = nil
        localNSMonitor = nil

        if let tap = eventTap {
            CGEvent.tapEnable(tap: tap, enable: false)
        }
        // Access runLoop under the lock to avoid a data race with the background thread.
        let rl = lock.withLock { runLoop }
        if let rl { CFRunLoopStop(rl) }

        // Release the retain taken in start() — guarded to only happen once.
        if let ptr = selfRetainPointer {
            Unmanaged<CursorTelemetry>.fromOpaque(ptr).release()
            selfRetainPointer = nil
        }

        runLoopSource = nil
        lock.withLock {
            eventTap = nil
            runLoop = nil
        }
        tapThread = nil
    }

    // MARK: - Incremental save

    func startIncrementalSave(to url: URL, interval: TimeInterval = incrementalSaveInterval) {
        let timer = DispatchSource.makeTimerSource(queue: saveQueue)
        timer.schedule(deadline: .now(), repeating: interval)
        timer.setEventHandler { [weak self] in self?.saveIfChanged(to: url) }
        timer.resume()
        saveTimer = timer
    }

    /// Returns whether there was anything new to save.
    // ponytail: rewrites the whole file each time; append-only JSON Lines if hours-long recordings make this slow.
    @discardableResult
    func saveIfChanged(to url: URL) -> Bool {
        // Marked as saved up front, so an origin change during the write still triggers another save.
        let changed = lock.withLock {
            let count = events.count + keystrokes.count
            defer { lastSavedEventCount = count }
            return count != lastSavedEventCount
        }
        guard changed else { return false }
        do {
            try JSONEncoder().encode(exportData()).write(to: url, options: .atomic)
            return true
        } catch {
            lock.withLock { lastSavedEventCount = -1 }
            return false
        }
    }

    // MARK: - Export & persistence

    /// Returns a snapshot of all events collected so far, thread-safely, with
    /// timestamps relative to the start of the video and paused time removed.
    public func exportData() -> CursorTelemetryData {
        let (events, keystrokes, pauses, origin) = lock.withLock {
            (self.events, self.keystrokes, self.pauses, self.origin)
        }

        func videoTime(_ hostTime: TimeInterval) -> TimeInterval? {
            guard hostTime >= origin else { return nil }
            var paused: TimeInterval = 0
            for pause in pauses where pause.start <= hostTime {
                guard let end = pause.end, end <= hostTime else { return nil }
                paused += max(0, end - max(pause.start, origin))
            }
            return hostTime - origin - paused
        }

        let videoKeystrokes = keystrokes.compactMap { key in
            videoTime(key.timestamp).map { KeystrokeEvent(timestamp: $0, label: key.label, isCommand: key.isCommand) }
        }

        // Shapes are only recorded when they change, so one on an event left out here moves to the next.
        var skippedShape: CursorShape?
        var previousReport: TimeInterval?
        return CursorTelemetryData(
            recordingAreaWidth: Double(recordingRect.width),
            recordingAreaHeight: Double(recordingRect.height),
            events: events.compactMap { event in
                let shape = event.shape ?? skippedShape
                guard let time = videoTime(event.timestamp) else {
                    skippedShape = shape
                    return nil
                }
                skippedShape = nil
                var sample = CursorEvent(timestamp: time, x: event.x, y: event.y, type: event.type, shape: shape)
                if reportsOnly, event.type == .move {
                    // Keep the previous target still for at least half of a short gap.
                    let gap = max(0, time - (previousReport ?? time))
                    sample.reportedMoveStart = time - min(CursorEvent.reportedMoveDuration, gap / 2)
                    previousReport = time
                }
                return sample
            },
            keystrokes: videoKeystrokes.isEmpty ? nil : videoKeystrokes
        )
    }

    /// Encodes the telemetry data as JSON and writes it to the given URL.
    public func save(to url: URL) throws {
        let data = exportData()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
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
        let location = event.location
        let point = CGPoint(x: location.x, y: location.y)

        // Cursor outside the captured region — skip, same rationale as
        // handleNSEvent (avoid edge-clamped positions in telemetry).
        guard isInsideRecordingRect(point) else { return }

        let timestamp = ProcessInfo.processInfo.systemUptime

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

        addEvent(timestamp: timestamp, globalPoint: point, type: eventType, source: .tap)
    }

    // MARK: - Deinit

    deinit {
        shapeTimer?.cancel()
        if let tap = eventTap {
            CGEvent.tapEnable(tap: tap, enable: false)
        }
        // Use the lock-protected accessor to avoid reading runLoop on an arbitrary thread.
        let rl = lock.withLock { runLoop }
        if let rl { CFRunLoopStop(rl) }

        // Release the retain taken in start() if stop() was never called.
        if let ptr = selfRetainPointer {
            Unmanaged<CursorTelemetry>.fromOpaque(ptr).release()
            selfRetainPointer = nil
        }
    }
}
