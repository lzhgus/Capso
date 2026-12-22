@preconcurrency import AVFoundation
import CoreImage
import EditorKit
import ExportKit
import MetalKit
import MotionKit
import SharedKit
import SpeechKit
import SwiftUI
import UniformTypeIdentifiers
import XCTest
@testable import Capso

/// Deterministic suspending `HTMLFrameRasterizing` mock for testing trailing refresh
/// coalescing and zero-flicker cache behavior in `MetalPreviewRenderer`.
private actor SuspendingHTMLRasterizer: HTMLFrameRasterizing {
    struct Call: Sendable {
        let payload: HTMLOverlayPayload
        let localTime: TimeInterval
        let duration: TimeInterval
        let canvasSize: CGSize
    }

    private(set) var calls: [Call] = []
    private var suspendedIndices: Set<Int>
    private var pendingResumes: [Int: CheckedContinuation<Void, Never>] = [:]
    private var callArrivedWaiters: [Int: [CheckedContinuation<Void, Never>]] = [:]

    init(suspendCallIndices: Set<Int>) {
        self.suspendedIndices = suspendCallIndices
    }

    func renderFrame(
        payload: HTMLOverlayPayload,
        localTime: TimeInterval,
        duration: TimeInterval,
        canvasSize: CGSize
    ) async throws -> CIImage {
        let index = calls.count
        calls.append(Call(payload: payload, localTime: localTime, duration: duration, canvasSize: canvasSize))

        if let waiters = callArrivedWaiters.removeValue(forKey: index) {
            for waiter in waiters {
                waiter.resume()
            }
        }

        if suspendedIndices.contains(index) {
            await withCheckedContinuation { continuation in
                pendingResumes[index] = continuation
            }
        }

        return CIImage(color: .magenta).cropped(to: CGRect(x: 0, y: 0, width: 64, height: 32))
    }

    func waitForCall(index: Int) async {
        if calls.count > index { return }
        await withCheckedContinuation { continuation in
            callArrivedWaiters[index, default: []].append(continuation)
        }
    }

    func resumeCall(index: Int) {
        suspendedIndices.remove(index)
        if let continuation = pendingResumes.removeValue(forKey: index) {
            continuation.resume()
        }
    }

    func recordedCalls() -> [Call] {
        calls
    }
}

/// Deterministic async gate used to suspend and resume mock services in flight.
private actor AsyncGate {
    private var arrivedCalls: Set<Int> = []
    private var arrivedWaiters: [Int: [CheckedContinuation<Void, Never>]] = [:]
    private var releasedCalls: Set<Int> = []
    private var releaseWaiters: [Int: CheckedContinuation<Void, Never>] = [:]

    func enterAndSuspend(callIndex: Int) async {
        arrivedCalls.insert(callIndex)
        if let waiters = arrivedWaiters.removeValue(forKey: callIndex) {
            for waiter in waiters {
                waiter.resume()
            }
        }
        if releasedCalls.contains(callIndex) {
            return
        }
        await withCheckedContinuation { continuation in
            releaseWaiters[callIndex] = continuation
        }
    }

    func waitUntilArrived(callIndex: Int) async {
        if arrivedCalls.contains(callIndex) { return }
        await withCheckedContinuation { continuation in
            arrivedWaiters[callIndex, default: []].append(continuation)
        }
    }

    func release(callIndex: Int) {
        releasedCalls.insert(callIndex)
        if let waiter = releaseWaiters.removeValue(forKey: callIndex) {
            waiter.resume()
        }
    }
}

@MainActor
final class W8EditorUITests: XCTestCase {

    // MARK: - 1. EditorOutputFormat (.m4a + codec/quality capabilities)

    func testEditorOutputFormatSupportsM4AAndExportCapabilities() {
        let m4a = EditorOutputFormat.m4a
        XCTAssertEqual(m4a.displayName, "M4A")
        XCTAssertEqual(m4a.fileExtension, "m4a")
        XCTAssertEqual(m4a.defaultFilename, "Recording.m4a")
        XCTAssertEqual(m4a.exportFormat, .m4a)
        XCTAssertEqual(m4a.contentType, .mpeg4Audio)
        XCTAssertFalse(m4a.supportsVideoCodecSelection)
        XCTAssertFalse(m4a.supportsQualitySelection)

        XCTAssertTrue(EditorOutputFormat.mp4.supportsVideoCodecSelection)
        XCTAssertTrue(EditorOutputFormat.mp4.supportsQualitySelection)
        XCTAssertFalse(EditorOutputFormat.gif.supportsVideoCodecSelection)
        XCTAssertTrue(EditorOutputFormat.gif.supportsQualitySelection)
        XCTAssertEqual(EditorOutputFormat.allCases, [.mp4, .gif, .m4a])
    }

    // MARK: - 2. MetalPreviewRenderer HTML Trailing Refresh, Full Canvas Size & Zero-Flicker Cache

    func testMetalPreviewRendererHTMLTrailingRefreshAndZeroFlickerCache() async throws {
        let videoURL = try EditorVideoFixture.make(
            frames: (0..<15).map { (Int64($0), 0x44) },
            timescale: 5,
            width: 320,
            height: 180
        )
        defer { try? FileManager.default.removeItem(at: videoURL) }

        let item = AVPlayerItem(url: videoURL)
        let player = AVPlayer(playerItem: item)
        let output = AVPlayerItemVideoOutput(pixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferMetalCompatibilityKey as String: true,
        ])
        item.add(output)

        guard let renderer = MetalPreviewRenderer(player: player, videoOutput: output) else {
            throw XCTSkip("Metal is unavailable")
        }
        defer { renderer.teardown() }

        let canvasSize = CGSize(width: 640, height: 360)
        let view = MTKView(frame: CGRect(origin: .zero, size: canvasSize), device: renderer.device)
        view.autoResizeDrawable = false
        view.drawableSize = canvasSize
        view.delegate = renderer
        renderer.mtkView(view, drawableSizeWillChange: canvasSize)

        _ = renderer.updateCompositor(
            sourceSize: canvasSize,
            backgroundStyle: BackgroundStyle(enabled: false)
        )

        // Suspend call 0 (to test param edits while in flight) and call 2 (to test seek while in flight).
        let mockRasterizer = SuspendingHTMLRasterizer(suspendCallIndices: [0, 2])
        renderer.updateHTMLRasterizer(mockRasterizer)

        let segmentID = UUID()
        let lowerThirdRect = NormalizedRect(x: 0.03, y: 0.70, width: 0.56, height: 0.25)
        func makeSegment(title: String) -> RecordingEffectSegment {
            RecordingEffectSegment(
                id: segmentID,
                startTime: 0.0,
                endTime: 3.0,
                payload: .htmlOverlay(
                    HTMLOverlayPayload(
                        templateID: BuiltInMotionTemplates.lowerThirdID,
                        parameters: ["title": .string(title)],
                        rect: lowerThirdRect
                    )
                )
            )
        }

        _ = renderer.updateEffects([makeSegment(title: "First")])
        renderer.draw(in: view)

        // Call 0 is now suspended inside renderFrame.
        await mockRasterizer.waitForCall(index: 0)
        let callsAfterFirst = await mockRasterizer.recordedCalls()
        XCTAssertEqual(callsAfterFirst.count, 1)
        // SPEC-1 + ARCH-1: MetalPreviewRenderer must pass FULL canvasSize, NOT pre-multiplied by payload.rect.
        XCTAssertEqual(callsAfterFirst[0].canvasSize, canvasSize)
        XCTAssertEqual(callsAfterFirst[0].payload.parameters["title"], .string("First"))

        // Rapidly edit HTML params while call 0 is suspended.
        _ = renderer.updateEffects([makeSegment(title: "Intermediate")])
        _ = renderer.updateEffects([makeSegment(title: "Final")])

        // Resume call 0 -> trailing refresh (call 1) must run automatically with "Final" payload.
        await mockRasterizer.resumeCall(index: 0)
        await mockRasterizer.waitForCall(index: 1)

        // Wait briefly for call 1 (unsuspended) to settle and populate cachedHTMLOverlays.
        for _ in 0..<40 where renderer.htmlOverlayRefreshCount == 0 {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(renderer.debugCachedHTMLOverlayCount, 1)

        let callsAfterSecond = await mockRasterizer.recordedCalls()
        XCTAssertEqual(callsAfterSecond.count, 2)
        XCTAssertEqual(callsAfterSecond[1].payload.parameters["title"], .string("Final"))
        XCTAssertEqual(callsAfterSecond[1].canvasSize, canvasSize)

        // SPEC-5 zero-flicker cache: updating HTML params must NOT synchronously clear cachedHTMLOverlays.
        _ = renderer.updateEffects([makeSegment(title: "Typing")])
        XCTAssertEqual(
            renderer.debugCachedHTMLOverlayCount,
            1,
            "Previous cached HTML overlay frame must stay visible until the updated snapshot replaces it"
        )

        // Call 2 is now in flight and suspended; seek to t = 1.5s while it is suspended.
        await mockRasterizer.waitForCall(index: 2)
        await player.seek(to: CMTime(seconds: 1.5, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
        renderer.syncPlaybackState(isPlaying: false, didSeek: true, settingsChanged: false, in: view)

        // Resume call 2 -> trailing refresh (call 3) must run automatically with localTime ≈ 1.5s.
        await mockRasterizer.resumeCall(index: 2)
        await mockRasterizer.waitForCall(index: 3)

        let finalCalls = await mockRasterizer.recordedCalls()
        XCTAssertGreaterThanOrEqual(finalCalls.count, 4)
        XCTAssertEqual(finalCalls[3].payload.parameters["title"], .string("Typing"))
        XCTAssertEqual(finalCalls[3].localTime, 1.5, accuracy: 0.05)
    }

    func testMetalPreviewRendererPausedHTMLOverlaySettlesWithZeroIdleLoop() async throws {
        let videoURL = try EditorVideoFixture.make(
            frames: (0..<15).map { (Int64($0), 0x44) },
            timescale: 5,
            width: 320,
            height: 180
        )
        defer { try? FileManager.default.removeItem(at: videoURL) }

        let item = AVPlayerItem(url: videoURL)
        let player = AVPlayer()
        let output = AVPlayerItemVideoOutput(pixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferMetalCompatibilityKey as String: true,
        ])
        item.add(output)
        defer { item.remove(output) }

        guard let renderer = MetalPreviewRenderer(player: player, videoOutput: output) else {
            throw XCTSkip("Metal is unavailable")
        }
        defer { renderer.teardown() }

        let canvasSize = CGSize(width: 320, height: 180)
        let view = MTKView(frame: CGRect(origin: .zero, size: canvasSize), device: renderer.device)
        let window = NSWindow(contentRect: view.frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.contentView = view
        defer { window.contentView = nil }
        view.framebufferOnly = false
        view.autoResizeDrawable = false
        view.drawableSize = canvasSize
        view.delegate = renderer
        renderer.mtkView(view, drawableSizeWillChange: canvasSize)
        _ = renderer.updateCompositor(
            sourceSize: canvasSize,
            backgroundStyle: BackgroundStyle(enabled: false)
        )
        renderer.syncPlaybackState(isPlaying: false, didSeek: false, settingsChanged: false, in: view)

        // Prime an initial video frame so lastRawFrame is populated and recomposites execute.
        player.replaceCurrentItem(with: item)
        let primeDeadline = Date().addingTimeInterval(5.0)
        while renderer.renderedFrameCount == 0 && Date() < primeDeadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertGreaterThan(renderer.renderedFrameCount, 0, "Expected initial paused frame to render")

        let mockRasterizer = SuspendingHTMLRasterizer(suspendCallIndices: [])
        renderer.updateHTMLRasterizer(mockRasterizer)

        let segment = RecordingEffectSegment(
            startTime: 0.0,
            endTime: 3.0,
            payload: .htmlOverlay(
                HTMLOverlayPayload(
                    templateID: BuiltInMotionTemplates.lowerThirdID,
                    parameters: ["title": .string("Settled")],
                    rect: NormalizedRect(x: 0.03, y: 0.70, width: 0.56, height: 0.25)
                )
            )
        )
        _ = renderer.updateEffects([segment])

        // Wait for the single HTML overlay refresh to commit and trigger its paused redraw.
        let settleDeadline = Date().addingTimeInterval(5.0)
        while renderer.htmlOverlayRefreshCount == 0 && Date() < settleDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        try await Task.sleep(for: .milliseconds(25))

        let settledCalls = await mockRasterizer.recordedCalls().count
        let settledRefreshCount = renderer.htmlOverlayRefreshCount
        let settledRecompositeCount = renderer.recompositeCount

        XCTAssertEqual(settledCalls, 1)
        XCTAssertEqual(settledRefreshCount, 1)
        XCTAssertEqual(renderer.debugCachedHTMLOverlayCount, 1)
        XCTAssertGreaterThanOrEqual(settledRecompositeCount, 2)

        // Wait >120ms while paused and idle — must produce zero additional refreshes or recomposites.
        try await Task.sleep(for: .milliseconds(180))

        let afterIdleCalls = await mockRasterizer.recordedCalls().count
        XCTAssertEqual(afterIdleCalls, settledCalls, "Paused idle preview must not re-invoke renderFrame")
        XCTAssertEqual(renderer.htmlOverlayRefreshCount, settledRefreshCount, "Paused idle preview must not increment htmlOverlayRefreshCount")
        XCTAssertEqual(renderer.recompositeCount, settledRecompositeCount, "Paused idle preview must not increment recompositeCount")
    }

    func testMetalPreviewRendererSeekingOutsideOverlayRangeDropsInFlightStaleSnapshot() async throws {
        let videoURL = try EditorVideoFixture.make(
            frames: (0..<25).map { (Int64($0), 0x44) },
            timescale: 5,
            width: 320,
            height: 180
        )
        defer { try? FileManager.default.removeItem(at: videoURL) }

        let item = AVPlayerItem(url: videoURL)
        let player = AVPlayer(playerItem: item)
        let output = AVPlayerItemVideoOutput(pixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferMetalCompatibilityKey as String: true,
        ])
        item.add(output)
        defer { item.remove(output) }

        guard let renderer = MetalPreviewRenderer(player: player, videoOutput: output) else {
            throw XCTSkip("Metal is unavailable")
        }
        defer { renderer.teardown() }

        let canvasSize = CGSize(width: 320, height: 180)
        let view = MTKView(frame: CGRect(origin: .zero, size: canvasSize), device: renderer.device)
        let window = NSWindow(contentRect: view.frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.contentView = view
        defer { window.contentView = nil }
        view.framebufferOnly = false
        view.autoResizeDrawable = false
        view.drawableSize = canvasSize
        view.delegate = renderer
        renderer.mtkView(view, drawableSizeWillChange: canvasSize)
        _ = renderer.updateCompositor(
            sourceSize: canvasSize,
            backgroundStyle: BackgroundStyle(enabled: false)
        )

        // Suspend call 0 while inside [0.0, 1.5].
        let mockRasterizer = SuspendingHTMLRasterizer(suspendCallIndices: [0])
        renderer.updateHTMLRasterizer(mockRasterizer)

        let segment = RecordingEffectSegment(
            startTime: 0.0,
            endTime: 1.5,
            payload: .htmlOverlay(
                HTMLOverlayPayload(
                    templateID: BuiltInMotionTemplates.titleCardID,
                    parameters: ["title": .string("In-Flight")],
                    rect: .fullFrame
                )
            )
        )
        _ = renderer.updateEffects([segment])
        renderer.draw(in: view)

        await mockRasterizer.waitForCall(index: 0)

        // Seek outside the overlay's [0.0, 1.5] range while call 0 is still in flight.
        let outsideTime = CMTime(seconds: 3.5, preferredTimescale: 600)
        _ = await player.seek(to: outsideTime, toleranceBefore: .zero, toleranceAfter: .zero)
        renderer.syncPlaybackState(isPlaying: false, didSeek: true, settingsChanged: false, in: view)

        // Complete the stale in-flight snapshot; it must be dropped and never commit.
        await mockRasterizer.resumeCall(index: 0)
        try await Task.sleep(for: .milliseconds(120))

        XCTAssertEqual(renderer.debugCachedHTMLOverlayCount, 0, "Stale in-flight snapshot must not commit after seeking outside overlay range")
        XCTAssertEqual(renderer.htmlOverlayRefreshCount, 0, "Dropped stale snapshot must not increment htmlOverlayRefreshCount")
        let calls = await mockRasterizer.recordedCalls()
        XCTAssertEqual(calls.count, 1, "No follow-up renderFrame should run while outside overlay range")
    }

    func testMetalPreviewRendererRepeatedSameHTMLRasterizerSkipsRedundantRefresh() async throws {
        let videoURL = try EditorVideoFixture.make(
            frames: (0..<15).map { (Int64($0), 0x44) },
            timescale: 5,
            width: 320,
            height: 180
        )
        defer { try? FileManager.default.removeItem(at: videoURL) }

        let item = AVPlayerItem(url: videoURL)
        let player = AVPlayer()
        let output = AVPlayerItemVideoOutput(pixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferMetalCompatibilityKey as String: true,
        ])
        item.add(output)
        defer { item.remove(output) }

        guard let renderer = MetalPreviewRenderer(player: player, videoOutput: output) else {
            throw XCTSkip("Metal is unavailable")
        }
        defer { renderer.teardown() }

        let canvasSize = CGSize(width: 320, height: 180)
        let view = MTKView(frame: CGRect(origin: .zero, size: canvasSize), device: renderer.device)
        let window = NSWindow(contentRect: view.frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.contentView = view
        defer { window.contentView = nil }
        view.framebufferOnly = false
        view.autoResizeDrawable = false
        view.drawableSize = canvasSize
        view.delegate = renderer
        renderer.mtkView(view, drawableSizeWillChange: canvasSize)

        var initialBackground = BackgroundStyle(enabled: true)
        initialBackground.padding = 16
        initialBackground.cornerRadius = 8
        _ = renderer.updateCompositor(sourceSize: canvasSize, backgroundStyle: initialBackground)
        renderer.syncPlaybackState(isPlaying: false, didSeek: false, settingsChanged: false, in: view)

        player.replaceCurrentItem(with: item)
        let primeDeadline = Date().addingTimeInterval(5.0)
        while renderer.renderedFrameCount == 0 && Date() < primeDeadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertGreaterThan(renderer.renderedFrameCount, 0)

        let mockRasterizer = SuspendingHTMLRasterizer(suspendCallIndices: [])
        renderer.updateHTMLRasterizer(mockRasterizer)

        let segment = RecordingEffectSegment(
            startTime: 0.0,
            endTime: 3.0,
            payload: .htmlOverlay(
                HTMLOverlayPayload(
                    templateID: BuiltInMotionTemplates.lowerThirdID,
                    parameters: ["title": .string("Stable")],
                    rect: NormalizedRect(x: 0.03, y: 0.70, width: 0.56, height: 0.25)
                )
            )
        )
        _ = renderer.updateEffects([segment])

        let settleDeadline = Date().addingTimeInterval(5.0)
        while renderer.htmlOverlayRefreshCount == 0 && Date() < settleDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        try await Task.sleep(for: .milliseconds(25))

        let settledCalls = await mockRasterizer.recordedCalls().count
        let settledRefreshCount = renderer.htmlOverlayRefreshCount
        let settledRecompositeCount = renderer.recompositeCount
        XCTAssertEqual(settledCalls, 1)
        XCTAssertEqual(settledRefreshCount, 1)

        // Simulate repeated SwiftUI MetalPreviewView.updateNSView passes during unrelated
        // background cornerRadius / shadow and subtitle edits at unchanged canvas size.
        for step in 1...5 {
            var bg = initialBackground
            bg.cornerRadius = Double(8 + step * 4)
            bg.shadowRadius = Double(step * 6)
            let compositorChanged = renderer.updateCompositor(sourceSize: canvasSize, backgroundStyle: bg)
            let subtitlesChanged = renderer.updateSubtitles(
                cues: [SubtitleCue(startTime: 0.0, endTime: 3.0, primaryText: "Line \(step)")],
                style: .default
            )
            renderer.updateHTMLRasterizer(mockRasterizer)
            renderer.syncPlaybackState(
                isPlaying: false,
                didSeek: false,
                settingsChanged: compositorChanged || subtitlesChanged,
                in: view
            )
            renderer.draw(in: view)
        }

        try await Task.sleep(for: .milliseconds(100))

        let afterCalls = await mockRasterizer.recordedCalls().count
        XCTAssertGreaterThan(
            renderer.recompositeCount,
            settledRecompositeCount,
            "Unrelated background/subtitle edits must still trigger paused recomposites"
        )
        XCTAssertEqual(
            afterCalls,
            settledCalls,
            "Repeated updateHTMLRasterizer(sameRasterizer) + paused redraw must produce zero additional renderFrame calls"
        )
        XCTAssertEqual(renderer.htmlOverlayRefreshCount, settledRefreshCount)
        XCTAssertEqual(renderer.debugCachedHTMLOverlayCount, 1)
    }

    func testMetalPreviewRendererSwappingHTMLRasterizerInvalidatesInFlightSnapshot() async throws {
        let videoURL = try EditorVideoFixture.make(
            frames: (0..<15).map { (Int64($0), 0x44) },
            timescale: 5,
            width: 320,
            height: 180
        )
        defer { try? FileManager.default.removeItem(at: videoURL) }

        let item = AVPlayerItem(url: videoURL)
        let player = AVPlayer(playerItem: item)
        let output = AVPlayerItemVideoOutput(pixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferMetalCompatibilityKey as String: true,
        ])
        item.add(output)
        defer { item.remove(output) }

        guard let renderer = MetalPreviewRenderer(player: player, videoOutput: output) else {
            throw XCTSkip("Metal is unavailable")
        }
        defer { renderer.teardown() }

        let canvasSize = CGSize(width: 640, height: 360)
        let view = MTKView(frame: CGRect(origin: .zero, size: canvasSize), device: renderer.device)
        view.autoResizeDrawable = false
        view.drawableSize = canvasSize
        view.delegate = renderer
        renderer.mtkView(view, drawableSizeWillChange: canvasSize)

        _ = renderer.updateCompositor(
            sourceSize: canvasSize,
            backgroundStyle: BackgroundStyle(enabled: false)
        )

        let oldRasterizer = SuspendingHTMLRasterizer(suspendCallIndices: [0])
        let newRasterizer = SuspendingHTMLRasterizer(suspendCallIndices: [])
        renderer.updateHTMLRasterizer(oldRasterizer)

        let segment = RecordingEffectSegment(
            startTime: 0.0,
            endTime: 3.0,
            payload: .htmlOverlay(
                HTMLOverlayPayload(
                    templateID: BuiltInMotionTemplates.titleCardID,
                    parameters: ["title": .string("Swap Test")],
                    rect: .fullFrame
                )
            )
        )
        _ = renderer.updateEffects([segment])
        renderer.draw(in: view)

        // Old rasterizer call 0 is suspended in flight.
        await oldRasterizer.waitForCall(index: 0)

        // Swap to a different non-nil rasterizer while old snapshot is in flight.
        renderer.updateHTMLRasterizer(newRasterizer)

        // Release the invalidated old snapshot; it must be dropped and trigger the new rasterizer.
        await oldRasterizer.resumeCall(index: 0)
        await newRasterizer.waitForCall(index: 0)

        let settleDeadline = Date().addingTimeInterval(5.0)
        while renderer.htmlOverlayRefreshCount == 0 && Date() < settleDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        try await Task.sleep(for: .milliseconds(25))

        let oldCalls = await oldRasterizer.recordedCalls()
        let newCalls = await newRasterizer.recordedCalls()
        XCTAssertEqual(oldCalls.count, 1)
        XCTAssertEqual(newCalls.count, 1)
        XCTAssertEqual(newCalls[0].payload.parameters["title"], .string("Swap Test"))
        XCTAssertEqual(
            renderer.htmlOverlayRefreshCount,
            1,
            "Invalidated snapshot from old rasterizer must not commit; only new rasterizer snapshot should commit"
        )
        XCTAssertEqual(renderer.debugCachedHTMLOverlayCount, 1)

        // Clearing rasterizer to nil removes cached overlays; redundant nil is a no-op.
        renderer.updateHTMLRasterizer(nil)
        XCTAssertEqual(renderer.debugCachedHTMLOverlayCount, 0)
        renderer.updateHTMLRasterizer(nil)
        XCTAssertEqual(renderer.debugCachedHTMLOverlayCount, 0)
    }

    // MARK: - 3. Speech Recognition Permission Flow & Preferences Tracking (SPEC-2)

    func testTranscribeAudioDeniesWhenSpeechPermissionNotGranted() async {
        let project = RecordingProject(
            sourceVideoURL: URL(fileURLWithPath: "/tmp/speech-denied.mov"),
            showsCursor: false,
            videoDuration: 5.0,
            videoSize: CGSize(width: 160, height: 120),
            recordingAreaSize: CGSize(width: 160, height: 120)
        )

        final class Counter: @unchecked Sendable {
            var transcriberInvocations = 0
        }
        let counter = Counter()

        let services = EditorServiceContainer(
            mediaLoader: { _, _ in .empty },
            speechPermissionRequester: { false },
            speechTranscriber: { _, locale, _ in
                counter.transcriberInvocations += 1
                return SpeechTranscriptionResult(
                    words: [],
                    cues: [],
                    localeIdentifier: locale.identifier,
                    formattedText: ""
                )
            },
            htmlFrameRasterizer: nil
        )

        let coordinator = EditorCoordinator(project: project, outputFormat: .mp4, services: services)
        await coordinator.transcribeAudio()

        XCTAssertEqual(counter.transcriberInvocations, 0, "Transcriber must not run when permission is denied")
        XCTAssertNotNil(coordinator.transcriptionError)
        XCTAssertTrue(coordinator.transcriptionNeedsPermissionSettings)
        XCTAssertTrue(coordinator.project.subtitleCues.isEmpty)
    }

    func testPreferencesViewModelTracksSpeechRecognitionPermission() async {
        let suiteName = "capso-w8-prefs-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let settings = AppSettings(defaults: defaults)
        let permissionManager = PermissionManager()
        let viewModel = PreferencesViewModel(settings: settings, permissionManager: permissionManager)

        await viewModel.refreshPermissions()
        XCTAssertEqual(viewModel.speechRecognitionGranted, permissionManager.speechRecognitionGranted)
    }

    // MARK: - 4. Locale Normalization & Bilingual Auto-Detection (SPEC-4)

    func testLocaleNormalizationMatchesPickerOptionsAndBilingualUsesAutoDetect() async {
        let availableIDs = LocalSpeechTranscriber.speechLocaleOptions.map(\.id)
        XCTAssertEqual(LocalSpeechTranscriber.normalizedSpeechLocaleID("en_US", availableIDs: availableIDs), "en-US")
        XCTAssertEqual(LocalSpeechTranscriber.normalizedSpeechLocaleID("en_GB", availableIDs: availableIDs), "en-GB")
        XCTAssertEqual(LocalSpeechTranscriber.normalizedSpeechLocaleID("en_US@calendar=gregorian", availableIDs: availableIDs), "en-US")
        XCTAssertEqual(LocalSpeechTranscriber.normalizedSpeechLocaleID("zh_CN", availableIDs: availableIDs), "zh-Hans-CN")
        XCTAssertEqual(LocalSpeechTranscriber.normalizedSpeechLocaleID("zh_Hans_CN", availableIDs: availableIDs), "zh-Hans-CN")
        XCTAssertEqual(LocalSpeechTranscriber.normalizedSpeechLocaleID("zh_TW", availableIDs: availableIDs), "zh-Hant-TW")
        XCTAssertEqual(LocalSpeechTranscriber.normalizedSpeechLocaleID("ja_JP", availableIDs: availableIDs), "ja-JP")
        XCTAssertEqual(LocalSpeechTranscriber.normalizedSpeechLocaleID("en_AU", availableIDs: availableIDs), "en-US")
        XCTAssertEqual(LocalSpeechTranscriber.normalizedSpeechLocaleID("pt_BR", availableIDs: availableIDs), "en-US")

        final class Capture: @unchecked Sendable {
            var capturedSourceLanguage: String? = "sentinel"
        }
        let capture = Capture()

        var project = RecordingProject(
            sourceVideoURL: URL(fileURLWithPath: "/tmp/bilingual-auto.mov"),
            showsCursor: false,
            videoDuration: 5.0,
            videoSize: CGSize(width: 160, height: 120),
            recordingAreaSize: CGSize(width: 160, height: 120)
        )
        project.subtitleCues = [SubtitleCue(startTime: 0, endTime: 2, primaryText: "Bonjour le monde")]

        let services = EditorServiceContainer(
            mediaLoader: { _, _ in .empty },
            bilingualTranslator: { cues, _, sourceLanguage in
                capture.capturedSourceLanguage = sourceLanguage
                return cues.map { cue in
                    var copy = cue
                    copy.secondaryText = "Hello world"
                    return copy
                }
            },
            htmlFrameRasterizer: nil
        )

        let coordinator = EditorCoordinator(project: project, outputFormat: .mp4, services: services)
        XCTAssertTrue(
            availableIDs.contains(coordinator.transcriptionLocaleID),
            "Initial transcriptionLocaleID '\(coordinator.transcriptionLocaleID)' must match a Picker option"
        )

        // Even when transcriptionLocaleID equals target language, translateSubtitles() must pass sourceLanguage == nil.
        coordinator.transcriptionLocaleID = "en-US"
        coordinator.translationTargetLanguage = "en"
        await coordinator.translateSubtitles()

        XCTAssertNil(capture.capturedSourceLanguage, "translateSubtitles must pass sourceLanguage: nil for auto-detection")
        XCTAssertEqual(coordinator.project.subtitleCues.first?.secondaryText, "Hello world")
    }

    // MARK: - 5. Codec Default & RegionEffectOverlay Coordinate Space (SPEC-3, SPEC-6)

    func testEditorCoordinatorInheritsRecordingVideoCodecDefault() {
        let settings = AppSettings()
        let originalCodec = settings.recordingVideoCodec
        defer { settings.recordingVideoCodec = originalCodec }

        let project = RecordingProject(
            sourceVideoURL: URL(fileURLWithPath: "/tmp/codec-default.mov"),
            showsCursor: false,
            videoDuration: 5.0,
            videoSize: CGSize(width: 160, height: 120),
            recordingAreaSize: CGSize(width: 160, height: 120)
        )
        let services = EditorServiceContainer(mediaLoader: { _, _ in .empty }, htmlFrameRasterizer: nil)

        settings.recordingVideoCodec = .hevc
        let inherited = EditorCoordinator(project: project, outputFormat: .mp4, services: services)
        XCTAssertEqual(inherited.exportCodec, .hevc)

        let explicit = EditorCoordinator(project: project, outputFormat: .mp4, exportCodec: .h264, services: services)
        XCTAssertEqual(explicit.exportCodec, .h264)
    }

    func testRegionEffectOverlayMapsVideoContentVsFullCanvasAndUnifiedAccentColor() {
        let videoContentRect = NormalizedRect(x: 0.1, y: 0.2, width: 0.8, height: 0.6)
        let canvasSize = CGSize(width: 1000, height: 500)
        let effectRect = NormalizedRect(x: 0.25, y: 0.5, width: 0.5, height: 0.25)

        // Video-space effects (Blur, Spotlight, Crop) map inside videoContentRect.
        let videoBounds = RegionEffectOverlay.coordinateBounds(
            usesVideoContentSpace: true,
            videoContentRect: videoContentRect,
            in: canvasSize
        )
        XCTAssertEqual(videoBounds, CGRect(x: 100, y: 100, width: 800, height: 300))
        let videoFrame = RegionEffectOverlay.rectFrame(effectRect, in: videoBounds)
        XCTAssertEqual(videoFrame, CGRect(x: 300, y: 250, width: 400, height: 75))

        // Canvas-space effects (Sticker, HTML Overlay) map across full canvasSize.
        let canvasBounds = RegionEffectOverlay.coordinateBounds(
            usesVideoContentSpace: false,
            videoContentRect: videoContentRect,
            in: canvasSize
        )
        XCTAssertEqual(canvasBounds, CGRect(x: 0, y: 0, width: 1000, height: 500))
        let canvasFrame = RegionEffectOverlay.rectFrame(effectRect, in: canvasBounds)
        XCTAssertEqual(canvasFrame, CGRect(x: 250, y: 250, width: 500, height: 125))

        // Unified accent color on RecordingEffectKind.
        XCTAssertEqual(RecordingEffectKind.sticker.accentColor, .pink)
    }

    // MARK: - 6. EditorCoordinator Undo/Redo, Unified Region Rect, Markers, Speed/Freeze, Smart Cut, Persistent Export

    func testCoordinatorWorkflowsAndUndoRedo() async throws {
        let videoURL = try EditorVideoFixture.make(frames: (0..<10).map { (Int64($0), 0x44) }, timescale: 5)
        let exportURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("capso-w8-export-\(UUID().uuidString).mp4")
        defer {
            try? FileManager.default.removeItem(at: videoURL)
            try? FileManager.default.removeItem(at: exportURL)
        }

        let project = RecordingProject(
            sourceVideoURL: videoURL,
            showsCursor: false,
            videoDuration: 10.0,
            videoSize: CGSize(width: 160, height: 120),
            recordingAreaSize: CGSize(width: 160, height: 120)
        )

        let services = EditorServiceContainer(
            mediaLoader: { _, _ in .empty },
            speechPermissionRequester: { true },
            speechTranscriber: { _, locale, _ in
                SpeechTranscriptionResult(
                    words: [TranscriptWord(text: "um", startTime: 2.2, endTime: 2.5)],
                    cues: [SubtitleCue(startTime: 0.5, endTime: 2.0, primaryText: "Hello Capso")],
                    localeIdentifier: locale.identifier,
                    formattedText: "Hello Capso"
                )
            },
            acousticAnalyzer: { _, _, _ in
                [
                    AcousticCutCandidate(kind: .silencePause, startTime: 3.0, endTime: 4.0, label: "1.0s pause", isSelected: true),
                    AcousticCutCandidate(kind: .fillerWord, startTime: 5.0, endTime: 5.4, label: "Filler", isSelected: false),
                ]
            },
            bilingualTranslator: { cues, _, _ in
                cues.map { cue in
                    var copy = cue
                    copy.secondaryText = "你好 Capso"
                    return copy
                }
            },
            htmlFrameRasterizer: nil
        )

        let coordinator = EditorCoordinator(project: project, outputFormat: .mp4, services: services)

        // Markers + Undo/Redo
        coordinator.addMarker(at: 2.5, label: "Intro")
        XCTAssertEqual(coordinator.project.markers.count, 1)
        XCTAssertTrue(coordinator.canUndo)
        coordinator.undo()
        XCTAssertTrue(coordinator.project.markers.isEmpty)
        coordinator.redo()
        XCTAssertEqual(coordinator.project.markers.count, 1)

        // Speed & Freeze & effectiveOutputDuration
        coordinator.addSpeedSegment(at: 0.0, rate: 2.0) // 3s source -> 1.5s output (-1.5s)
        coordinator.addFreezeFrame(at: 5.0, duration: 2.0) // +2.0s output
        XCTAssertEqual(coordinator.effectiveOutputDuration, 10.5, accuracy: 1e-4)

        // Keyboard stepping
        coordinator.seek(to: 2.0, exact: true)
        coordinator.jumpSeconds(1.0)
        XCTAssertEqual(coordinator.currentTime, 3.0, accuracy: 1e-4)
        coordinator.stepFrame(forward: true)
        XCTAssertGreaterThan(coordinator.currentTime, 3.0)

        // Unified region rect update across Spotlight, Sticker, HTML Overlay, and Crop
        coordinator.addSpotlightEffect(at: 1.0)
        let spotlightID = try XCTUnwrap(coordinator.selectedEffectSegmentID)
        let newRect = NormalizedRect(x: 0.1, y: 0.2, width: 0.4, height: 0.3)
        coordinator.setEffectRect(id: spotlightID, rect: newRect)
        if case .spotlight(let payload) = coordinator.selectedEffectSegment?.payload {
            XCTAssertEqual(payload.rect, newRect)
        } else {
            XCTFail("Expected spotlight payload")
        }

        let template = try XCTUnwrap(BuiltInMotionTemplates.template(id: "title-card"))
        coordinator.addHTMLOverlay(template: template, at: 2.0)
        let htmlID = try XCTUnwrap(coordinator.selectedEffectSegmentID)
        coordinator.setHTMLOverlayParameter(id: htmlID, key: "title", value: .string("Custom Title"))
        if case .htmlOverlay(let payload) = coordinator.selectedEffectSegment?.payload {
            XCTAssertEqual(payload.parameters["title"], .string("Custom Title"))
        } else {
            XCTFail("Expected htmlOverlay payload")
        }

        // Crop toggle & reset
        coordinator.toggleCropMode()
        XCTAssertTrue(coordinator.isCropModeActive)
        XCTAssertNotNil(coordinator.project.cropRect)
        coordinator.resetCrop()
        XCTAssertFalse(coordinator.isCropModeActive)
        XCTAssertNil(coordinator.project.cropRect)

        // Transcription + Bilingual translation + Smart Cut single-undo batch apply
        await coordinator.transcribeAudio()
        XCTAssertEqual(coordinator.project.subtitleCues.count, 1)
        await coordinator.translateSubtitles()
        XCTAssertEqual(coordinator.project.subtitleCues.first?.secondaryText, "你好 Capso")
        XCTAssertTrue(coordinator.project.subtitleStyle.showBilingual)

        await coordinator.analyzeAcousticCuts()
        XCTAssertEqual(coordinator.acousticCandidates.count, 2)
        coordinator.applySelectedAcousticCuts()
        XCTAssertEqual(coordinator.project.trimRegions.count, 1) // Only selected candidate applied
        coordinator.undo()
        XCTAssertTrue(coordinator.project.trimRegions.isEmpty) // Single undo reverts entire batch

        // Persistent export window (no auto-close, banner populated)
        var didClose = false
        coordinator.onClose = { didClose = true }
        let exported = try await coordinator.exportVideo(
            format: .mp4,
            quality: .maximum,
            codec: .h264,
            destination: exportURL
        )
        XCTAssertTrue(FileManager.default.fileExists(atPath: exported.path))
        XCTAssertFalse(didClose, "Export must NOT auto-close the editor window")
        XCTAssertEqual(coordinator.lastExportBanner?.url, exported)
        XCTAssertEqual(coordinator.lastExportBanner?.format, .mp4)
    }

    func testExportSRTRetimesSubtitlesThroughTimelineMap() throws {
        // 10s project with:
        //   - head cut [0, 1]
        //   - middle cut [3, 4]
        //   - 2x speed [4, 6] -> output duration 1.0s
        //   - freeze frame at source 7.0 for 1.5s
        // Resulting output mapping:
        //   source [1, 3] @ 1x -> out [0.0, 2.0]
        //   source [4, 6] @ 2x -> out [2.0, 3.0]
        //   source [6, 7] @ 1x -> out [3.0, 4.0]
        //   freeze 7.0 (1.5s)  -> out [4.0, 5.5]
        //   source [7, 10]@ 1x -> out [5.5, 8.5]
        let videoURL = try EditorVideoFixture.make(
            frames: (0..<10).map { (Int64($0), 0x40) },
            timescale: 1,
            width: 160,
            height: 120
        )
        let srtURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("capso-w8-retimed-\(UUID().uuidString).srt")
        defer {
            try? FileManager.default.removeItem(at: videoURL)
            try? FileManager.default.removeItem(at: srtURL)
        }

        var project = RecordingProject(
            sourceVideoURL: videoURL,
            showsCursor: false,
            videoDuration: 10.0,
            videoSize: CGSize(width: 160, height: 120),
            recordingAreaSize: CGSize(width: 160, height: 120),
            trimRegions: [
                TrimRegion(startTime: 0.0, endTime: 1.0),
                TrimRegion(startTime: 3.0, endTime: 4.0),
            ],
            speedSegments: [
                SpeedSegment(startTime: 4.0, endTime: 6.0, rate: 2.0),
            ],
            freezeFrameSegments: [
                FreezeFrameSegment(sourceTime: 7.0, duration: 1.5),
            ]
        )
        project.subtitleStyle.enabled = true
        project.subtitleStyle.showBilingual = true
        project.subtitleCues = [
            SubtitleCue(startTime: 0.1, endTime: 0.9, primaryText: "Dropped head"),
            SubtitleCue(startTime: 1.5, endTime: 2.5, primaryText: "Shifted", secondaryText: "已偏移"),
            SubtitleCue(startTime: 3.2, endTime: 3.8, primaryText: "Dropped middle"),
            SubtitleCue(startTime: 4.0, endTime: 6.0, primaryText: "Sped up 2x"),
            SubtitleCue(startTime: 6.5, endTime: 8.0, primaryText: "Spans freeze"),
        ]

        let coordinator = EditorCoordinator(project: project, outputFormat: .mp4)
        try coordinator.exportSRT(to: srtURL)

        let rawSRT = try String(contentsOf: srtURL, encoding: .utf8)
        let parsed = SRTCodec.parse(rawSRT, options: SRTImportOptions(parseBilingualLines: true))
        XCTAssertEqual(parsed.count, 3)

        XCTAssertEqual(parsed[0].primaryText, "Shifted")
        XCTAssertEqual(parsed[0].secondaryText, "已偏移")
        XCTAssertEqual(parsed[0].startTime, 0.5, accuracy: 0.01)
        XCTAssertEqual(parsed[0].endTime, 1.5, accuracy: 0.01)

        XCTAssertEqual(parsed[1].primaryText, "Sped up 2x")
        XCTAssertEqual(parsed[1].startTime, 2.0, accuracy: 0.01)
        XCTAssertEqual(parsed[1].endTime, 3.0, accuracy: 0.01)

        XCTAssertEqual(parsed[2].primaryText, "Spans freeze")
        XCTAssertEqual(parsed[2].startTime, 3.5, accuracy: 0.01)
        XCTAssertEqual(parsed[2].endTime, 6.5, accuracy: 0.01)
    }

    // MARK: - 7. In-Flight Subtitle Translation Merge & Live Playback Pitch Sync

    func testTranslateSubtitlesPreservesInterveningEditsMovesDeletionsAndAdditions() async throws {
        let cueA = SubtitleCue(startTime: 0.0, endTime: 1.5, primaryText: "Alpha")
        let cueB = SubtitleCue(startTime: 1.5, endTime: 3.0, primaryText: "Bravo")
        let cueC = SubtitleCue(startTime: 3.0, endTime: 4.5, primaryText: "Charlie")
        let cueD = SubtitleCue(startTime: 4.5, endTime: 6.0, primaryText: "Delta")

        var project = RecordingProject(
            sourceVideoURL: URL(fileURLWithPath: "/tmp/translate-merge.mov"),
            showsCursor: false,
            videoDuration: 10.0,
            videoSize: CGSize(width: 160, height: 120),
            recordingAreaSize: CGSize(width: 160, height: 120)
        )
        project.subtitleCues = [cueA, cueB, cueC, cueD]
        project.subtitleStyle.enabled = true
        project.subtitleStyle.showBilingual = false

        let gate = AsyncGate()
        let services = EditorServiceContainer(
            mediaLoader: { _, _ in .empty },
            bilingualTranslator: { cues, _, _ in
                await gate.enterAndSuspend(callIndex: 0)
                return cues.map { cue in
                    var translated = cue
                    translated.secondaryText = "TR:\(cue.primaryText)"
                    return translated
                }
            },
            liveAudioMixBuilder: { _, _ in nil },
            htmlFrameRasterizer: nil
        )

        let coordinator = EditorCoordinator(project: project, outputFormat: .mp4, services: services)
        let translationTask = Task {
            await coordinator.translateSubtitles()
        }
        await gate.waitUntilArrived(callIndex: 0)
        XCTAssertTrue(coordinator.isTranslatingSubtitles)

        // While translation is suspended in flight:
        // 1. Edit cue A's primaryText
        coordinator.updateSubtitleCueText(id: cueA.id, primaryText: "Alpha edited")

        // 2. Edit cue B's secondaryText manually
        coordinator.updateSubtitleCueText(id: cueB.id, secondaryText: "Manual Bravo")

        // 3. Move & resize cue C's timestamps (text unchanged)
        coordinator.moveSubtitleCue(id: cueC.id, to: 3.5)
        coordinator.resizeSubtitleCue(id: cueC.id, newEnd: 5.75)

        // 4. Delete cue D
        coordinator.removeSubtitleCue(id: cueD.id)

        // 5. Add new cue E
        coordinator.addSubtitleCue(at: 7.0, text: "Echo added")
        let cueEID = try XCTUnwrap(coordinator.selectedSubtitleCueID)

        // Resume translation and wait for merge to complete.
        await gate.release(callIndex: 0)
        await translationTask.value
        XCTAssertFalse(coordinator.isTranslatingSubtitles)

        let finalCues = coordinator.project.subtitleCues
        XCTAssertEqual(finalCues.count, 4, "Deleted cue D must stay deleted and added cue E must remain")

        let finalA = try XCTUnwrap(finalCues.first { $0.id == cueA.id })
        XCTAssertEqual(finalA.primaryText, "Alpha edited")
        XCTAssertNil(finalA.secondaryText, "Edited primaryText cue must not receive stale translation")

        let finalB = try XCTUnwrap(finalCues.first { $0.id == cueB.id })
        XCTAssertEqual(finalB.primaryText, "Bravo")
        XCTAssertEqual(finalB.secondaryText, "Manual Bravo", "Manual secondaryText edit must not be overwritten")

        let finalC = try XCTUnwrap(finalCues.first { $0.id == cueC.id })
        XCTAssertEqual(finalC.startTime, 3.5, accuracy: 1e-4, "Moved cue startTime must be preserved")
        XCTAssertEqual(finalC.endTime, 5.75, accuracy: 1e-4, "Resized cue endTime must be preserved")
        XCTAssertEqual(finalC.secondaryText, "TR:Charlie", "Unchanged-text moved cue must still receive translation")

        XCTAssertNil(finalCues.first { $0.id == cueD.id }, "Deleted cue D must NOT be resurrected")

        let finalE = try XCTUnwrap(finalCues.first { $0.id == cueEID })
        XCTAssertEqual(finalE.primaryText, "Echo added")
        XCTAssertNil(finalE.secondaryText)

        XCTAssertTrue(coordinator.project.subtitleStyle.showBilingual)
        XCTAssertTrue(coordinator.project.subtitleStyle.enabled)

        // Undo reverts only the translation merge on cue C while keeping intervening edits.
        coordinator.undo()
        let undoneC = try XCTUnwrap(coordinator.project.subtitleCues.first { $0.id == cueC.id })
        XCTAssertNil(undoneC.secondaryText)
        XCTAssertEqual(undoneC.startTime, 3.5, accuracy: 1e-4)
        XCTAssertEqual(coordinator.project.subtitleCues.first { $0.id == cueA.id }?.primaryText, "Alpha edited")
    }

    func testTranslateSubtitlesIgnoresStaleResultAfterSRTImport() async throws {
        let originalCue = SubtitleCue(startTime: 0.0, endTime: 2.0, primaryText: "Original line")
        var project = RecordingProject(
            sourceVideoURL: URL(fileURLWithPath: "/tmp/translate-srt-stale.mov"),
            showsCursor: false,
            videoDuration: 10.0,
            videoSize: CGSize(width: 160, height: 120),
            recordingAreaSize: CGSize(width: 160, height: 120)
        )
        project.subtitleCues = [originalCue]
        project.subtitleStyle.enabled = true
        project.subtitleStyle.showBilingual = false

        let srtURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("capso-w8-monolingual-\(UUID().uuidString).srt")
        defer { try? FileManager.default.removeItem(at: srtURL) }
        let monolingualSRT = """
        1
        00:00:00,500 --> 00:00:02,500
        Imported line one

        2
        00:00:03,000 --> 00:00:05,000
        Imported line two
        """
        try monolingualSRT.write(to: srtURL, atomically: true, encoding: .utf8)

        let gate = AsyncGate()
        let services = EditorServiceContainer(
            mediaLoader: { _, _ in .empty },
            bilingualTranslator: { cues, _, _ in
                await gate.enterAndSuspend(callIndex: 0)
                return cues.map { cue in
                    var copy = cue
                    copy.secondaryText = "Stale translation"
                    return copy
                }
            },
            liveAudioMixBuilder: { _, _ in nil },
            htmlFrameRasterizer: nil
        )

        let coordinator = EditorCoordinator(project: project, outputFormat: .mp4, services: services)
        let translationTask = Task {
            await coordinator.translateSubtitles()
        }
        await gate.waitUntilArrived(callIndex: 0)

        // Replace cues via monolingual SRT import while translation is in flight.
        try coordinator.importSRT(from: srtURL)
        let importedCues = coordinator.project.subtitleCues
        XCTAssertEqual(importedCues.map(\.primaryText), ["Imported line one", "Imported line two"])
        XCTAssertFalse(coordinator.project.subtitleStyle.showBilingual)

        // Resume stale translation.
        await gate.release(callIndex: 0)
        await translationTask.value

        // Imported cues and monolingual display state must be untouched.
        XCTAssertEqual(coordinator.project.subtitleCues, importedCues)
        XCTAssertFalse(
            coordinator.project.subtitleStyle.showBilingual,
            "Stale translation must not flip showBilingual on newly imported monolingual SRT"
        )

        // Verify no no-op undo snapshot was recorded: a single undo reverts the SRT import directly.
        coordinator.undo()
        XCTAssertEqual(coordinator.project.subtitleCues, [originalCue])
    }

    func testLivePlaybackPitchSyncAcrossSeekEditUndoAndAsyncAudioMixRebuild() async throws {
        let mediaURL = try await makeAudioVideoFixture(duration: 6.0)
        defer { try? FileManager.default.removeItem(at: mediaURL) }

        var project = RecordingProject(
            sourceVideoURL: mediaURL,
            showsCursor: false,
            videoDuration: 6.0,
            videoSize: CGSize(width: 160, height: 120),
            recordingAreaSize: CGSize(width: 160, height: 120),
            speedSegments: [
                SpeedSegment(startTime: 2.0, endTime: 4.0, rate: 2.0, preservesPitch: false),
            ]
        )
        project.audioMix.systemVolume = 1.8 // >100% attaches MTAudioProcessingTap

        let gate = AsyncGate()
        let callCounter = CounterBox()
        let services = EditorServiceContainer(
            mediaLoader: { _, _ in .empty },
            liveAudioMixBuilder: { asset, settings in
                let index = callCounter.next()
                if index == 1 {
                    // Suspend the second audio mix rebuild to test async completion race.
                    await gate.enterAndSuspend(callIndex: 1)
                }
                return try await AudioAnalysisStore().buildLiveAudioMixThrowing(asset: asset, settings: settings)
            },
            htmlFrameRasterizer: nil
        )

        let coordinator = EditorCoordinator(project: project, outputFormat: .mp4, services: services)
        await coordinator.waitForAudioMixReady()

        // Initially at t = 0.0 (outside speed segment) -> .spectral on both playerItem and audioMix.
        XCTAssertEqual(coordinator.playerItem.audioTimePitchAlgorithm, .spectral)
        let initialMix = try XCTUnwrap(coordinator.playerItem.audioMix)
        XCTAssertEqual(initialMix.inputParameters.count, 1)
        XCTAssertEqual(initialMix.inputParameters[0].audioTimePitchAlgorithm, .spectral)
        XCTAssertNotNil(initialMix.inputParameters[0].audioTapProcessor)

        // 1. Seek into preservesPitch == false speed segment [2, 4) -> both switch to .varispeed.
        coordinator.seek(to: 2.5, exact: true)
        XCTAssertEqual(coordinator.playerItem.audioTimePitchAlgorithm, .varispeed)
        let inSegmentMix = try XCTUnwrap(coordinator.playerItem.audioMix)
        XCTAssertEqual(inSegmentMix.inputParameters[0].audioTimePitchAlgorithm, .varispeed)
        XCTAssertNotNil(inSegmentMix.inputParameters[0].audioTapProcessor, "MTAudioProcessingTap must survive seek pitch switch")

        // 2. Seek back outside segment -> both switch back to .spectral.
        coordinator.seek(to: 0.5, exact: true)
        XCTAssertEqual(coordinator.playerItem.audioTimePitchAlgorithm, .spectral)
        XCTAssertEqual(coordinator.playerItem.audioMix?.inputParameters.first?.audioTimePitchAlgorithm, .spectral)

        // 3. Seek into segment and toggle setSpeedPreservesPitch + undo/redo.
        coordinator.seek(to: 3.0, exact: true)
        XCTAssertEqual(coordinator.playerItem.audioTimePitchAlgorithm, .varispeed)
        let speedID = try XCTUnwrap(coordinator.project.speedSegments.first?.id)

        coordinator.setSpeedPreservesPitch(id: speedID, preservesPitch: true)
        XCTAssertEqual(coordinator.playerItem.audioTimePitchAlgorithm, .spectral)
        XCTAssertEqual(coordinator.playerItem.audioMix?.inputParameters.first?.audioTimePitchAlgorithm, .spectral)

        coordinator.undo()
        XCTAssertEqual(coordinator.playerItem.audioTimePitchAlgorithm, .varispeed)
        XCTAssertEqual(coordinator.playerItem.audioMix?.inputParameters.first?.audioTimePitchAlgorithm, .varispeed)

        coordinator.redo()
        XCTAssertEqual(coordinator.playerItem.audioTimePitchAlgorithm, .spectral)
        XCTAssertEqual(coordinator.playerItem.audioMix?.inputParameters.first?.audioTimePitchAlgorithm, .spectral)

        // Restore preservesPitch == false before testing async audioMix rebuild.
        coordinator.undo()
        XCTAssertEqual(coordinator.playerItem.audioTimePitchAlgorithm, .varispeed)

        // 4. Trigger async audioMix rebuild (volume change > 100%) while positioned inside preservesPitch == false segment.
        coordinator.project.audioMix.systemVolume = 2.0
        await gate.waitUntilArrived(callIndex: 1)

        // Even after the async builder returns a default .timeDomain mix, completion must apply .varispeed
        // and preserve the >100% MTAudioProcessingTap.
        await gate.release(callIndex: 1)
        await coordinator.waitForAudioMixReady()

        XCTAssertEqual(coordinator.playerItem.audioTimePitchAlgorithm, .varispeed)
        let rebuiltMix = try XCTUnwrap(coordinator.playerItem.audioMix)
        XCTAssertEqual(rebuiltMix.inputParameters.count, 1)
        XCTAssertEqual(
            rebuiltMix.inputParameters[0].audioTimePitchAlgorithm,
            .varispeed,
            "Async audioMix rebuild completing inside a preservesPitch == false segment must not revert to .timeDomain"
        )
        XCTAssertNotNil(
            rebuiltMix.inputParameters[0].audioTapProcessor,
            "Async audioMix rebuild with >100% gain must preserve MTAudioProcessingTap"
        )
    }

    // MARK: - 8. Starting-Position Freeze Frame Playback

    func testPlayTriggersFreezeFrameAtInitialPlayheadAndRestartFromEnd() async throws {
        let mediaURL = try await makeAudioVideoFixture(duration: 3.0)
        defer { try? FileManager.default.removeItem(at: mediaURL) }

        let project = RecordingProject(
            sourceVideoURL: mediaURL,
            showsCursor: false,
            videoDuration: 3.0,
            videoSize: CGSize(width: 160, height: 120),
            recordingAreaSize: CGSize(width: 160, height: 120),
            freezeFrameSegments: [
                FreezeFrameSegment(sourceTime: 0.0, duration: 0.25),
            ]
        )
        let services = EditorServiceContainer(
            mediaLoader: { _, _ in .empty },
            liveAudioMixBuilder: { _, _ in nil },
            htmlFrameRasterizer: nil
        )

        let coordinator = EditorCoordinator(project: project, outputFormat: .mp4, services: services)
        defer { coordinator.pause() }

        // 1. Start playback from initial playhead 0.0s.
        XCTAssertEqual(coordinator.currentTime, 0.0, accuracy: 1e-4)
        coordinator.play()

        try await waitUntil(timeout: 5.0) { coordinator.isHoldingFreezeFrame }
        XCTAssertTrue(coordinator.isPlaying)
        XCTAssertEqual(coordinator.currentTime, 0.0, accuracy: 1e-4)
        XCTAssertEqual(coordinator.player.rate, 0.0, accuracy: 1e-4)

        // After ~0.25s freeze hold, playback resumes smoothly without re-triggering.
        try await waitUntil(timeout: 5.0) { !coordinator.isHoldingFreezeFrame }
        XCTAssertTrue(coordinator.isPlaying)
        XCTAssertGreaterThan(coordinator.player.rate, 0.0)
        try await Task.sleep(for: .milliseconds(120))
        XCTAssertFalse(coordinator.isHoldingFreezeFrame, "Initial 0.0s freeze must not re-trigger after resuming")
        XCTAssertTrue(coordinator.isPlaying)

        // 2. Restarting from effectiveEndTime must also trigger the 0.0s freeze hold.
        coordinator.pause()
        coordinator.seek(to: coordinator.effectiveEndTime, exact: true)
        coordinator.play()

        try await waitUntil(timeout: 5.0) { coordinator.isHoldingFreezeFrame }
        XCTAssertTrue(coordinator.isPlaying)
        XCTAssertEqual(coordinator.currentTime, 0.0, accuracy: 1e-4)
        XCTAssertEqual(coordinator.player.rate, 0.0, accuracy: 1e-4)

        try await waitUntil(timeout: 5.0) { !coordinator.isHoldingFreezeFrame }
        XCTAssertTrue(coordinator.isPlaying)
        XCTAssertGreaterThan(coordinator.player.rate, 0.0)
        try await Task.sleep(for: .milliseconds(120))
        XCTAssertFalse(coordinator.isHoldingFreezeFrame, "Restarted 0.0s freeze must not re-trigger after resuming")
    }

    func testPlayTriggersFreezeFrameAtInteriorStartingPosition() async throws {
        let mediaURL = try await makeAudioVideoFixture(duration: 3.0)
        defer { try? FileManager.default.removeItem(at: mediaURL) }

        let project = RecordingProject(
            sourceVideoURL: mediaURL,
            showsCursor: false,
            videoDuration: 3.0,
            videoSize: CGSize(width: 160, height: 120),
            recordingAreaSize: CGSize(width: 160, height: 120),
            freezeFrameSegments: [
                FreezeFrameSegment(sourceTime: 1.0, duration: 0.25),
            ]
        )
        let services = EditorServiceContainer(
            mediaLoader: { _, _ in .empty },
            liveAudioMixBuilder: { _, _ in nil },
            htmlFrameRasterizer: nil
        )

        let coordinator = EditorCoordinator(project: project, outputFormat: .mp4, services: services)
        defer { coordinator.pause() }

        // 1. Direct play(from: 1.0)
        coordinator.play(from: 1.0)
        try await waitUntil(timeout: 5.0) { coordinator.isHoldingFreezeFrame }
        XCTAssertTrue(coordinator.isPlaying)
        XCTAssertEqual(coordinator.currentTime, 1.0, accuracy: 1e-4)
        XCTAssertEqual(coordinator.player.rate, 0.0, accuracy: 1e-4)

        try await waitUntil(timeout: 5.0) { !coordinator.isHoldingFreezeFrame }
        XCTAssertTrue(coordinator.isPlaying)
        XCTAssertGreaterThan(coordinator.player.rate, 0.0)
        try await Task.sleep(for: .milliseconds(120))
        XCTAssertFalse(coordinator.isHoldingFreezeFrame, "Interior 1.0s freeze must not re-trigger after resuming")

        // 2. seek(to: 1.0) followed by play()
        coordinator.pause()
        coordinator.seek(to: 1.0, exact: true)
        coordinator.play()

        try await waitUntil(timeout: 5.0) { coordinator.isHoldingFreezeFrame }
        XCTAssertTrue(coordinator.isPlaying)
        XCTAssertEqual(coordinator.currentTime, 1.0, accuracy: 1e-4)
        XCTAssertEqual(coordinator.player.rate, 0.0, accuracy: 1e-4)

        try await waitUntil(timeout: 5.0) { !coordinator.isHoldingFreezeFrame }
        XCTAssertTrue(coordinator.isPlaying)
        XCTAssertGreaterThan(coordinator.player.rate, 0.0)
    }

    func testPlayTriggersFreezeFrameAtHeadTrimEffectiveStartTime() async throws {
        let mediaURL = try await makeAudioVideoFixture(duration: 3.0)
        defer { try? FileManager.default.removeItem(at: mediaURL) }

        let project = RecordingProject(
            sourceVideoURL: mediaURL,
            showsCursor: false,
            videoDuration: 3.0,
            videoSize: CGSize(width: 160, height: 120),
            recordingAreaSize: CGSize(width: 160, height: 120),
            trimRegions: [
                TrimRegion(startTime: 0.0, endTime: 0.5),
            ],
            freezeFrameSegments: [
                FreezeFrameSegment(sourceTime: 0.5, duration: 0.25),
            ]
        )
        let services = EditorServiceContainer(
            mediaLoader: { _, _ in .empty },
            liveAudioMixBuilder: { _, _ in nil },
            htmlFrameRasterizer: nil
        )

        let coordinator = EditorCoordinator(project: project, outputFormat: .mp4, services: services)
        defer { coordinator.pause() }

        XCTAssertEqual(coordinator.currentTime, 0.0, accuracy: 1e-4)
        XCTAssertEqual(coordinator.effectiveStartTime, 0.5, accuracy: 1e-4)

        // Calling play() from 0.0 must seek to effectiveStartTime (0.5) and trigger the freeze there.
        coordinator.play()

        try await waitUntil(timeout: 5.0) { coordinator.isHoldingFreezeFrame }
        XCTAssertTrue(coordinator.isPlaying)
        XCTAssertEqual(coordinator.currentTime, 0.5, accuracy: 1e-4)
        XCTAssertEqual(coordinator.player.rate, 0.0, accuracy: 1e-4)

        try await waitUntil(timeout: 5.0) { !coordinator.isHoldingFreezeFrame }
        XCTAssertTrue(coordinator.isPlaying)
        XCTAssertGreaterThan(coordinator.player.rate, 0.0)
        try await Task.sleep(for: .milliseconds(120))
        XCTAssertFalse(coordinator.isHoldingFreezeFrame, "Effective-start freeze must not re-trigger after resuming")
    }

    func testCrossingFreezeFrameInsideAcceleratedSegmentSeeksExactFrameBeforeHold() async throws {
        let mediaURL = try await makeAudioVideoFixture(duration: 3.0)
        defer { try? FileManager.default.removeItem(at: mediaURL) }

        let project = RecordingProject(
            sourceVideoURL: mediaURL,
            showsCursor: false,
            videoDuration: 3.0,
            videoSize: CGSize(width: 160, height: 120),
            recordingAreaSize: CGSize(width: 160, height: 120),
            speedSegments: [
                SpeedSegment(startTime: 0.0, endTime: 2.0, rate: 2.0),
            ],
            freezeFrameSegments: [
                FreezeFrameSegment(sourceTime: 0.5, duration: 0.35),
            ]
        )
        let services = EditorServiceContainer(
            mediaLoader: { _, _ in .empty },
            liveAudioMixBuilder: { _, _ in nil },
            htmlFrameRasterizer: nil
        )

        let coordinator = EditorCoordinator(project: project, outputFormat: .mp4, services: services)
        defer { coordinator.pause() }

        let initialSeekRevision = coordinator.seekRevision
        coordinator.play(from: 0.1)

        try await waitUntil(timeout: 5.0) {
            coordinator.isHoldingFreezeFrame && coordinator.seekRevision > initialSeekRevision
        }
        XCTAssertTrue(coordinator.isPlaying)
        XCTAssertEqual(coordinator.currentTime, 0.5, accuracy: 1e-4)
        let heldPlayerTime = coordinator.player.currentTime().seconds
        XCTAssertTrue(heldPlayerTime.isFinite)
        XCTAssertLessThan(
            abs(heldPlayerTime - 0.5),
            0.05,
            "Player must seek back to exact freeze timestamp 0.5s before holding, got \(heldPlayerTime)s"
        )
        XCTAssertEqual(coordinator.player.rate, 0.0, accuracy: 1e-4)

        try await waitUntil(timeout: 5.0) { !coordinator.isHoldingFreezeFrame }
        XCTAssertFalse(coordinator.isHoldingFreezeFrame)
        XCTAssertTrue(coordinator.isPlaying)
        XCTAssertGreaterThan(coordinator.player.rate, 0.0)

        try await Task.sleep(for: .milliseconds(120))
        XCTAssertFalse(coordinator.isHoldingFreezeFrame, "Crossed freeze frame must not re-trigger after resuming")
        XCTAssertTrue(coordinator.isPlaying)
    }

    // MARK: - 9. Live Preview Loudness Normalization & Stale Transcription Guard

    func testLiveAudioMixAppliesLoudnessNormalizationBoostAndTargetLevel() async throws {
        // 1. Quiet tone clip (amplitude 0.02, ~-37 dBFS): normalization boosts via MTAudioProcessingTap.
        let quietURL = try await makeAudioVideoFixture(duration: 2.0, toneAmplitude: 0.02)
        defer { try? FileManager.default.removeItem(at: quietURL) }
        let quietAsset = AVURLAsset(url: quietURL)

        let quietUnnormalized = AudioMixSettings(
            systemVolume: 1.0,
            normalizeLoudness: false,
            targetLoudnessDBFS: -14.0
        )
        let quietUnnormalizedRaw = try await AudioAnalysisStore().buildLiveAudioMixThrowing(
            asset: quietAsset,
            settings: quietUnnormalized
        )
        let quietUnnormalizedMix = try XCTUnwrap(quietUnnormalizedRaw)
        XCTAssertEqual(quietUnnormalizedMix.inputParameters.count, 1)
        XCTAssertNil(
            quietUnnormalizedMix.inputParameters[0].audioTapProcessor,
            "Without loudness normalization, unity-gain live mix should not attach a boost tap"
        )

        let quietNormalized = AudioMixSettings(
            systemVolume: 1.0,
            normalizeLoudness: true,
            targetLoudnessDBFS: -14.0
        )
        let quietNormalizedRaw = try await AudioAnalysisStore().buildLiveAudioMixThrowing(
            asset: quietAsset,
            settings: quietNormalized
        )
        let quietNormalizedMix = try XCTUnwrap(quietNormalizedRaw)
        XCTAssertEqual(quietNormalizedMix.inputParameters.count, 1)
        XCTAssertNotNil(
            quietNormalizedMix.inputParameters[0].audioTapProcessor,
            "Enabling loudness normalization on a quiet clip must attach MTAudioProcessingTap to boost live preview"
        )

        // 2. Loud tone clip (amplitude 0.5, ~-9 dBFS): normalization attenuates track volume and
        //    lowering targetLoudnessDBFS lowers volume further.
        let loudURL = try await makeAudioVideoFixture(duration: 2.0, toneAmplitude: 0.5)
        defer { try? FileManager.default.removeItem(at: loudURL) }
        let loudAsset = AVURLAsset(url: loudURL)

        func volumeAtZero(of mix: AVAudioMix) throws -> Float {
            let params = try XCTUnwrap(mix.inputParameters.first)
            var startVol: Float = -1
            var endVol: Float = -1
            XCTAssertTrue(params.getVolumeRamp(for: .zero, startVolume: &startVol, endVolume: &endVol, timeRange: nil))
            return startVol
        }

        let loudUnnormalizedRaw = try await AudioAnalysisStore().buildLiveAudioMixThrowing(
            asset: loudAsset,
            settings: AudioMixSettings(systemVolume: 1.0, normalizeLoudness: false, targetLoudnessDBFS: -18.0)
        )
        let loudUnnormalizedMix = try XCTUnwrap(loudUnnormalizedRaw)
        let loudUnnormalizedVol = try volumeAtZero(of: loudUnnormalizedMix)
        XCTAssertEqual(loudUnnormalizedVol, 1.0, accuracy: 0.01)
        XCTAssertNil(loudUnnormalizedMix.inputParameters[0].audioTapProcessor)

        let loudMinus18Raw = try await AudioAnalysisStore().buildLiveAudioMixThrowing(
            asset: loudAsset,
            settings: AudioMixSettings(systemVolume: 1.0, normalizeLoudness: true, targetLoudnessDBFS: -18.0)
        )
        let loudMinus18Mix = try XCTUnwrap(loudMinus18Raw)
        let loudMinus18Vol = try volumeAtZero(of: loudMinus18Mix)
        XCTAssertLessThan(
            loudMinus18Vol,
            0.6,
            "Normalizing a ~-9 dBFS clip to -18 dBFS must significantly attenuate live preview volume"
        )
        XCTAssertNil(loudMinus18Mix.inputParameters[0].audioTapProcessor)

        let loudMinus24Raw = try await AudioAnalysisStore().buildLiveAudioMixThrowing(
            asset: loudAsset,
            settings: AudioMixSettings(systemVolume: 1.0, normalizeLoudness: true, targetLoudnessDBFS: -24.0)
        )
        let loudMinus24Mix = try XCTUnwrap(loudMinus24Raw)
        let loudMinus24Vol = try volumeAtZero(of: loudMinus24Mix)
        XCTAssertLessThan(
            loudMinus24Vol,
            loudMinus18Vol,
            "Lowering targetLoudnessDBFS from -18 to -24 must produce strictly lower live preview volume"
        )
        XCTAssertNil(loudMinus24Mix.inputParameters[0].audioTapProcessor)
    }

    func testTranscribeAudioRejectsStaleResultAfterSRTImport() async throws {
        let initialCue = SubtitleCue(startTime: 0.0, endTime: 1.0, primaryText: "Initial cue")
        let initialWords = [TranscriptWord(text: "initial", startTime: 0.0, endTime: 0.5)]

        var project = RecordingProject(
            sourceVideoURL: URL(fileURLWithPath: "/tmp/transcribe-srt-stale.mov"),
            showsCursor: false,
            videoDuration: 10.0,
            videoSize: CGSize(width: 160, height: 120),
            recordingAreaSize: CGSize(width: 160, height: 120)
        )
        project.subtitleCues = [initialCue]
        project.subtitleStyle.enabled = false

        let srtURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("capso-w8-transcribe-srt-\(UUID().uuidString).srt")
        defer { try? FileManager.default.removeItem(at: srtURL) }
        let srtText = """
        1
        00:00:01,000 --> 00:00:03,000
        Imported subtitle
        """
        try srtText.write(to: srtURL, atomically: true, encoding: .utf8)

        let gate = AsyncGate()
        let services = EditorServiceContainer(
            mediaLoader: { _, _ in .empty },
            speechPermissionRequester: { true },
            speechTranscriber: { _, locale, _ in
                await gate.enterAndSuspend(callIndex: 0)
                return SpeechTranscriptionResult(
                    words: [TranscriptWord(text: "stale", startTime: 0.2, endTime: 0.8)],
                    cues: [SubtitleCue(startTime: 0.2, endTime: 1.2, primaryText: "Stale transcript")],
                    localeIdentifier: locale.identifier,
                    formattedText: "Stale transcript"
                )
            },
            liveAudioMixBuilder: { _, _ in nil },
            htmlFrameRasterizer: nil
        )

        let coordinator = EditorCoordinator(project: project, outputFormat: .mp4, services: services)
        coordinator.transcriptWords = initialWords

        let transcriptionTask = Task {
            await coordinator.transcribeAudio()
        }
        await gate.waitUntilArrived(callIndex: 0)
        XCTAssertTrue(coordinator.isTranscribing)

        // Import an SRT while transcription is awaiting its result.
        try coordinator.importSRT(from: srtURL)
        let importedCues = coordinator.project.subtitleCues
        XCTAssertEqual(importedCues.map(\.primaryText), ["Imported subtitle"])

        await gate.release(callIndex: 0)
        await transcriptionTask.value
        XCTAssertFalse(coordinator.isTranscribing)

        XCTAssertEqual(
            coordinator.project.subtitleCues,
            importedCues,
            "Stale transcription must not overwrite cues imported while it was running"
        )
        XCTAssertEqual(
            coordinator.transcriptWords,
            initialWords,
            "Rejected stale transcription must leave transcriptWords unchanged"
        )

        // Single undo reverts the SRT import directly (no extra undo snapshot from stale transcription).
        coordinator.undo()
        XCTAssertEqual(coordinator.project.subtitleCues, [initialCue])
    }

    func testTranscribeAudioRejectsStaleResultAfterCueEditAndTranslation() async throws {
        // Case A: Editing an existing cue while transcribeAudio() is awaiting rejects the stale result.
        do {
            let existingCue = SubtitleCue(startTime: 0.5, endTime: 2.0, primaryText: "Original cue")
            let existingWords = [TranscriptWord(text: "original", startTime: 0.5, endTime: 1.0)]

            var project = RecordingProject(
                sourceVideoURL: URL(fileURLWithPath: "/tmp/transcribe-edit-stale.mov"),
                showsCursor: false,
                videoDuration: 10.0,
                videoSize: CGSize(width: 160, height: 120),
                recordingAreaSize: CGSize(width: 160, height: 120)
            )
            project.subtitleCues = [existingCue]
            project.subtitleStyle.enabled = false

            let gate = AsyncGate()
            let services = EditorServiceContainer(
                mediaLoader: { _, _ in .empty },
                speechPermissionRequester: { true },
                speechTranscriber: { _, locale, _ in
                    await gate.enterAndSuspend(callIndex: 0)
                    return SpeechTranscriptionResult(
                        words: [TranscriptWord(text: "stale", startTime: 0.0, endTime: 0.5)],
                        cues: [SubtitleCue(startTime: 0.0, endTime: 1.5, primaryText: "Stale overwrite")],
                        localeIdentifier: locale.identifier,
                        formattedText: "Stale overwrite"
                    )
                },
                liveAudioMixBuilder: { _, _ in nil },
                htmlFrameRasterizer: nil
            )

            let coordinator = EditorCoordinator(project: project, outputFormat: .mp4, services: services)
            coordinator.transcriptWords = existingWords

            let transcriptionTask = Task {
                await coordinator.transcribeAudio()
            }
            await gate.waitUntilArrived(callIndex: 0)

            var editedCue = existingCue
            editedCue.primaryText = "User edited cue"
            coordinator.updateSubtitleCueText(id: existingCue.id, primaryText: editedCue.primaryText)

            await gate.release(callIndex: 0)
            await transcriptionTask.value

            XCTAssertEqual(coordinator.project.subtitleCues, [editedCue])
            XCTAssertFalse(
                coordinator.project.subtitleStyle.enabled,
                "Rejected stale transcription must not mutate subtitleStyle.enabled"
            )
            XCTAssertEqual(coordinator.transcriptWords, existingWords)

            coordinator.undo()
            XCTAssertEqual(coordinator.project.subtitleCues, [existingCue])
        }

        // Case B: Completing translateSubtitles() while transcribeAudio() is awaiting rejects the stale result.
        do {
            let existingCue = SubtitleCue(startTime: 1.0, endTime: 3.0, primaryText: "Hello world")
            let existingWords = [TranscriptWord(text: "hello", startTime: 1.0, endTime: 1.5)]

            var project = RecordingProject(
                sourceVideoURL: URL(fileURLWithPath: "/tmp/transcribe-translate-stale.mov"),
                showsCursor: false,
                videoDuration: 10.0,
                videoSize: CGSize(width: 160, height: 120),
                recordingAreaSize: CGSize(width: 160, height: 120)
            )
            project.subtitleCues = [existingCue]
            project.subtitleStyle.enabled = true
            project.subtitleStyle.showBilingual = false

            let gate = AsyncGate()
            let services = EditorServiceContainer(
                mediaLoader: { _, _ in .empty },
                speechPermissionRequester: { true },
                speechTranscriber: { _, locale, _ in
                    await gate.enterAndSuspend(callIndex: 0)
                    return SpeechTranscriptionResult(
                        words: [TranscriptWord(text: "stale", startTime: 0.0, endTime: 0.4)],
                        cues: [SubtitleCue(startTime: 0.0, endTime: 1.0, primaryText: "Stale replacement")],
                        localeIdentifier: locale.identifier,
                        formattedText: "Stale replacement"
                    )
                },
                bilingualTranslator: { cues, _, _ in
                    cues.map { cue in
                        var copy = cue
                        copy.secondaryText = "你好世界"
                        return copy
                    }
                },
                liveAudioMixBuilder: { _, _ in nil },
                htmlFrameRasterizer: nil
            )

            let coordinator = EditorCoordinator(project: project, outputFormat: .mp4, services: services)
            coordinator.transcriptWords = existingWords

            let transcriptionTask = Task {
                await coordinator.transcribeAudio()
            }
            await gate.waitUntilArrived(callIndex: 0)

            await coordinator.translateSubtitles()
            let translatedCues = coordinator.project.subtitleCues
            XCTAssertEqual(translatedCues.first?.secondaryText, "你好世界")

            await gate.release(callIndex: 0)
            await transcriptionTask.value

            XCTAssertEqual(
                coordinator.project.subtitleCues,
                translatedCues,
                "Stale transcription must not overwrite translated cues"
            )
            XCTAssertEqual(coordinator.transcriptWords, existingWords)

            coordinator.undo()
            XCTAssertEqual(coordinator.project.subtitleCues, [existingCue])
        }
    }

    func testTranscribeAudioAppliesResultWhenNoInterveningSubtitleEdits() async {
        var project = RecordingProject(
            sourceVideoURL: URL(fileURLWithPath: "/tmp/transcribe-clean.mov"),
            showsCursor: false,
            videoDuration: 10.0,
            videoSize: CGSize(width: 160, height: 120),
            recordingAreaSize: CGSize(width: 160, height: 120)
        )
        project.subtitleStyle.enabled = false

        let lateCue = SubtitleCue(startTime: 2.5, endTime: 4.0, primaryText: "Second cue")
        let earlyCue = SubtitleCue(startTime: 0.5, endTime: 2.0, primaryText: "First cue")
        let expectedWords = [
            TranscriptWord(text: "First", startTime: 0.5, endTime: 0.9),
            TranscriptWord(text: "Second", startTime: 2.5, endTime: 2.9),
        ]

        let gate = AsyncGate()
        let services = EditorServiceContainer(
            mediaLoader: { _, _ in .empty },
            speechPermissionRequester: { true },
            speechTranscriber: { _, locale, _ in
                await gate.enterAndSuspend(callIndex: 0)
                return SpeechTranscriptionResult(
                    words: expectedWords,
                    cues: [lateCue, earlyCue],
                    localeIdentifier: locale.identifier,
                    formattedText: "First cue Second cue"
                )
            },
            liveAudioMixBuilder: { _, _ in nil },
            htmlFrameRasterizer: nil
        )

        let coordinator = EditorCoordinator(project: project, outputFormat: .mp4, services: services)
        let transcriptionTask = Task {
            await coordinator.transcribeAudio()
        }
        await gate.waitUntilArrived(callIndex: 0)
        await gate.release(callIndex: 0)
        await transcriptionTask.value

        XCTAssertFalse(coordinator.isTranscribing)
        XCTAssertNil(coordinator.transcriptionError)
        XCTAssertEqual(coordinator.project.subtitleCues, [earlyCue, lateCue])
        XCTAssertEqual(coordinator.transcriptWords, expectedWords)
        XCTAssertTrue(coordinator.project.subtitleStyle.enabled)
    }

    // MARK: - 10. Cut-Boundary Freeze Holds & Undoable Audio/Inspector Bindings

    func testLivePlaybackHoldsFreezeFrameAtCutEndBoundary() async throws {
        let videoURL = try await makeAudioVideoFixture(duration: 4.0)
        defer { try? FileManager.default.removeItem(at: videoURL) }

        let project = RecordingProject(
            sourceVideoURL: videoURL,
            showsCursor: false,
            videoDuration: 4.0,
            videoSize: CGSize(width: 160, height: 120),
            recordingAreaSize: CGSize(width: 160, height: 120),
            trimRegions: [
                TrimRegion(startTime: 0.5, endTime: 1.5),
            ],
            freezeFrameSegments: [
                FreezeFrameSegment(sourceTime: 1.5, duration: 0.3),
            ]
        )
        let services = EditorServiceContainer(
            mediaLoader: { _, _ in .empty },
            liveAudioMixBuilder: { _, _ in nil },
            htmlFrameRasterizer: nil
        )

        let coordinator = EditorCoordinator(project: project, outputFormat: .mp4, services: services)
        defer { coordinator.pause() }

        let initialSeekRevision = coordinator.seekRevision
        coordinator.play(from: 0.2)

        try await waitUntil(timeout: 5.0) {
            coordinator.isHoldingFreezeFrame && coordinator.seekRevision > initialSeekRevision
        }
        XCTAssertTrue(coordinator.isPlaying)
        XCTAssertEqual(coordinator.currentTime, 1.5, accuracy: 1e-4)
        let heldPlayerTime = coordinator.player.currentTime().seconds
        XCTAssertTrue(heldPlayerTime.isFinite)
        XCTAssertLessThan(
            abs(heldPlayerTime - 1.5),
            0.05,
            "Player must hold at cut-end freeze timestamp 1.5s, got \(heldPlayerTime)s"
        )
        XCTAssertEqual(coordinator.player.rate, 0.0, accuracy: 1e-4)

        try await waitUntil(timeout: 5.0) { !coordinator.isHoldingFreezeFrame }
        XCTAssertFalse(coordinator.isHoldingFreezeFrame)
        XCTAssertTrue(coordinator.isPlaying)
        XCTAssertGreaterThan(coordinator.player.rate, 0.0)

        try await waitUntil(timeout: 2.0) { coordinator.player.currentTime().seconds > 1.5 }
        XCTAssertFalse(coordinator.isHoldingFreezeFrame, "Cut-end freeze must not re-trigger after resuming")
        XCTAssertTrue(coordinator.isPlaying)
        XCTAssertGreaterThan(coordinator.player.currentTime().seconds, 1.5)
    }

    func testLivePlaybackHoldsFreezeFrameAtCutStartBoundaryThenSkipsCut() async throws {
        let videoURL = try await makeAudioVideoFixture(duration: 4.0)
        defer { try? FileManager.default.removeItem(at: videoURL) }

        let project = RecordingProject(
            sourceVideoURL: videoURL,
            showsCursor: false,
            videoDuration: 4.0,
            videoSize: CGSize(width: 160, height: 120),
            recordingAreaSize: CGSize(width: 160, height: 120),
            trimRegions: [
                TrimRegion(startTime: 0.5, endTime: 1.5),
            ],
            freezeFrameSegments: [
                FreezeFrameSegment(sourceTime: 0.5, duration: 0.25),
            ]
        )
        let services = EditorServiceContainer(
            mediaLoader: { _, _ in .empty },
            liveAudioMixBuilder: { _, _ in nil },
            htmlFrameRasterizer: nil
        )

        let coordinator = EditorCoordinator(project: project, outputFormat: .mp4, services: services)
        defer { coordinator.pause() }

        let initialSeekRevision = coordinator.seekRevision
        coordinator.play(from: 0.2)

        try await waitUntil(timeout: 5.0) {
            coordinator.isHoldingFreezeFrame && coordinator.seekRevision > initialSeekRevision
        }
        XCTAssertTrue(coordinator.isPlaying)
        XCTAssertEqual(coordinator.currentTime, 0.5, accuracy: 1e-4)
        let heldPlayerTime = coordinator.player.currentTime().seconds
        XCTAssertTrue(heldPlayerTime.isFinite)
        XCTAssertLessThan(
            abs(heldPlayerTime - 0.5),
            0.05,
            "Player must hold at cut-start freeze timestamp 0.5s, got \(heldPlayerTime)s"
        )
        XCTAssertEqual(coordinator.player.rate, 0.0, accuracy: 1e-4)

        try await waitUntil(timeout: 5.0) { !coordinator.isHoldingFreezeFrame }
        XCTAssertFalse(coordinator.isHoldingFreezeFrame)
        XCTAssertTrue(coordinator.isPlaying)
        XCTAssertGreaterThan(coordinator.player.rate, 0.0)
        XCTAssertGreaterThanOrEqual(coordinator.currentTime, 1.5 - 1e-4)
        let resumedPlayerTime = coordinator.player.currentTime().seconds
        XCTAssertTrue(resumedPlayerTime.isFinite)
        XCTAssertGreaterThanOrEqual(
            resumedPlayerTime,
            1.45,
            "Resuming from cut-start freeze must jump past [0.5, 1.5] cut, got \(resumedPlayerTime)s"
        )

        try await waitUntil(timeout: 2.0) { coordinator.player.currentTime().seconds > 1.5 }
        XCTAssertFalse(coordinator.isHoldingFreezeFrame)
        XCTAssertTrue(coordinator.isPlaying)
        XCTAssertGreaterThan(coordinator.player.currentTime().seconds, 1.5)
    }

    func testLivePlaybackHoldsFreezeFramesAtBothCutBoundariesInOrder() async throws {
        let videoURL = try await makeAudioVideoFixture(duration: 4.0)
        defer { try? FileManager.default.removeItem(at: videoURL) }

        let project = RecordingProject(
            sourceVideoURL: videoURL,
            showsCursor: false,
            videoDuration: 4.0,
            videoSize: CGSize(width: 160, height: 120),
            recordingAreaSize: CGSize(width: 160, height: 120),
            trimRegions: [
                TrimRegion(startTime: 0.5, endTime: 1.5),
            ],
            freezeFrameSegments: [
                FreezeFrameSegment(sourceTime: 0.5, duration: 0.2),
                FreezeFrameSegment(sourceTime: 1.5, duration: 0.25),
            ]
        )
        let services = EditorServiceContainer(
            mediaLoader: { _, _ in .empty },
            liveAudioMixBuilder: { _, _ in nil },
            htmlFrameRasterizer: nil
        )

        let coordinator = EditorCoordinator(project: project, outputFormat: .mp4, services: services)
        defer { coordinator.pause() }

        let initialSeekRevision = coordinator.seekRevision
        coordinator.play(from: 0.2)

        // First hold: cut-start boundary at 0.5s.
        try await waitUntil(timeout: 5.0) {
            coordinator.isHoldingFreezeFrame && coordinator.seekRevision > initialSeekRevision
        }
        XCTAssertTrue(coordinator.isPlaying)
        XCTAssertEqual(coordinator.currentTime, 0.5, accuracy: 1e-4)
        let firstHeldTime = coordinator.player.currentTime().seconds
        XCTAssertTrue(firstHeldTime.isFinite)
        XCTAssertLessThan(abs(firstHeldTime - 0.5), 0.05)
        XCTAssertEqual(coordinator.player.rate, 0.0, accuracy: 1e-4)

        // Second hold: transitions directly across cut [0.5, 1.5] to cut-end freeze at 1.5s.
        let revisionAtFirstHold = coordinator.seekRevision
        try await waitUntil(timeout: 5.0) {
            coordinator.isHoldingFreezeFrame
                && coordinator.seekRevision > revisionAtFirstHold
                && abs(coordinator.currentTime - 1.5) < 1e-4
        }
        XCTAssertTrue(coordinator.isPlaying)
        let secondHeldTime = coordinator.player.currentTime().seconds
        XCTAssertTrue(secondHeldTime.isFinite)
        XCTAssertLessThan(abs(secondHeldTime - 1.5), 0.05)
        XCTAssertEqual(coordinator.player.rate, 0.0, accuracy: 1e-4)

        // After second hold completes, playback resumes cleanly past 1.5s.
        try await waitUntil(timeout: 5.0) { !coordinator.isHoldingFreezeFrame }
        XCTAssertFalse(coordinator.isHoldingFreezeFrame)
        XCTAssertTrue(coordinator.isPlaying)
        XCTAssertGreaterThan(coordinator.player.rate, 0.0)
        XCTAssertGreaterThanOrEqual(coordinator.player.currentTime().seconds, 1.45)

        try await waitUntil(timeout: 2.0) { coordinator.player.currentTime().seconds > 1.5 }
        XCTAssertFalse(coordinator.isHoldingFreezeFrame)
        XCTAssertTrue(coordinator.isPlaying)
        XCTAssertGreaterThan(coordinator.player.currentTime().seconds, 1.5)
    }

    func testLivePlaybackHoldsStackedFreezeFramesAtInteriorTimestamp() async throws {
        let videoURL = try await makeAudioVideoFixture(duration: 4.0)
        defer { try? FileManager.default.removeItem(at: videoURL) }

        let project = RecordingProject(
            sourceVideoURL: videoURL,
            showsCursor: false,
            videoDuration: 4.0,
            videoSize: CGSize(width: 160, height: 120),
            recordingAreaSize: CGSize(width: 160, height: 120),
            freezeFrameSegments: [
                FreezeFrameSegment(sourceTime: 0.5, duration: 0.25),
                FreezeFrameSegment(sourceTime: 0.5, duration: 0.35),
            ]
        )
        let services = EditorServiceContainer(
            mediaLoader: { _, _ in .empty },
            liveAudioMixBuilder: { _, _ in nil },
            htmlFrameRasterizer: nil
        )

        let coordinator = EditorCoordinator(project: project, outputFormat: .mp4, services: services)
        defer { coordinator.pause() }

        let initialSeekRevision = coordinator.seekRevision
        coordinator.play(from: 0.2)

        try await waitUntil(timeout: 5.0) {
            coordinator.isHoldingFreezeFrame && coordinator.seekRevision > initialSeekRevision
        }
        let holdEnteredAt = ContinuousClock.now
        let revisionAtFirstHold = coordinator.seekRevision
        XCTAssertTrue(coordinator.isPlaying)
        XCTAssertEqual(coordinator.currentTime, 0.5, accuracy: 1e-4)
        XCTAssertEqual(coordinator.player.rate, 0.0, accuracy: 1e-4)

        // Stay continuously held past the first 0.25s freeze (0.35s after entering hold; combined is 0.60s).
        let midHoldDeadline = holdEnteredAt.advanced(by: .milliseconds(350))
        while ContinuousClock.now < midHoldDeadline {
            XCTAssertTrue(
                coordinator.isHoldingFreezeFrame,
                "Stacked freeze frames at 0.5s must remain continuously held past the first 0.25s segment"
            )
            XCTAssertEqual(coordinator.player.rate, 0.0, accuracy: 1e-4)
            try await Task.sleep(for: .milliseconds(15))
        }
        XCTAssertTrue(coordinator.isHoldingFreezeFrame)
        XCTAssertEqual(coordinator.currentTime, 0.5, accuracy: 1e-4)

        try await waitUntil(timeout: 5.0) { !coordinator.isHoldingFreezeFrame }
        let totalHoldDuration = holdEnteredAt.duration(to: .now)
        let totalHoldSeconds = Double(totalHoldDuration.components.seconds)
            + Double(totalHoldDuration.components.attoseconds) / 1e18
        XCTAssertGreaterThanOrEqual(
            totalHoldSeconds,
            0.55,
            "Stacked freezes (0.25s + 0.35s) must hold for combined duration, got \(totalHoldSeconds)s"
        )
        XCTAssertGreaterThan(
            coordinator.seekRevision,
            revisionAtFirstHold,
            "Second stacked freeze at 0.5s must have triggered before resuming"
        )
        XCTAssertFalse(coordinator.isHoldingFreezeFrame)
        XCTAssertTrue(coordinator.isPlaying)
        XCTAssertGreaterThan(coordinator.player.rate, 0.0)

        try await waitUntil(timeout: 2.0) { coordinator.player.currentTime().seconds > 0.5 }
        XCTAssertFalse(coordinator.isHoldingFreezeFrame, "Stacked freezes must not re-trigger after resuming")
        XCTAssertTrue(coordinator.isPlaying)
        XCTAssertGreaterThan(coordinator.player.currentTime().seconds, 0.5)
    }

    func testLivePlaybackHoldsStackedFreezeFramesAtPlaybackStart() async throws {
        let videoURL = try await makeAudioVideoFixture(duration: 4.0)
        defer { try? FileManager.default.removeItem(at: videoURL) }

        let project = RecordingProject(
            sourceVideoURL: videoURL,
            showsCursor: false,
            videoDuration: 4.0,
            videoSize: CGSize(width: 160, height: 120),
            recordingAreaSize: CGSize(width: 160, height: 120),
            freezeFrameSegments: [
                FreezeFrameSegment(sourceTime: 0.0, duration: 0.20),
                FreezeFrameSegment(sourceTime: 0.0, duration: 0.25),
            ]
        )
        let services = EditorServiceContainer(
            mediaLoader: { _, _ in .empty },
            liveAudioMixBuilder: { _, _ in nil },
            htmlFrameRasterizer: nil
        )

        let coordinator = EditorCoordinator(project: project, outputFormat: .mp4, services: services)
        defer { coordinator.pause() }

        let initialSeekRevision = coordinator.seekRevision
        coordinator.play()

        try await waitUntil(timeout: 5.0) {
            coordinator.isHoldingFreezeFrame && coordinator.seekRevision > initialSeekRevision
        }
        let holdEnteredAt = ContinuousClock.now
        let revisionAtFirstHold = coordinator.seekRevision
        XCTAssertTrue(coordinator.isPlaying)
        XCTAssertEqual(coordinator.currentTime, 0.0, accuracy: 1e-4)
        XCTAssertEqual(coordinator.player.rate, 0.0, accuracy: 1e-4)

        // Stay continuously held past the first 0.20s freeze (0.28s after entering hold; combined is 0.45s).
        let midHoldDeadline = holdEnteredAt.advanced(by: .milliseconds(280))
        while ContinuousClock.now < midHoldDeadline {
            XCTAssertTrue(
                coordinator.isHoldingFreezeFrame,
                "Stacked freeze frames at 0.0s must remain continuously held past the first 0.20s segment"
            )
            XCTAssertEqual(coordinator.player.rate, 0.0, accuracy: 1e-4)
            try await Task.sleep(for: .milliseconds(15))
        }
        XCTAssertTrue(coordinator.isHoldingFreezeFrame)
        XCTAssertEqual(coordinator.currentTime, 0.0, accuracy: 1e-4)

        try await waitUntil(timeout: 5.0) { !coordinator.isHoldingFreezeFrame }
        let totalHoldDuration = holdEnteredAt.duration(to: .now)
        let totalHoldSeconds = Double(totalHoldDuration.components.seconds)
            + Double(totalHoldDuration.components.attoseconds) / 1e18
        XCTAssertGreaterThanOrEqual(
            totalHoldSeconds,
            0.40,
            "Stacked freezes at 0.0s (0.20s + 0.25s) must hold for combined duration, got \(totalHoldSeconds)s"
        )
        XCTAssertGreaterThan(
            coordinator.seekRevision,
            revisionAtFirstHold,
            "Second stacked freeze at 0.0s must have triggered before resuming"
        )
        XCTAssertFalse(coordinator.isHoldingFreezeFrame)
        XCTAssertTrue(coordinator.isPlaying)
        XCTAssertGreaterThan(coordinator.player.rate, 0.0)

        try await waitUntil(timeout: 2.0) { coordinator.player.currentTime().seconds > 0.0 }
        XCTAssertFalse(coordinator.isHoldingFreezeFrame, "Stacked start freezes must not re-trigger after resuming")
        XCTAssertTrue(coordinator.isPlaying)
        XCTAssertGreaterThan(coordinator.player.currentTime().seconds, 0.0)
    }

    func testLivePlaybackHoldsTerminalFreezeFrameAtVideoEndAndIgnoresEndNotification() async throws {
        let videoURL = try await makeAudioVideoFixture(duration: 1.5)
        defer { try? FileManager.default.removeItem(at: videoURL) }

        let project = RecordingProject(
            sourceVideoURL: videoURL,
            showsCursor: false,
            videoDuration: 1.5,
            videoSize: CGSize(width: 160, height: 120),
            recordingAreaSize: CGSize(width: 160, height: 120)
        )
        let services = EditorServiceContainer(
            mediaLoader: { _, _ in .empty },
            liveAudioMixBuilder: { _, _ in nil },
            htmlFrameRasterizer: nil
        )

        let coordinator = EditorCoordinator(project: project, outputFormat: .mp4, services: services)
        defer { coordinator.pause() }

        coordinator.addFreezeFrame(at: 1.5, duration: 0.35)
        XCTAssertEqual(coordinator.effectiveEndTime, 1.5, accuracy: 1e-4)

        // 1. Play into the terminal freeze at duration (1.5s) and verify an end notification during
        //    the hold does not cancel it.
        let initialSeekRevision = coordinator.seekRevision
        coordinator.play(from: 1.1)

        try await waitUntil(timeout: 5.0) {
            coordinator.isHoldingFreezeFrame && coordinator.seekRevision > initialSeekRevision
        }
        let holdEnteredAt = ContinuousClock.now
        XCTAssertTrue(coordinator.isPlaying)
        XCTAssertEqual(coordinator.currentTime, 1.5, accuracy: 1e-4)
        XCTAssertEqual(coordinator.player.rate, 0.0, accuracy: 1e-4)

        // Simulate AVPlayerItemDidPlayToEndTime firing while the terminal freeze hold is active.
        NotificationCenter.default.post(name: .AVPlayerItemDidPlayToEndTime, object: coordinator.playerItem)
        try await Task.sleep(for: .milliseconds(60))
        XCTAssertTrue(
            coordinator.isHoldingFreezeFrame,
            "AVPlayerItemDidPlayToEndTime must not cancel an active terminal freeze hold"
        )
        XCTAssertTrue(coordinator.isPlaying)
        XCTAssertEqual(coordinator.currentTime, 1.5, accuracy: 1e-4)
        XCTAssertEqual(coordinator.player.rate, 0.0, accuracy: 1e-4)

        try await waitUntil(timeout: 5.0) {
            !coordinator.isHoldingFreezeFrame && !coordinator.isPlaying
        }
        let holdElapsed = holdEnteredAt.duration(to: .now)
        let holdSeconds = Double(holdElapsed.components.seconds)
            + Double(holdElapsed.components.attoseconds) / 1e18
        XCTAssertGreaterThanOrEqual(
            holdSeconds,
            0.30,
            "Terminal freeze at 1.5s (0.35s) must complete its hold before pausing, got \(holdSeconds)s"
        )
        XCTAssertFalse(coordinator.isHoldingFreezeFrame)
        XCTAssertFalse(coordinator.isPlaying)
        XCTAssertEqual(coordinator.currentTime, 1.5, accuracy: 1e-4)
        XCTAssertEqual(coordinator.player.rate, 0.0, accuracy: 1e-4)

        // 2. If AVPlayerItemDidPlayToEndTime arrives before the periodic observer crosses
        //    effectiveEndTime - 0.03, setupEndObserver must still trigger the pending terminal freeze.
        let secondSeekRevision = coordinator.seekRevision
        coordinator.play(from: 0.8)
        try await waitUntil(timeout: 5.0) {
            coordinator.isPlaying && !coordinator.isHoldingFreezeFrame
        }
        NotificationCenter.default.post(name: .AVPlayerItemDidPlayToEndTime, object: coordinator.playerItem)

        try await waitUntil(timeout: 5.0) {
            coordinator.isHoldingFreezeFrame && coordinator.seekRevision > secondSeekRevision
        }
        let secondHoldEnteredAt = ContinuousClock.now
        XCTAssertTrue(coordinator.isPlaying)
        XCTAssertEqual(coordinator.currentTime, 1.5, accuracy: 1e-4)
        XCTAssertEqual(coordinator.player.rate, 0.0, accuracy: 1e-4)

        try await waitUntil(timeout: 5.0) {
            !coordinator.isHoldingFreezeFrame && !coordinator.isPlaying
        }
        let secondHoldElapsed = secondHoldEnteredAt.duration(to: .now)
        let secondHoldSeconds = Double(secondHoldElapsed.components.seconds)
            + Double(secondHoldElapsed.components.attoseconds) / 1e18
        XCTAssertGreaterThanOrEqual(
            secondHoldSeconds,
            0.30,
            "End-notification terminal freeze (0.35s) must hold before pausing, got \(secondHoldSeconds)s"
        )
        XCTAssertFalse(coordinator.isHoldingFreezeFrame)
        XCTAssertFalse(coordinator.isPlaying)
        XCTAssertEqual(coordinator.currentTime, 1.5, accuracy: 1e-4)
    }

    func testLivePlaybackHoldsTerminalFreezeFrameAtTailTrimEffectiveEndTime() async throws {
        let videoURL = try await makeAudioVideoFixture(duration: 2.5)
        defer { try? FileManager.default.removeItem(at: videoURL) }

        let project = RecordingProject(
            sourceVideoURL: videoURL,
            showsCursor: false,
            videoDuration: 2.5,
            videoSize: CGSize(width: 160, height: 120),
            recordingAreaSize: CGSize(width: 160, height: 120)
        )
        let services = EditorServiceContainer(
            mediaLoader: { _, _ in .empty },
            liveAudioMixBuilder: { _, _ in nil },
            htmlFrameRasterizer: nil
        )

        let coordinator = EditorCoordinator(project: project, outputFormat: .mp4, services: services)
        defer { coordinator.pause() }

        coordinator.setTailTrim(to: 1.5)
        XCTAssertEqual(coordinator.effectiveEndTime, 1.5, accuracy: 1e-4)
        coordinator.addFreezeFrame(at: 1.5, duration: 0.3)

        let initialSeekRevision = coordinator.seekRevision
        coordinator.play(from: 1.1)

        try await waitUntil(timeout: 5.0) {
            coordinator.isHoldingFreezeFrame && coordinator.seekRevision > initialSeekRevision
        }
        let holdEnteredAt = ContinuousClock.now
        XCTAssertTrue(coordinator.isPlaying)
        XCTAssertEqual(coordinator.currentTime, 1.5, accuracy: 1e-4)
        XCTAssertEqual(coordinator.player.rate, 0.0, accuracy: 1e-4)

        try await waitUntil(timeout: 5.0) {
            !coordinator.isHoldingFreezeFrame && !coordinator.isPlaying
        }
        let holdElapsed = holdEnteredAt.duration(to: .now)
        let holdSeconds = Double(holdElapsed.components.seconds)
            + Double(holdElapsed.components.attoseconds) / 1e18
        XCTAssertGreaterThanOrEqual(
            holdSeconds,
            0.25,
            "Tail-trimmed terminal freeze at 1.5s (0.3s) must complete its hold before pausing, got \(holdSeconds)s"
        )
        XCTAssertFalse(coordinator.isHoldingFreezeFrame)
        XCTAssertFalse(coordinator.isPlaying)
        XCTAssertEqual(coordinator.currentTime, 1.5, accuracy: 1e-4)
        XCTAssertEqual(coordinator.player.rate, 0.0, accuracy: 1e-4)
    }

    func testSeekCancelsFreezeHoldAndResumesPlayback() async throws {
        let videoURL = try await makeAudioVideoFixture(duration: 3.0)
        defer { try? FileManager.default.removeItem(at: videoURL) }

        let project = RecordingProject(
            sourceVideoURL: videoURL,
            showsCursor: false,
            videoDuration: 3.0,
            videoSize: CGSize(width: 160, height: 120),
            recordingAreaSize: CGSize(width: 160, height: 120)
        )
        let services = EditorServiceContainer(
            mediaLoader: { _, _ in .empty },
            liveAudioMixBuilder: { _, _ in nil },
            htmlFrameRasterizer: nil
        )

        let coordinator = EditorCoordinator(project: project, outputFormat: .mp4, services: services)
        defer { coordinator.pause() }

        coordinator.addFreezeFrame(at: 0.0, duration: 2.0)

        let initialSeekRevision = coordinator.seekRevision
        coordinator.play()

        try await waitUntil(timeout: 5.0) {
            coordinator.isHoldingFreezeFrame
                && coordinator.isPlaying
                && coordinator.player.rate == 0
                && coordinator.seekRevision > initialSeekRevision
        }

        // Simulate clicking a marker or subtitle timestamp directly during an active freeze hold.
        let seekRevisionBeforeJump = coordinator.seekRevision
        coordinator.seek(to: 1.0, exact: true)

        try await waitUntil(timeout: 5.0) {
            coordinator.seekRevision > seekRevisionBeforeJump
                && !coordinator.isHoldingFreezeFrame
                && coordinator.player.rate > 0
        }

        XCTAssertFalse(coordinator.isHoldingFreezeFrame)
        XCTAssertTrue(coordinator.isPlaying)
        XCTAssertGreaterThan(coordinator.player.rate, 0.0)
        let resumedTime = coordinator.player.currentTime().seconds
        XCTAssertLessThan(
            abs(resumedTime - 1.0),
            0.35,
            "Playback must resume near seek target 1.0s after cancelling freeze hold, got \(resumedTime)s"
        )

        // Verify playback continues moving forward from 1.0s.
        try await waitUntil(timeout: 5.0) {
            coordinator.player.currentTime().seconds > resumedTime + 0.05
        }
        XCTAssertTrue(coordinator.isPlaying)
        XCTAssertFalse(coordinator.isHoldingFreezeFrame)
        XCTAssertGreaterThan(coordinator.player.rate, 0.0)
    }

    func testSeekDuringFreezeHoldOntoAnotherFreezeTimestampHoldsThenResumes() async throws {
        let videoURL = try await makeAudioVideoFixture(duration: 3.0)
        defer { try? FileManager.default.removeItem(at: videoURL) }

        let project = RecordingProject(
            sourceVideoURL: videoURL,
            showsCursor: false,
            videoDuration: 3.0,
            videoSize: CGSize(width: 160, height: 120),
            recordingAreaSize: CGSize(width: 160, height: 120)
        )
        let services = EditorServiceContainer(
            mediaLoader: { _, _ in .empty },
            liveAudioMixBuilder: { _, _ in nil },
            htmlFrameRasterizer: nil
        )

        let coordinator = EditorCoordinator(project: project, outputFormat: .mp4, services: services)
        defer { coordinator.pause() }

        coordinator.addFreezeFrame(at: 0.0, duration: 2.0)
        coordinator.addFreezeFrame(at: 1.5, duration: 0.3)

        let initialSeekRevision = coordinator.seekRevision
        coordinator.play()

        try await waitUntil(timeout: 5.0) {
            coordinator.isHoldingFreezeFrame
                && coordinator.isPlaying
                && coordinator.player.rate == 0
                && coordinator.seekRevision > initialSeekRevision
        }

        // Seek directly from the 0.0s freeze hold onto the 1.5s freeze timestamp.
        let seekRevisionBeforeJump = coordinator.seekRevision
        coordinator.seek(to: 1.5, exact: true)

        try await waitUntil(timeout: 5.0) {
            coordinator.isHoldingFreezeFrame
                && abs(coordinator.currentTime - 1.5) < 0.05
                && coordinator.seekRevision >= seekRevisionBeforeJump + 2
        }
        let targetHoldEnteredAt = ContinuousClock.now
        XCTAssertTrue(coordinator.isHoldingFreezeFrame)
        XCTAssertTrue(coordinator.isPlaying)
        XCTAssertEqual(coordinator.currentTime, 1.5, accuracy: 0.05)
        XCTAssertEqual(coordinator.player.rate, 0.0, accuracy: 1e-4)
        XCTAssertEqual(coordinator.player.currentTime().seconds, 1.5, accuracy: 0.1)

        // After the 0.3s hold completes, playback resumes cleanly past 1.5s.
        try await waitUntil(timeout: 5.0) {
            !coordinator.isHoldingFreezeFrame && coordinator.player.rate > 0
        }
        let holdElapsed = targetHoldEnteredAt.duration(to: .now)
        let holdSeconds = Double(holdElapsed.components.seconds)
            + Double(holdElapsed.components.attoseconds) / 1e18
        XCTAssertGreaterThanOrEqual(
            holdSeconds,
            0.25,
            "Target freeze at 1.5s (0.3s) must hold before resuming, got \(holdSeconds)s"
        )
        XCTAssertFalse(coordinator.isHoldingFreezeFrame)
        XCTAssertTrue(coordinator.isPlaying)
        XCTAssertGreaterThan(coordinator.player.rate, 0.0)

        try await waitUntil(timeout: 5.0) {
            coordinator.player.currentTime().seconds > 1.55
        }
        XCTAssertFalse(coordinator.isHoldingFreezeFrame, "Target freeze at 1.5s must not re-trigger after resuming")
        XCTAssertTrue(coordinator.isPlaying)
    }

    func testPauseBeforeSeekDuringFreezeHoldSettlesKeepsPlaybackPaused() async throws {
        let videoURL = try await makeAudioVideoFixture(duration: 3.0)
        defer { try? FileManager.default.removeItem(at: videoURL) }

        let project = RecordingProject(
            sourceVideoURL: videoURL,
            showsCursor: false,
            videoDuration: 3.0,
            videoSize: CGSize(width: 160, height: 120),
            recordingAreaSize: CGSize(width: 160, height: 120)
        )
        let services = EditorServiceContainer(
            mediaLoader: { _, _ in .empty },
            liveAudioMixBuilder: { _, _ in nil },
            htmlFrameRasterizer: nil
        )

        let coordinator = EditorCoordinator(project: project, outputFormat: .mp4, services: services)
        defer { coordinator.pause() }

        coordinator.addFreezeFrame(at: 0.0, duration: 2.0)

        let initialSeekRevision = coordinator.seekRevision
        coordinator.play()

        try await waitUntil(timeout: 5.0) {
            coordinator.isHoldingFreezeFrame
                && coordinator.isPlaying
                && coordinator.player.rate == 0
                && coordinator.seekRevision > initialSeekRevision
        }

        // Seek during freeze hold, then immediately pause before the seek settles.
        let seekRevisionBeforeJump = coordinator.seekRevision
        coordinator.seek(to: 1.0, exact: true)
        coordinator.pause()

        try await waitUntil(timeout: 5.0) {
            coordinator.seekRevision > seekRevisionBeforeJump
        }
        try await Task.sleep(for: .milliseconds(150))

        XCTAssertFalse(coordinator.isPlaying)
        XCTAssertFalse(coordinator.isHoldingFreezeFrame)
        XCTAssertEqual(coordinator.player.rate, 0.0, accuracy: 1e-4)
        XCTAssertEqual(coordinator.player.currentTime().seconds, 1.0, accuracy: 0.1)
    }

    func testAudioSliderDragCoalescesIntoSingleUndoStepAndClearsRedoHistory() {
        let project = RecordingProject(
            sourceVideoURL: URL(fileURLWithPath: "/tmp/audio-undo-drag.mov"),
            showsCursor: false,
            videoDuration: 5.0,
            videoSize: CGSize(width: 160, height: 120),
            recordingAreaSize: CGSize(width: 160, height: 120)
        )
        let services = EditorServiceContainer(
            mediaLoader: { _, _ in .empty },
            liveAudioMixBuilder: { _, _ in nil },
            htmlFrameRasterizer: nil
        )
        let coordinator = EditorCoordinator(project: project, outputFormat: .mp4, services: services)

        // Seed redo history from an earlier undone edit.
        coordinator.addMarker(at: 1.0, label: "Earlier")
        XCTAssertTrue(coordinator.canUndo)
        coordinator.undo()
        XCTAssertFalse(coordinator.canUndo)
        XCTAssertTrue(coordinator.canRedo)
        XCTAssertEqual(coordinator.project.audioMix.systemVolume, 1.0, accuracy: 1e-6)

        // Simulate continuous slider drag: 1.0 -> 0.5 -> 1.2 -> 1.6.
        let volumeBinding = coordinator.coalescedUndoBinding(\.audioMix.systemVolume)
        coordinator.handleUndoableSliderEditingChanged(true)
        volumeBinding.wrappedValue = 0.5
        volumeBinding.wrappedValue = 1.2
        volumeBinding.wrappedValue = 1.6
        coordinator.handleUndoableSliderEditingChanged(false)

        XCTAssertEqual(coordinator.project.audioMix.systemVolume, 1.6, accuracy: 1e-6)
        XCTAssertTrue(coordinator.canUndo)
        XCTAssertFalse(coordinator.canRedo, "Committed slider drag must clear stale redo history")

        // Single undo restores the pre-drag volume (1.0) directly.
        coordinator.undo()
        XCTAssertEqual(coordinator.project.audioMix.systemVolume, 1.0, accuracy: 1e-6)
        XCTAssertFalse(coordinator.canUndo, "Entire drag must collapse into exactly one undo entry")
        XCTAssertTrue(coordinator.canRedo)

        // Redo restores the final dragged value (1.6).
        coordinator.redo()
        XCTAssertEqual(coordinator.project.audioMix.systemVolume, 1.6, accuracy: 1e-6)
        XCTAssertTrue(coordinator.canUndo)
        XCTAssertFalse(coordinator.canRedo)
    }

    func testNoOpSliderClickReleasePreservesUndoAndRedoStacks() {
        let project = RecordingProject(
            sourceVideoURL: URL(fileURLWithPath: "/tmp/audio-undo-noop.mov"),
            showsCursor: false,
            videoDuration: 5.0,
            videoSize: CGSize(width: 160, height: 120),
            recordingAreaSize: CGSize(width: 160, height: 120)
        )
        let services = EditorServiceContainer(
            mediaLoader: { _, _ in .empty },
            liveAudioMixBuilder: { _, _ in nil },
            htmlFrameRasterizer: nil
        )
        let coordinator = EditorCoordinator(project: project, outputFormat: .mp4, services: services)

        // Seed redo history so we can verify it is not discarded by a no-op click/release.
        coordinator.addMarker(at: 2.0, label: "Keep redo")
        coordinator.undo()
        XCTAssertFalse(coordinator.canUndo)
        XCTAssertTrue(coordinator.canRedo)

        // Click and release without changing value.
        coordinator.handleUndoableSliderEditingChanged(true)
        coordinator.handleUndoableSliderEditingChanged(false)

        XCTAssertFalse(coordinator.canUndo, "No-op slider click/release must not push an undo entry")
        XCTAssertTrue(coordinator.canRedo, "No-op slider click/release must preserve existing redo history")

        // Dragging away and returning to the exact baseline value before release is also a no-op.
        let volumeBinding = coordinator.coalescedUndoBinding(\.audioMix.systemVolume)
        coordinator.handleUndoableSliderEditingChanged(true)
        volumeBinding.wrappedValue = 1.4
        volumeBinding.wrappedValue = 1.0
        coordinator.handleUndoableSliderEditingChanged(false)

        XCTAssertFalse(coordinator.canUndo)
        XCTAssertTrue(coordinator.canRedo)
    }

    func testDirectAudioBindingStepAndDiscreteTogglesRecordUndoAndClearRedo() {
        let project = RecordingProject(
            sourceVideoURL: URL(fileURLWithPath: "/tmp/audio-undo-discrete.mov"),
            showsCursor: false,
            videoDuration: 5.0,
            videoSize: CGSize(width: 160, height: 120),
            recordingAreaSize: CGSize(width: 160, height: 120)
        )
        let services = EditorServiceContainer(
            mediaLoader: { _, _ in .empty },
            liveAudioMixBuilder: { _, _ in nil },
            htmlFrameRasterizer: nil
        )
        let coordinator = EditorCoordinator(project: project, outputFormat: .mp4, services: services)

        // 1. Direct non-drag slider step (e.g. keyboard/accessibility) on microphoneVolume.
        coordinator.addMarker(at: 1.0, label: "Redo seed 1")
        coordinator.undo()
        XCTAssertTrue(coordinator.canRedo)

        let micBinding = coordinator.coalescedUndoBinding(\.audioMix.microphoneVolume)
        micBinding.wrappedValue = 0.65
        XCTAssertEqual(coordinator.project.audioMix.microphoneVolume, 0.65, accuracy: 1e-6)
        XCTAssertTrue(coordinator.canUndo)
        XCTAssertFalse(coordinator.canRedo, "Direct non-drag slider step must clear redo history")

        coordinator.undo()
        XCTAssertEqual(coordinator.project.audioMix.microphoneVolume, 1.0, accuracy: 1e-6)
        coordinator.redo()
        XCTAssertEqual(coordinator.project.audioMix.microphoneVolume, 0.65, accuracy: 1e-6)

        // 2. Discrete toggle via undoableBinding for duckingEnabled.
        coordinator.undo()
        XCTAssertTrue(coordinator.canRedo)
        let duckingBinding = coordinator.undoableBinding(\.audioMix.duckingEnabled)
        duckingBinding.wrappedValue = true
        XCTAssertTrue(coordinator.project.audioMix.duckingEnabled)
        XCTAssertTrue(coordinator.canUndo)
        XCTAssertFalse(coordinator.canRedo)

        coordinator.undo()
        XCTAssertFalse(coordinator.project.audioMix.duckingEnabled)
        coordinator.redo()
        XCTAssertTrue(coordinator.project.audioMix.duckingEnabled)

        // 3. Discrete toggle via undoableBinding for normalizeLoudness.
        coordinator.undo()
        XCTAssertTrue(coordinator.canRedo)
        let loudnessBinding = coordinator.undoableBinding(\.audioMix.normalizeLoudness)
        loudnessBinding.wrappedValue = true
        XCTAssertTrue(coordinator.project.audioMix.normalizeLoudness)
        XCTAssertTrue(coordinator.canUndo)
        XCTAssertFalse(coordinator.canRedo)

        coordinator.undo()
        XCTAssertFalse(coordinator.project.audioMix.normalizeLoudness)
        coordinator.redo()
        XCTAssertTrue(coordinator.project.audioMix.normalizeLoudness)

        // 4. Assigning an unchanged value via undoableBinding is a no-op and preserves redo.
        coordinator.undo()
        XCTAssertTrue(coordinator.canRedo)
        loudnessBinding.wrappedValue = false
        XCTAssertTrue(coordinator.canRedo, "Assigning unchanged value must not clear redo history")
    }

    // MARK: - Helpers

    private func waitUntil(
        timeout: TimeInterval,
        pollInterval: Duration = .milliseconds(10),
        file: StaticString = #filePath,
        line: UInt = #line,
        condition: () -> Bool
    ) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() >= deadline {
                XCTFail("Timed out waiting for condition after \(timeout)s", file: file, line: line)
                return
            }
            try await Task.sleep(for: pollInterval)
        }
    }

    private final class CounterBox: @unchecked Sendable {
        private let lock = NSLock()
        private var value = 0

        func next() -> Int {
            lock.lock()
            defer { lock.unlock() }
            let current = value
            value += 1
            return current
        }

        func count() -> Int {
            lock.lock()
            defer { lock.unlock() }
            return value
        }
    }

    private final class AudioVideoFixtureWriterState: @unchecked Sendable {
        let queue = DispatchQueue(label: "com.capso.w8tests.avfixture")
        let writer: AVAssetWriter
        let videoInput: AVAssetWriterInput
        let adaptor: AVAssetWriterInputPixelBufferAdaptor
        let audioInput: AVAssetWriterInput
        let audioFormat: CMAudioFormatDescription
        let width: Int
        let height: Int
        let fps: Int32
        let totalVideoFrames: Int
        let sampleRate: Int
        let totalAudioFrames: Int
        let toneAmplitude: Double
        let continuation: CheckedContinuation<Void, Error>

        var videoIndex = 0
        var videoDone = false
        var audioWritten = 0
        var audioDone = false
        var completed = false

        init(
            writer: AVAssetWriter,
            videoInput: AVAssetWriterInput,
            adaptor: AVAssetWriterInputPixelBufferAdaptor,
            audioInput: AVAssetWriterInput,
            audioFormat: CMAudioFormatDescription,
            width: Int,
            height: Int,
            fps: Int32,
            totalVideoFrames: Int,
            sampleRate: Int,
            totalAudioFrames: Int,
            toneAmplitude: Double,
            continuation: CheckedContinuation<Void, Error>
        ) {
            self.writer = writer
            self.videoInput = videoInput
            self.adaptor = adaptor
            self.audioInput = audioInput
            self.audioFormat = audioFormat
            self.width = width
            self.height = height
            self.fps = fps
            self.totalVideoFrames = totalVideoFrames
            self.sampleRate = sampleRate
            self.totalAudioFrames = totalAudioFrames
            self.toneAmplitude = toneAmplitude
            self.continuation = continuation
        }

        func start() {
            videoInput.requestMediaDataWhenReady(on: queue) { [self] in
                guard !completed, !videoDone else { return }
                while videoInput.isReadyForMoreMediaData {
                    guard writer.status == .writing else {
                        fail(writer.error ?? NSError(domain: "W8AudioVideoFixture", code: 4))
                        return
                    }
                    if videoIndex >= totalVideoFrames {
                        videoInput.markAsFinished()
                        videoDone = true
                        checkFinished()
                        return
                    }
                    var pb: CVPixelBuffer?
                    CVPixelBufferCreate(kCFAllocatorDefault, width, height, kCVPixelFormatType_32BGRA, nil, &pb)
                    guard let pb else {
                        fail(NSError(domain: "W8AudioVideoFixture", code: 5))
                        return
                    }
                    CVPixelBufferLockBaseAddress(pb, [])
                    if let ptr = CVPixelBufferGetBaseAddress(pb) {
                        memset(ptr, 0x44, CVPixelBufferGetDataSize(pb))
                    }
                    CVPixelBufferUnlockBaseAddress(pb, [])
                    let pts = CMTime(value: CMTimeValue(videoIndex), timescale: fps)
                    guard adaptor.append(pb, withPresentationTime: pts) else {
                        fail(writer.error ?? NSError(domain: "W8AudioVideoFixture", code: 6))
                        return
                    }
                    videoIndex += 1
                }
            }

            audioInput.requestMediaDataWhenReady(on: queue) { [self] in
                guard !completed, !audioDone else { return }
                let chunkSize = 1024
                while audioInput.isReadyForMoreMediaData {
                    guard writer.status == .writing else {
                        fail(writer.error ?? NSError(domain: "W8AudioVideoFixture", code: 7))
                        return
                    }
                    if audioWritten >= totalAudioFrames {
                        audioInput.markAsFinished()
                        audioDone = true
                        checkFinished()
                        return
                    }
                    let frameCount = min(chunkSize, totalAudioFrames - audioWritten)
                    do {
                        let sampleBuffer = try makeSineSampleBuffer(
                            startFrame: audioWritten,
                            frameCount: frameCount
                        )
                        guard audioInput.append(sampleBuffer) else {
                            fail(writer.error ?? NSError(domain: "W8AudioVideoFixture", code: 8))
                            return
                        }
                        audioWritten += frameCount
                    } catch {
                        fail(error)
                        return
                    }
                }
            }
        }

        private func makeSineSampleBuffer(startFrame: Int, frameCount: Int) throws -> CMSampleBuffer {
            let byteCount = frameCount * 8
            var samples = [Float](repeating: 0, count: frameCount * 2)
            for f in 0..<frameCount {
                let sample = Float(toneAmplitude * sin(2.0 * Double.pi * 440.0 * Double(startFrame + f) / Double(sampleRate)))
                samples[f * 2] = sample
                samples[f * 2 + 1] = sample
            }
            var blockBuffer: CMBlockBuffer?
            guard CMBlockBufferCreateWithMemoryBlock(
                allocator: kCFAllocatorDefault,
                memoryBlock: nil,
                blockLength: byteCount,
                blockAllocator: nil,
                customBlockSource: nil,
                offsetToData: 0,
                dataLength: byteCount,
                flags: kCMBlockBufferAssureMemoryNowFlag,
                blockBufferOut: &blockBuffer
            ) == kCMBlockBufferNoErr, let blockBuffer else {
                throw NSError(domain: "W8AudioVideoFixture", code: 9)
            }
            let copyStatus = samples.withUnsafeBytes { raw in
                CMBlockBufferReplaceDataBytes(
                    with: raw.baseAddress!,
                    blockBuffer: blockBuffer,
                    offsetIntoDestination: 0,
                    dataLength: byteCount
                )
            }
            guard copyStatus == kCMBlockBufferNoErr else {
                throw NSError(domain: "W8AudioVideoFixture", code: 10)
            }
            let pts = CMTime(value: CMTimeValue(startFrame), timescale: CMTimeScale(sampleRate))
            var timing = CMSampleTimingInfo(
                duration: CMTime(value: 1, timescale: CMTimeScale(sampleRate)),
                presentationTimeStamp: pts,
                decodeTimeStamp: .invalid
            )
            var sampleBuffer: CMSampleBuffer?
            guard CMSampleBufferCreate(
                allocator: kCFAllocatorDefault,
                dataBuffer: blockBuffer,
                dataReady: true,
                makeDataReadyCallback: nil,
                refcon: nil,
                formatDescription: audioFormat,
                sampleCount: frameCount,
                sampleTimingEntryCount: 1,
                sampleTimingArray: &timing,
                sampleSizeEntryCount: 0,
                sampleSizeArray: nil,
                sampleBufferOut: &sampleBuffer
            ) == noErr, let sampleBuffer else {
                throw NSError(domain: "W8AudioVideoFixture", code: 11)
            }
            return sampleBuffer
        }

        private func fail(_ error: Error) {
            guard !completed else { return }
            completed = true
            if !videoDone { videoInput.markAsFinished(); videoDone = true }
            if !audioDone { audioInput.markAsFinished(); audioDone = true }
            continuation.resume(throwing: error)
        }

        private func checkFinished() {
            guard !completed, videoDone, audioDone else { return }
            completed = true
            continuation.resume()
        }
    }

    private func makeAudioVideoFixture(duration: TimeInterval, toneAmplitude: Double = 0.25) async throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("capso-w8-av-\(UUID().uuidString).mov")
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)

        let width = 160
        let height = 120
        let fps: Int32 = 10
        let videoInput = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
        ])
        videoInput.expectsMediaDataInRealTime = false
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: videoInput,
            sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: width,
                kCVPixelBufferHeightKey as String: height,
            ]
        )
        writer.add(videoInput)

        let audioInput = AVAssetWriterInput(mediaType: .audio, outputSettings: [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: 48_000,
            AVNumberOfChannelsKey: 2,
            AVEncoderBitRateKey: 128_000,
        ])
        audioInput.expectsMediaDataInRealTime = false
        writer.add(audioInput)

        guard writer.startWriting() else {
            throw writer.error ?? NSError(domain: "W8AudioVideoFixture", code: 1)
        }
        writer.startSession(atSourceTime: .zero)

        let sampleRate = 48_000
        let totalVideoFrames = max(2, Int((duration * Double(fps)).rounded()))
        let totalAudioFrames = max(1024, Int((duration * Double(sampleRate)).rounded()))

        var asbd = AudioStreamBasicDescription(
            mSampleRate: Double(sampleRate),
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 8,
            mFramesPerPacket: 1,
            mBytesPerFrame: 8,
            mChannelsPerFrame: 2,
            mBitsPerChannel: 32,
            mReserved: 0
        )
        var formatDesc: CMAudioFormatDescription?
        guard CMAudioFormatDescriptionCreate(
            allocator: kCFAllocatorDefault,
            asbd: &asbd,
            layoutSize: 0,
            layout: nil,
            magicCookieSize: 0,
            magicCookie: nil,
            extensions: nil,
            formatDescriptionOut: &formatDesc
        ) == noErr, let audioFormat = formatDesc else {
            throw NSError(domain: "W8AudioVideoFixture", code: 2)
        }

        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let state = AudioVideoFixtureWriterState(
                writer: writer,
                videoInput: videoInput,
                adaptor: adaptor,
                audioInput: audioInput,
                audioFormat: audioFormat,
                width: width,
                height: height,
                fps: fps,
                totalVideoFrames: totalVideoFrames,
                sampleRate: sampleRate,
                totalAudioFrames: totalAudioFrames,
                toneAmplitude: toneAmplitude,
                continuation: continuation
            )
            state.start()
        }

        await writer.finishWriting()
        guard writer.status == .completed else {
            throw writer.error ?? NSError(domain: "W8AudioVideoFixture", code: 3)
        }
        return url
    }

    // MARK: - Performance Fix Verification Tests (P0-2, P1-15, P1-16, P1-17, P1-18, P1-19)

    func testAudioAnalysisStoreCachesPreMixLoudnessAcrossTargetDBFSChangesAndRemeasuresOnVolumeChange() async throws {
        let mediaURL = try await makeAudioVideoFixture(duration: 2.0, toneAmplitude: 0.4)
        defer { try? FileManager.default.removeItem(at: mediaURL) }
        let asset = AVURLAsset(url: mediaURL)
        let store = AudioAnalysisStore(maxConcurrentReaders: 2)

        func volumeAtZero(of mix: AVAudioMix) throws -> Float {
            let params = try XCTUnwrap(mix.inputParameters.first)
            var startVol: Float = -1
            var endVol: Float = -1
            XCTAssertTrue(params.getVolumeRamp(for: .zero, startVolume: &startVol, endVolume: &endVol, timeRange: nil))
            return startVol
        }

        // 1. Initial loudness measurement at -14 dBFS.
        let mix14Raw = await store.buildLiveAudioMix(
            asset: asset,
            settings: AudioMixSettings(systemVolume: 1.0, normalizeLoudness: true, targetLoudnessDBFS: -14.0)
        )
        let mix14 = try XCTUnwrap(mix14Raw)
        let statsAfter14 = await store.stats()
        XCTAssertEqual(statsAfter14.metadataLoadCount, 1)
        XCTAssertEqual(statsAfter14.loudnessMeasurementCount, 1)

        // 2. Changing only targetLoudnessDBFS to -20 dBFS recomputes gain in memory with 0 new AVAssetReaders.
        let mix20Raw = await store.buildLiveAudioMix(
            asset: asset,
            settings: AudioMixSettings(systemVolume: 1.0, normalizeLoudness: true, targetLoudnessDBFS: -20.0)
        )
        let mix20 = try XCTUnwrap(mix20Raw)
        let statsAfter20 = await store.stats()
        XCTAssertEqual(statsAfter20.metadataLoadCount, 1)
        XCTAssertEqual(
            statsAfter20.loudnessMeasurementCount,
            1,
            "Target dBFS adjustment must reuse cached pre-mix RMS/peak without restarting AVAssetReader"
        )
        XCTAssertLessThan(try volumeAtZero(of: mix20), try volumeAtZero(of: mix14))

        // 3. Changing systemVolume alters pre-mix peak/RMS, so it must re-measure (must NOT cache gain by asset alone).
        let mixVolRaw = await store.buildLiveAudioMix(
            asset: asset,
            settings: AudioMixSettings(systemVolume: 0.5, normalizeLoudness: true, targetLoudnessDBFS: -20.0)
        )
        _ = try XCTUnwrap(mixVolRaw)
        let statsAfterVol = await store.stats()
        XCTAssertEqual(statsAfterVol.loudnessMeasurementCount, 2)
        XCTAssertLessThanOrEqual(statsAfterVol.peakConcurrentReaders, 2)
    }

    func testAudioMixDebounceCoalescesSliderUpdatesAndCommitsImmediatelyOnRelease() async throws {
        let mediaURL = try await makeAudioVideoFixture(duration: 2.0)
        defer { try? FileManager.default.removeItem(at: mediaURL) }

        let callCounter = CounterBox()
        let services = EditorServiceContainer(
            mediaLoader: { _, _ in .empty },
            liveAudioMixBuilder: { _, _ in
                _ = callCounter.next()
                return nil
            },
            htmlFrameRasterizer: nil
        )
        var project = RecordingProject(
            sourceVideoURL: mediaURL,
            showsCursor: false,
            videoDuration: 2.0,
            videoSize: CGSize(width: 160, height: 120),
            recordingAreaSize: CGSize(width: 160, height: 120)
        )
        project.audioMix.systemVolume = 0.8
        let coordinator = EditorCoordinator(project: project, outputFormat: .mp4, services: services)
        defer { coordinator.shutdown() }
        coordinator.audioMixDebounceNanoseconds = 90_000_000 // 90 ms
        await coordinator.waitForAudioMixReady()
        let initialCalls = callCounter.count()

        // Simulate rapid slider dragging while editing == true.
        coordinator.handleAudioSliderEditingChanged(true)
        coordinator.project.audioMix.systemVolume = 1.1
        coordinator.project.audioMix.systemVolume = 1.2
        coordinator.project.audioMix.systemVolume = 1.3
        coordinator.project.audioMix.systemVolume = 1.4
        // Release slider: must immediately commit without waiting out the debounce timer.
        coordinator.handleAudioSliderEditingChanged(false)
        await coordinator.waitForAudioMixReady()

        XCTAssertEqual(
            callCounter.count(),
            initialCalls + 1,
            "Rapid slider changes followed by release should coalesce into a single audio mix rebuild"
        )
    }

    func testEditorShutdownIsIdempotentCancelsManagedTasksAndPreservesSharedCachesWhileAnotherWindowLives() async throws {
        let mediaURL = try await makeAudioVideoFixture(duration: 2.0)
        defer { try? FileManager.default.removeItem(at: mediaURL) }

        let gate = AsyncGate()
        let services1 = EditorServiceContainer(
            mediaLoader: { _, _ in .empty },
            speechPermissionRequester: { true },
            speechTranscriber: { _, _, _ in
                await gate.enterAndSuspend(callIndex: 0)
                return SpeechTranscriptionResult(
                    words: [],
                    cues: [SubtitleCue(startTime: 0, endTime: 1, primaryText: "Late result")],
                    localeIdentifier: "en-US",
                    formattedText: "Late result"
                )
            },
            liveAudioMixBuilder: { _, _ in nil },
            htmlFrameRasterizer: nil
        )
        let services2 = EditorServiceContainer(
            mediaLoader: { _, _ in .empty },
            liveAudioMixBuilder: { _, _ in nil },
            htmlFrameRasterizer: nil
        )

        var project = RecordingProject(
            sourceVideoURL: mediaURL,
            showsCursor: false,
            videoDuration: 2.0,
            videoSize: CGSize(width: 160, height: 120),
            recordingAreaSize: CGSize(width: 160, height: 120)
        )
        project.audioMix.systemVolume = 0.8

        let coord1 = EditorCoordinator(project: project, outputFormat: .mp4, services: services1)
        let coord2 = EditorCoordinator(project: project, outputFormat: .mp4, services: services2)

        // Seed shared SubtitleRenderer cache so we can observe shrink behavior.
        _ = SubtitleRenderer.shared.render(
            cue: SubtitleCue(startTime: 0, endTime: 1, primaryText: "Shared cache test"),
            style: .default,
            canvasSize: CGSize(width: 640, height: 360),
            scale: 1.0
        )
        XCTAssertGreaterThan(SubtitleRenderer.shared.cacheStats().count, 0)

        // Start managed transcription on coord1 and wait until it suspends.
        coord1.startTranscription()
        await gate.waitUntilArrived(callIndex: 0)
        XCTAssertTrue(coord1.isTranscribing)

        // Shutdown coord1 while coord2 is still open.
        coord1.shutdown()
        coord1.shutdown() // idempotent
        XCTAssertTrue(coord1.isShutDown)
        XCTAssertFalse(coord1.isPlaying)
        XCTAssertFalse(coord1.isTranscribing)
        XCTAssertGreaterThan(
            SubtitleRenderer.shared.cacheStats().count,
            0,
            "Closing one editor window must not evict shared caches while another editor session is active"
        )

        // Release suspended transcription; coord1 must ignore the late result.
        await gate.release(callIndex: 0)
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertTrue(coord1.project.subtitleCues.isEmpty)

        // Closing the final live editor window shrinks shared render caches.
        coord2.shutdown()
        if EditorCoordinator.activeEditorSessionCount == 0 {
            XCTAssertEqual(SubtitleRenderer.shared.cacheStats().count, 0)
        }
    }

    func testTrimAndCutMutationsAreAtomicReuseHeadTailUUIDsAndRebuildCacheOnce() async throws {
        let mediaURL = try await makeAudioVideoFixture(duration: 10.0)
        defer { try? FileManager.default.removeItem(at: mediaURL) }

        let project = RecordingProject(
            sourceVideoURL: mediaURL,
            showsCursor: false,
            videoDuration: 10.0,
            videoSize: CGSize(width: 160, height: 120),
            recordingAreaSize: CGSize(width: 160, height: 120)
        )
        let services = EditorServiceContainer(
            mediaLoader: { _, _ in .empty },
            liveAudioMixBuilder: { _, _ in nil },
            htmlFrameRasterizer: nil
        )
        let coordinator = EditorCoordinator(project: project, outputFormat: .mp4, services: services)
        defer { coordinator.shutdown() }

        let baselineRebuilds = coordinator.rebuildTrimCacheCount

        // First head trim -> exactly 1 rebuild.
        coordinator.setHeadTrim(to: 1.0, exact: false)
        XCTAssertEqual(coordinator.rebuildTrimCacheCount, baselineRebuilds + 1)
        let headID = try XCTUnwrap(coordinator.project.trimRegions.first?.id)

        // Second head trim -> reuses UUID and triggers exactly 1 rebuild (not 3).
        coordinator.setHeadTrim(to: 2.0, exact: false)
        XCTAssertEqual(coordinator.rebuildTrimCacheCount, baselineRebuilds + 2)
        XCTAssertEqual(coordinator.project.trimRegions.first?.id, headID)

        // Unchanged head trim -> skips write & 0 rebuilds.
        coordinator.setHeadTrim(to: 2.0, exact: true)
        XCTAssertEqual(coordinator.rebuildTrimCacheCount, baselineRebuilds + 2)

        // Tail trim -> reuses UUID and 1 rebuild per change.
        coordinator.setTailTrim(to: 9.0, exact: false)
        XCTAssertEqual(coordinator.rebuildTrimCacheCount, baselineRebuilds + 3)
        let tailID = try XCTUnwrap(coordinator.project.trimRegions.first(where: { $0.endTime >= 9.99 })?.id)

        coordinator.setTailTrim(to: 8.5, exact: true)
        XCTAssertEqual(coordinator.rebuildTrimCacheCount, baselineRebuilds + 4)
        XCTAssertEqual(coordinator.project.trimRegions.first(where: { $0.endTime >= 9.99 })?.id, tailID)

        // Add & move cut -> 1 rebuild for add, 1 rebuild for move (not 3).
        coordinator.addCut(at: 4.0)
        XCTAssertEqual(coordinator.rebuildTrimCacheCount, baselineRebuilds + 5)
        let cutID = try XCTUnwrap(coordinator.timelineCuts.first?.id)
        coordinator.moveCutRegion(id: cutID, to: 5.0, exact: true)
        XCTAssertEqual(coordinator.rebuildTrimCacheCount, baselineRebuilds + 6)
    }

    func testTimelineMapSnapshotCachesAcrossReadsAndRebuildsOnFreezeChanges() async throws {
        let mediaURL = try await makeAudioVideoFixture(duration: 10.0)
        defer { try? FileManager.default.removeItem(at: mediaURL) }

        let project = RecordingProject(
            sourceVideoURL: mediaURL,
            showsCursor: false,
            videoDuration: 10.0,
            videoSize: CGSize(width: 160, height: 120),
            recordingAreaSize: CGSize(width: 160, height: 120)
        )
        let services = EditorServiceContainer(
            mediaLoader: { _, _ in .empty },
            liveAudioMixBuilder: { _, _ in nil },
            htmlFrameRasterizer: nil
        )
        let coordinator = EditorCoordinator(project: project, outputFormat: .mp4, services: services)
        defer { coordinator.shutdown() }

        let initialBuilds = coordinator.timelineMapBuildCount
        for _ in 0..<50 {
            _ = coordinator.effectiveOutputDuration
        }
        XCTAssertEqual(coordinator.timelineMapBuildCount, initialBuilds)

        // Unrelated project change (background padding) must NOT rebuild TimelineMap.
        coordinator.project.backgroundStyle.padding = 40
        XCTAssertEqual(coordinator.timelineMapBuildCount, initialBuilds)

        // Adding a freeze frame MUST rebuild TimelineMap and update outputDuration.
        coordinator.addFreezeFrame(at: 3.0, duration: 2.0)
        XCTAssertEqual(coordinator.timelineMapBuildCount, initialBuilds + 1)
        XCTAssertEqual(coordinator.effectiveOutputDuration, 12.0, accuracy: 1e-4)
    }

    func testSubtitleTextEditSkipsSortingCoalescesUndoAndOwnerScopesPreventCrossControlPollution() async throws {
        let mediaURL = try await makeAudioVideoFixture(duration: 10.0)
        defer { try? FileManager.default.removeItem(at: mediaURL) }

        let cueLater = SubtitleCue(startTime: 5.0, endTime: 7.0, primaryText: "Later")
        let cueEarlier = SubtitleCue(startTime: 1.0, endTime: 3.0, primaryText: "Earlier")
        let htmlSegment = RecordingEffectSegment(
            startTime: 0.0,
            endTime: 4.0,
            payload: .htmlOverlay(
                HTMLOverlayPayload(
                    templateID: "title-card",
                    parameters: ["title": .string("Initial"), "size": .number(24)],
                    rect: .fullFrame
                )
            )
        )

        var project = RecordingProject(
            sourceVideoURL: mediaURL,
            showsCursor: false,
            videoDuration: 10.0,
            videoSize: CGSize(width: 160, height: 120),
            recordingAreaSize: CGSize(width: 160, height: 120),
            subtitleCues: [cueLater, cueEarlier] // deliberately unsorted to verify text edit never sorts
        )
        project.effectSegments = [htmlSegment]
        let services = EditorServiceContainer(
            mediaLoader: { _, _ in .empty },
            liveAudioMixBuilder: { _, _ in nil },
            htmlFrameRasterizer: nil
        )
        let coordinator = EditorCoordinator(project: project, outputFormat: .mp4, services: services)
        defer { coordinator.shutdown() }

        let initialStructureVersion = coordinator.timelineStructureVersion

        // 1. Typing in subtitle cue text preserves array order (no sorting), coalesces into 1 undo step,
        //    and does not bump timelineStructureVersion.
        coordinator.updateSubtitleCueText(id: cueLater.id, primaryText: "Later!")
        coordinator.updateSubtitleCueText(id: cueLater.id, primaryText: "Later!!")
        coordinator.updateSubtitleCueText(id: cueLater.id, primaryText: "Later!!!")
        coordinator.commitUndoGroup(owner: .subtitleText(cueID: cueLater.id, isSecondary: false))

        XCTAssertEqual(coordinator.project.subtitleCues.map(\.id), [cueLater.id, cueEarlier.id])
        XCTAssertEqual(coordinator.timelineStructureVersion, initialStructureVersion)
        coordinator.undo()
        XCTAssertEqual(coordinator.project.subtitleCues[0].primaryText, "Later")

        // 2. setHTMLOverlayParameter equality guard does not record no-op undo entries.
        coordinator.setHTMLOverlayParameter(id: htmlSegment.id, key: "title", value: .string("Initial"))
        XCTAssertFalse(coordinator.canUndo)

        // 3. Coalesced HTML text edits and device frame title edits use distinct owners so they never merge.
        coordinator.setHTMLOverlayParameter(
            id: htmlSegment.id,
            key: "title",
            value: .string("Hello"),
            coalescedOwner: .htmlParamText(segmentID: htmlSegment.id, key: "title")
        )
        coordinator.setHTMLOverlayParameter(
            id: htmlSegment.id,
            key: "title",
            value: .string("Hello World"),
            coalescedOwner: .htmlParamText(segmentID: htmlSegment.id, key: "title")
        )
        // Switch directly to editing device frame title without explicit commit -> distinct undo step.
        let titleBinding = coordinator.coalescedTextUndoBinding(\.deviceFrame.title, owner: .deviceFrameTitle)
        titleBinding.wrappedValue = "D"
        titleBinding.wrappedValue = "Demo"
        coordinator.commitUndoGroup(owner: .deviceFrameTitle)

        // Undo 1 reverts device frame title only; HTML title remains "Hello World".
        coordinator.undo()
        XCTAssertEqual(coordinator.project.deviceFrame.title, "")
        if case .htmlOverlay(let payload) = coordinator.project.effectSegments[0].payload {
            XCTAssertEqual(payload.parameters["title"], .string("Hello World"))
        } else {
            XCTFail("Expected HTML overlay payload")
        }

        // Undo 2 reverts HTML title back to "Initial".
        coordinator.undo()
        if case .htmlOverlay(let payload) = coordinator.project.effectSegments[0].payload {
            XCTAssertEqual(payload.parameters["title"], .string("Initial"))
        } else {
            XCTFail("Expected HTML overlay payload")
        }

        // 4. Cross-window ColorPanelBridge isolation: switching coordinators commits Window A's undo group cleanly.
        let coordB = EditorCoordinator(project: project, outputFormat: .mp4, services: services)
        defer { coordB.shutdown() }
        ColorPanelBridge.shared.attach(to: coordinator)
        coordinator.updateBackgroundSolidColorFromPanel(CodableColor(red: 0.2, green: 0.3, blue: 0.4))
        coordinator.updateBackgroundSolidColorFromPanel(CodableColor(red: 0.5, green: 0.6, blue: 0.7))

        ColorPanelBridge.shared.attach(to: coordB)
        coordB.updateBackgroundSolidColorFromPanel(CodableColor(red: 0.8, green: 0.1, blue: 0.2))
        coordB.commitUndoGroup(owner: .backgroundSolidColorPanel)

        coordinator.undo()
        XCTAssertEqual(coordinator.project.backgroundStyle.solidColor, project.backgroundStyle.solidColor)
        XCTAssertEqual(
            coordB.project.backgroundStyle.solidColor,
            CodableColor(red: 0.8, green: 0.1, blue: 0.2)
        )
    }

    // MARK: - Cross-Review Regression Tests (STD-6, ARCH-6, SPEC-4, SPEC-V2, STD-A2, ARCH-A2, SIMP-8)

    func testColorPanelEditFollowedImmediatelyByTimelineDragUndoesEntireDragInOneStep() async throws {
        let mediaURL = try await makeAudioVideoFixture(duration: 10.0)
        defer { try? FileManager.default.removeItem(at: mediaURL) }

        let initialCut = TrimRegion(startTime: 2.0, endTime: 4.0)
        let project = RecordingProject(
            sourceVideoURL: mediaURL,
            showsCursor: false,
            videoDuration: 10.0,
            videoSize: CGSize(width: 160, height: 120),
            recordingAreaSize: CGSize(width: 160, height: 120),
            trimRegions: [initialCut]
        )
        let services = EditorServiceContainer(
            mediaLoader: { _, _ in .empty },
            liveAudioMixBuilder: { _, _ in nil },
            htmlFrameRasterizer: nil
        )
        let coordinator = EditorCoordinator(project: project, outputFormat: .mp4, services: services)
        defer { coordinator.shutdown() }

        let originalColor = coordinator.project.backgroundStyle.solidColor
        let updatedColor = CodableColor(red: 0.85, green: 0.25, blue: 0.15)

        // 1. Implicit color-panel edit leaves an active .backgroundSolidColorPanel group (600ms idle timer).
        coordinator.updateBackgroundSolidColorFromPanel(updatedColor)
        XCTAssertEqual(coordinator.project.backgroundStyle.solidColor, updatedColor)

        // 2. Immediately begin timeline drag with explicit .timelineDrag owner before idle timeout expires.
        coordinator.beginUndoGroup(owner: .timelineDrag)
        for step in 1...8 {
            coordinator.moveCutRegion(id: initialCut.id, to: 2.0 + Double(step) * 0.25, exact: false)
        }
        // A late/unrelated commit for the previous owner must not prematurely close the active timeline drag group.
        coordinator.commitUndoGroup(owner: .backgroundSolidColorPanel)
        coordinator.moveCutRegion(id: initialCut.id, to: 4.5, exact: true)
        coordinator.commitUndoGroup(owner: .timelineDrag)

        XCTAssertEqual(coordinator.project.trimRegions.first?.startTime ?? -1, 4.5, accuracy: 1e-4)

        // 3. First Undo reverts the ENTIRE timeline drag in one step while keeping the updated color.
        coordinator.undo()
        XCTAssertEqual(coordinator.project.trimRegions.first?.startTime ?? -1, 2.0, accuracy: 1e-4)
        XCTAssertEqual(coordinator.project.trimRegions.first?.endTime ?? -1, 4.0, accuracy: 1e-4)
        XCTAssertEqual(coordinator.project.backgroundStyle.solidColor, updatedColor)

        // 4. Second Undo reverts the color edit.
        coordinator.undo()
        XCTAssertEqual(coordinator.project.backgroundStyle.solidColor, originalColor)
        XCTAssertFalse(coordinator.canUndo)
    }

    func testEffectsTrackCutResizeAndMoveUseStableCoordinateSpaceWithoutSnapBack() async throws {
        let mediaURL = try await makeAudioVideoFixture(duration: 10.0)
        defer { try? FileManager.default.removeItem(at: mediaURL) }

        let initialCut = TrimRegion(startTime: 2.0, endTime: 4.0)
        let project = RecordingProject(
            sourceVideoURL: mediaURL,
            showsCursor: false,
            videoDuration: 10.0,
            videoSize: CGSize(width: 160, height: 120),
            recordingAreaSize: CGSize(width: 160, height: 120),
            trimRegions: [initialCut]
        )
        let services = EditorServiceContainer(
            mediaLoader: { _, _ in .empty },
            liveAudioMixBuilder: { _, _ in nil },
            htmlFrameRasterizer: nil
        )
        let coordinator = EditorCoordinator(project: project, outputFormat: .mp4, services: services)
        defer { coordinator.shutdown() }

        let host = NSHostingView(rootView: EffectsTrackView(coordinator: coordinator))
        host.sizingOptions = []
        // 6pt padding on each side leaves a 600pt track -> 60pt per second.
        let panel = NSPanel(
            contentRect: NSRect(x: -6000, y: -6000, width: 612, height: 148),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.contentView = host
        panel.orderFrontRegardless()
        defer { panel.orderOut(nil) }
        host.layoutSubtreeIfNeeded()

        func sendMouse(_ type: NSEvent.EventType, x: CGFloat, y: CGFloat = 130) throws {
            let event = try XCTUnwrap(NSEvent.mouseEvent(
                with: type,
                location: NSPoint(x: x, y: y),
                modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: panel.windowNumber,
                context: nil,
                eventNumber: 1,
                clickCount: 1,
                pressure: type == .leftMouseUp ? 0 : 1
            ))
            panel.sendEvent(event)
            RunLoop.main.run(until: Date().addingTimeInterval(0.025))
            host.layoutSubtreeIfNeeded()
        }

        // 1. Drag trailing resize handle of cut [2.0, 4.0] (trailing edge at x = 6 + 240 = 246) right to 6.5s (x = 6 + 390).
        let trailingHandleX: CGFloat = 6 + 240 - 4
        try sendMouse(.leftMouseDown, x: trailingHandleX)
        for targetSec in [4.5, 5.2, 6.0, 6.5] {
            let dragX = trailingHandleX + CGFloat((targetSec - 4.0) * 60.0)
            try sendMouse(.leftMouseDragged, x: dragX)
        }
        let finalDragX = trailingHandleX + CGFloat((6.5 - 4.0) * 60.0)
        try sendMouse(.leftMouseUp, x: finalDragX)

        // Release must stay at 6.5s with no snap-back caused by handle frame relocation.
        let resizedCut = try XCTUnwrap(coordinator.project.trimRegions.first { $0.id == initialCut.id })
        XCTAssertEqual(resizedCut.startTime, 2.0, accuracy: 0.05)
        XCTAssertEqual(resizedCut.endTime, 6.5, accuracy: 0.05)

        // Single undo restores [2.0, 4.0].
        coordinator.undo()
        let undoneCut = try XCTUnwrap(coordinator.project.trimRegions.first { $0.id == initialCut.id })
        XCTAssertEqual(undoneCut.endTime, 4.0, accuracy: 0.01)

        // 2. Drag leading resize handle of cut [2.0, 4.0] (leading edge at x = 6 + 120 = 126) left to 1.0s.
        let leadingHandleX: CGFloat = 6 + 120 + 4
        try sendMouse(.leftMouseDown, x: leadingHandleX)
        for targetSec in [1.7, 1.3, 1.0] {
            let dragX = leadingHandleX + CGFloat((targetSec - 2.0) * 60.0)
            try sendMouse(.leftMouseDragged, x: dragX)
        }
        try sendMouse(.leftMouseUp, x: leadingHandleX - 60.0)
        let leadingResized = try XCTUnwrap(coordinator.project.trimRegions.first { $0.id == initialCut.id })
        XCTAssertEqual(leadingResized.startTime, 1.0, accuracy: 0.05)
        XCTAssertEqual(leadingResized.endTime, 4.0, accuracy: 0.05)
    }

    func testGIFBudgetAdjustmentNoticeSurfacesDowngradedResolutionAndFPSBeforeExport() async throws {
        let mediaURL = try await makeAudioVideoFixture(duration: 2.0)
        defer { try? FileManager.default.removeItem(at: mediaURL) }

        let services = EditorServiceContainer(
            mediaLoader: { _, _ in .empty },
            liveAudioMixBuilder: { _, _ in nil },
            htmlFrameRasterizer: nil
        )

        // 1. 1920x1080 30s clip at .maximum quality triggers GIFExportPlan budget downgrade.
        for ownsSourceFile in [true, false] {
            let largeProject = RecordingProject(
                sourceVideoURL: mediaURL,
                showsCursor: false,
                videoDuration: 30.0,
                videoSize: CGSize(width: 1920, height: 1080),
                recordingAreaSize: CGSize(width: 1920, height: 1080),
                ownsSourceFile: ownsSourceFile
            )
            let coordinator = EditorCoordinator(project: largeProject, outputFormat: .mp4, services: services)
            defer { coordinator.shutdown() }
            coordinator.exportQuality = .maximum

            // MP4 format must not show a GIF budget notice.
            XCTAssertNil(coordinator.gifBudgetConstrainedPlan)
            XCTAssertNil(coordinator.gifBudgetAdjustmentNotice)

            // Switching to GIF immediately exposes the exact constrained plan and formatted notice.
            coordinator.outputFormat = .gif
            let plan = try XCTUnwrap(coordinator.gifBudgetConstrainedPlan)
            XCTAssertTrue(plan.wasConstrainedByBudget)
            XCTAssertLessThan(plan.targetWidth, 1920)

            let notice = try XCTUnwrap(coordinator.gifBudgetAdjustmentNotice)
            XCTAssertTrue(
                notice.contains("\(plan.targetWidth)×\(plan.targetHeight)"),
                "Notice should include adjusted resolution \(plan.targetWidth)×\(plan.targetHeight), got: \(notice)"
            )
            XCTAssertTrue(notice.contains("fps") || notice.contains("кадр/с"), "Notice should surface adjusted fps, got: \(notice)")

            // Lowering quality to .web fits within budget -> notice clears.
            coordinator.exportQuality = .web
            if !coordinator.gifExportPlan().wasConstrainedByBudget {
                XCTAssertNil(coordinator.gifBudgetConstrainedPlan)
                XCTAssertNil(coordinator.gifBudgetAdjustmentNotice)
            }
        }
    }

    func testSequentialHTMLExportUsesDedicatedSmallBudgetRasterizerAndShutsItDown() async throws {
        let mediaURL = try await makeAudioVideoFixture(duration: 0.6)
        let mp4Output = FileManager.default.temporaryDirectory
            .appendingPathComponent("capso-w8-html-budget-\(UUID().uuidString).mp4")
        let gifOutput = FileManager.default.temporaryDirectory
            .appendingPathComponent("capso-w8-html-budget-\(UUID().uuidString).gif")
        defer {
            try? FileManager.default.removeItem(at: mediaURL)
            try? FileManager.default.removeItem(at: mp4Output)
            try? FileManager.default.removeItem(at: gifOutput)
        }

        let previewRasterizer = HTMLMotionRasterizer(maxCacheEntries: 128, maxCacheBytes: HTMLMotionRasterizer.defaultMaxCacheBytes)
        let services = EditorServiceContainer(
            mediaLoader: { _, _ in .empty },
            liveAudioMixBuilder: { _, _ in nil },
            htmlFrameRasterizer: previewRasterizer
        )
        var project = RecordingProject(
            sourceVideoURL: mediaURL,
            showsCursor: false,
            videoDuration: 0.6,
            videoSize: CGSize(width: 160, height: 120),
            recordingAreaSize: CGSize(width: 160, height: 120)
        )
        let template = try XCTUnwrap(BuiltInMotionTemplates.all.first)
        project.effectSegments = [
            RecordingEffectSegment(
                startTime: 0.0,
                endTime: 0.6,
                payload: .htmlOverlay(template.makeDefaultPayload())
            )
        ]

        let coordinator = EditorCoordinator(project: project, outputFormat: .mp4, services: services)
        defer { coordinator.shutdown() }

        var createdExportRasterizers: [HTMLMotionRasterizer] = []
        coordinator.makeExportHTMLRasterizer = {
            let instance = HTMLMotionRasterizer(
                maxCacheEntries: EditorCoordinator.exportHTMLRasterizerMaxCacheEntries,
                maxCacheBytes: EditorCoordinator.exportHTMLRasterizerMaxCacheBytes
            )
            createdExportRasterizers.append(instance)
            return instance
        }

        _ = try await coordinator.exportVideo(format: .mp4, quality: .web, destination: mp4Output)
        _ = try await coordinator.exportVideo(format: .gif, quality: .web, destination: gifOutput)

        XCTAssertEqual(createdExportRasterizers.count, 2, "MP4 and GIF exports should each allocate a dedicated export rasterizer")
        for exportRasterizer in createdExportRasterizers {
            XCTAssertFalse(exportRasterizer === previewRasterizer)
            let stats = await exportRasterizer.stats()
            XCTAssertEqual(stats.cachedFrameCount, 0, "Export rasterizer must be shut down and cleared before exportVideo returns")
            XCTAssertEqual(stats.cachedBytes, 0)
        }

        // Live preview rasterizer remains untouched (0 snapshots triggered by export).
        let previewStats = await previewRasterizer.stats()
        XCTAssertEqual(previewStats.snapshotCount, 0)
    }

    func testFrozenExportPredicatesAndDeinitCacheTrimFallback() async throws {
        let mediaURL = try await makeAudioVideoFixture(duration: 2.0)
        defer { try? FileManager.default.removeItem(at: mediaURL) }

        let services = EditorServiceContainer(
            mediaLoader: { _, _ in .empty },
            liveAudioMixBuilder: { _, _ in nil },
            htmlFrameRasterizer: nil
        )
        let cleanProject = RecordingProject(
            sourceVideoURL: mediaURL,
            showsCursor: false,
            videoDuration: 2.0,
            videoSize: CGSize(width: 160, height: 120),
            recordingAreaSize: CGSize(width: 160, height: 120)
        )

        // 1. Snapshot predicates inspect the passed project rather than mutated live coordinator state.
        do {
            let coordinator = EditorCoordinator(project: cleanProject, outputFormat: .mp4, services: services)
            XCTAssertFalse(coordinator.hasCompositingEffects(for: cleanProject))
            XCTAssertFalse(coordinator.hasTimelineEdits(for: cleanProject))

            coordinator.project.backgroundStyle.enabled = true
            coordinator.addCut(at: 0.5)

            XCTAssertTrue(coordinator.hasCompositingEffects)
            XCTAssertFalse(coordinator.hasCompositingEffects(for: cleanProject))
            XCTAssertFalse(coordinator.hasTimelineEdits(for: cleanProject))

            // Seed shared SubtitleRenderer cache and let coordinator deallocate WITHOUT calling shutdown().
            _ = SubtitleRenderer.shared.render(
                cue: SubtitleCue(startTime: 0, endTime: 1, primaryText: "Deinit trim test"),
                style: .default,
                canvasSize: CGSize(width: 640, height: 360),
                scale: 1.0
            )
            XCTAssertGreaterThan(SubtitleRenderer.shared.cacheStats().count, 0)
        }

        // 2. If no other editor session is alive, deinit must have trimmed shared render caches.
        if EditorCoordinator.activeEditorSessionCount == 0 {
            XCTAssertEqual(
                SubtitleRenderer.shared.cacheStats().count,
                0,
                "EditorCoordinator.deinit must trim shared caches when the last active session deallocates without shutdown()"
            )
        }
    }

    func testSubtitleTextEditOnlyBumpsTextRevisionNotTimingRevision() async throws {
        let mediaURL = try await makeAudioVideoFixture(duration: 5.0)
        defer { try? FileManager.default.removeItem(at: mediaURL) }

        let cue = SubtitleCue(startTime: 1.0, endTime: 3.0, primaryText: "Initial")
        let project = RecordingProject(
            sourceVideoURL: mediaURL,
            showsCursor: false,
            videoDuration: 5.0,
            videoSize: CGSize(width: 160, height: 120),
            recordingAreaSize: CGSize(width: 160, height: 120),
            subtitleCues: [cue]
        )
        let services = EditorServiceContainer(
            mediaLoader: { _, _ in .empty },
            liveAudioMixBuilder: { _, _ in nil },
            htmlFrameRasterizer: nil
        )
        let coordinator = EditorCoordinator(project: project, outputFormat: .mp4, services: services)
        defer { coordinator.shutdown() }

        let initialTimingRev = coordinator.subtitleTimingRevision
        let initialTextRev = coordinator.subtitleTextRevision
        let initialStructureVer = coordinator.timelineStructureVersion

        coordinator.updateSubtitleCueText(id: cue.id, primaryText: "Edited text")
        XCTAssertEqual(coordinator.subtitleTimingRevision, initialTimingRev)
        XCTAssertEqual(coordinator.subtitleTextRevision, initialTextRev + 1)
        XCTAssertEqual(coordinator.timelineStructureVersion, initialStructureVer)

        coordinator.moveSubtitleCue(id: cue.id, to: 1.5)
        XCTAssertEqual(coordinator.subtitleTimingRevision, initialTimingRev + 1)
        XCTAssertEqual(coordinator.subtitleTextRevision, initialTextRev + 2)
    }

    func testAcousticAnalysisOptionsForwardsDetectionSwitchesAndSkipsRepeatedTakesWhenDisabled() async throws {
        var options = AcousticAnalysisOptions()
        options.includeSilencePauses = false
        options.includeFillerWords = false
        options.includeRepeatedTakes = false

        let config = options.makeConfig(trackSelection: .system)
        XCTAssertEqual(config.trackSelection, .system)
        XCTAssertFalse(config.detectSilencePauses)
        XCTAssertFalse(config.detectFillerWords)
        XCTAssertFalse(config.detectRepeatedTakes)

        // When includeSilencePauses is false, SpeechKit skips PCM decoding entirely (even for a non-existent URL)
        // and when includeRepeatedTakes is toggled off, repeated takes are skipped at the analyzer level.
        let dummyURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("capso-acoustic-switch-\(UUID().uuidString).mov")
        let words: [TranscriptWord] = [
            TranscriptWord(text: "hello", startTime: 0.0, endTime: 0.3, confidence: 0.95),
            TranscriptWord(text: "world", startTime: 0.35, endTime: 0.65, confidence: 0.95),
            TranscriptWord(text: "hello", startTime: 1.0, endTime: 1.3, confidence: 0.95),
            TranscriptWord(text: "world", startTime: 1.35, endTime: 1.65, confidence: 0.95),
        ]

        var repeatedEnabled = options
        repeatedEnabled.includeRepeatedTakes = true
        let withRepeated = try await DefaultEditorServices.analyzeAcousticCuts(
            url: dummyURL,
            words: words,
            options: repeatedEnabled
        )
        XCTAssertTrue(
            withRepeated.contains(where: { $0.kind == .repeatedTake }),
            "Repeated takes should be detected when includeRepeatedTakes is true"
        )

        let withoutRepeated = try await DefaultEditorServices.analyzeAcousticCuts(
            url: dummyURL,
            words: words,
            options: options
        )
        XCTAssertTrue(
            withoutRepeated.isEmpty,
            "Disabling includeRepeatedTakes/includeFillerWords/includeSilencePauses must skip detection"
        )
    }

    func testScheduleAudioMixUpdateCancellationPreservesExistingAudioMixAndAppliedSettings() async throws {
        let mediaURL = try await makeAudioVideoFixture(duration: 2.0)
        defer { try? FileManager.default.removeItem(at: mediaURL) }

        let cancelGate = CounterBox()
        let services = EditorServiceContainer(
            mediaLoader: { _, _ in .empty },
            liveAudioMixBuilder: { asset, settings in
                if cancelGate.count() > 0 {
                    throw CancellationError()
                }
                return try await AudioAnalysisStore().buildLiveAudioMixThrowing(asset: asset, settings: settings)
            },
            htmlFrameRasterizer: nil
        )
        var project = RecordingProject(
            sourceVideoURL: mediaURL,
            showsCursor: false,
            videoDuration: 2.0,
            videoSize: CGSize(width: 160, height: 120),
            recordingAreaSize: CGSize(width: 160, height: 120)
        )
        project.audioMix.systemVolume = 0.8
        let coordinator = EditorCoordinator(project: project, outputFormat: .mp4, services: services)
        defer { coordinator.shutdown() }
        await coordinator.waitForAudioMixReady()

        let initialMix = try XCTUnwrap(coordinator.playerItem.audioMix)
        let initialSettings = coordinator.project.audioMix

        // Simulate a CancellationError thrown by AudioAnalysisStore (e.g. store.clear() or single-flight cancel).
        _ = cancelGate.next()
        coordinator.project.audioMix.systemVolume = 0.42
        coordinator.scheduleAudioMixUpdate(immediate: true)
        await coordinator.waitForAudioMixReady()

        XCTAssertNotNil(
            coordinator.playerItem.audioMix,
            "CancellationError must never clear playerItem.audioMix to nil"
        )
        XCTAssertEqual(
            coordinator.playerItem.audioMix?.inputParameters.count,
            initialMix.inputParameters.count
        )
        XCTAssertEqual(
            coordinator.lastAppliedAudioMix,
            initialSettings,
            "CancellationError must never mark unapplied settings as lastAppliedAudioMix"
        )
    }
}
