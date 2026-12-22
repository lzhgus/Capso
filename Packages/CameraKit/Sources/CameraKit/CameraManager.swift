// Packages/CameraKit/Sources/CameraKit/CameraManager.swift
import Foundation
import AVFoundation
import CoreAudio
import Observation
import os

public enum CameraClipShape: String, CaseIterable, Sendable {
    case circle
    case roundedRect
}

public enum CameraPosition: String, CaseIterable, Sendable {
    case bottomLeft
    case bottomRight
    case topLeft
    case topRight
}

public enum CameraError: Error, LocalizedError {
    case permissionDenied

    public var errorDescription: String? {
        switch self {
        case .permissionDenied:
            return "Camera access is required. Grant permission in System Settings → Privacy & Security → Camera."
        }
    }
}

public struct CameraDevice: Identifiable, Sendable, Equatable {
    public let id: String
    public let name: String
    public let isBuiltIn: Bool

    public init(id: String, name: String, isBuiltIn: Bool) {
        self.id = id
        self.name = name
        self.isBuiltIn = isBuiltIn
    }

    public init(from device: AVCaptureDevice) {
        self.id = device.uniqueID
        self.name = device.localizedName
        self.isBuiltIn = device.deviceType == .builtInWideAngleCamera
    }
}

/// Immutable, `Sendable` metadata snapshot for a discovered audio or video capture device.
public struct CaptureDeviceDescriptor: Identifiable, Sendable, Equatable {
    public let id: String
    public let name: String
    public let isBuiltIn: Bool
    public let isContinuityCamera: Bool

    public init(
        id: String,
        name: String,
        isBuiltIn: Bool,
        isContinuityCamera: Bool = false
    ) {
        self.id = id
        self.name = name
        self.isBuiltIn = isBuiltIn
        self.isContinuityCamera = isContinuityCamera
    }

    public init(from device: AVCaptureDevice) {
        self.id = device.uniqueID
        self.name = device.localizedName
        self.isBuiltIn = device.deviceType == .builtInWideAngleCamera
        self.isContinuityCamera = device.deviceType == .continuityCamera
    }

    public var asCameraDevice: CameraDevice {
        CameraDevice(id: id, name: name, isBuiltIn: isBuiltIn)
    }
}

/// Immutable snapshot of currently discovered microphones and cameras.
/// Preserves the product distinction between standard cameras (`[.builtInWideAngleCamera, .external]`)
/// and Continuity Camera devices (`[.builtInWideAngleCamera, .external, .continuityCamera]`).
public struct CaptureDeviceSnapshot: Sendable, Equatable {
    public let microphones: [CaptureDeviceDescriptor]
    public let defaultMicrophoneID: String?
    /// Standard camera list (`builtInWideAngleCamera`, `external`) matching PiP/toolbar menus.
    public let cameras: [CaptureDeviceDescriptor]
    /// Full camera list including Continuity Camera devices.
    public let camerasIncludingContinuity: [CaptureDeviceDescriptor]

    public init(
        microphones: [CaptureDeviceDescriptor],
        defaultMicrophoneID: String?,
        cameras: [CaptureDeviceDescriptor],
        camerasIncludingContinuity: [CaptureDeviceDescriptor]
    ) {
        self.microphones = microphones
        self.defaultMicrophoneID = defaultMicrophoneID
        self.cameras = cameras
        self.camerasIncludingContinuity = camerasIncludingContinuity
    }
}

/// Shared, thread-safe capture device catalog that reuses `AVCaptureDevice.DiscoverySession`
/// instances and caches immutable device lists until invalidated by connect/disconnect or
/// default-input change events, while always resolving the live system default microphone ID.
public final class CaptureDeviceCatalog: @unchecked Sendable {
    public static let shared = CaptureDeviceCatalog()

    private struct CacheState: Sendable {
        var snapshot: CaptureDeviceSnapshot?
        /// Monotonically incremented on every `invalidate()`.
        var generation: UInt64 = 0
        /// Generation at which `snapshot` was queried. Valid iff `snapshot != nil && snapshotGeneration == generation`.
        var snapshotGeneration: UInt64?
        /// Cached system default microphone unique ID updated off `@MainActor` via
        /// `queryLiveDevicesOnQueue()` and the CoreAudio `kAudioHardwarePropertyDefaultInputDevice` listener.
        var cachedDefaultMicrophoneID: String?
        var hasCachedDefaultMicrophoneID = false
        /// Coalesces background `prewarm()` / hotplug dispatches onto `discoveryQueue`.
        var backgroundRefreshScheduled = false
    }

    private let discoveryQueue = DispatchQueue(label: "com.capso.camera.device-catalog", qos: .userInitiated)
    private let cacheLock = OSAllocatedUnfairLock(initialState: CacheState())
    private let notificationCenter: NotificationCenter
    private let provider: @Sendable () -> CaptureDeviceSnapshot
    private let defaultMicrophoneIDProvider: (@Sendable () -> String?)?

    // Lazily created & reused on `discoveryQueue` when using the live AVFoundation provider.
    private nonisolated(unsafe) var micDiscoverySession: AVCaptureDevice.DiscoverySession?
    private nonisolated(unsafe) var continuityCameraDiscoverySession: AVCaptureDevice.DiscoverySession?
    private nonisolated(unsafe) var notificationTokens: [NSObjectProtocol] = []
    private nonisolated(unsafe) var defaultInputPropertyListener: AudioObjectPropertyListenerBlock?

    public convenience init() {
        self.init(notificationCenter: .default, defaultMicrophoneIDProvider: nil, provider: nil)
    }

    internal init(
        notificationCenter: NotificationCenter = .default,
        defaultMicrophoneIDProvider: (@Sendable () -> String?)? = nil,
        provider: (@Sendable () -> CaptureDeviceSnapshot)?
    ) {
        self.notificationCenter = notificationCenter
        let liveDiscovery = (provider == nil)
        self.useLiveDiscovery = liveDiscovery
        if let provider {
            self.provider = provider
            self.defaultMicrophoneIDProvider = defaultMicrophoneIDProvider
        } else {
            self.provider = {
                CaptureDeviceSnapshot(
                    microphones: [],
                    defaultMicrophoneID: nil,
                    cameras: [],
                    camerasIncludingContinuity: []
                )
            }
            // Live discovery tracks `defaultMicrophoneID` asynchronously via CoreAudio's
            // `kAudioHardwarePropertyDefaultInputDevice` listener and `queryLiveDevicesOnQueue()`
            // so `@MainActor` callers never block on `AVCaptureDevice.default(for: .audio)`.
            self.defaultMicrophoneIDProvider = defaultMicrophoneIDProvider
        }
        installObservers(on: notificationCenter)
        if liveDiscovery {
            installDefaultInputAudioListener()
        }
    }

    private let useLiveDiscovery: Bool

    deinit {
        for token in notificationTokens {
            notificationCenter.removeObserver(token)
        }
        if let listener = defaultInputPropertyListener {
            var address = Self.defaultInputDeviceAddress
            AudioObjectRemovePropertyListenerBlock(
                AudioObjectID(kAudioObjectSystemObject),
                &address,
                discoveryQueue,
                listener
            )
            defaultInputPropertyListener = nil
        }
    }

    /// Asynchronously returns the device snapshot, executing any needed `AVCaptureDevice.DiscoverySession`
    /// queries (including Continuity Camera) on `discoveryQueue` without blocking the caller or `@MainActor`.
    public func snapshotAsync(forceRefresh: Bool = false) async -> CaptureDeviceSnapshot {
        if !forceRefresh, let cached = validCachedSnapshot() {
            return applyDefaultMicrophone(to: cached)
        }
        let base = await withCheckedContinuation { continuation in
            discoveryQueue.async { [self] in
                let result = self.fetchDeviceListOnQueue(forceRefresh: forceRefresh)
                continuation.resume(returning: result)
            }
        }
        return applyDefaultMicrophone(to: base)
    }

    /// Immediately returns the most recently cached snapshot (even if an invalidation refresh is
    /// still in flight) without blocking on `discoveryQueue` or calling AVFoundation on the caller's thread.
    public func cachedSnapshot() -> CaptureDeviceSnapshot? {
        let cached: CaptureDeviceSnapshot? = cacheLock.withLock { state in
            guard let snapshot = state.snapshot else { return nil }
            if state.hasCachedDefaultMicrophoneID,
               snapshot.defaultMicrophoneID != state.cachedDefaultMicrophoneID {
                return CaptureDeviceSnapshot(
                    microphones: snapshot.microphones,
                    defaultMicrophoneID: state.cachedDefaultMicrophoneID,
                    cameras: snapshot.cameras,
                    camerasIncludingContinuity: snapshot.camerasIncludingContinuity
                )
            }
            return snapshot
        }
        guard let cached else { return nil }
        return applyDefaultMicrophone(to: cached)
    }

    /// Schedules an asynchronous, coalesced refresh on `discoveryQueue` if the cache is empty or dirty.
    /// Safe to call from `@MainActor` at app startup or menu open without blocking.
    public func prewarm() {
        let shouldSchedule = cacheLock.withLock { state -> Bool in
            let isFresh = state.snapshot != nil && state.snapshotGeneration == state.generation
            guard !isFresh, !state.backgroundRefreshScheduled else { return false }
            state.backgroundRefreshScheduled = true
            return true
        }
        guard shouldSchedule else { return }
        discoveryQueue.async { [self] in
            self.cacheLock.withLock { $0.backgroundRefreshScheduled = false }
            _ = self.fetchDeviceListOnQueue(forceRefresh: false)
        }
    }

    /// Returns the current system default microphone unique ID without blocking `@MainActor`.
    public func defaultMicrophoneID() -> String? {
        if let defaultMicrophoneIDProvider {
            return defaultMicrophoneIDProvider()
        }
        if useLiveDiscovery {
            let cached: (hasValue: Bool, value: String?) = cacheLock.withLock { state in
                (state.hasCachedDefaultMicrophoneID, state.cachedDefaultMicrophoneID)
            }
            if cached.hasValue {
                return cached.value
            }
            if Thread.isMainThread {
                prewarm()
                return nil
            }
            return discoveryQueue.sync {
                let liveDefaultMic = AVCaptureDevice.default(for: .audio)?.uniqueID
                cacheLock.withLock { state in
                    state.cachedDefaultMicrophoneID = liveDefaultMic
                    state.hasCachedDefaultMicrophoneID = true
                }
                return liveDefaultMic
            }
        }
        return cachedDeviceListSnapshot(forceRefresh: false).defaultMicrophoneID
    }

    /// Asynchronously resolves `AVCaptureDevice.default(for: .video)?.uniqueID` off `@MainActor`.
    public func defaultCameraIDAsync() async -> String? {
        guard useLiveDiscovery else {
            return (await snapshotAsync()).cameras.first?.id
        }
        return await withCheckedContinuation { continuation in
            discoveryQueue.async {
                continuation.resume(returning: AVCaptureDevice.default(for: .video)?.uniqueID)
            }
        }
    }

    public func cameras(includeContinuity: Bool = false, forceRefresh: Bool = false) -> [CaptureDeviceDescriptor] {
        let current = cachedDeviceListSnapshot(forceRefresh: forceRefresh)
        return includeContinuity ? current.camerasIncludingContinuity : current.cameras
    }

    public func camerasAsync(includeContinuity: Bool = false, forceRefresh: Bool = false) async -> [CaptureDeviceDescriptor] {
        let current = await snapshotAsync(forceRefresh: forceRefresh)
        return includeContinuity ? current.camerasIncludingContinuity : current.cameras
    }

    /// Marks the cached snapshot dirty by advancing the monotonic generation so any
    /// in-flight concurrent query cannot mark the cache clean with stale results.
    public func invalidate() {
        cacheLock.withLock { state in
            state.generation &+= 1
        }
    }

    private func validCachedSnapshot() -> CaptureDeviceSnapshot? {
        cacheLock.withLock { state in
            guard let snapshot = state.snapshot, state.snapshotGeneration == state.generation else {
                return nil
            }
            return snapshot
        }
    }

    private func applyDefaultMicrophone(to base: CaptureDeviceSnapshot) -> CaptureDeviceSnapshot {
        let resolvedDefaultMic: String?
        if let defaultMicrophoneIDProvider {
            resolvedDefaultMic = defaultMicrophoneIDProvider()
        } else if useLiveDiscovery {
            let cached: (hasValue: Bool, value: String?) = cacheLock.withLock { state in
                (state.hasCachedDefaultMicrophoneID, state.cachedDefaultMicrophoneID)
            }
            guard cached.hasValue else { return base }
            resolvedDefaultMic = cached.value
        } else {
            return base
        }
        guard resolvedDefaultMic != base.defaultMicrophoneID else {
            return base
        }
        return CaptureDeviceSnapshot(
            microphones: base.microphones,
            defaultMicrophoneID: resolvedDefaultMic,
            cameras: base.cameras,
            camerasIncludingContinuity: base.camerasIncludingContinuity
        )
    }

    private func cachedDeviceListSnapshot(forceRefresh: Bool) -> CaptureDeviceSnapshot {
        if !forceRefresh, let cached = validCachedSnapshot() {
            return cached
        }

        return discoveryQueue.sync {
            fetchDeviceListOnQueue(forceRefresh: forceRefresh)
        }
    }

    private func fetchDeviceListOnQueue(forceRefresh: Bool) -> CaptureDeviceSnapshot {
        let check: (cached: CaptureDeviceSnapshot?, generation: UInt64) = cacheLock.withLock { state in
            if !forceRefresh,
               let snapshot = state.snapshot,
               state.snapshotGeneration == state.generation {
                return (snapshot, state.generation)
            }
            return (nil, state.generation)
        }
        if let cached = check.cached {
            return cached
        }

        let queryGeneration = check.generation
        let fresh = useLiveDiscovery ? queryLiveDevicesOnQueue() : provider()
        cacheLock.withLock { state in
            if useLiveDiscovery {
                state.cachedDefaultMicrophoneID = fresh.defaultMicrophoneID
                state.hasCachedDefaultMicrophoneID = true
            }
            // Only mark the cache clean if no `invalidate()` occurred while querying.
            if state.generation == queryGeneration {
                state.snapshot = fresh
                state.snapshotGeneration = queryGeneration
            }
        }
        return fresh
    }

    private static var defaultInputDeviceAddress: AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
    }

    private func installDefaultInputAudioListener() {
        var address = Self.defaultInputDeviceAddress
        let listener: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            self?.handleDefaultInputDeviceChangedOnQueue()
        }
        let status = AudioObjectAddPropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            discoveryQueue,
            listener
        )
        if status == noErr {
            defaultInputPropertyListener = listener
        }
    }

    private func handleDefaultInputDeviceChangedOnQueue() {
        let liveDefaultMic = AVCaptureDevice.default(for: .audio)?.uniqueID
        cacheLock.withLock { state in
            state.cachedDefaultMicrophoneID = liveDefaultMic
            state.hasCachedDefaultMicrophoneID = true
            if let existing = state.snapshot, existing.defaultMicrophoneID != liveDefaultMic {
                state.snapshot = CaptureDeviceSnapshot(
                    microphones: existing.microphones,
                    defaultMicrophoneID: liveDefaultMic,
                    cameras: existing.cameras,
                    camerasIncludingContinuity: existing.camerasIncludingContinuity
                )
            }
        }
    }

    private func installObservers(on center: NotificationCenter) {
        let connected = center.addObserver(
            forName: AVCaptureDevice.wasConnectedNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            guard let self else { return }
            self.invalidate()
            if self.useLiveDiscovery {
                self.prewarm()
            }
        }
        let disconnected = center.addObserver(
            forName: AVCaptureDevice.wasDisconnectedNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            guard let self else { return }
            self.invalidate()
            if self.useLiveDiscovery {
                self.prewarm()
            }
        }
        notificationTokens = [connected, disconnected]
    }

    private func queryLiveDevicesOnQueue() -> CaptureDeviceSnapshot {
        if micDiscoverySession == nil {
            micDiscoverySession = AVCaptureDevice.DiscoverySession(
                deviceTypes: [.microphone, .external],
                mediaType: .audio,
                position: .unspecified
            )
        }
        if continuityCameraDiscoverySession == nil {
            continuityCameraDiscoverySession = AVCaptureDevice.DiscoverySession(
                deviceTypes: [.builtInWideAngleCamera, .external, .continuityCamera],
                mediaType: .video,
                position: .unspecified
            )
        }

        let mics = (micDiscoverySession?.devices ?? []).map(CaptureDeviceDescriptor.init(from:))
        let defaultMic = AVCaptureDevice.default(for: .audio)?.uniqueID
        // Single video DiscoverySession query: standard cameras are the non-Continuity subset.
        let allCameras = (continuityCameraDiscoverySession?.devices ?? []).map(CaptureDeviceDescriptor.init(from:))
        let standardCameras = allCameras.filter { !$0.isContinuityCamera }
        return CaptureDeviceSnapshot(
            microphones: mics,
            defaultMicrophoneID: defaultMic,
            cameras: standardCameras,
            camerasIncludingContinuity: allCameras
        )
    }
}

/// Desired lifecycle state for the camera capture session, paired with a
/// monotonically increasing generation so stale work on `sessionQueue`
/// never overrides a newer start/stop/switch intent.
enum CameraDesiredState: Equatable, Sendable {
    case stopped
    case running(deviceID: String)
}

/// Internal hardware abstraction so `CameraManager` lifecycle ordering and
/// race protection can be verified deterministically in unit tests without
/// physical camera hardware.
protocol CameraSessionControlling: AnyObject, Sendable {
    var captureSession: AVCaptureSession { get }
    var isRunningOnSessionQueue: Bool { get }
    func configure(deviceID: String) -> Bool
    func startRunning()
    func stopRunningAndTeardown()
    func setRecordingOutputEnabled(_ enabled: Bool)
}

extension CameraSessionControlling {
    func setRecordingOutputEnabled(_ enabled: Bool) {}
}

@MainActor
@Observable
public final class CameraManager {
    /// Logical capture state requested by callers (`true` as soon as `start()`
    /// schedules a valid device, `false` on `stop()` or startup failure).
    public private(set) var isRunning = false

    /// Hardware session state updated once `AVCaptureSession.startRunning()`
    /// completes on the background session queue.
    public private(set) var isSessionRunning = false

    public private(set) var availableDevices: [CameraDevice] = []

    public var selectedDeviceID: String?

    /// Read-only `AVCaptureSession` for zero-copy hardware preview via
    /// `AVCaptureVideoPreviewLayer(session:)`. All mutating configuration and
    /// `startRunning()`/`stopRunning()` calls run on a dedicated serial queue.
    @ObservationIgnored
    public var captureSession: AVCaptureSession {
        coordinator.captureSession
    }

    /// Shared with the capture queue. Holds a recorder while the camera is being recorded.
    @ObservationIgnored
    private nonisolated let trackRecorder: OSAllocatedUnfairLock<CameraTrackRecorder?>

    @ObservationIgnored
    private let coordinator: CameraSessionCoordinator

    @ObservationIgnored
    private var activeGeneration: UInt64 = 0
    @ObservationIgnored
    private var deviceRefreshGeneration: UInt64 = 0

    @ObservationIgnored
    private var deviceRefreshTask: Task<Void, Never>?

    public convenience init() {
        let trackRecorder = OSAllocatedUnfairLock<CameraTrackRecorder?>(initialState: nil)
        self.init(
            backend: AVCaptureSessionController(trackRecorder: trackRecorder),
            trackRecorder: trackRecorder
        )
    }

    init(
        backend: any CameraSessionControlling,
        sessionQueue: DispatchQueue = DispatchQueue(
            label: "com.capso.camera.session",
            qos: .userInitiated
        ),
        trackRecorder: OSAllocatedUnfairLock<CameraTrackRecorder?> = OSAllocatedUnfairLock(initialState: nil)
    ) {
        self.trackRecorder = trackRecorder
        self.coordinator = CameraSessionCoordinator(
            backend: backend,
            sessionQueue: sessionQueue
        )
    }

    deinit {
        coordinator.shutdown()
    }

    public func refreshDevices(force: Bool = false) {
        if let cached = CaptureDeviceCatalog.shared.cachedSnapshot() {
            applyDiscoveredCameras(cached.cameras)
            if !force {
                CaptureDeviceCatalog.shared.prewarm()
                return
            }
        }
        deviceRefreshGeneration &+= 1
        let generation = deviceRefreshGeneration
        deviceRefreshTask?.cancel()
        deviceRefreshTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let discovered = await CaptureDeviceCatalog.shared.camerasAsync(
                includeContinuity: false,
                forceRefresh: force
            )
            guard !Task.isCancelled, self.deviceRefreshGeneration == generation else { return }
            self.applyDiscoveredCameras(discovered)
        }
    }

    public func refreshDevicesAsync(force: Bool = false) async {
        deviceRefreshGeneration &+= 1
        let generation = deviceRefreshGeneration
        deviceRefreshTask?.cancel()
        deviceRefreshTask = nil
        let discovered = await CaptureDeviceCatalog.shared.camerasAsync(
            includeContinuity: false,
            forceRefresh: force
        )
        guard !Task.isCancelled, deviceRefreshGeneration == generation else { return }
        applyDiscoveredCameras(discovered)
    }

    private func applyDiscoveredCameras(_ discovered: [CaptureDeviceDescriptor]) {
        availableDevices = discovered.map(\.asCameraDevice)
        if selectedDeviceID == nil {
            selectedDeviceID = availableDevices.first?.id
        }
    }

    /// Request camera permission (if not yet determined) and start the
    /// capture session. Shows the system prompt on first use. Throws
    /// ``CameraError/permissionDenied`` if the user declines or has
    /// previously denied access.
    public func requestAccessAndStart() async throws {
        let status = AVCaptureDevice.authorizationStatus(for: .video)
        switch status {
        case .authorized:
            break
        case .notDetermined:
            let granted = await AVCaptureDevice.requestAccess(for: .video)
            guard granted else { throw CameraError.permissionDenied }
        default:
            throw CameraError.permissionDenied
        }
        try start()
    }

    /// Schedules capture session configuration and startup on the dedicated
    /// serial background queue without blocking the main thread.
    public func start() throws {
        guard let deviceID = selectedDeviceID else { return }
        let desired = CameraDesiredState.running(deviceID: deviceID)

        guard let generation = coordinator.commitIntent(desired) else { return }

        activeGeneration = generation
        isRunning = true
        isSessionRunning = false

        coordinator.enqueueReconcile(
            generation: generation,
            desired: desired
        ) { [weak self] completedGeneration, sessionRunning in
            Task { @MainActor [weak self] in
                guard let self, self.activeGeneration == completedGeneration else { return }
                self.isSessionRunning = sessionRunning
                if !sessionRunning {
                    self.isRunning = false
                }
            }
        }
    }

    nonisolated static func preferredPreset(
        isSupported: (AVCaptureSession.Preset) -> Bool
    ) -> AVCaptureSession.Preset {
        [.hd1280x720, .high].first(where: isSupported) ?? .medium
    }

    /// Immediately marks capture stopped and schedules hardware teardown on the
    /// dedicated serial background queue without blocking the main thread.
    public func stop() {
        isRunning = false
        isSessionRunning = false

        guard let generation = coordinator.commitIntent(.stopped) else { return }
        activeGeneration = generation
        coordinator.enqueueReconcile(
            generation: generation,
            desired: .stopped,
            onCompleted: nil
        )
    }

    /// Waits for all queued background session operations to finish. Used in tests.
    func waitForPendingOperations() async {
        await coordinator.waitUntilIdle()
        await Task.yield()
    }

    // MARK: - Recording

    /// Records the camera to its own movie. Frames are kept from `setRecordingOrigin(hostTime:)` on.
    public func startRecording(to url: URL) {
        discardRecording()
        trackRecorder.withLock { $0 = CameraTrackRecorder(url: url) }
        coordinator.setRecordingOutputEnabled(true)
    }

    /// Lines the camera movie up with the screen recording's first frame. Host time is in seconds.
    public nonisolated func setRecordingOrigin(hostTime: TimeInterval) {
        trackRecorder.withLock { $0 }?.setOrigin(hostTime: hostTime)
    }

    public nonisolated func pauseRecording(at hostTime: TimeInterval) {
        trackRecorder.withLock { $0 }?.pause(at: hostTime)
    }

    public nonisolated func resumeRecording(at hostTime: TimeInterval) {
        trackRecorder.withLock { $0 }?.resume(at: hostTime)
    }

    /// Returns the finished movie, or `nil` if the camera wasn't recorded or delivered no frames.
    public func stopRecording() async -> URL? {
        coordinator.setRecordingOutputEnabled(false)
        return await takeTrackRecorder()?.finish()
    }

    /// Stops recording the camera and deletes its movie.
    public func discardRecording() {
        coordinator.setRecordingOutputEnabled(false)
        takeTrackRecorder()?.discard()
    }

    private func takeTrackRecorder() -> CameraTrackRecorder? {
        trackRecorder.withLock { current in
            defer { current = nil }
            return current
        }
    }
}

private final class CameraSessionCoordinator: @unchecked Sendable {
    private struct IntentState: Sendable {
        var generation: UInt64 = 0
        var desired: CameraDesiredState = .stopped
    }

    private let backend: any CameraSessionControlling
    private let sessionQueue: DispatchQueue
    private let intentLock = OSAllocatedUnfairLock(initialState: IntentState())

    // Accessed exclusively on `sessionQueue`.
    private var activeDeviceID: String?

    var captureSession: AVCaptureSession {
        backend.captureSession
    }

    init(backend: any CameraSessionControlling, sessionQueue: DispatchQueue) {
        self.backend = backend
        self.sessionQueue = sessionQueue
    }

    /// Records `desired` if it differs from the latest intent and returns its
    /// monotonically increasing generation, or `nil` when unchanged.
    func commitIntent(_ desired: CameraDesiredState) -> UInt64? {
        intentLock.withLock { state in
            if state.desired == desired {
                return nil
            }
            state.generation &+= 1
            state.desired = desired
            return state.generation
        }
    }

    func enqueueReconcile(
        generation: UInt64,
        desired: CameraDesiredState,
        onCompleted: (@Sendable (_ generation: UInt64, _ isSessionRunning: Bool) -> Void)?
    ) {
        sessionQueue.async { [self] in
            self.reconcile(
                generation: generation,
                expectedDesired: desired,
                onCompleted: onCompleted
            )
        }
    }

    func shutdown() {
        let generation: UInt64 = intentLock.withLock { state in
            state.generation &+= 1
            state.desired = .stopped
            return state.generation
        }
        sessionQueue.async { [self] in
            self.reconcile(
                generation: generation,
                expectedDesired: .stopped,
                onCompleted: nil
            )
        }
    }

    func waitUntilIdle() async {
        await withCheckedContinuation { continuation in
            sessionQueue.async {
                continuation.resume()
            }
        }
    }

    func setRecordingOutputEnabled(_ enabled: Bool) {
        sessionQueue.async { [self] in
            self.backend.setRecordingOutputEnabled(enabled)
        }
    }

    private func isCurrent(_ generation: UInt64) -> Bool {
        intentLock.withLock { $0.generation == generation }
    }

    private func resetDesiredToStoppedIfCurrent(_ generation: UInt64) {
        intentLock.withLock { state in
            if state.generation == generation {
                state.desired = .stopped
            }
        }
    }

    private func reconcile(
        generation: UInt64,
        expectedDesired: CameraDesiredState,
        onCompleted: (@Sendable (_ generation: UInt64, _ isSessionRunning: Bool) -> Void)?
    ) {
        // Coalesce superseded intents without touching hardware.
        guard isCurrent(generation) else { return }

        switch expectedDesired {
        case .stopped:
            backend.stopRunningAndTeardown()
            activeDeviceID = nil
            guard isCurrent(generation) else { return }
            onCompleted?(generation, false)

        case let .running(deviceID):
            let needsConfigure =
                activeDeviceID != deviceID
                || !backend.isRunningOnSessionQueue

            if needsConfigure {
                let configured = backend.configure(deviceID: deviceID)
                guard configured else {
                    activeDeviceID = nil
                    resetDesiredToStoppedIfCurrent(generation)
                    guard isCurrent(generation) else { return }
                    onCompleted?(generation, false)
                    return
                }

                // Immediately record the hardware configuration that was just committed
                // so any newer intent sees the true active device even if we bail out below.
                activeDeviceID = deviceID

                // A newer stop/switch may have arrived while opening the device input.
                guard isCurrent(generation) else {
                    if intentLock.withLock({ $0.desired }) == .stopped {
                        backend.stopRunningAndTeardown()
                        activeDeviceID = nil
                    }
                    return
                }

                backend.startRunning()
            }

            // A newer stop/switch may have arrived while `startRunning()` blocked.
            guard isCurrent(generation) else {
                if intentLock.withLock({ $0.desired }) == .stopped {
                    backend.stopRunningAndTeardown()
                    activeDeviceID = nil
                }
                return
            }

            let runningNow = backend.isRunningOnSessionQueue
            if !runningNow {
                backend.stopRunningAndTeardown()
                activeDeviceID = nil
                resetDesiredToStoppedIfCurrent(generation)
            }
            onCompleted?(generation, runningNow)
        }
    }
}

private final class AVCaptureSessionController: CameraSessionControlling, @unchecked Sendable {
    let captureSession = AVCaptureSession()
    private let trackRecorder: OSAllocatedUnfairLock<CameraTrackRecorder?>
    private let sampleQueue = DispatchQueue(label: "com.capso.camera.track-sample", qos: .userInteractive)
    private var sampleDelegate: CameraTrackSampleDelegate?
    private var videoDataOutput: AVCaptureVideoDataOutput?

    init(trackRecorder: OSAllocatedUnfairLock<CameraTrackRecorder?> = OSAllocatedUnfairLock(initialState: nil)) {
        self.trackRecorder = trackRecorder
    }

    var isRunningOnSessionQueue: Bool {
        captureSession.isRunning
    }

    func setRecordingOutputEnabled(_ enabled: Bool) {
        videoDataOutput?.connection(with: .video)?.isEnabled = enabled
    }

    func configure(deviceID: String) -> Bool {
        guard let device = AVCaptureDevice(uniqueID: deviceID) else {
            stopRunningAndTeardown()
            return false
        }

        let input: AVCaptureDeviceInput
        do {
            input = try AVCaptureDeviceInput(device: device)
        } catch {
            stopRunningAndTeardown()
            return false
        }

        var didAddInput = false
        captureSession.beginConfiguration()

        for existingInput in captureSession.inputs {
            captureSession.removeInput(existingInput)
        }
        for existingOutput in captureSession.outputs {
            captureSession.removeOutput(existingOutput)
        }
        sampleDelegate = nil
        videoDataOutput = nil

        if captureSession.canAddInput(input) {
            captureSession.addInput(input)
            didAddInput = true
            // Checked after adding the input, since support depends on the camera.
            let preset = CameraManager.preferredPreset(isSupported: captureSession.canSetSessionPreset)
            if captureSession.canSetSessionPreset(preset) {
                captureSession.sessionPreset = preset
            }

            let output = AVCaptureVideoDataOutput()
            // Native NV12 avoids NV12->32BGRA->NV12 double conversion and cuts
            // per-frame pixel bandwidth by 2.67x into VideoToolbox H.264.
            output.videoSettings = [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
            ]
            output.alwaysDiscardsLateVideoFrames = true
            let delegate = CameraTrackSampleDelegate(session: captureSession, trackRecorder: trackRecorder)
            output.setSampleBufferDelegate(delegate, queue: sampleQueue)
            if captureSession.canAddOutput(output) {
                captureSession.addOutput(output)
                // Only deliver frames to `sampleQueue` while recording is active so
                // preview-only PiP stays purely zero-copy via `AVCaptureVideoPreviewLayer`.
                output.connection(with: .video)?.isEnabled = trackRecorder.withLock { $0 != nil }
                sampleDelegate = delegate
                videoDataOutput = output
            }
        }
        captureSession.commitConfiguration()

        if !didAddInput {
            stopRunningAndTeardown()
        }
        return didAddInput
    }

    func startRunning() {
        if !captureSession.isRunning {
            captureSession.startRunning()
        }
    }

    func stopRunningAndTeardown() {
        if captureSession.isRunning {
            captureSession.stopRunning()
        }
        sampleDelegate = nil
        videoDataOutput = nil
        guard !captureSession.inputs.isEmpty || !captureSession.outputs.isEmpty else { return }
        captureSession.beginConfiguration()
        for existingInput in captureSession.inputs {
            captureSession.removeInput(existingInput)
        }
        for existingOutput in captureSession.outputs {
            captureSession.removeOutput(existingOutput)
        }
        captureSession.commitConfiguration()
    }
}

private final class CameraTrackSampleDelegate: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate, @unchecked Sendable {
    private weak var session: AVCaptureSession?
    private let trackRecorder: OSAllocatedUnfairLock<CameraTrackRecorder?>

    init(
        session: AVCaptureSession,
        trackRecorder: OSAllocatedUnfairLock<CameraTrackRecorder?>
    ) {
        self.session = session
        self.trackRecorder = trackRecorder
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        trackRecorder.withLock { $0 }?.append(sampleBuffer, clock: session?.synchronizationClock)
    }
}
