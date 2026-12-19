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
        let exportSlices = ExportCompositionBuilder.computeSlices(
            sourceDuration: 10.0,
            trimRegions: trims,
            speedSegments: speeds,
            freezeFrameSegments: freezes
        )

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

        let resolvedRamps = await AudioMixHelper.resolveDuckingRamps(
            asset: asset,
            audioTracks: audioTracks,
            settings: duckingSettings
        )
        XCTAssertFalse(resolvedRamps.isEmpty, "AudioDuckingPlanner should detect speech activity on track 1 and generate ramps")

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
        actor RecordingMotionRasterizer: HTMLFrameRasterizing {
            let inner: HTMLMotionRasterizer
            private(set) var receivedCanvasSizes: [CGSize] = []
            private(set) var outputImageSizes: [CGSize] = []

            init() {
                self.inner = HTMLMotionRasterizer(maxCacheEntries: 8, quantizationFPS: 30, maxPoolSize: 1)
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
                await inner.releaseWebViews()
            }

            func snapshotRecords() -> (canvasSizes: [CGSize], outputSizes: [CGSize]) {
                (receivedCanvasSizes, outputImageSizes)
            }
        }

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

        let spy = RecordingMotionRasterizer()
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
        defer { Task { await rasterizer.releaseWebViews() } }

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
        actor ExportRecordingMotionRasterizer: HTMLFrameRasterizing {
            let inner: HTMLMotionRasterizer
            private(set) var receivedCanvasSizes: [CGSize] = []
            private(set) var outputImageSizes: [CGSize] = []

            init() {
                self.inner = HTMLMotionRasterizer(maxCacheEntries: 16, quantizationFPS: 30, maxPoolSize: 1)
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
                await inner.releaseWebViews()
            }

            func snapshotRecords() -> (canvasSizes: [CGSize], outputSizes: [CGSize]) {
                (receivedCanvasSizes, outputImageSizes)
            }
        }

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

        let spy = ExportRecordingMotionRasterizer()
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
        let rawLiveMicMutedMix = await DefaultEditorServices.buildLiveAudioMix(asset: asset, settings: micMutedSettings)
        let liveMicMutedMix = try XCTUnwrap(rawLiveMicMutedMix)
        let liveMicMutedParams = try XCTUnwrap(liveMicMutedMix.inputParameters.first)
        var startVol: Float = -1
        var endVol: Float = -1
        XCTAssertTrue(
            liveMicMutedParams.getVolumeRamp(for: .zero, startVolume: &startVol, endVolume: &endVol, timeRange: nil)
        )
        XCTAssertEqual(startVol, 0.0, accuracy: 1e-4)

        let rawLiveSysMutedMix = await DefaultEditorServices.buildLiveAudioMix(asset: asset, settings: sysMutedSettings)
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

    // MARK: - Synthetic Dual-Track Audio+Video Fixture Helpers

    private func makeSingleTrackTaggedMicrophoneFixture(duration: TimeInterval) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("capso-w9-mic-only-\(UUID().uuidString).mov")
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)

        let width = 160
        let height = 120
        let fps = 15
        let videoInput = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
        ])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: videoInput,
            sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: width,
                kCVPixelBufferHeightKey as String: height,
            ]
        )

        let micAudioInput = AVAssetWriterInput(mediaType: .audio, outputSettings: [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: 48_000,
            AVNumberOfChannelsKey: 2,
            AVEncoderBitRateKey: 128_000,
        ])
        let titleItem = AVMutableMetadataItem()
        titleItem.identifier = .commonIdentifierTitle
        titleItem.value = "Microphone" as NSString
        titleItem.extendedLanguageTag = "und"
        micAudioInput.metadata = [(titleItem.copy() as? AVMetadataItem) ?? titleItem]

        writer.add(videoInput)
        writer.add(micAudioInput)
        guard writer.startWriting() else {
            throw NSError(domain: "W9Test", code: 3)
        }
        writer.startSession(atSourceTime: .zero)

        let totalFrames = Int((duration * Double(fps)).rounded())
        for i in 0..<totalFrames {
            while !videoInput.isReadyForMoreMediaData { Thread.sleep(forTimeInterval: 0.001) }
            var pb: CVPixelBuffer?
            CVPixelBufferCreate(kCFAllocatorDefault, width, height, kCVPixelFormatType_32BGRA, nil, &pb)
            if let pb {
                CVPixelBufferLockBaseAddress(pb, [])
                if let ptr = CVPixelBufferGetBaseAddress(pb) {
                    memset(ptr, 0x44, CVPixelBufferGetDataSize(pb))
                }
                CVPixelBufferUnlockBaseAddress(pb, [])
                adaptor.append(pb, withPresentationTime: CMTime(value: CMTimeValue(i), timescale: CMTimeScale(fps)))
            }
        }
        videoInput.markAsFinished()

        let sampleRate = 48_000
        let chunkFrames = 4800
        let totalChunks = Int((duration / 0.1).rounded())
        for chunk in 0..<totalChunks {
            let pts = CMTime(value: CMTimeValue(chunk * chunkFrames), timescale: CMTimeScale(sampleRate))
            while !micAudioInput.isReadyForMoreMediaData { Thread.sleep(forTimeInterval: 0.001) }
            if let micBuf = makeStereoSineBuffer(
                frameCount: chunkFrames,
                sampleRate: Double(sampleRate),
                frequency: 660,
                amplitude: 0.45,
                pts: pts
            ) {
                micAudioInput.append(micBuf)
            }
        }
        micAudioInput.markAsFinished()

        let group = DispatchGroup()
        group.enter()
        writer.finishWriting { group.leave() }
        group.wait()
        guard writer.status == .completed else {
            throw writer.error ?? NSError(domain: "W9Test", code: 4)
        }
        return url
    }

    private func makeDualTrackAudioVideoFixture(duration: TimeInterval) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("capso-w9-dualaudio-\(UUID().uuidString).mov")
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)

        let width = 160
        let height = 120
        let fps = 15
        let videoInput = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
        ])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: videoInput,
            sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: width,
                kCVPixelBufferHeightKey as String: height,
            ]
        )

        let audioSettings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: 48_000,
            AVNumberOfChannelsKey: 2,
            AVEncoderBitRateKey: 128_000,
        ]
        let systemAudioInput = AVAssetWriterInput(mediaType: .audio, outputSettings: audioSettings)
        let micAudioInput = AVAssetWriterInput(mediaType: .audio, outputSettings: audioSettings)

        writer.add(videoInput)
        writer.add(systemAudioInput)
        writer.add(micAudioInput)
        guard writer.startWriting() else {
            throw NSError(domain: "W9Test", code: 1)
        }
        writer.startSession(atSourceTime: .zero)

        let totalFrames = Int((duration * Double(fps)).rounded())
        for i in 0..<totalFrames {
            while !videoInput.isReadyForMoreMediaData { Thread.sleep(forTimeInterval: 0.001) }
            var pb: CVPixelBuffer?
            CVPixelBufferCreate(kCFAllocatorDefault, width, height, kCVPixelFormatType_32BGRA, nil, &pb)
            if let pb {
                CVPixelBufferLockBaseAddress(pb, [])
                if let ptr = CVPixelBufferGetBaseAddress(pb) {
                    memset(ptr, 0x55, CVPixelBufferGetDataSize(pb))
                }
                CVPixelBufferUnlockBaseAddress(pb, [])
                adaptor.append(pb, withPresentationTime: CMTime(value: CMTimeValue(i), timescale: CMTimeScale(fps)))
            }
        }
        videoInput.markAsFinished()

        // Track 0 (System): continuous 440Hz tone at 0.4 amplitude across full duration.
        // Track 1 (Mic): silent 0.0..0.6s, active 880Hz speech tone 0.6..1.5s at 0.5 amplitude, silent 1.5..end.
        let sampleRate = 48_000
        let chunkFrames = 4800 // 100ms chunks
        let totalChunks = Int((duration / 0.1).rounded())

        for chunk in 0..<totalChunks {
            let chunkStart = Double(chunk) * 0.1
            let pts = CMTime(value: CMTimeValue(chunk * chunkFrames), timescale: CMTimeScale(sampleRate))

            while !systemAudioInput.isReadyForMoreMediaData { Thread.sleep(forTimeInterval: 0.001) }
            if let sysBuf = makeStereoSineBuffer(
                frameCount: chunkFrames,
                sampleRate: Double(sampleRate),
                frequency: 440,
                amplitude: 0.4,
                pts: pts
            ) {
                systemAudioInput.append(sysBuf)
            }

            let micAmp: Float = (chunkStart >= 0.6 && chunkStart < 1.5) ? 0.5 : 0.0
            while !micAudioInput.isReadyForMoreMediaData { Thread.sleep(forTimeInterval: 0.001) }
            if let micBuf = makeStereoSineBuffer(
                frameCount: chunkFrames,
                sampleRate: Double(sampleRate),
                frequency: 880,
                amplitude: micAmp,
                pts: pts
            ) {
                micAudioInput.append(micBuf)
            }
        }
        systemAudioInput.markAsFinished()
        micAudioInput.markAsFinished()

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
