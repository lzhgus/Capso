// Packages/CameraKit/Sources/CameraKit/CameraManager.swift
import Foundation
import AVFoundation
import CoreAudio
import CoreImage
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
    private nonisolated(unsafe) var cameraDiscoverySession: AVCaptureDevice.DiscoverySession?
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

    /// Returns the cached device snapshot, refreshing the device lists on first access, after
    /// connect/disconnect/default-input invalidations, or when `forceRefresh` is `true`.
    /// When a live default-microphone provider is configured, `defaultMicrophoneID` is resolved
    /// without re-querying video/audio discovery sessions.
    public func snapshot(forceRefresh: Bool = false) -> CaptureDeviceSnapshot {
        let base = cachedDeviceListSnapshot(forceRefresh: forceRefresh)
        return applyDefaultMicrophone(to: base)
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

    public func microphones(forceRefresh: Bool = false) -> [CaptureDeviceDescriptor] {
        cachedDeviceListSnapshot(forceRefresh: forceRefresh).microphones
    }

    public func microphonesAsync(forceRefresh: Bool = false) async -> [CaptureDeviceDescriptor] {
        await snapshotAsync(forceRefresh: forceRefresh).microphones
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
        if cameraDiscoverySession == nil {
            cameraDiscoverySession = AVCaptureDevice.DiscoverySession(
                deviceTypes: [.builtInWideAngleCamera, .external],
                mediaType: .video,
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
        let standardCameras = (cameraDiscoverySession?.devices ?? []).map(CaptureDeviceDescriptor.init(from:))
        let allCameras = (continuityCameraDiscoverySession?.devices ?? []).map(CaptureDeviceDescriptor.init(from:))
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
    case running(deviceID: String, captureFrames: Bool)
}

/// Internal hardware abstraction so `CameraManager` lifecycle ordering and
/// race protection can be verified deterministically in unit tests without
/// physical camera hardware.
protocol CameraSessionControlling: AnyObject, Sendable {
    var captureSession: AVCaptureSession { get }
    var isRunningOnSessionQueue: Bool { get }
    func configure(
        deviceID: String,
        captureFrames: Bool,
        frameHandler: (@Sendable (CGImage) -> Void)?
    ) -> Bool
    func startRunning()
    func stopRunningAndTeardown()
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

    /// Populated only when ``capturesFrames`` is explicitly enabled.
    /// Zero-copy PiP preview uses ``captureSession`` with `AVCaptureVideoPreviewLayer`
    /// and leaves this `nil` to avoid 30fps `CIContext` pixel copies.
    public private(set) var currentFrame: CGImage?

    /// Opt-in flag for delivering `CGImage` snapshots to ``currentFrame``.
    /// Defaults to `false` so hardware preview layers incur zero CPU/GPU readback.
    public var capturesFrames = false

    public var selectedDeviceID: String?
    public var shape: CameraClipShape = .circle
    public var position: CameraPosition = .bottomRight

    /// Read-only `AVCaptureSession` for zero-copy hardware preview via
    /// `AVCaptureVideoPreviewLayer(session:)`. All mutating configuration and
    /// `startRunning()`/`stopRunning()` calls run on a dedicated serial queue.
    @ObservationIgnored
    public var captureSession: AVCaptureSession {
        coordinator.captureSession
    }

    @ObservationIgnored
    private let coordinator: CameraSessionCoordinator

    @ObservationIgnored
    private var activeGeneration: UInt64 = 0
    @ObservationIgnored
    private var deviceRefreshGeneration: UInt64 = 0

    @ObservationIgnored
    private var frameCoalescer: CameraFrameCoalescer?

    @ObservationIgnored
    private var deviceRefreshTask: Task<Void, Never>?

    public convenience init() {
        self.init(backend: AVCaptureSessionController())
    }

    init(
        backend: any CameraSessionControlling,
        sessionQueue: DispatchQueue = DispatchQueue(
            label: "com.capso.camera.session",
            qos: .userInitiated
        )
    ) {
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
        let shouldCaptureFrames = capturesFrames
        let desired = CameraDesiredState.running(
            deviceID: deviceID,
            captureFrames: shouldCaptureFrames
        )

        guard let generation = coordinator.commitIntent(desired) else { return }

        var coalescerForRun: CameraFrameCoalescer?
        var frameHandler: (@Sendable (CGImage) -> Void)?
        if shouldCaptureFrames {
            let coalescer = CameraFrameCoalescer { [weak self] image in
                guard let self, self.isRunning, self.activeGeneration == generation else { return }
                self.currentFrame = image
            }
            coalescerForRun = coalescer
            frameHandler = { image in
                coalescer.submit(image)
            }
        }

        frameCoalescer?.cancel()
        frameCoalescer = coalescerForRun
        if !shouldCaptureFrames {
            currentFrame = nil
        }

        activeGeneration = generation
        isRunning = true
        isSessionRunning = false

        coordinator.enqueueReconcile(
            generation: generation,
            desired: desired,
            frameHandler: frameHandler
        ) { [weak self] completedGeneration, sessionRunning in
            Task { @MainActor [weak self] in
                guard let self, self.activeGeneration == completedGeneration else { return }
                self.isSessionRunning = sessionRunning
                if !sessionRunning {
                    self.isRunning = false
                    self.frameCoalescer?.cancel()
                    self.frameCoalescer = nil
                    self.currentFrame = nil
                }
            }
        }
    }

    /// Immediately marks capture stopped and schedules hardware teardown on the
    /// dedicated serial background queue without blocking the main thread.
    public func stop() {
        isRunning = false
        isSessionRunning = false
        frameCoalescer?.cancel()
        frameCoalescer = nil
        currentFrame = nil

        guard let generation = coordinator.commitIntent(.stopped) else { return }
        activeGeneration = generation
        coordinator.enqueueReconcile(
            generation: generation,
            desired: .stopped,
            frameHandler: nil,
            onCompleted: nil
        )
    }

    /// Waits for all queued background session operations to finish. Used in tests.
    func waitForPendingOperations() async {
        await coordinator.waitUntilIdle()
        await Task.yield()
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
    private var activeCaptureFrames = false
    private var activeFrameGeneration: UInt64?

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
        frameHandler: (@Sendable (CGImage) -> Void)?,
        onCompleted: (@Sendable (_ generation: UInt64, _ isSessionRunning: Bool) -> Void)?
    ) {
        sessionQueue.async { [self] in
            self.reconcile(
                generation: generation,
                expectedDesired: desired,
                frameHandler: frameHandler,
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
                frameHandler: nil,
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
        frameHandler: (@Sendable (CGImage) -> Void)?,
        onCompleted: (@Sendable (_ generation: UInt64, _ isSessionRunning: Bool) -> Void)?
    ) {
        // Coalesce superseded intents without touching hardware.
        guard isCurrent(generation) else { return }

        switch expectedDesired {
        case .stopped:
            backend.stopRunningAndTeardown()
            activeDeviceID = nil
            activeCaptureFrames = false
            activeFrameGeneration = nil
            guard isCurrent(generation) else { return }
            onCompleted?(generation, false)

        case let .running(deviceID, captureFrames):
            let needsConfigure =
                activeDeviceID != deviceID
                || activeCaptureFrames != captureFrames
                || (captureFrames && activeFrameGeneration != generation)
                || !backend.isRunningOnSessionQueue

            if needsConfigure {
                let configured = backend.configure(
                    deviceID: deviceID,
                    captureFrames: captureFrames,
                    frameHandler: frameHandler
                )
                guard configured else {
                    activeDeviceID = nil
                    activeCaptureFrames = false
                    activeFrameGeneration = nil
                    resetDesiredToStoppedIfCurrent(generation)
                    guard isCurrent(generation) else { return }
                    onCompleted?(generation, false)
                    return
                }

                // Immediately record the hardware configuration that was just committed
                // so any newer intent sees the true active device/handler even if we bail out below.
                activeDeviceID = deviceID
                activeCaptureFrames = captureFrames
                activeFrameGeneration = captureFrames ? generation : nil

                // A newer stop/switch may have arrived while opening the device input.
                guard isCurrent(generation) else {
                    if intentLock.withLock({ $0.desired }) == .stopped {
                        backend.stopRunningAndTeardown()
                        activeDeviceID = nil
                        activeCaptureFrames = false
                        activeFrameGeneration = nil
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
                    activeCaptureFrames = false
                    activeFrameGeneration = nil
                }
                return
            }

            let runningNow = backend.isRunningOnSessionQueue
            if !runningNow {
                backend.stopRunningAndTeardown()
                activeDeviceID = nil
                activeCaptureFrames = false
                activeFrameGeneration = nil
                resetDesiredToStoppedIfCurrent(generation)
            }
            onCompleted?(generation, runningNow)
        }
    }
}

private final class AVCaptureSessionController: CameraSessionControlling, @unchecked Sendable {
    let captureSession = AVCaptureSession()
    private let videoOutputQueue = DispatchQueue(
        label: "com.capso.camera.videoOutput",
        qos: .userInteractive
    )
    private var videoOutput: AVCaptureVideoDataOutput?
    private var frameDelegate: CameraFrameDelegate?

    var isRunningOnSessionQueue: Bool {
        captureSession.isRunning
    }

    func configure(
        deviceID: String,
        captureFrames: Bool,
        frameHandler: (@Sendable (CGImage) -> Void)?
    ) -> Bool {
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
        if captureSession.canSetSessionPreset(.medium) {
            captureSession.sessionPreset = .medium
        }

        for existingInput in captureSession.inputs {
            captureSession.removeInput(existingInput)
        }
        for existingOutput in captureSession.outputs {
            captureSession.removeOutput(existingOutput)
        }
        videoOutput?.setSampleBufferDelegate(nil, queue: nil)
        videoOutput = nil
        frameDelegate = nil

        if captureSession.canAddInput(input) {
            captureSession.addInput(input)
            didAddInput = true

            if captureFrames, let frameHandler {
                let output = AVCaptureVideoDataOutput()
                output.alwaysDiscardsLateVideoFrames = true
                output.videoSettings = [
                    kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA
                ]
                let delegate = CameraFrameDelegate(onFrame: frameHandler)
                output.setSampleBufferDelegate(delegate, queue: videoOutputQueue)
                if captureSession.canAddOutput(output) {
                    captureSession.addOutput(output)
                    videoOutput = output
                    frameDelegate = delegate
                }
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
        videoOutput?.setSampleBufferDelegate(nil, queue: nil)
        videoOutput = nil
        frameDelegate = nil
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

final class CameraFrameCoalescer: @unchecked Sendable {
    private let lock = NSLock()
    private var pendingFrame: CGImage?
    private var isScheduled = false
    private var isCancelled = false
    private let deliver: @MainActor (CGImage) -> Void

    init(deliver: @escaping @MainActor (CGImage) -> Void) {
        self.deliver = deliver
    }

    func submit(_ image: CGImage) {
        let shouldSchedule: Bool = lock.withLock {
            guard !isCancelled else { return false }
            pendingFrame = image
            if isScheduled { return false }
            isScheduled = true
            return true
        }
        guard shouldSchedule else { return }

        Task { @MainActor [self] in
            self.drain()
        }
    }

    func cancel() {
        lock.withLock {
            isCancelled = true
            pendingFrame = nil
            isScheduled = false
        }
    }

    @MainActor
    private func drain() {
        while true {
            let next: CGImage? = lock.withLock {
                if isCancelled {
                    pendingFrame = nil
                    isScheduled = false
                    return nil
                }
                guard let frame = pendingFrame else {
                    isScheduled = false
                    return nil
                }
                pendingFrame = nil
                return frame
            }
            guard let next else { return }
            deliver(next)
        }
    }
}

private final class CameraFrameDelegate: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate, @unchecked Sendable {
    private let ciContext = CIContext(options: [.cacheIntermediates: false])
    private let onFrame: @Sendable (CGImage) -> Void

    init(onFrame: @escaping @Sendable (CGImage) -> Void) {
        self.onFrame = onFrame
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard let imageBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let ciImage = CIImage(cvImageBuffer: imageBuffer)
        guard let cgImage = ciContext.createCGImage(ciImage, from: ciImage.extent) else { return }
        onFrame(cgImage)
    }
}
