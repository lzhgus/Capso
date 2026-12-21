// Packages/CameraKit/Tests/CameraKitTests/CameraManagerTests.swift
import AVFoundation
import CoreGraphics
import Foundation
import os
import Testing
@testable import CameraKit

@Suite("CameraManager")
struct CameraManagerTests {
    @Test("CameraClipShape has expected cases")
    func shapes() {
        let shapes: [CameraClipShape] = [.circle, .roundedRect]
        #expect(shapes.count == 2)
    }

    @Test("CameraPosition has expected cases")
    func positions() {
        let positions: [CameraPosition] = [.bottomLeft, .bottomRight, .topLeft, .topRight]
        #expect(positions.count == 4)
    }

    @Test("CameraFrameCoalescer drops superseded frames and delivers the latest")
    @MainActor
    func coalescerDeliversLatestFrame() async {
        var deliveredWidths: [Int] = []
        let coalescer = CameraFrameCoalescer { image in
            deliveredWidths.append(image.width)
        }

        // Submit multiple frames synchronously before MainActor drains them.
        coalescer.submit(makeTestImage(width: 10))
        coalescer.submit(makeTestImage(width: 20))
        coalescer.submit(makeTestImage(width: 30))

        await Task.yield()
        await Task.yield()

        #expect(deliveredWidths == [30])
    }

    @Test("CameraFrameCoalescer drops queued and subsequent frames after cancel")
    @MainActor
    func coalescerCancelDropsPendingAndSubsequentFrames() async {
        var deliveredWidths: [Int] = []
        let coalescer = CameraFrameCoalescer { image in
            deliveredWidths.append(image.width)
        }

        // Queue a frame, then cancel before MainActor drains it.
        coalescer.submit(makeTestImage(width: 10))
        coalescer.cancel()

        await Task.yield()
        await Task.yield()

        #expect(deliveredWidths.isEmpty)

        // Frames submitted after cancel must also be dropped.
        coalescer.submit(makeTestImage(width: 20))

        await Task.yield()
        await Task.yield()

        #expect(deliveredWidths.isEmpty)
    }

    @Test("start and stop execute off the main thread and keep state synchronized")
    @MainActor
    func startAndStopRunOnBackgroundQueueAndSyncState() async throws {
        let backend = MockSessionController()
        let manager = CameraManager(backend: backend)
        manager.selectedDeviceID = "cam-1"

        #expect(manager.captureSession === backend.captureSession)
        #expect(manager.isRunning == false)
        #expect(manager.isSessionRunning == false)

        try manager.start()
        #expect(manager.isRunning == true)

        await manager.waitForPendingOperations()
        await drainMainActor()

        #expect(manager.isRunning == true)
        #expect(manager.isSessionRunning == true)
        #expect(backend.snapshotEvents() == [
            .configure(deviceID: "cam-1", captureFrames: false, hasFrameHandler: false, onMainThread: false),
            .startRunning(onMainThread: false),
        ])

        // Duplicate start for the same device is idempotent.
        try manager.start()
        await manager.waitForPendingOperations()
        await drainMainActor()
        #expect(backend.snapshotEvents().count == 2)

        manager.stop()
        #expect(manager.isRunning == false)
        #expect(manager.isSessionRunning == false)

        await manager.waitForPendingOperations()
        await drainMainActor()

        #expect(manager.isRunning == false)
        #expect(manager.isSessionRunning == false)
        #expect(backend.isRunningSnapshot == false)
        #expect(backend.snapshotEvents() == [
            .configure(deviceID: "cam-1", captureFrames: false, hasFrameHandler: false, onMainThread: false),
            .startRunning(onMainThread: false),
            .stopRunningAndTeardown(onMainThread: false),
        ])
    }

    @Test("stop while startRunning is blocked prevents stale start from leaving camera active")
    @MainActor
    func stopDuringInFlightStartRunningPreventsStaleStart() async throws {
        let enteredStart = DispatchSemaphore(value: 0)
        let releaseStart = DispatchSemaphore(value: 0)
        let backend = MockSessionController()
        backend.onStartRunningHook = {
            enteredStart.signal()
            releaseStart.wait()
        }

        let manager = CameraManager(backend: backend)
        manager.selectedDeviceID = "cam-slow"

        try manager.start()
        // Wait until `sessionQueue` is blocked inside `startRunning()`.
        await waitForSemaphore(enteredStart)

        // Calling `stop()` on MainActor returns immediately without waiting for `startRunning()`.
        manager.stop()
        #expect(manager.isRunning == false)
        #expect(manager.isSessionRunning == false)

        // Now let the stale `startRunning()` complete.
        releaseStart.signal()
        await manager.waitForPendingOperations()
        await drainMainActor()

        // Stale start must NOT flip state back to running and must tear down hardware.
        #expect(manager.isRunning == false)
        #expect(manager.isSessionRunning == false)
        #expect(backend.isRunningSnapshot == false)
        #expect(backend.snapshotEvents().last == .stopRunningAndTeardown(onMainThread: false))
    }

    @Test("stop while configure is blocked aborts before calling startRunning")
    @MainActor
    func stopDuringInFlightConfigureSkipsStartRunning() async throws {
        let enteredConfigure = DispatchSemaphore(value: 0)
        let releaseConfigure = DispatchSemaphore(value: 0)
        let backend = MockSessionController()
        backend.onConfigureHook = {
            enteredConfigure.signal()
            releaseConfigure.wait()
        }

        let manager = CameraManager(backend: backend)
        manager.selectedDeviceID = "cam-usb"

        try manager.start()
        await waitForSemaphore(enteredConfigure)

        manager.stop()
        releaseConfigure.signal()

        await manager.waitForPendingOperations()
        await drainMainActor()

        #expect(manager.isRunning == false)
        #expect(manager.isSessionRunning == false)
        #expect(backend.isRunningSnapshot == false)
        let startCalls = backend.snapshotEvents().filter {
            if case .startRunning = $0 { return true }
            return false
        }
        #expect(startCalls.isEmpty)
    }

    @Test("rapid toggle and device switch coalesces superseded intents to latest device")
    @MainActor
    func rapidToggleCoalescesToLatestDevice() async throws {
        let queue = DispatchQueue(label: "test.camera.session.coalesce")
        let gateEntered = DispatchSemaphore(value: 0)
        let gateRelease = DispatchSemaphore(value: 0)
        let backend = MockSessionController()
        let manager = CameraManager(backend: backend, sessionQueue: queue)

        // Hold the serial queue so rapid MainActor transitions queue up ahead of execution.
        queue.async {
            gateEntered.signal()
            gateRelease.wait()
        }
        await waitForSemaphore(gateEntered)

        manager.selectedDeviceID = "cam-A"
        try manager.start()
        manager.stop()
        manager.selectedDeviceID = "cam-B"
        try manager.start()
        manager.stop()
        manager.selectedDeviceID = "cam-C"
        try manager.start()

        gateRelease.signal()
        await manager.waitForPendingOperations()
        await drainMainActor()

        #expect(manager.isRunning == true)
        #expect(manager.isSessionRunning == true)
        #expect(backend.isRunningSnapshot == true)
        // Only the final intent ("cam-C") should touch hardware.
        #expect(backend.snapshotEvents() == [
            .configure(deviceID: "cam-C", captureFrames: false, hasFrameHandler: false, onMainThread: false),
            .startRunning(onMainThread: false),
        ])
    }

    @Test("switching selectedDeviceID while running reconfigures to the new device")
    @MainActor
    func switchingDeviceWhileRunningReconfigures() async throws {
        let backend = MockSessionController()
        let manager = CameraManager(backend: backend)

        manager.selectedDeviceID = "cam-1"
        try manager.start()
        await manager.waitForPendingOperations()
        await drainMainActor()
        #expect(manager.isSessionRunning == true)

        manager.selectedDeviceID = "cam-2"
        try manager.start()
        await manager.waitForPendingOperations()
        await drainMainActor()

        #expect(manager.isRunning == true)
        #expect(manager.isSessionRunning == true)
        #expect(backend.snapshotEvents() == [
            .configure(deviceID: "cam-1", captureFrames: false, hasFrameHandler: false, onMainThread: false),
            .startRunning(onMainThread: false),
            .configure(deviceID: "cam-2", captureFrames: false, hasFrameHandler: false, onMainThread: false),
            .startRunning(onMainThread: false),
        ])
    }

    @Test("configuration failure resets state and allows subsequent retry")
    @MainActor
    func configureFailureResetsStateAndAllowsRetry() async throws {
        let backend = MockSessionController()
        backend.configureResult = false
        let manager = CameraManager(backend: backend)
        manager.selectedDeviceID = "cam-flaky"

        try manager.start()
        await manager.waitForPendingOperations()
        await drainMainActor()

        #expect(manager.isRunning == false)
        #expect(manager.isSessionRunning == false)
        #expect(backend.isRunningSnapshot == false)

        // Device recovers; retrying start() with the same deviceID must succeed.
        backend.configureResult = true
        try manager.start()
        await manager.waitForPendingOperations()
        await drainMainActor()

        #expect(manager.isRunning == true)
        #expect(manager.isSessionRunning == true)
        #expect(backend.isRunningSnapshot == true)
    }

    @Test("capturesFrames opt-in delivers currentFrame and stop clears it")
    @MainActor
    func optInFrameCaptureDeliversAndClearsCurrentFrame() async throws {
        let backend = MockSessionController()
        let manager = CameraManager(backend: backend)
        manager.selectedDeviceID = "cam-frames"
        manager.capturesFrames = true

        try manager.start()
        await manager.waitForPendingOperations()
        await drainMainActor()

        #expect(backend.snapshotEvents().first == .configure(
            deviceID: "cam-frames",
            captureFrames: true,
            hasFrameHandler: true,
            onMainThread: false
        ))

        backend.emitFrame(makeTestImage(width: 42))
        await drainMainActor()
        #expect(manager.currentFrame?.width == 42)

        manager.stop()
        #expect(manager.currentFrame == nil)

        // Late frame arriving after stop must be dropped.
        backend.emitFrame(makeTestImage(width: 99))
        await drainMainActor()
        #expect(manager.currentFrame == nil)
    }

    @Test("switching A -> B (in-flight) -> A reconfigures hardware back to A")
    @MainActor
    func switchAtoBInFlightThenBackToAReconfiguresHardwareToA() async throws {
        let enteredConfigureB = DispatchSemaphore(value: 0)
        let releaseConfigureB = DispatchSemaphore(value: 0)
        let backend = MockSessionController()
        let manager = CameraManager(backend: backend)

        manager.selectedDeviceID = "cam-A"
        try manager.start()
        await manager.waitForPendingOperations()
        await drainMainActor()
        #expect(manager.isSessionRunning == true)

        // Block while configuring cam-B; switch back to cam-A before cam-B returns.
        backend.onConfigureHook = {
            enteredConfigureB.signal()
            releaseConfigureB.wait()
        }
        manager.selectedDeviceID = "cam-B"
        try manager.start()
        await waitForSemaphore(enteredConfigureB)

        backend.onConfigureHook = nil
        manager.selectedDeviceID = "cam-A"
        try manager.start()
        releaseConfigureB.signal()

        await manager.waitForPendingOperations()
        await drainMainActor()

        #expect(manager.isRunning == true)
        #expect(manager.isSessionRunning == true)
        #expect(backend.activeConfiguredDeviceID == "cam-A")
        #expect(backend.snapshotEvents() == [
            .configure(deviceID: "cam-A", captureFrames: false, hasFrameHandler: false, onMainThread: false),
            .startRunning(onMainThread: false),
            .configure(deviceID: "cam-B", captureFrames: false, hasFrameHandler: false, onMainThread: false),
            .configure(deviceID: "cam-A", captureFrames: false, hasFrameHandler: false, onMainThread: false),
            .startRunning(onMainThread: false),
        ])
    }

    @Test("capturesFrames rapid stop and restart on same device rebinds frame handler")
    @MainActor
    func capturesFramesRapidStopStartRebindsHandler() async throws {
        let queue = DispatchQueue(label: "test.camera.session.rebind")
        let gateEntered = DispatchSemaphore(value: 0)
        let gateRelease = DispatchSemaphore(value: 0)
        let backend = MockSessionController()
        let manager = CameraManager(backend: backend, sessionQueue: queue)
        manager.capturesFrames = true
        manager.selectedDeviceID = "cam-1"

        try manager.start()
        await manager.waitForPendingOperations()
        await drainMainActor()

        backend.emitFrame(makeTestImage(width: 11))
        await drainMainActor()
        #expect(manager.currentFrame?.width == 11)

        // Hold sessionQueue so stop() + start() coalesce before stop executes.
        queue.async {
            gateEntered.signal()
            gateRelease.wait()
        }
        await waitForSemaphore(gateEntered)

        manager.stop()
        try manager.start()

        gateRelease.signal()
        await manager.waitForPendingOperations()
        await drainMainActor()

        #expect(manager.isRunning == true)
        #expect(manager.isSessionRunning == true)

        // Newly bound frameHandler must deliver frames to currentFrame.
        backend.emitFrame(makeTestImage(width: 77))
        await drainMainActor()
        #expect(manager.currentFrame?.width == 77)
    }

    @Test("startRunning failure tears down configured session and allows retry")
    @MainActor
    func startRunningFailureTearsDownAndAllowsRetry() async throws {
        let backend = MockSessionController()
        backend.startRunningSucceeds = false
        let manager = CameraManager(backend: backend)
        manager.selectedDeviceID = "cam-1"

        try manager.start()
        await manager.waitForPendingOperations()
        await drainMainActor()

        #expect(manager.isRunning == false)
        #expect(manager.isSessionRunning == false)
        #expect(backend.activeConfiguredDeviceID == nil)
        #expect(backend.snapshotEvents().last == .stopRunningAndTeardown(onMainThread: false))

        backend.startRunningSucceeds = true
        try manager.start()
        await manager.waitForPendingOperations()
        await drainMainActor()

        #expect(manager.isRunning == true)
        #expect(manager.isSessionRunning == true)
        #expect(backend.activeConfiguredDeviceID == "cam-1")
    }

    @Test("CaptureDeviceCatalog caches snapshots, preserves Continuity Camera separation, and invalidates on device changes")
    func deviceCatalogCachesAndInvalidates() {
        let center = NotificationCenter()
        let queryCount = OSAllocatedUnfairLock(initialState: 0)
        let catalog = CaptureDeviceCatalog(notificationCenter: center) {
            let count = queryCount.withLock { c -> Int in
                c += 1
                return c
            }
            let builtIn = CaptureDeviceDescriptor(id: "cam-built-in-\(count)", name: "FaceTime", isBuiltIn: true)
            let continuity = CaptureDeviceDescriptor(id: "cam-iphone-\(count)", name: "iPhone", isBuiltIn: false, isContinuityCamera: true)
            let mic = CaptureDeviceDescriptor(id: "mic-\(count)", name: "Studio Mic", isBuiltIn: false)
            return CaptureDeviceSnapshot(
                microphones: [mic],
                defaultMicrophoneID: mic.id,
                cameras: [builtIn],
                camerasIncludingContinuity: [builtIn, continuity]
            )
        }

        // First read queries provider once.
        let s1 = catalog.snapshot()
        #expect(queryCount.withLock { $0 } == 1)
        #expect(s1.cameras.count == 1)
        #expect(s1.camerasIncludingContinuity.count == 2)

        // Repeated reads reuse cached snapshot without re-querying.
        let s2 = catalog.snapshot()
        #expect(s2 == s1)
        #expect(catalog.cameras(includeContinuity: false) == s1.cameras)
        #expect(catalog.cameras(includeContinuity: true) == s1.camerasIncludingContinuity)
        #expect(queryCount.withLock { $0 } == 1)

        // Device connect notification invalidates cache -> next read refreshes.
        center.post(name: AVCaptureDevice.wasConnectedNotification, object: nil)
        let s3 = catalog.snapshot()
        #expect(queryCount.withLock { $0 } == 2)
        #expect(s3.cameras.first?.id == "cam-built-in-2")

        // Device disconnect notification also invalidates cache.
        center.post(name: AVCaptureDevice.wasDisconnectedNotification, object: nil)
        let s4 = catalog.snapshot()
        #expect(queryCount.withLock { $0 } == 3)
        #expect(s4.microphones.first?.id == "mic-3")
    }

    @Test("CaptureDeviceCatalog reflects system default microphone switch without connect/disconnect events")
    func deviceCatalogTracksDefaultMicrophoneSwitchWithoutDeviceListRefresh() {
        let center = NotificationCenter()
        let queryCount = OSAllocatedUnfairLock(initialState: 0)
        let activeDefaultMic = OSAllocatedUnfairLock<String?>(initialState: "mic-A")

        let catalog = CaptureDeviceCatalog(
            notificationCenter: center,
            defaultMicrophoneIDProvider: { activeDefaultMic.withLock { $0 } }
        ) {
            queryCount.withLock { $0 += 1 }
            let micA = CaptureDeviceDescriptor(id: "mic-A", name: "Built-in Mic", isBuiltIn: true)
            let micB = CaptureDeviceDescriptor(id: "mic-B", name: "USB Studio Mic", isBuiltIn: false)
            return CaptureDeviceSnapshot(
                microphones: [micA, micB],
                defaultMicrophoneID: activeDefaultMic.withLock { $0 },
                cameras: [],
                camerasIncludingContinuity: []
            )
        }

        let initial = catalog.snapshot()
        #expect(queryCount.withLock { $0 } == 1)
        #expect(initial.defaultMicrophoneID == "mic-A")
        #expect(initial.microphones.map(\.id) == ["mic-A", "mic-B"])

        // Switch system default input from mic-A to mic-B without plugging/unplugging any device.
        activeDefaultMic.withLock { $0 = "mic-B" }

        let updated = catalog.snapshot()
        #expect(updated.defaultMicrophoneID == "mic-B")
        #expect(catalog.defaultMicrophoneID() == "mic-B")
        #expect(updated.microphones.map(\.id) == ["mic-A", "mic-B"])
        // Cached device list is still reused (no expensive DiscoverySession re-query).
        #expect(queryCount.withLock { $0 } == 1)
    }

    @Test("CaptureDeviceCatalog concurrent invalidate during query keeps cache dirty via generation")
    func deviceCatalogConcurrentInvalidatePreventsMarkingStaleResultClean() async {
        let center = NotificationCenter()
        let enteredFirstQuery = DispatchSemaphore(value: 0)
        let releaseFirstQuery = DispatchSemaphore(value: 0)
        let queryCount = OSAllocatedUnfairLock(initialState: 0)

        let catalog = CaptureDeviceCatalog(notificationCenter: center) {
            let call = queryCount.withLock { c -> Int in
                c += 1
                return c
            }
            if call == 1 {
                enteredFirstQuery.signal()
                releaseFirstQuery.wait()
            }
            let mic = CaptureDeviceDescriptor(id: "mic-v\(call)", name: "Mic v\(call)", isBuiltIn: false)
            return CaptureDeviceSnapshot(
                microphones: [mic],
                defaultMicrophoneID: mic.id,
                cameras: [],
                camerasIncludingContinuity: []
            )
        }

        // Start query 1 on a background thread; it pauses mid-query.
        let firstTask = Task.detached {
            catalog.snapshot()
        }
        await waitForSemaphore(enteredFirstQuery)

        // While query 1 is in flight, invalidate the cache (advancing generation).
        catalog.invalidate()
        releaseFirstQuery.signal()

        let firstSnapshot = await firstTask.value
        #expect(firstSnapshot.microphones.first?.id == "mic-v1")
        #expect(queryCount.withLock { $0 } == 1)

        // Because generation changed during query 1, the cache MUST remain dirty and re-query now!
        let secondSnapshot = catalog.snapshot()
        #expect(queryCount.withLock { $0 } == 2)
        #expect(secondSnapshot.microphones.first?.id == "mic-v2")

        // Without another invalidation, subsequent reads hit the clean v2 cache.
        let thirdSnapshot = catalog.snapshot()
        #expect(queryCount.withLock { $0 } == 2)
        #expect(thirdSnapshot.microphones.first?.id == "mic-v2")
    }

    @Test("CaptureDeviceCatalog snapshotAsync and prewarm run off MainActor without blocking")
    @MainActor
    func deviceCatalogSnapshotAsyncAndPrewarmRunOffMainActor() async {
        let center = NotificationCenter()
        let ranOnMainThread = OSAllocatedUnfairLock(initialState: true)
        let queryCount = OSAllocatedUnfairLock(initialState: 0)

        let catalog = CaptureDeviceCatalog(notificationCenter: center) {
            ranOnMainThread.withLock { $0 = Thread.isMainThread }
            let count = queryCount.withLock { c -> Int in
                c += 1
                return c
            }
            let cam = CaptureDeviceDescriptor(id: "cam-\(count)", name: "Cam \(count)", isBuiltIn: true)
            let mic = CaptureDeviceDescriptor(id: "mic-\(count)", name: "Mic \(count)", isBuiltIn: true)
            return CaptureDeviceSnapshot(
                microphones: [mic],
                defaultMicrophoneID: mic.id,
                cameras: [cam],
                camerasIncludingContinuity: [cam]
            )
        }

        // Before prewarm/query, cachedSnapshot() returns nil without triggering a sync query.
        #expect(catalog.cachedSnapshot() == nil)
        #expect(queryCount.withLock { $0 } == 0)

        // snapshotAsync runs discovery off MainActor.
        let asyncSnap = await catalog.snapshotAsync()
        #expect(ranOnMainThread.withLock { $0 } == false)
        #expect(queryCount.withLock { $0 } == 1)
        #expect(asyncSnap.cameras.first?.id == "cam-1")
        #expect(catalog.cachedSnapshot() == asyncSnap)

        // Invalidate and prewarm asynchronously; cachedSnapshot() still returns stale value immediately.
        catalog.invalidate()
        #expect(catalog.cachedSnapshot()?.cameras.first?.id == "cam-1")
        catalog.prewarm()
        let refreshed = await catalog.snapshotAsync()
        #expect(refreshed.cameras.first?.id == "cam-2")
        #expect(queryCount.withLock { $0 } == 2)
    }

    // MARK: - Helpers

    private func drainMainActor() async {
        for _ in 0..<4 {
            await Task.yield()
        }
    }

    private func waitForSemaphore(_ semaphore: DispatchSemaphore) async {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                semaphore.wait()
                continuation.resume()
            }
        }
    }

    private func makeTestImage(width: Int) -> CGImage {
        let context = CGContext(
            data: nil,
            width: width,
            height: 10,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        return context.makeImage()!
    }
}

private final class MockSessionController: CameraSessionControlling, @unchecked Sendable {
    enum Event: Equatable, Sendable {
        case configure(deviceID: String, captureFrames: Bool, hasFrameHandler: Bool, onMainThread: Bool)
        case startRunning(onMainThread: Bool)
        case stopRunningAndTeardown(onMainThread: Bool)
    }

    private struct State: Sendable {
        var events: [Event] = []
        var isRunning = false
        var activeConfiguredDeviceID: String?
        var configureResult = true
        var startRunningSucceeds = true
        var frameHandler: (@Sendable (CGImage) -> Void)?
        var onConfigureHook: (@Sendable () -> Void)?
        var onStartRunningHook: (@Sendable () -> Void)?
    }

    let captureSession = AVCaptureSession()
    private let state = OSAllocatedUnfairLock(initialState: State())

    var configureResult: Bool {
        get { state.withLock { $0.configureResult } }
        set { state.withLock { $0.configureResult = newValue } }
    }

    var startRunningSucceeds: Bool {
        get { state.withLock { $0.startRunningSucceeds } }
        set { state.withLock { $0.startRunningSucceeds = newValue } }
    }

    var activeConfiguredDeviceID: String? {
        state.withLock { $0.activeConfiguredDeviceID }
    }

    var onConfigureHook: (@Sendable () -> Void)? {
        get { state.withLock { $0.onConfigureHook } }
        set { state.withLock { $0.onConfigureHook = newValue } }
    }

    var onStartRunningHook: (@Sendable () -> Void)? {
        get { state.withLock { $0.onStartRunningHook } }
        set { state.withLock { $0.onStartRunningHook = newValue } }
    }

    var isRunningOnSessionQueue: Bool {
        state.withLock { $0.isRunning }
    }

    var isRunningSnapshot: Bool {
        state.withLock { $0.isRunning }
    }

    func snapshotEvents() -> [Event] {
        state.withLock { $0.events }
    }

    func emitFrame(_ image: CGImage) {
        let handler = state.withLock { $0.frameHandler }
        handler?(image)
    }

    func configure(
        deviceID: String,
        captureFrames: Bool,
        frameHandler: (@Sendable (CGImage) -> Void)?
    ) -> Bool {
        let onMain = Thread.isMainThread
        let hook = state.withLock { s -> (@Sendable () -> Void)? in
            s.events.append(.configure(
                deviceID: deviceID,
                captureFrames: captureFrames,
                hasFrameHandler: frameHandler != nil,
                onMainThread: onMain
            ))
            s.frameHandler = frameHandler
            return s.onConfigureHook
        }
        hook?()
        let ok = state.withLock { $0.configureResult }
        if ok {
            state.withLock { $0.activeConfiguredDeviceID = deviceID }
        } else {
            state.withLock {
                $0.isRunning = false
                $0.activeConfiguredDeviceID = nil
                $0.frameHandler = nil
            }
        }
        return ok
    }

    func startRunning() {
        let onMain = Thread.isMainThread
        let hook = state.withLock { s -> (@Sendable () -> Void)? in
            s.events.append(.startRunning(onMainThread: onMain))
            return s.onStartRunningHook
        }
        hook?()
        state.withLock { s in
            s.isRunning = s.startRunningSucceeds
        }
    }

    func stopRunningAndTeardown() {
        let onMain = Thread.isMainThread
        state.withLock { s in
            s.isRunning = false
            s.activeConfiguredDeviceID = nil
            s.frameHandler = nil
            s.events.append(.stopRunningAndTeardown(onMainThread: onMain))
        }
    }
}
