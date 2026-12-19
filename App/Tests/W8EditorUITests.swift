import AVFoundation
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
}
