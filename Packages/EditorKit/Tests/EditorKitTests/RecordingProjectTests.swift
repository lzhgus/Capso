// Packages/EditorKit/Tests/EditorKitTests/RecordingProjectTests.swift

import Testing
import Foundation
@testable import EditorKit

// MARK: - Helpers

private func makeProject(
    duration: TimeInterval = 60.0,
    trimRegions: [TrimRegion] = [],
    zoomSegments: [ZoomSegment] = [],
    showsCursor: Bool = true
) -> RecordingProject {
    RecordingProject(
        sourceVideoURL: URL(fileURLWithPath: "/tmp/test.mov"),
        showsCursor: showsCursor,
        videoDuration: duration,
        videoSize: CGSize(width: 1920, height: 1080),
        recordingAreaSize: CGSize(width: 1920, height: 1080),
        trimRegions: trimRegions,
        zoomSegments: zoomSegments
    )
}

// MARK: - RecordingProject Suite

@Suite("RecordingProject")
struct RecordingProjectTests {

    @Test("Round-trip JSON encode/decode")
    func jsonRoundTrip() throws {
        let original = makeProject(duration: 42.5)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(original)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let loaded = try decoder.decode(RecordingProject.self, from: data)

        #expect(loaded.id == original.id)
        #expect(loaded.videoDuration == original.videoDuration)
        #expect(loaded.videoSize.width == original.videoSize.width)
        #expect(loaded.videoSize.height == original.videoSize.height)
        #expect(loaded.sourceVideoURL == original.sourceVideoURL)
        #expect(loaded.showsCursor == original.showsCursor)
        #expect(loaded.trimRegions.count == original.trimRegions.count)
        #expect(loaded.zoomSegments.count == original.zoomSegments.count)
    }

    @Test("Audio mix survives a JSON round trip")
    func audioMixRoundTrip() throws {
        var project = makeProject()
        project.audioTracks = [
            AudioTrackMix(id: 0, label: "System Audio", volume: 0.35),
            AudioTrackMix(id: 1, label: "Microphone", isMuted: true),
        ]
        let decoded = try JSONDecoder().decode(RecordingProject.self, from: JSONEncoder().encode(project))
        #expect(decoded.audioTracks == project.audioTracks)
        #expect(decoded == project)
    }

    @Test("A project saved without audio tracks still decodes")
    func missingAudioTracks() throws {
        let data = try JSONEncoder().encode(makeProject())
        var json = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(json.removeValue(forKey: "audioTracks") != nil)
        let decoded = try JSONDecoder().decode(
            RecordingProject.self, from: JSONSerialization.data(withJSONObject: json)
        )
        #expect(decoded.audioTracks.isEmpty)
    }

    @Test("Cursor scale round-trips, defaults to 1 for older projects, and is clamped for drawing")
    func cursorScale() throws {
        var project = makeProject()
        #expect(project.cursorScale == 1)
        project.cursorScale = 1.7
        let data = try JSONEncoder().encode(project)
        #expect(try JSONDecoder().decode(RecordingProject.self, from: data).cursorScale == 1.7)

        var json = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(json.removeValue(forKey: "cursorScale") != nil)
        let old = try JSONDecoder().decode(
            RecordingProject.self, from: JSONSerialization.data(withJSONObject: json)
        )
        #expect(old.cursorScale == 1)

        for (scale, clamped) in [(0.1, 0.5), (1.7, 1.7), (9, 2.5)] {
            project.cursorScale = scale
            #expect(project.clampedCursorScale == clamped)
        }
    }

    @Test("Custom and fully muted mixes are detected")
    func audioMixFlags() {
        var project = makeProject()
        #expect(!project.hasCustomAudioMix && !project.isAllAudioMuted)

        project.audioTracks = [AudioTrackMix(id: 0, label: "A"), AudioTrackMix(id: 1, label: "B")]
        #expect(!project.hasCustomAudioMix && !project.isAllAudioMuted)
        project.audioTracks[0].isMuted = true
        #expect(project.hasCustomAudioMix && !project.isAllAudioMuted)
        project.audioTracks[1].volume = 0
        #expect(project.hasCustomAudioMix && project.isAllAudioMuted)
    }

    @Test("Effective volume is clamped and zero when muted")
    func effectiveVolume() {
        #expect(AudioTrackMix(id: 0, label: "", volume: 1.5).effectiveVolume == 1)
        #expect(AudioTrackMix(id: 0, label: "", volume: -1).effectiveVolume == 0)
        #expect(AudioTrackMix(id: 0, label: "", volume: 0.5, isMuted: true).effectiveVolume == 0)
    }

    @Test("legacy zoom segments decode into timeline effects")
    func legacyZoomSegmentsDecodeIntoEffects() throws {
        let legacyJSON = """
        {
          "id": "11111111-1111-1111-1111-111111111111",
          "sourceVideoURL": "file:///tmp/test.mov",
          "showsCursor": true,
          "videoDuration": 12,
          "videoSizeWidth": 1920,
          "videoSizeHeight": 1080,
          "recordingAreaWidth": 1920,
          "recordingAreaHeight": 1080,
          "trimRegions": [],
          "zoomSegments": [
            {
              "id": "22222222-2222-2222-2222-222222222222",
              "startTime": 1,
              "endTime": 4,
              "zoomLevel": 1.5,
              "focusMode": { "followCursor": {} },
              "source": "auto"
            }
          ],
          "backgroundStyle": {
            "enabled": false,
            "colorType": "solid",
            "solidColor": { "red": 0.2, "green": 0.2, "blue": 0.2, "alpha": 1 },
            "gradientFrom": { "red": 0, "green": 0, "blue": 0, "alpha": 1 },
            "gradientTo": { "red": 0.2, "green": 0.2, "blue": 0.2, "alpha": 1 },
            "gradientAngle": 135,
            "padding": 20,
            "cornerRadius": 12,
            "shadowEnabled": true,
            "shadowRadius": 15,
            "shadowOpacity": 0.5
          },
          "cursorSmoothing": {
            "enabled": true,
            "stiffness": 800,
            "damping": 56,
            "mass": 1
          },
          "createdAt": "2026-04-18T00:00:00Z"
        }
        """.data(using: .utf8)!

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let decoded = try decoder.decode(RecordingProject.self, from: legacyJSON)

        #expect(decoded.effectSegments.count == 1)
        #expect(decoded.zoomSegments.count == 1)
        #expect(decoded.zoomSegments[0].source == .auto)
    }

    @Test("blur effect payload round-trips through project JSON")
    func blurEffectRoundTrip() throws {
        let blur = RecordingEffectSegment(
            startTime: 2,
            endTime: 5,
            payload: .blur(
                BlurEffectPayload(
                    rect: NormalizedRect(x: 0.25, y: 0.3, width: 0.5, height: 0.2),
                    radius: 24
                )
            )
        )
        let original = makeProject(duration: 10)
        var project = original
        project.effectSegments.append(blur)

        let data = try JSONEncoder().encode(project)
        let decoded = try JSONDecoder().decode(RecordingProject.self, from: data)

        #expect(decoded.effectSegments == project.effectSegments)
    }

    @Test("cursor visibility round-trips through JSON")
    func cursorVisibilityRoundTrip() throws {
        let original = makeProject(showsCursor: false)
        let data = try JSONEncoder().encode(original)
        let decoded = try JSONDecoder().decode(RecordingProject.self, from: data)
        #expect(decoded.showsCursor == false)
    }

    @Test("legacy JSON without cursor visibility defaults to true")
    func legacyJSONDefaultsCursorVisibility() throws {
        let legacyJSON = """
        {
          "id": "11111111-1111-1111-1111-111111111111",
          "sourceVideoURL": "file:///tmp/test.mov",
          "videoDuration": 12,
          "videoSizeWidth": 1920,
          "videoSizeHeight": 1080,
          "recordingAreaWidth": 1920,
          "recordingAreaHeight": 1080,
          "trimRegions": [],
          "zoomSegments": [],
          "backgroundStyle": {
            "enabled": false,
            "colorType": "solid",
            "solidColor": { "red": 0.2, "green": 0.2, "blue": 0.2, "alpha": 1 },
            "gradientFrom": { "red": 0, "green": 0, "blue": 0, "alpha": 1 },
            "gradientTo": { "red": 0.2, "green": 0.2, "blue": 0.2, "alpha": 1 },
            "gradientAngle": 135,
            "padding": 20,
            "cornerRadius": 12,
            "shadowEnabled": true,
            "shadowRadius": 15,
            "shadowOpacity": 0.5
          },
          "cursorSmoothing": {
            "enabled": true,
            "stiffness": 120,
            "damping": 14,
            "mass": 1
          },
          "createdAt": "2026-04-18T00:00:00Z"
        }
        """.data(using: .utf8)!

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let decoded = try decoder.decode(RecordingProject.self, from: legacyJSON)
        #expect(decoded.showsCursor == true)
    }

    @Test("Speed segments survive a JSON round trip")
    func speedRoundTrip() throws {
        var project = makeProject(zoomSegments: [ZoomSegment(startTime: 1, endTime: 3)])
        project.effectSegments.append(RecordingEffectSegment(
            startTime: 10, endTime: 20, payload: .speed(SpeedEffectPayload(rate: 1.25, muteAudio: true))
        ))
        let decoded = try JSONDecoder().decode(RecordingProject.self, from: JSONEncoder().encode(project))
        #expect(decoded == project)
        #expect(decoded.effectSegments.speedSegments.count == 1)
        #expect(decoded.zoomSegments.count == 1)
        #expect(decoded.effectiveDuration == 58)

        // Replacing the zooms, as auto-zoom does, keeps the speeds.
        project.zoomSegments = []
        #expect(project.effectSegments.map(\.kind) == [.speed])
    }

    @Test("A speed segment without a mute setting keeps its audio")
    func speedWithoutMute() throws {
        let json = #"{"type": "speed", "payload": {"rate": 4}}"#
        let payload = try JSONDecoder().decode(RecordingEffectPayload.self, from: Data(json.utf8))
        #expect(payload == .speed(SpeedEffectPayload(rate: 4, muteAudio: false)))
    }

    @Test("Rates are clamped and formatted")
    func speedPayload() {
        #expect(SpeedEffectPayload().rate == 2)
        #expect(SpeedEffectPayload.ratePresets.map { SpeedEffectPayload(rate: $0).formattedRate }
            == ["0.5×", "1.25×", "1.5×", "2×", "4×"])
        #expect(SpeedEffectPayload(rate: 0).clampedRate == 0.25)
        #expect(SpeedEffectPayload(rate: 100).clampedRate == 8)
        #expect(SpeedEffectPayload(rate: .nan).clampedRate == 0.25)
    }

    @Test("hasSpeedChanges only counts what plays differently")
    func hasSpeedChanges() {
        func project(_ payload: SpeedEffectPayload, trims: [TrimRegion] = []) -> RecordingProject {
            var project = makeProject(trimRegions: trims)
            project.effectSegments = [RecordingEffectSegment(startTime: 10, endTime: 20, payload: .speed(payload))]
            return project
        }
        #expect(!makeProject().hasSpeedChanges)
        #expect(project(SpeedEffectPayload(rate: 2)).hasSpeedChanges)
        #expect(project(SpeedEffectPayload(rate: 1, muteAudio: true)).hasSpeedChanges)
        #expect(!project(SpeedEffectPayload(rate: 1.0005)).hasSpeedChanges)
        #expect(!project(SpeedEffectPayload(rate: 2), trims: [TrimRegion(startTime: 5, endTime: 25)]).hasSpeedChanges)
    }

    @Test("effectiveDuration subtracts trim regions")
    func effectiveDurationSubtractsTrim() {
        let trims = [
            TrimRegion(startTime: 0, endTime: 5),   // 5s
            TrimRegion(startTime: 20, endTime: 25),  // 5s
        ]
        let project = makeProject(duration: 60.0, trimRegions: trims)
        #expect(project.effectiveDuration == 50.0)
    }

    @Test("effectiveDuration counts overlapping trim regions once")
    func effectiveDurationOverlappingTrims() {
        let trims = [
            TrimRegion(startTime: 10, endTime: 20),
            TrimRegion(startTime: 15, endTime: 25),
            TrimRegion(startTime: 12, endTime: 14),
        ]
        let project = makeProject(duration: 60.0, trimRegions: trims)
        #expect(project.effectiveDuration == 45.0)
    }

    @Test("effectiveDuration never goes negative")
    func effectiveDurationClampedToZero() {
        let trims = [TrimRegion(startTime: 0, endTime: 100)]
        let project = makeProject(duration: 30.0, trimRegions: trims)
        #expect(project.effectiveDuration == 0.0)
    }

    @Test("W0 new fields and effect payloads round-trip and ownsSourceFile is not serialized")
    func w0ContractsRoundTrip() throws {
        var project = makeProject(duration: 30.0)
        project.ownsSourceFile = false
        project.markers = [RecordingMarker(time: 4.2, label: "Chapter 1", colorHex: "#FFCC00")]
        project.speedSegments = [SpeedSegment(startTime: 5, endTime: 10, rate: 2.0, preservesPitch: true)]
        project.freezeFrameSegments = [FreezeFrameSegment(sourceTime: 12, duration: 1.5)]
        project.cropRect = NormalizedRect(x: 0.1, y: 0.1, width: 0.8, height: 0.8)
        project.aspectRatio = .ratio9x16
        project.deviceFrame = DeviceFrameStyle(kind: .macOSWindow, appearance: .dark, title: "Demo")
        project.cursorStyle = CursorStyleConfig(scale: 1.5, pointerStyle: .modern, clickRippleIntensity: 0.6)
        project.audioMix = AudioMixSettings(systemVolume: 0.8, microphoneVolume: 1.2, duckingEnabled: true, normalizeLoudness: true)
        project.subtitleCues = [
            SubtitleCue(
                startTime: 1.0,
                endTime: 3.0,
                primaryText: "Hello",
                secondaryText: "你好",
                words: [TranscriptWord(text: "Hello", startTime: 1.0, endTime: 1.6, confidence: 0.98)]
            )
        ]
        project.subtitleStyle = SubtitleStyle(enabled: true, showBilingual: true, fontSize: 40)
        project.effectSegments = [
            RecordingEffectSegment(startTime: 1, endTime: 3, payload: .spotlight(SpotlightEffectPayload(dimOpacity: 0.7))),
            RecordingEffectSegment(startTime: 4, endTime: 6, payload: .motion3d(Motion3DEffectPayload(tiltX: 5, tiltY: -10, pushScale: 1.1))),
            RecordingEffectSegment(startTime: 7, endTime: 9, payload: .sticker(StickerEffectPayload(assetIdentifier: "arrow", opacity: 0.9))),
            RecordingEffectSegment(
                startTime: 10,
                endTime: 14,
                payload: .htmlOverlay(
                    HTMLOverlayPayload(
                        templateID: "title-card",
                        parameters: [
                            "title": .string("Intro"),
                            "speed": .number(1.25),
                            "showAccent": .bool(true),
                        ]
                    )
                )
            ),
        ]

        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(project)
        let jsonString = String(decoding: data, as: UTF8.self)
        #expect(!jsonString.contains("ownsSourceFile"))

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let decoded = try decoder.decode(RecordingProject.self, from: data)

        #expect(decoded.ownsSourceFile == true)
        #expect(decoded.markers == project.markers)
        #expect(decoded.speedSegments == project.speedSegments)
        #expect(decoded.freezeFrameSegments == project.freezeFrameSegments)
        #expect(decoded.cropRect == project.cropRect)
        #expect(decoded.aspectRatio == .ratio9x16)
        #expect(decoded.deviceFrame == project.deviceFrame)
        #expect(decoded.cursorStyle == project.cursorStyle)
        #expect(decoded.audioMix == project.audioMix)
        #expect(decoded.subtitleCues == project.subtitleCues)
        #expect(decoded.subtitleStyle == project.subtitleStyle)
        #expect(decoded.effectSegments == project.effectSegments)
    }
}

// MARK: - TrimRegion Suite

@Suite("TrimRegion")
struct TrimRegionTests {

    @Test("duration computed correctly")
    func duration() {
        let region = TrimRegion(startTime: 5.0, endTime: 15.5)
        #expect(region.duration == 10.5)
    }

    @Test("id defaults to unique UUID")
    func uniqueIDs() {
        let a = TrimRegion(startTime: 0, endTime: 1)
        let b = TrimRegion(startTime: 0, endTime: 1)
        #expect(a.id != b.id)
    }

    @Test("kept ranges split around middle cuts")
    func keptRangesSplitAroundMiddleCuts() {
        let cuts = [
            TrimRegion(startTime: 2, endTime: 4),
            TrimRegion(startTime: 7, endTime: 8),
        ]

        let ranges = TrimRegion.keptRanges(duration: 10, removing: cuts)

        #expect(ranges == [
            TrimRegion.TimeRange(start: 0, end: 2),
            TrimRegion.TimeRange(start: 4, end: 7),
            TrimRegion.TimeRange(start: 8, end: 10),
        ])
    }

    @Test("kept ranges merge overlapping cuts")
    func keptRangesMergeOverlappingCuts() {
        let cuts = [
            TrimRegion(startTime: 2, endTime: 5),
            TrimRegion(startTime: 4, endTime: 6),
        ]

        let ranges = TrimRegion.keptRanges(duration: 8, removing: cuts)

        #expect(ranges == [
            TrimRegion.TimeRange(start: 0, end: 2),
            TrimRegion.TimeRange(start: 6, end: 8),
        ])
    }

    @Test("kept ranges ignore invalid and clamp out-of-bounds cuts")
    func keptRangesClampCuts() {
        let cuts = [
            TrimRegion(startTime: -2, endTime: 1),
            TrimRegion(startTime: 3, endTime: 3),
            TrimRegion(startTime: 5, endTime: 12),
        ]

        let ranges = TrimRegion.keptRanges(duration: 8, removing: cuts)

        #expect(ranges == [
            TrimRegion.TimeRange(start: 1, end: 5),
        ])
    }
}

// MARK: - ZoomSegment Suite

@Suite("ZoomSegment")
struct ZoomSegmentTests {

    @Test("defaults to followCursor and 1.5x zoom")
    func defaults() {
        let seg = ZoomSegment(startTime: 2.0, endTime: 8.0)
        #expect(seg.zoomLevel == 1.5)
        #expect(seg.focusMode == .followCursor)
    }

    @Test("manual focus mode stores correct coordinates")
    func manualFocusMode() {
        let seg = ZoomSegment(
            startTime: 0,
            endTime: 5,
            zoomLevel: 2.0,
            focusMode: .manual(x: 0.3, y: 0.7)
        )
        if case .manual(let x, let y) = seg.focusMode {
            #expect(x == 0.3)
            #expect(y == 0.7)
        } else {
            Issue.record("Expected .manual focus mode")
        }
    }

    @Test("ZoomSegment manual focus mode encodes/decodes correctly")
    func manualFocusModeRoundTrip() throws {
        let seg = ZoomSegment(
            startTime: 1.0,
            endTime: 4.0,
            zoomLevel: 3.0,
            focusMode: .manual(x: 0.5, y: 0.25)
        )
        let data = try JSONEncoder().encode(seg)
        let decoded = try JSONDecoder().decode(ZoomSegment.self, from: data)
        #expect(decoded.zoomLevel == seg.zoomLevel)
        #expect(decoded.focusMode == seg.focusMode)
    }

    @Test("duration computed correctly")
    func duration() {
        let seg = ZoomSegment(startTime: 3.0, endTime: 9.0)
        #expect(seg.duration == 6.0)
    }

    @Test("decodes legacy JSON without source key as .manual")
    func legacyJSONDecodesAsManual() throws {
        // JSON produced before Phase 2.1 — no `source` key.
        let legacyJSON = """
        {
          "id": "11111111-1111-1111-1111-111111111111",
          "startTime": 1.0,
          "endTime": 4.0,
          "zoomLevel": 1.5,
          "focusMode": { "followCursor": {} }
        }
        """.data(using: .utf8)!

        let decoded = try JSONDecoder().decode(ZoomSegment.self, from: legacyJSON)
        #expect(decoded.source == .manual)
        #expect(decoded.startTime == 1.0)
        #expect(decoded.endTime == 4.0)
    }

    @Test("defaults to .manual source when not specified")
    func defaultSourceIsManual() {
        let seg = ZoomSegment(startTime: 0, endTime: 3)
        #expect(seg.source == .manual)
    }
}

// MARK: - NormalizedRect Suite

@Suite("NormalizedRect")
struct NormalizedRectTests {

    @Test("clamped keeps rect inside unit bounds")
    func clampedKeepsRectInsideUnitBounds() {
        let rect = NormalizedRect(x: -0.2, y: 0.9, width: 1.4, height: 0.4)
        let clamped = rect.clamped(minSize: 0.1)

        #expect(clamped.x == 0)
        #expect(clamped.y == 0.6)
        #expect(clamped.width == 1)
        #expect(clamped.height == 0.4)
    }

    @Test("clamped preserves minimum visible size")
    func clampedPreservesMinimumVisibleSize() {
        let rect = NormalizedRect(x: 0.98, y: 0.98, width: 0.01, height: 0.01)
        let clamped = rect.clamped(minSize: 0.08)

        #expect(clamped.width == 0.08)
        #expect(clamped.height == 0.08)
        #expect(clamped.x == 0.92)
        #expect(clamped.y == 0.92)
    }
}

// MARK: - BackgroundStyle Suite

@Suite("BackgroundStyle")
struct BackgroundStyleTests {

    @Test("default background style has expected values")
    func defaultValues() {
        let style = BackgroundStyle.default
        #expect(style.enabled == false)
        #expect(style.colorType == .solid)
        #expect(style.padding == 20.0)
        #expect(style.cornerRadius == 12.0)
        #expect(style.shadowEnabled == true)
        #expect(style.shadowRadius == 15.0)
        #expect(style.shadowOpacity == 0.5)
    }

    @Test("CodableColor static presets have correct channels")
    func colorPresets() {
        let white = CodableColor.white
        #expect(white.red == 1.0)
        #expect(white.green == 1.0)
        #expect(white.blue == 1.0)
        #expect(white.alpha == 1.0)

        let black = CodableColor.black
        #expect(black.red == 0.0)
        #expect(black.green == 0.0)
        #expect(black.blue == 0.0)

        let darkGray = CodableColor.darkGray
        #expect(darkGray.red == 0.2)
        #expect(darkGray.green == 0.2)
        #expect(darkGray.blue == 0.2)
    }

    @Test("BackgroundStyle round-trips through JSON")
    func jsonRoundTrip() throws {
        let style = BackgroundStyle(
            enabled: true,
            colorType: .gradient,
            solidColor: .white,
            gradientFrom: .black,
            gradientTo: .white,
            gradientAngle: 90.0,
            padding: 40.0,
            cornerRadius: 8.0,
            shadowEnabled: false,
            shadowRadius: 0.0,
            shadowOpacity: 0.0
        )
        let data = try JSONEncoder().encode(style)
        let decoded = try JSONDecoder().decode(BackgroundStyle.self, from: data)
        #expect(decoded.enabled == style.enabled)
        #expect(decoded.colorType == style.colorType)
        #expect(decoded.gradientAngle == style.gradientAngle)
        #expect(decoded.shadowEnabled == style.shadowEnabled)
    }

    @Test("BackgroundStyle corner radius clamps to the editor max")
    func cornerRadiusClamp() {
        // Frame 300×120 → geometric cap = 60. With the editor max also at 60,
        // a radius of 400 should be clamped to the smaller of the two = 60.
        let style = BackgroundStyle(cornerRadius: 400)
        let clamped = style.clampedCornerRadius(for: CGSize(width: 300, height: 120))
        #expect(clamped == min(BackgroundStyle.maxCornerRadius, 60.0))
    }

    @Test("BackgroundStyle corner radius clamps below the geometric cap")
    func cornerRadiusClampsToGeometry() {
        // Frame 60×40 → geometric cap = 20, well below the editor max.
        // The clamp should honour the smaller (geometric) limit.
        let style = BackgroundStyle(cornerRadius: 400)
        let clamped = style.clampedCornerRadius(for: CGSize(width: 60, height: 40))
        #expect(clamped == 20)
    }

    @Test("Styles saved without an aspect ratio still decode")
    func decodesWithoutAspectRatio() throws {
        let style = BackgroundStyle(
            enabled: true, colorType: .gradient, gradientAngle: 90, padding: 33, cornerRadius: 7,
            shadowEnabled: false, shadowRadius: 4, shadowOpacity: 0.2, aspectRatio: .square1x1
        )
        var json = try #require(
            JSONSerialization.jsonObject(with: JSONEncoder().encode(style)) as? [String: Any]
        )
        #expect(json.removeValue(forKey: "aspectRatio") as? String == "square1x1")
        let decoded = try JSONDecoder().decode(BackgroundStyle.self, from: JSONSerialization.data(withJSONObject: json))
        var expected = style
        expected.aspectRatio = .auto
        #expect(decoded == expected)
    }

    @Test("Every aspect ratio round-trips through JSON", arguments: VideoAspectRatio.allCases)
    func aspectRatioRoundTrip(ratio: VideoAspectRatio) throws {
        let style = BackgroundStyle(aspectRatio: ratio)
        #expect(try JSONDecoder().decode(BackgroundStyle.self, from: JSONEncoder().encode(style)) == style)
    }

    @Test("A gradient preset matches only its own colors and angle, also after saving")
    func gradientPresets() throws {
        for preset in BackgroundGradientPreset.allCases {
            var style = BackgroundStyle(
                gradientFrom: preset.from, gradientTo: preset.to, gradientAngle: preset.angle
            )
            style = try JSONDecoder().decode(BackgroundStyle.self, from: JSONEncoder().encode(style))
            #expect(BackgroundGradientPreset.allCases.filter { $0.matches(style) } == [preset])
            style.gradientAngle = 90
            #expect(!preset.matches(style))
            #expect(!preset.matches(.default))
        }
        #expect(BackgroundGradientPreset.linen.from == CodableColor(red: 246 / 255, green: 240 / 255, blue: 230 / 255))
    }
}

// MARK: - CursorSmoothingConfig Suite

@Suite("CursorSmoothingConfig")
struct CursorSmoothingConfigTests {

    @Test("smooth preset is the default init")
    func smoothPreset() {
        let smooth = CursorSmoothingConfig.smooth
        let defaultInit = CursorSmoothingConfig()
        #expect(smooth.stiffness == defaultInit.stiffness)
        #expect(smooth.damping == defaultInit.damping)
        #expect(smooth.mass == defaultInit.mass)
        #expect(smooth.enabled == defaultInit.enabled)
    }

    @Test("snappy preset has higher stiffness than smooth")
    func snappyHigherStiffness() {
        #expect(CursorSmoothingConfig.snappy.stiffness > CursorSmoothingConfig.smooth.stiffness)
    }

    @Test("floaty preset has lower stiffness than smooth")
    func floatyLowerStiffness() {
        #expect(CursorSmoothingConfig.floaty.stiffness < CursorSmoothingConfig.smooth.stiffness)
    }

    @Test("floaty preset has higher mass than smooth")
    func floatyHigherMass() {
        #expect(CursorSmoothingConfig.floaty.mass > CursorSmoothingConfig.smooth.mass)
    }

    @Test("snappy config maps back to snappy preset")
    func snappyPresetLookup() {
        #expect(CursorSmoothingConfig.snappy.preset == .snappy)
    }

    @Test("preset lookup ignores enabled flag")
    func presetLookupIgnoresEnabledFlag() {
        var config = CursorSmoothingConfig.floaty
        config.enabled = false
        #expect(config.preset == .floaty)
    }
}

// MARK: - Camera Suite

@Suite("RecordingProject camera")
struct RecordingProjectCameraTests {
    private let project = RecordingProject(
        sourceVideoURL: URL(fileURLWithPath: "/tmp/video.mov"),
        cameraVideoURL: URL(fileURLWithPath: "/tmp/camera.mov"),
        videoDuration: 10,
        videoSize: CGSize(width: 1920, height: 1080),
        recordingAreaSize: CGSize(width: 960, height: 540),
        cameraOverlay: CameraOverlayStyle(
            position: .topRight, shape: .square, sizeFraction: 0.35, cornerRadius: 8,
            mirrored: false, shadowEnabled: false, shrinkOnZoom: false
        ),
        createdAt: Date(timeIntervalSinceReferenceDate: 0)
    )

    @Test("The camera survives encoding")
    func roundTrip() throws {
        let data = try JSONEncoder().encode(project)
        #expect(try JSONDecoder().decode(RecordingProject.self, from: data) == project)
    }

    @Test("Projects from before the camera track still open, without a camera")
    func legacyProject() throws {
        var json = try #require(
            try JSONSerialization.jsonObject(with: JSONEncoder().encode(project)) as? [String: Any]
        )
        json["cameraVideoURL"] = nil
        json["cameraOverlay"] = nil
        let decoded = try JSONDecoder().decode(
            RecordingProject.self, from: JSONSerialization.data(withJSONObject: json)
        )
        #expect(decoded.cameraVideoURL == nil)
        #expect(decoded.cameraOverlay == .default)
        #expect(!decoded.hasVisibleCameraOverlay)
    }

    @Test("The camera is visible when there is a video and it's switched on")
    func visibility() {
        var project = project
        #expect(project.hasVisibleCameraOverlay)
        project.cameraOverlay.enabled = false
        #expect(!project.hasVisibleCameraOverlay)
    }
}

// MARK: - FrameTransform Suite

@Suite("FrameTransform")
struct FrameTransformTests {

    @Test("identity transform has scale 1.0 and zero translation")
    func identityValues() {
        let id = FrameTransform.identity
        #expect(id.scale == 1.0)
        #expect(id.translateX == 0.0)
        #expect(id.translateY == 0.0)
    }

    @Test("default init equals identity")
    func defaultInitEqualsIdentity() {
        #expect(FrameTransform() == FrameTransform.identity)
    }

    @Test("non-identity transforms are not equal to identity")
    func nonIdentityNotEqual() {
        let zoomed = FrameTransform(scale: 2.0, translateX: 0.1, translateY: -0.1)
        #expect(zoomed != FrameTransform.identity)
    }
}
