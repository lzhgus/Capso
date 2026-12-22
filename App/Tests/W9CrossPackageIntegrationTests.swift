import AVFoundation
import CoreImage
import EditorKit
import EffectsKit
import ExportKit
import MetalKit
import MotionKit
import SharedKit
import SpeechKit
import TranslationKit
import UniformTypeIdentifiers
import XCTest
@testable import Capso

/// Spy wrapper around a real `HTMLMotionRasterizer` recording canvas and output image sizes.
private actor RecordingMotionRasterizer: HTMLFrameRasterizing {
    let inner: HTMLMotionRasterizer
    private(set) var receivedCanvasSizes: [CGSize] = []
    private(set) var outputImageSizes: [CGSize] = []

    init(maxCacheEntries: Int = 16, quantizationFPS: Double = 30, maxPoolSize: Int = 1) {
        self.inner = HTMLMotionRasterizer(
            maxCacheEntries: maxCacheEntries,
            quantizationFPS: quantizationFPS,
            maxPoolSize: maxPoolSize
        )
    }

    func renderFrame(
        payload: HTMLOverlayPayload,
        localTime: TimeInterval,
        duration: TimeInterval,
        canvasSize: CGSize
    ) async throws -> CIImage {
        receivedCanvasSizes.append(canvasSize)
        let image = try await inner.renderFrame(
            payload: payload,
            localTime: localTime,
            duration: duration,
            canvasSize: canvasSize
        )
        outputImageSizes.append(image.extent.size)
        return image
    }

    func release() async {
        await inner.shutdown()
    }

    func snapshotRecords() -> (canvasSizes: [CGSize], outputSizes: [CGSize]) {
        (receivedCanvasSizes, outputImageSizes)
    }
}

/// End-to-end W9 cross-package integration tests verifying real wiring across
/// `EditorKit` (W4/W5), `ExportKit` (W3), `SpeechKit` (W6), `MotionKit` (W7),
/// `TranslationKit`, and `App/Sources/Editor` (W8).
@MainActor
final class W9CrossPackageIntegrationTests: XCTestCase {

    // MARK: - 1. ExportCompositionBuilder <-> TimelineMap Timing Parity

    func testExportCompositionBuilderAgreesWithTimelineMap() {
        let trims = [TrimRegion(startTime: 2.0, endTime: 3.5)]
        let speeds = [SpeedSegment(startTime: 4.0, endTime: 7.0, rate: 2.0)]
        let freezes = [FreezeFrameSegment(sourceTime: 8.0, duration: 1.5)]

        let map = TimelineMap(
            sourceDuration: 10.0,
            trimRegions: trims,
            speedSegments: speeds,
            freezeFrames: freezes
        )
        let exportSlices = ExportCompositionBuilder.buildTimelineMap(
            sourceDuration: 10.0,
            trimRegions: trims,
            speedSegments: speeds,
            freezeFrameSegments: freezes
        ).slices

        XCTAssertEqual(exportSlices, map.slices)
        XCTAssertEqual(exportSlices.last?.outputEnd ?? 0, map.outputDuration, accuracy: 1e-6)
        // 10.0 - 1.5 (trim) - 1.5 (3s@2x -> 1.5s) + 1.5 (freeze) = 8.5s
        XCTAssertEqual(map.outputDuration, 8.5, accuracy: 1e-6)
    }

    // MARK: - 2. ExportKit <-> EditorKit W5 Full Visual Pipeline + Single-Pass Trim/Speed/Freeze

    func testCompositorExporterAppliesCropAspectRatioDeviceFrameEffectsSubtitlesAndTrimInSinglePass() async throws {
        let sourceURL = try EditorVideoFixture.make(
            frames: (0..<24).map { (Int64($0), 0x66) },
            timescale: 12,
            width: 320,
            height: 240
        )
        let destinationURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("capso-w9-full-compositor-\(UUID().uuidString).mp4")
        defer {
            try? FileManager.default.removeItem(at: sourceURL)
            try? FileManager.default.removeItem(at: destinationURL)
        }

        var project = RecordingProject(
            sourceVideoURL: sourceURL,
            showsCursor: false,
            videoDuration: 2.0,
            videoSize: CGSize(width: 320, height: 240),
            recordingAreaSize: CGSize(width: 320, height: 240)
        )
        ScenePreset.browserShowcase.apply(to: &project)
        project.cropRect = NormalizedRect(x: 0.1, y: 0.1, width: 0.8, height: 0.8)
        project.trimRegions = [TrimRegion(startTime: 0.0, endTime: 0.5)]
        project.speedSegments = [SpeedSegment(startTime: 0.5, endTime: 1.5, rate: 2.0)]
        project.effectSegments = [
            RecordingEffectSegment(
                startTime: 0.5,
                endTime: 1.5,
                payload: .spotlight(SpotlightEffectPayload(rect: NormalizedRect(x: 0.2, y: 0.2, width: 0.5, height: 0.5)))
            ),
            RecordingEffectSegment(
                startTime: 0.5,
                endTime: 1.5,
                payload: .motion3d(Motion3DEffectPayload(tiltX: 6, tiltY: -8, pushScale: 1.06))
            ),
            RecordingEffectSegment(
                startTime: 0.5,
                endTime: 1.8,
                payload: .sticker(StickerEffectPayload(assetIdentifier: "badge.star"))
            ),
        ]
        project.subtitleStyle.enabled = true
        project.subtitleStyle.showBilingual = true
        project.subtitleCues = [
            SubtitleCue(startTime: 0.5, endTime: 1.9, primaryText: "Capso W9", secondaryText: "端到端验证")
        ]

        let exported = try await CompositorExporter.export(
            source: sourceURL,
            project: project,
            cursorTimeline: nil,
            zoomInterpolator: nil,
            applyTrimRegions: true,
            destination: destinationURL,
            quality: .maximum,
            codec: .h264
        )

        let asset = AVURLAsset(url: exported)
        let outDuration = try await asset.load(.duration).seconds
        let videoTracks = try await asset.loadTracks(withMediaType: .video)
        let videoTrack = try XCTUnwrap(videoTracks.first)
        let outSize = try await videoTrack.load(.naturalSize)

        // Expected output duration: 0.5..1.5 @ 2x (=0.5s) + 1.5..2.0 @ 1x (=0.5s) ≈ 1.0s
        XCTAssertEqual(outDuration, 1.0, accuracy: 0.22)
        // ScenePreset.browserShowcase enforces 16:9 aspect ratio with even pixel dimensions
        XCTAssertEqual(Int(outSize.width) % 2, 0)
        XCTAssertEqual(Int(outSize.height) % 2, 0)
        XCTAssertEqual(outSize.width / outSize.height, 16.0 / 9.0, accuracy: 0.03)
    }

    // MARK: - 3. AudioDuckingPlanner Wired Automatically into ExportKit (M4A + MP4)

    func testAudioDuckingPlannerAutoResolvesRampsForDualTrackM4AExport() async throws {
        let sourceURL = try makeDualTrackAudioVideoFixture(duration: 2.0)
        let duckedOut = FileManager.default.temporaryDirectory
            .appendingPathComponent("capso-w9-ducked-\(UUID().uuidString).m4a")
        let unduckedOut = FileManager.default.temporaryDirectory
            .appendingPathComponent("capso-w9-unducked-\(UUID().uuidString).m4a")
        defer {
            try? FileManager.default.removeItem(at: sourceURL)
            try? FileManager.default.removeItem(at: duckedOut)
            try? FileManager.default.removeItem(at: unduckedOut)
        }

        let asset = AVURLAsset(url: sourceURL)
        let audioTracks = try await asset.loadTracks(withMediaType: .audio)
        XCTAssertEqual(audioTracks.count, 2)

        let duckingSettings = AudioMixSettings(
            systemVolume: 1.0,
            systemMuted: false,
            microphoneVolume: 0.0, // isolate system track in final mix so attenuation is directly measurable
            microphoneMuted: false,
            duckingEnabled: true,
            duckingAttenuationDB: -12.0
        )

        let analysisStore = AudioAnalysisStore()
        let rawDuckedLiveMix = try await analysisStore.buildLiveAudioMixThrowing(
            asset: asset,
            settings: duckingSettings
        )
        let duckedLiveMix = try XCTUnwrap(rawDuckedLiveMix)
        let duckingStats = await analysisStore.stats()
        XCTAssertGreaterThan(
            duckingStats.duckingPlanCount,
            0,
            "AudioDuckingPlanner should detect speech activity on track 1 and generate ramps"
        )

        let systemTrackID = audioTracks[0].trackID
        let systemInputParams = try XCTUnwrap(
            duckedLiveMix.inputParameters.first { $0.trackID == systemTrackID },
            "Live audio mix should include input parameters for the system audio track"
        )
        var speechStartVol: Float = 0
        var speechEndVol: Float = 0
        var speechTimeRange = CMTimeRange.zero
        let hasSpeechRamp = systemInputParams.getVolumeRamp(
            for: CMTime(seconds: 1.0, preferredTimescale: 600),
            startVolume: &speechStartVol,
            endVolume: &speechEndVol,
            timeRange: &speechTimeRange
        )
        XCTAssertTrue(hasSpeechRamp, "Live audio mix should provide a volume ramp for the system track during speech")
        XCTAssertLessThan(
            max(speechStartVol, speechEndVol),
            0.5,
            "Live preview AVAudioMix should attenuate the system track during the microphone speech window"
        )

        _ = try await M4AExporter.export(
            source: sourceURL,
            quality: .maximum,
            destination: duckedOut,
            audioMix: duckingSettings
        )

        var noDuckSettings = duckingSettings
        noDuckSettings.duckingEnabled = false
        _ = try await M4AExporter.export(
            source: sourceURL,
            quality: .maximum,
            destination: unduckedOut,
            audioMix: noDuckSettings
        )

        let duckedSpeechRMS = try await measureMonoRMS(url: duckedOut, start: 0.8, end: 1.3)
        let unduckedSpeechRMS = try await measureMonoRMS(url: unduckedOut, start: 0.8, end: 1.3)
        XCTAssertLessThan(duckedSpeechRMS, unduckedSpeechRMS * 0.5, "System audio should be ducked during microphone speech")
    }

    // MARK: - 4. EditorCoordinator Live Wiring (W4/W5/W6/W7 + Single-Pass Exports + Cross-Cut Cursor)

    func testEditorCoordinatorLiveServicesScenePresetsCursorStyleAndSinglePassExports() async throws {
        let sourceURL = try makeDualTrackAudioVideoFixture(duration: 1.5)
        let telemetryURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("capso-w9-telemetry-\(UUID().uuidString).json")
        let mp4URL = FileManager.default.temporaryDirectory
            .appendingPathComponent("capso-w9-export-\(UUID().uuidString).mp4")
        let m4aURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("capso-w9-export-\(UUID().uuidString).m4a")
        let gifURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("capso-w9-export-\(UUID().uuidString).gif")
        defer {
            try? FileManager.default.removeItem(at: sourceURL)
            try? FileManager.default.removeItem(at: telemetryURL)
            try? FileManager.default.removeItem(at: mp4URL)
            try? FileManager.default.removeItem(at: m4aURL)
            try? FileManager.default.removeItem(at: gifURL)
        }

        let telemetry = CursorTelemetryData(
            recordingAreaWidth: 160,
            recordingAreaHeight: 120,
            events: [
                CursorEvent(timestamp: 0.0, x: 0.1, y: 0.1, type: .move),
                CursorEvent(timestamp: 0.4, x: 0.2, y: 0.2, type: .leftClick),
                CursorEvent(timestamp: 0.5, x: 0.2, y: 0.2, type: .mouseUp),
                CursorEvent(timestamp: 1.0, x: 0.8, y: 0.8, type: .move),
                CursorEvent(timestamp: 1.4, x: 0.9, y: 0.9, type: .move),
            ]
        )
        try JSONEncoder().encode(telemetry).write(to: telemetryURL)

        let project = RecordingProject(
            sourceVideoURL: sourceURL,
            cursorTelemetryURL: telemetryURL,
            showsCursor: true,
            videoDuration: 1.5,
            videoSize: CGSize(width: 160, height: 120),
            recordingAreaSize: CGSize(width: 160, height: 120)
        )

        // Default live coordinator uses real W4/W5/W6/W7 services (zero stubs).
        let coordinator = EditorCoordinator(project: project, outputFormat: .mp4)
        XCTAssertTrue(coordinator.htmlFrameRasterizer is HTMLMotionRasterizer)

        await coordinator.waitForTelemetryReady()
        XCTAssertNotNil(coordinator.cursorTimeline)
        XCTAssertNotNil(coordinator.cursorOverlayProvider)

        // Updating CursorStyleConfig rebuilds CursorOverlayProvider with the new style.
        coordinator.project.cursorStyle = CursorStyleConfig(
            scale: 1.75,
            pointerStyle: .modern,
            clickRippleEnabled: true,
            clickRippleRadius: 32
        )
        await coordinator.waitForTelemetryReady()
        XCTAssertEqual(coordinator.cursorOverlayProvider?.styleConfig.pointerStyle, .modern)
        XCTAssertEqual(coordinator.cursorOverlayProvider?.clampedCursorScale ?? 0, 1.75, accuracy: 1e-6)

        // Applying real W5 ScenePreset updates project and supports ProjectUndoStack undo/redo.
        coordinator.applyScenePreset(.studioDark)
        XCTAssertEqual(coordinator.project.deviceFrame, ScenePreset.studioDark.deviceFrame)
        XCTAssertEqual(coordinator.project.aspectRatio, .ratio16x9)
        coordinator.undo()
        XCTAssertEqual(coordinator.project.deviceFrame, .none)
        coordinator.redo()
        XCTAssertEqual(coordinator.project.deviceFrame, ScenePreset.studioDark.deviceFrame)

        // Adding a trim rebuilds cross-cut CursorSmoother timeline.
        let prevRev = coordinator.cursorTimelineRevision
        coordinator.addCut(at: 0.5)
        await coordinator.waitForTelemetryReady()
        XCTAssertGreaterThan(coordinator.cursorTimelineRevision, prevRev)

        // Real W6 AcousticEditAnalyzer runs via live container.
        await coordinator.analyzeAcousticCuts()
        XCTAssertNil(coordinator.acousticAnalysisError)

        // Single-pass MP4 (HEVC), M4A, and GIF exports all succeed without closing the editor.
        _ = try await coordinator.exportVideo(format: .mp4, quality: .social, codec: .hevc, destination: mp4URL)
        XCTAssertTrue(FileManager.default.fileExists(atPath: mp4URL.path))

        _ = try await coordinator.exportVideo(format: .m4a, quality: .maximum, destination: m4aURL)
        XCTAssertTrue(FileManager.default.fileExists(atPath: m4aURL.path))

        _ = try await coordinator.exportVideo(format: .gif, quality: .web, destination: gifURL)
        let gifSource = try XCTUnwrap(CGImageSourceCreateWithURL(gifURL as CFURL, nil))
        XCTAssertEqual(CGImageSourceGetType(gifSource) as String?, UTType.gif.identifier)
        XCTAssertGreaterThan(CGImageSourceGetCount(gifSource), 0)

        coordinator.closeEditor()
    }

    // MARK: - 5. Non-Full-Frame (`lower-third`) HTML Overlay Sizing (MetalPreviewRenderer <-> MotionKit)

    func testMetalPreviewRendererNonFullFrameLowerThirdOverlaySizeIsSingleScaled() async throws {
        let output = AVPlayerItemVideoOutput(pixelBufferAttributes: nil)
        guard let renderer = MetalPreviewRenderer(player: AVPlayer(), videoOutput: output) else {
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

        let template = try XCTUnwrap(BuiltInMotionTemplates.template(id: BuiltInMotionTemplates.lowerThirdID))
        let payload = template.makeDefaultPayload()
        XCTAssertNotEqual(payload.rect, .fullFrame, "lower-third must be a non-full-frame template")

        let spy = RecordingMotionRasterizer(maxCacheEntries: 8)
        defer { Task { await spy.release() } }

        renderer.updateHTMLRasterizer(spy)
        _ = renderer.updateEffects([
            RecordingEffectSegment(startTime: 0.0, endTime: 4.0, payload: .htmlOverlay(payload))
        ])
        renderer.draw(in: view)

        // Wait for async WebKit snapshot to finish.
        let deadline = Date().addingTimeInterval(15.0)
        while renderer.htmlOverlayRefreshCount == 0 && Date() < deadline {
            try await Task.sleep(for: .milliseconds(50))
        }

        let records = await spy.snapshotRecords()
        XCTAssertFalse(records.canvasSizes.isEmpty, "Expected MetalPreviewRenderer to invoke renderFrame")
        XCTAssertFalse(records.outputSizes.isEmpty, "Expected HTMLMotionRasterizer to return a rasterized frame")

        // Verify MetalPreviewRenderer passed the FULL canvasSize (640x360), not pre-scaled by payload.rect.
        let passedCanvas = try XCTUnwrap(records.canvasSizes.first)
        XCTAssertEqual(passedCanvas.width, canvasSize.width, accuracy: 1.0)
        XCTAssertEqual(passedCanvas.height, canvasSize.height, accuracy: 1.0)

        // Verify HTMLMotionRasterizer scaled canvasSize by payload.rect ONCE (~358x90), not twice (~200x22).
        let renderedSize = try XCTUnwrap(records.outputSizes.first)
        let expectedWidth = canvasSize.width * CGFloat(payload.rect.width)
        let expectedHeight = canvasSize.height * CGFloat(payload.rect.height)
        XCTAssertEqual(renderedSize.width, expectedWidth, accuracy: 2.0)
        XCTAssertEqual(renderedSize.height, expectedHeight, accuracy: 2.0)
    }

    // MARK: - 6. MetalPreviewRenderer Full W5 Pipeline (Crop, AspectRatio, DeviceFrame, Effects, Subtitles)

    func testMetalPreviewRendererUpdatesFullW5CompositorPipeline() throws {
        let output = AVPlayerItemVideoOutput(pixelBufferAttributes: nil)
        guard let renderer = MetalPreviewRenderer(player: AVPlayer(), videoOutput: output) else {
            throw XCTSkip("Metal is unavailable")
        }
        let view = MTKView(frame: CGRect(x: 0, y: 0, width: 320, height: 180), device: renderer.device)
        view.autoResizeDrawable = false
        view.drawableSize = CGSize(width: 320, height: 180)
        view.delegate = renderer
        renderer.mtkView(view, drawableSizeWillChange: view.drawableSize)

        let changed = renderer.updateCompositor(
            sourceSize: CGSize(width: 320, height: 240),
            backgroundStyle: ScenePreset.browserShowcase.backgroundStyle,
            cropRect: NormalizedRect(x: 0.1, y: 0.1, width: 0.8, height: 0.8),
            aspectRatio: .ratio16x9,
            deviceFrame: ScenePreset.browserShowcase.deviceFrame
        )
        XCTAssertTrue(changed)
        let outSize = try XCTUnwrap(renderer.currentCompositorOutputSize)
        XCTAssertEqual(outSize.width / outSize.height, 16.0 / 9.0, accuracy: 0.04)

        let subtitleChanged = renderer.updateSubtitles(
            cues: [SubtitleCue(startTime: 0, endTime: 2, primaryText: "Live Metal Subtitle")],
            style: SubtitleStyle(enabled: true)
        )
        XCTAssertTrue(subtitleChanged)
    }

    // MARK: - 7. MotionKit HTMLMotionRasterizer <-> ExportKit CompositorExporter End-to-End

    func testCompositorExporterWithLiveHTMLMotionRasterizerSinglePassExport() async throws {
        let sourceURL = try EditorVideoFixture.make(
            frames: (0..<6).map { (Int64($0), 0x30) },
            timescale: 12,
            width: 320,
            height: 180
        )
        let destinationURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("capso-w9-html-export-\(UUID().uuidString).mp4")
        defer {
            try? FileManager.default.removeItem(at: sourceURL)
            try? FileManager.default.removeItem(at: destinationURL)
        }

        let template = try XCTUnwrap(BuiltInMotionTemplates.template(id: BuiltInMotionTemplates.titleCardID))
        var project = RecordingProject(
            sourceVideoURL: sourceURL,
            showsCursor: false,
            videoDuration: 0.5,
            videoSize: CGSize(width: 320, height: 180),
            recordingAreaSize: CGSize(width: 320, height: 180)
        )
        project.effectSegments = [
            RecordingEffectSegment(
                startTime: 0.0,
                endTime: 0.3,
                payload: .htmlOverlay(template.makeDefaultPayload())
            )
        ]

        let rasterizer = HTMLMotionRasterizer(maxCacheEntries: 16, quantizationFPS: 30, maxPoolSize: 1)
        defer { Task { await rasterizer.shutdown() } }

        let exported = try await CompositorExporter.export(
            source: sourceURL,
            project: project,
            cursorTimeline: nil,
            zoomInterpolator: nil,
            applyTrimRegions: true,
            destination: destinationURL,
            quality: .maximum,
            codec: .h264,
            htmlRasterizer: rasterizer
        )

        XCTAssertTrue(FileManager.default.fileExists(atPath: exported.path))
        let stats = await rasterizer.stats()
        XCTAssertGreaterThan(stats.snapshotCount, 0, "HTMLMotionRasterizer should rasterize active HTML overlay frames")
    }

    func testCompositorExporterNonFullFrameLowerThirdSizingWithRealHTMLMotionRasterizer() async throws {
        let sourceSize = CGSize(width: 640, height: 360)
        let sourceURL = try EditorVideoFixture.make(
            frames: (0..<6).map { (Int64($0), 0x20) },
            timescale: 12,
            width: Int(sourceSize.width),
            height: Int(sourceSize.height)
        )
        let destinationURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("capso-w9-lower-third-export-\(UUID().uuidString).mp4")
        defer {
            try? FileManager.default.removeItem(at: sourceURL)
            try? FileManager.default.removeItem(at: destinationURL)
        }

        let template = try XCTUnwrap(BuiltInMotionTemplates.template(id: BuiltInMotionTemplates.lowerThirdID))
        let payload = template.makeDefaultPayload()
        XCTAssertNotEqual(payload.rect, .fullFrame, "lower-third must be a non-full-frame template")

        var project = RecordingProject(
            sourceVideoURL: sourceURL,
            showsCursor: false,
            videoDuration: 0.5,
            videoSize: sourceSize,
            recordingAreaSize: sourceSize
        )
        project.backgroundStyle = BackgroundStyle(enabled: false)
        project.effectSegments = [
            RecordingEffectSegment(
                startTime: 0.0,
                endTime: 0.4,
                payload: .htmlOverlay(payload)
            )
        ]

        let spy = RecordingMotionRasterizer()
        defer { Task { await spy.release() } }

        let exported = try await CompositorExporter.export(
            source: sourceURL,
            project: project,
            cursorTimeline: nil,
            zoomInterpolator: nil,
            applyTrimRegions: true,
            destination: destinationURL,
            quality: .maximum,
            codec: .h264,
            htmlRasterizer: spy
        )

        XCTAssertTrue(FileManager.default.fileExists(atPath: exported.path))
        let records = await spy.snapshotRecords()
        XCTAssertFalse(records.canvasSizes.isEmpty, "CompositorExporter should call HTMLMotionRasterizer for active lower-third frames")
        XCTAssertFalse(records.outputSizes.isEmpty)

        // Verify CompositorExporter passed the FULL compositor canvasSize (640x360), not pre-scaled by payload.rect.
        let passedCanvas = try XCTUnwrap(records.canvasSizes.first)
        XCTAssertEqual(passedCanvas.width, sourceSize.width, accuracy: 1.0)
        XCTAssertEqual(passedCanvas.height, sourceSize.height, accuracy: 1.0)

        // Verify real HTMLMotionRasterizer scaled canvasSize by payload.rect ONCE (~358x90), not twice (~200x22).
        let renderedSize = try XCTUnwrap(records.outputSizes.first)
        let expectedWidth = sourceSize.width * CGFloat(payload.rect.width)
        let expectedHeight = sourceSize.height * CGFloat(payload.rect.height)
        XCTAssertEqual(renderedSize.width, expectedWidth, accuracy: 2.0)
        XCTAssertEqual(renderedSize.height, expectedHeight, accuracy: 2.0)

        let outAsset = AVURLAsset(url: exported)
        let outTracks = try await outAsset.loadTracks(withMediaType: .video)
        let outTrack = try XCTUnwrap(outTracks.first)
        let outSize = try await outTrack.load(.naturalSize)
        XCTAssertEqual(outSize.width, sourceSize.width, accuracy: 1.0)
        XCTAssertEqual(outSize.height, sourceSize.height, accuracy: 1.0)
    }

    // MARK: - 8. Single-Track "Microphone" Tagged Recording Role Parity (RecordingKit -> ExportKit + Live Preview)

    func testSingleTrackMicrophoneTaggedRecordingMuteParityAcrossAudioMixHelperLiveMixAndExport() async throws {
        let sourceURL = try makeSingleTrackTaggedMicrophoneFixture(duration: 1.0)
        let micMutedOut = FileManager.default.temporaryDirectory
            .appendingPathComponent("capso-w9-mic-only-muted-\(UUID().uuidString).m4a")
        let sysMutedOut = FileManager.default.temporaryDirectory
            .appendingPathComponent("capso-w9-mic-only-sysmuted-\(UUID().uuidString).m4a")
        defer {
            try? FileManager.default.removeItem(at: sourceURL)
            try? FileManager.default.removeItem(at: micMutedOut)
            try? FileManager.default.removeItem(at: sysMutedOut)
        }

        let asset = AVURLAsset(url: sourceURL)
        let tracks = try await asset.loadTracks(withMediaType: .audio)
        XCTAssertEqual(tracks.count, 1)

        // 1. AudioMixHelper resolves the single track as .microphone via its "Microphone" title metadata.
        let roles = await AudioMixHelper.resolveTrackRoles(for: tracks)
        XCTAssertEqual(roles, [.microphone])

        let micMutedSettings = AudioMixSettings(
            systemVolume: 1.0,
            systemMuted: false,
            microphoneVolume: 1.0,
            microphoneMuted: true
        )
        let sysMutedSettings = AudioMixSettings(
            systemVolume: 1.0,
            systemMuted: true,
            microphoneVolume: 1.0,
            microphoneMuted: false
        )

        // 2. Live preview audio mix matches export role resolution (mutes mic when microphoneMuted == true).
        let rawLiveMicMutedMix = try await AudioAnalysisStore().buildLiveAudioMixThrowing(asset: asset, settings: micMutedSettings)
        let liveMicMutedMix = try XCTUnwrap(rawLiveMicMutedMix)
        let liveMicMutedParams = try XCTUnwrap(liveMicMutedMix.inputParameters.first)
        var startVol: Float = -1
        var endVol: Float = -1
        XCTAssertTrue(
            liveMicMutedParams.getVolumeRamp(for: .zero, startVolume: &startVol, endVolume: &endVol, timeRange: nil)
        )
        XCTAssertEqual(startVol, 0.0, accuracy: 1e-4)

        let rawLiveSysMutedMix = try await AudioAnalysisStore().buildLiveAudioMixThrowing(asset: asset, settings: sysMutedSettings)
        let liveSysMutedMix = try XCTUnwrap(rawLiveSysMutedMix)
        let liveSysMutedParams = try XCTUnwrap(liveSysMutedMix.inputParameters.first)
        startVol = -1
        endVol = -1
        XCTAssertTrue(
            liveSysMutedParams.getVolumeRamp(for: .zero, startVolume: &startVol, endVolume: &endVol, timeRange: nil)
        )
        XCTAssertEqual(startVol, 1.0, accuracy: 1e-4)

        // 3. End-to-end export via M4AExporter respects the "Microphone" role metadata.
        _ = try await M4AExporter.export(
            source: sourceURL,
            quality: .maximum,
            destination: micMutedOut,
            audioMix: micMutedSettings
        )
        _ = try await M4AExporter.export(
            source: sourceURL,
            quality: .maximum,
            destination: sysMutedOut,
            audioMix: sysMutedSettings
        )

        let micMutedRMS = try await measureMonoRMS(url: micMutedOut, start: 0.1, end: 0.8)
        let sysMutedRMS = try await measureMonoRMS(url: sysMutedOut, start: 0.1, end: 0.8)
        XCTAssertLessThan(micMutedRMS, 0.005, "Muting microphone must silence a single-track Microphone recording")
        XCTAssertGreaterThan(sysMutedRMS, 0.1, "Muting system audio must leave a single-track Microphone recording audible")
    }

    func testLiveAudioMixAttachesPostMixGainTapWhenVolumeExceeds100Percent() async throws {
        let sourceURL = try makeDualTrackAudioVideoFixture(duration: 1.0)
        defer { try? FileManager.default.removeItem(at: sourceURL) }

        let asset = AVURLAsset(url: sourceURL)

        // 200% System + 100% Mic -> normalized track gains 1.0 & 0.5 plus post-mix gain tap (2.0x).
        let boostedSettings = AudioMixSettings(
            systemVolume: 2.0,
            systemMuted: false,
            microphoneVolume: 1.0,
            microphoneMuted: false
        )
        let rawBoostedMix = try await AudioAnalysisStore().buildLiveAudioMixThrowing(asset: asset, settings: boostedSettings)
        let boostedMix = try XCTUnwrap(rawBoostedMix)
        XCTAssertEqual(boostedMix.inputParameters.count, 2)

        for (index, params) in boostedMix.inputParameters.enumerated() {
            XCTAssertNotNil(
                params.audioTapProcessor,
                "Track \(index) must attach post-mix MTAudioProcessingTap when volume > 100%"
            )
            var startVol: Float = -1
            var endVol: Float = -1
            XCTAssertTrue(
                params.getVolumeRamp(for: .zero, startVolume: &startVol, endVolume: &endVol, timeRange: nil)
            )
            let expectedNormalized: Float = index == 0 ? 1.0 : 0.5
            XCTAssertEqual(startVol, expectedNormalized, accuracy: 1e-4)
        }

        // <= 100% volumes must NOT attach a processing tap.
        let unitySettings = AudioMixSettings(
            systemVolume: 1.0,
            systemMuted: false,
            microphoneVolume: 0.6,
            microphoneMuted: false
        )
        let rawUnityMix = try await AudioAnalysisStore().buildLiveAudioMixThrowing(asset: asset, settings: unitySettings)
        let unityMix = try XCTUnwrap(rawUnityMix)
        XCTAssertEqual(unityMix.inputParameters.count, 2)
        for params in unityMix.inputParameters {
            XCTAssertNil(params.audioTapProcessor)
        }
    }

    // MARK: - 9. Imported Rotated Video Preview vs CompositorExporter Parity

    func testRotatedPortraitImportedVideoPreviewMatchesCompositorExporterCornerForCorner() async throws {
        // 640x360 natural buffer with 90° clockwise preferredTransform -> 360x640 portrait display.
        let naturalW = 640
        let naturalH = 360
        let rot90 = CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: CGFloat(naturalH), ty: 0)
        let expectedOrientedSize = CGSize(width: 360, height: 640)

        let sourceURL = try makeRotatedFourQuadrantVideoFixture(
            width: naturalW,
            height: naturalH,
            preferredTransform: rot90
        )
        let exportedURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("capso-w9-rotated-export-\(UUID().uuidString).mp4")
        let suite = "W9RotatedPreviewTest.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer {
            try? FileManager.default.removeItem(at: sourceURL)
            try? FileManager.default.removeItem(at: exportedURL)
            UserDefaults.standard.removePersistentDomain(forName: suite)
        }

        // 1. Verify orientedVideoSize returns 360x640 portrait.
        let orientedSize = MetalPreviewRenderer.orientedVideoSize(
            naturalSize: CGSize(width: naturalW, height: naturalH),
            preferredTransform: rot90
        )
        XCTAssertEqual(orientedSize, expectedOrientedSize)

        // 2. Verify RecordingCoordinator.openLocalVideo populates oriented videoSize & preferredTransform.
        let recCoordinator = RecordingCoordinator(settings: AppSettings(defaults: defaults))
        XCTAssertTrue(recCoordinator.openLocalVideo(at: sourceURL))
        let openDeadline = Date(timeIntervalSinceNow: 4.0)
        while recCoordinator.editorCoordinator == nil && Date() < openDeadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        let editor = try XCTUnwrap(recCoordinator.editorCoordinator)
        defer { recCoordinator.editorWindow?.close() }
        XCTAssertEqual(editor.project.videoSize, expectedOrientedSize)
        XCTAssertEqual(editor.project.recordingAreaSize, expectedOrientedSize)
        XCTAssertEqual(editor.videoPreferredTransform, rot90)

        // 3. Export via CompositorExporter and read back the 4 corner quadrant colors.
        var exportProject = editor.project
        exportProject.backgroundStyle = BackgroundStyle(enabled: false)
        _ = try await CompositorExporter.export(
            source: sourceURL,
            project: exportProject,
            cursorTimeline: nil,
            zoomInterpolator: nil,
            applyTrimRegions: false,
            destination: exportedURL,
            quality: .maximum,
            codec: .h264
        )

        let exportAsset = AVURLAsset(url: exportedURL)
        let exportGenerator = AVAssetImageGenerator(asset: exportAsset)
        exportGenerator.appliesPreferredTrackTransform = true
        exportGenerator.requestedTimeToleranceBefore = .zero
        exportGenerator.requestedTimeToleranceAfter = CMTime(seconds: 0.2, preferredTimescale: 600)
        let exportedCGImage = try await exportGenerator.image(at: .zero).image
        XCTAssertEqual(exportedCGImage.width, 360)
        XCTAssertEqual(exportedCGImage.height, 640)

        func sampleCGImageTopLeft(_ image: CGImage, x: Int, y: Int) -> (r: UInt8, g: UInt8, b: UInt8) {
            var pixel = [UInt8](repeating: 0, count: 4)
            let cs = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
            let ctx = CGContext(
                data: &pixel,
                width: 1,
                height: 1,
                bitsPerComponent: 8,
                bytesPerRow: 4,
                space: cs,
                bitmapInfo: CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
            )!
            let cgY = image.height - 1 - y
            ctx.draw(image, in: CGRect(x: -x, y: -cgY, width: image.width, height: image.height))
            return (pixel[0], pixel[1], pixel[2])
        }

        // 4. Render the same rotated source video through MetalPreviewRenderer (real AVPlayer + AVPlayerItemVideoOutput).
        let player = AVPlayer()
        let item = AVPlayerItem(url: sourceURL)
        let videoOutput = AVPlayerItemVideoOutput(pixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferMetalCompatibilityKey as String: true,
        ])
        item.add(videoOutput)
        defer { item.remove(videoOutput) }

        guard let renderer = MetalPreviewRenderer(
            player: player,
            videoOutput: videoOutput,
            videoPreferredTransform: editor.videoPreferredTransform
        ) else {
            throw XCTSkip("Metal is unavailable")
        }

        let previewView = MTKView(
            frame: CGRect(origin: .zero, size: expectedOrientedSize),
            device: renderer.device
        )
        let previewWindow = NSWindow(
            contentRect: previewView.frame,
            styleMask: .borderless,
            backing: .buffered,
            defer: false
        )
        previewWindow.contentView = previewView
        defer { previewWindow.contentView = nil }
        previewView.autoResizeDrawable = false
        previewView.framebufferOnly = false
        previewView.drawableSize = expectedOrientedSize
        previewView.delegate = renderer

        var capturedTexture: MTLTexture?
        renderer.onRenderedTextureForTesting = { sourceTexture, commandBuffer in
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: sourceTexture.pixelFormat,
                width: sourceTexture.width,
                height: sourceTexture.height,
                mipmapped: false
            )
            descriptor.usage = [.shaderRead]
            descriptor.storageMode = .shared
            guard let copy = renderer.device.makeTexture(descriptor: descriptor),
                  let blit = commandBuffer.makeBlitCommandEncoder() else { return }
            blit.copy(
                from: sourceTexture,
                sourceSlice: 0,
                sourceLevel: 0,
                sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0),
                sourceSize: MTLSize(width: sourceTexture.width, height: sourceTexture.height, depth: 1),
                to: copy,
                destinationSlice: 0,
                destinationLevel: 0,
                destinationOrigin: MTLOrigin(x: 0, y: 0, z: 0)
            )
            blit.endEncoding()
            capturedTexture = copy
        }

        renderer.mtkView(previewView, drawableSizeWillChange: expectedOrientedSize)
        _ = renderer.updateCompositor(
            sourceSize: expectedOrientedSize,
            backgroundStyle: BackgroundStyle(enabled: false)
        )
        renderer.syncPlaybackState(isPlaying: false, didSeek: false, settingsChanged: true, in: previewView)
        player.replaceCurrentItem(with: item)

        let renderDeadline = Date(timeIntervalSinceNow: 5.0)
        while renderer.renderedFrameCount == 0 && Date() < renderDeadline {
            if videoOutput.hasNewPixelBuffer(forItemTime: player.currentTime()) {
                previewView.draw()
            } else {
                try await Task.sleep(for: .milliseconds(20))
            }
        }
        renderer.waitUntilRenderedForTesting()

        let previewTexture = try XCTUnwrap(capturedTexture, "MetalPreviewRenderer must render rotated video frame")
        XCTAssertEqual(previewTexture.width, 360)
        XCTAssertEqual(previewTexture.height, 640)

        let texW = previewTexture.width
        let texH = previewTexture.height
        var texBytes = [UInt8](repeating: 0, count: texW * texH * 4)
        previewTexture.getBytes(
            &texBytes,
            bytesPerRow: texW * 4,
            from: MTLRegionMake2D(0, 0, texW, texH),
            mipmapLevel: 0
        )

        func samplePreviewTopLeft(x: Int, y: Int) -> (r: UInt8, g: UInt8, b: UInt8) {
            let off = (y * texW + x) * 4
            // MTKView colorPixelFormat is .bgra8Unorm (B, G, R, A) with row 0 at top.
            return (texBytes[off + 2], texBytes[off + 1], texBytes[off])
        }

        // 5. Compare all 4 corner quadrants between MetalPreviewRenderer and CompositorExporter.
        let corners: [(name: String, x: Int, y: Int)] = [
            ("top-left (Blue)", 60, 80),
            ("top-right (Red)", 300, 80),
            ("bottom-right (Green)", 300, 560),
            ("bottom-left (Yellow)", 60, 560),
        ]

        for corner in corners {
            let previewPx = samplePreviewTopLeft(x: corner.x, y: corner.y)
            let exportPx = sampleCGImageTopLeft(exportedCGImage, x: corner.x, y: corner.y)
            XCTAssertLessThan(abs(Int(previewPx.r) - Int(exportPx.r)), 35, "\(corner.name) R mismatch: preview=\(previewPx) export=\(exportPx)")
            XCTAssertLessThan(abs(Int(previewPx.g) - Int(exportPx.g)), 35, "\(corner.name) G mismatch: preview=\(previewPx) export=\(exportPx)")
            XCTAssertLessThan(abs(Int(previewPx.b) - Int(exportPx.b)), 35, "\(corner.name) B mismatch: preview=\(previewPx) export=\(exportPx)")
        }

        // Explicitly verify exact upright corner colors (zero sideways rotation, zero vertical flip):
        let tl = samplePreviewTopLeft(x: 60, y: 80)
        let tr = samplePreviewTopLeft(x: 300, y: 80)
        let br = samplePreviewTopLeft(x: 300, y: 560)
        let bl = samplePreviewTopLeft(x: 60, y: 560)
        XCTAssertTrue(tl.b > 170 && tl.r < 70 && tl.g < 70, "Top-left must be Blue, got \(tl)")
        XCTAssertTrue(tr.r > 170 && tr.g < 70 && tr.b < 70, "Top-right must be Red, got \(tr)")
        XCTAssertTrue(br.g > 170 && br.r < 70 && br.b < 70, "Bottom-right must be Green, got \(br)")
        XCTAssertTrue(bl.r > 170 && bl.g > 170 && bl.b < 70, "Bottom-left must be Yellow, got \(bl)")

        // 6. Direct EditorCoordinator(project:) without passing videoPreferredTransform resolves it asynchronously.
        let unorientedProject = RecordingProject(
            sourceVideoURL: sourceURL,
            showsCursor: false,
            videoDuration: 0.4,
            videoSize: CGSize(width: naturalW, height: naturalH),
            recordingAreaSize: CGSize(width: naturalW, height: naturalH),
            ownsSourceFile: false
        )
        let directCoordinator = EditorCoordinator(project: unorientedProject, outputFormat: .mp4)
        let resolveDeadline = Date(timeIntervalSinceNow: 4.0)
        while directCoordinator.videoPreferredTransform == .identity && Date() < resolveDeadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(directCoordinator.videoPreferredTransform, rot90)
        XCTAssertEqual(directCoordinator.project.videoSize, expectedOrientedSize)
        XCTAssertEqual(directCoordinator.project.recordingAreaSize, expectedOrientedSize)
    }

    private func makeRotatedFourQuadrantVideoFixture(
        width: Int,
        height: Int,
        preferredTransform: CGAffineTransform
    ) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("capso-w9-rotated-\(UUID().uuidString).mov")
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        let videoInput = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
            AVVideoColorPropertiesKey: [
                AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
                AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2,
            ],
        ])
        videoInput.expectsMediaDataInRealTime = false
        videoInput.transform = preferredTransform
        writer.add(videoInput)

        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: videoInput,
            sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: width,
                kCVPixelBufferHeightKey as String: height,
            ]
        )
        guard writer.startWriting() else {
            throw writer.error ?? NSError(domain: "W9RotatedFixture", code: 1)
        }
        writer.startSession(atSourceTime: .zero)

        var pbOpt: CVPixelBuffer?
        let status = CVPixelBufferCreate(
            kCFAllocatorDefault,
            width,
            height,
            kCVPixelFormatType_32BGRA,
            [kCVPixelBufferCGImageCompatibilityKey: true,
             kCVPixelBufferCGBitmapContextCompatibilityKey: true] as CFDictionary,
            &pbOpt
        )
        guard status == kCVReturnSuccess, let pb = pbOpt else {
            throw NSError(domain: "W9RotatedFixture", code: 2)
        }
        CVPixelBufferLockBaseAddress(pb, [])
        if let basePtr = CVPixelBufferGetBaseAddress(pb)?.assumingMemoryBound(to: UInt8.self) {
            let bpr = CVPixelBufferGetBytesPerRow(pb)
            for y in 0..<height {
                let isTop = y < height / 2
                let row = basePtr.advanced(by: y * bpr)
                for x in 0..<width {
                    let isLeft = x < width / 2
                    let off = x * 4
                    if isTop && isLeft {
                        // Raw top-left -> Red (BGRA)
                        row[off] = 0; row[off + 1] = 0; row[off + 2] = 255; row[off + 3] = 255
                    } else if isTop && !isLeft {
                        // Raw top-right -> Green (BGRA)
                        row[off] = 0; row[off + 1] = 255; row[off + 2] = 0; row[off + 3] = 255
                    } else if !isTop && isLeft {
                        // Raw bottom-left -> Blue (BGRA)
                        row[off] = 255; row[off + 1] = 0; row[off + 2] = 0; row[off + 3] = 255
                    } else {
                        // Raw bottom-right -> Yellow (BGRA)
                        row[off] = 0; row[off + 1] = 255; row[off + 2] = 255; row[off + 3] = 255
                    }
                }
            }
        }
        CVPixelBufferUnlockBaseAddress(pb, [])

        for i in 0..<4 {
            while !videoInput.isReadyForMoreMediaData {
                guard writer.status == .writing else {
                    throw writer.error ?? NSError(domain: "W9Test", code: 3)
                }
                Thread.sleep(forTimeInterval: 0.001)
            }
            adaptor.append(pb, withPresentationTime: CMTime(value: CMTimeValue(i), timescale: 10))
        }
        videoInput.markAsFinished()
        let group = DispatchGroup()
        group.enter()
        writer.finishWriting { group.leave() }
        group.wait()
        guard writer.status == .completed else {
            throw writer.error ?? NSError(domain: "W9RotatedFixture", code: 3)
        }
        return url
    }

    // MARK: - Synthetic Audio+Video Fixture Helpers

    private struct SyntheticAudioTrackSpec {
        let title: String?
        let frequency: Double
        let amplitudeAtChunkStart: (TimeInterval) -> Float
    }

    private func makeSingleTrackTaggedMicrophoneFixture(duration: TimeInterval) throws -> URL {
        try makeSyntheticAudioVideoFixture(
            prefix: "capso-w9-mic-only",
            duration: duration,
            videoFillByte: 0x44,
            audioTracks: [
                SyntheticAudioTrackSpec(
                    title: "Microphone",
                    frequency: 660,
                    amplitudeAtChunkStart: { _ in 0.45 }
                )
            ]
        )
    }

    private func makeDualTrackAudioVideoFixture(duration: TimeInterval) throws -> URL {
        // Track 0 (System): continuous 440Hz tone at 0.4 amplitude across full duration.
        // Track 1 (Mic): silent 0.0..0.6s, active 880Hz speech tone 0.6..1.5s at 0.5 amplitude, silent 1.5..end.
        try makeSyntheticAudioVideoFixture(
            prefix: "capso-w9-dualaudio",
            duration: duration,
            videoFillByte: 0x55,
            audioTracks: [
                SyntheticAudioTrackSpec(
                    title: nil,
                    frequency: 440,
                    amplitudeAtChunkStart: { _ in 0.4 }
                ),
                SyntheticAudioTrackSpec(
                    title: nil,
                    frequency: 880,
                    amplitudeAtChunkStart: { ($0 >= 0.6 && $0 < 1.5) ? 0.5 : 0.0 }
                ),
            ]
        )
    }

    private func makeSyntheticAudioVideoFixture(
        prefix: String,
        duration: TimeInterval,
        videoFillByte: Int32,
        audioTracks: [SyntheticAudioTrackSpec]
    ) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString).mov")
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)

        let width = 160
        let height = 120
        let fps = 15
        let videoInput = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
            AVVideoColorPropertiesKey: [
                AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
                AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2,
            ],
        ])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: videoInput,
            sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: width,
                kCVPixelBufferHeightKey as String: height,
            ]
        )
        writer.add(videoInput)

        let audioSettings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: 48_000,
            AVNumberOfChannelsKey: 2,
            AVEncoderBitRateKey: 128_000,
        ]
        let audioInputs: [(input: AVAssetWriterInput, spec: SyntheticAudioTrackSpec)] = audioTracks.map { spec in
            let input = AVAssetWriterInput(mediaType: .audio, outputSettings: audioSettings)
            if let title = spec.title {
                let titleItem = AVMutableMetadataItem()
                titleItem.identifier = .commonIdentifierTitle
                titleItem.value = title as NSString
                titleItem.extendedLanguageTag = "und"
                input.metadata = [(titleItem.copy() as? AVMetadataItem) ?? titleItem]
            }
            writer.add(input)
            return (input, spec)
        }

        guard writer.startWriting() else {
            throw NSError(domain: "W9Test", code: 1)
        }
        writer.startSession(atSourceTime: .zero)

        let totalFrames = Int((duration * Double(fps)).rounded())
        let sampleRate = 48_000
        let chunkFrames = 4800 // 100ms chunks
        let totalChunks = Int((duration / 0.1).rounded())

        var frameIndex = 0
        var videoFinished = totalFrames == 0
        if videoFinished { videoInput.markAsFinished() }
        var audioChunkIndices = Array(repeating: 0, count: audioInputs.count)
        var audioFinished = audioInputs.map { _ in totalChunks == 0 }
        for idx in audioInputs.indices where audioFinished[idx] {
            audioInputs[idx].input.markAsFinished()
        }

        // Interleave video and all audio tracks whenever each input is ready so
        // AVAssetWriter never deadlocks on multi-track backpressure.
        let deadline = Date().addingTimeInterval(30)
        while !videoFinished || audioFinished.contains(false) {
            guard writer.status == .writing else {
                throw writer.error ?? NSError(domain: "W9Test", code: 3)
            }
            guard Date() < deadline else {
                writer.cancelWriting()
                throw NSError(domain: "W9Test", code: 4)
            }
            var progressed = false

            if !videoFinished, videoInput.isReadyForMoreMediaData {
                var pb: CVPixelBuffer?
                CVPixelBufferCreate(kCFAllocatorDefault, width, height, kCVPixelFormatType_32BGRA, nil, &pb)
                if let pb {
                    CVPixelBufferLockBaseAddress(pb, [])
                    if let ptr = CVPixelBufferGetBaseAddress(pb) {
                        memset(ptr, videoFillByte, CVPixelBufferGetDataSize(pb))
                    }
                    CVPixelBufferUnlockBaseAddress(pb, [])
                    adaptor.append(pb, withPresentationTime: CMTime(value: CMTimeValue(frameIndex), timescale: CMTimeScale(fps)))
                }
                frameIndex += 1
                if frameIndex >= totalFrames {
                    videoInput.markAsFinished()
                    videoFinished = true
                }
                progressed = true
            }

            for idx in audioInputs.indices where !audioFinished[idx] {
                let (input, spec) = audioInputs[idx]
                if input.isReadyForMoreMediaData {
                    let chunk = audioChunkIndices[idx]
                    let chunkStart = Double(chunk) * 0.1
                    let pts = CMTime(value: CMTimeValue(chunk * chunkFrames), timescale: CMTimeScale(sampleRate))
                    if let buf = makeStereoSineBuffer(
                        frameCount: chunkFrames,
                        sampleRate: Double(sampleRate),
                        frequency: spec.frequency,
                        amplitude: spec.amplitudeAtChunkStart(chunkStart),
                        pts: pts
                    ) {
                        input.append(buf)
                    }
                    audioChunkIndices[idx] = chunk + 1
                    if audioChunkIndices[idx] >= totalChunks {
                        input.markAsFinished()
                        audioFinished[idx] = true
                    }
                    progressed = true
                }
            }

            if !progressed {
                Thread.sleep(forTimeInterval: 0.001)
            }
        }

        let group = DispatchGroup()
        group.enter()
        writer.finishWriting { group.leave() }
        group.wait()
        guard writer.status == .completed else {
            throw writer.error ?? NSError(domain: "W9Test", code: 2)
        }
        return url
    }

    private func makeStereoSineBuffer(
        frameCount: Int,
        sampleRate: Double,
        frequency: Double,
        amplitude: Float,
        pts: CMTime
    ) -> CMSampleBuffer? {
        var asbd = AudioStreamBasicDescription(
            mSampleRate: sampleRate,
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
        ) == noErr, let formatDesc else { return nil }

        let byteCount = frameCount * 8
        var samples = [Float](repeating: 0, count: frameCount * 2)
        if amplitude > 0 {
            for i in 0..<frameCount {
                let value = amplitude * sinf(Float(2.0 * Double.pi * frequency * Double(i) / sampleRate))
                samples[i * 2] = value
                samples[i * 2 + 1] = value
            }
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
        ) == kCMBlockBufferNoErr, let blockBuffer else { return nil }

        _ = samples.withUnsafeBytes { raw in
            CMBlockBufferReplaceDataBytes(with: raw.baseAddress!, blockBuffer: blockBuffer, offsetIntoDestination: 0, dataLength: byteCount)
        }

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
            formatDescription: formatDesc,
            sampleCount: frameCount,
            sampleTimingEntryCount: 1,
            sampleTimingArray: &timing,
            sampleSizeEntryCount: 0,
            sampleSizeArray: nil,
            sampleBufferOut: &sampleBuffer
        ) == noErr else { return nil }
        return sampleBuffer
    }

    private func measureMonoRMS(url: URL, start: TimeInterval, end: TimeInterval) async throws -> Float {
        let asset = AVURLAsset(url: url)
        let audioTracks = try await asset.loadTracks(withMediaType: .audio)
        let track = try XCTUnwrap(audioTracks.first)
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: 48_000,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsNonInterleaved: false,
            AVLinearPCMIsBigEndianKey: false,
        ])
        reader.add(output)
        reader.timeRange = CMTimeRange(
            start: CMTime(seconds: start, preferredTimescale: 600),
            end: CMTime(seconds: end, preferredTimescale: 600)
        )
        XCTAssertTrue(reader.startReading())

        var sumSq: Double = 0
        var count = 0
        while let sb = output.copyNextSampleBuffer(),
              let bb = CMSampleBufferGetDataBuffer(sb) {
            var length = 0
            var ptr: UnsafeMutablePointer<Int8>?
            if CMBlockBufferGetDataPointer(bb, atOffset: 0, lengthAtOffsetOut: nil, totalLengthOut: &length, dataPointerOut: &ptr) == kCMBlockBufferNoErr,
               let ptr, length >= 4 {
                let floatCount = length / 4
                ptr.withMemoryRebound(to: Float.self, capacity: floatCount) { floats in
                    for i in 0..<floatCount {
                        let v = Double(floats[i])
                        sumSq += v * v
                    }
                    count += floatCount
                }
            }
        }
        guard count > 0 else { return 0 }
        return Float(sqrt(sumSq / Double(count)))
    }
}
