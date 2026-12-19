import AVFoundation
import CoreImage
import EditorKit
import ExportKit
import MotionKit
import SharedKit
import SpeechKit
import UniformTypeIdentifiers
import XCTest
@testable import Capso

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

    // MARK: - 2. EditorUndoStack

    func testUndoStackSupportsPushUndoRedoCoalescingAndMaxSteps() {
        let dummyURL = URL(fileURLWithPath: "/tmp/w8-undo.mov")
        func makeProject(duration: TimeInterval, padding: Double = 20) -> RecordingProject {
            var bg = BackgroundStyle.default
            bg.padding = padding
            return RecordingProject(
                sourceVideoURL: dummyURL,
                videoDuration: duration,
                videoSize: CGSize(width: 1920, height: 1080),
                recordingAreaSize: CGSize(width: 1920, height: 1080),
                backgroundStyle: bg
            )
        }

        var stack = EditorUndoStack(maxSteps: 3)
        var current = makeProject(duration: 10, padding: 10)

        // Discrete edits
        stack.recordBeforeMutation(current)
        current.backgroundStyle.padding = 20

        stack.recordBeforeMutation(current)
        current.backgroundStyle.padding = 30

        XCTAssertTrue(stack.canUndo)
        XCTAssertFalse(stack.canRedo)
        XCTAssertEqual(stack.undoCount, 2)

        // Undo once -> 20
        current = stack.undo(current: current)!
        XCTAssertEqual(current.backgroundStyle.padding, 20)
        XCTAssertTrue(stack.canRedo)

        // Redo -> 30
        current = stack.redo(current: current)!
        XCTAssertEqual(current.backgroundStyle.padding, 30)
        XCTAssertFalse(stack.canRedo)

        // Coalesced drag gesture -> 1 undo step despite multiple mutations
        stack.beginCoalescedEdit(current)
        stack.recordBeforeMutation(current) // ignored during coalescing
        current.backgroundStyle.padding = 35
        stack.recordBeforeMutation(current) // ignored during coalescing
        current.backgroundStyle.padding = 45
        stack.commitCoalescedEdit()

        XCTAssertEqual(stack.undoCount, 3)
        current = stack.undo(current: current)!
        XCTAssertEqual(current.backgroundStyle.padding, 30)

        // Max steps eviction (maxSteps = 3)
        for step in 1...5 {
            stack.recordBeforeMutation(current)
            current.backgroundStyle.padding = Double(50 + step)
        }
        XCTAssertEqual(stack.undoCount, 3)
    }

    // MARK: - 3. TimelineSnapEngine (6pt threshold)

    func testTimelineSnapEngineSnapsWithinSixPointsAndIgnoresBeyondThreshold() {
        let duration: TimeInterval = 100.0
        let trackWidth: Double = 500.0 // 5pt per second -> 6pt = 1.2s threshold
        let targets: [TimeInterval] = [0, 25.0, 50.0, 100.0]

        // 25.9s is 0.9s = 4.5pt away from 25.0s -> must snap to 25.0s
        let snapped = TimelineSnapEngine.snap(
            time: 25.9,
            targets: targets,
            duration: duration,
            trackWidth: trackWidth,
            thresholdPoints: 6.0
        )
        XCTAssertTrue(snapped.didSnap)
        XCTAssertEqual(snapped.time, 25.0, accuracy: 1e-6)
        XCTAssertEqual(snapped.snappedTo, 25.0)

        // 27.0s is 2.0s = 10pt away -> must NOT snap
        let unsnapped = TimelineSnapEngine.snap(
            time: 27.0,
            targets: targets,
            duration: duration,
            trackWidth: trackWidth,
            thresholdPoints: 6.0
        )
        XCTAssertFalse(unsnapped.didSnap)
        XCTAssertEqual(unsnapped.time, 27.0, accuracy: 1e-6)
        XCTAssertNil(unsnapped.snappedTo)

        // Moving segment end edge snaps cleanly to 50.0s
        let moved = TimelineSnapEngine.snapMovingSegment(
            proposedStart: 39.2,
            segmentDuration: 10.0, // end at 49.2 -> 0.8s = 4pt from 50.0
            targets: targets,
            timelineDuration: duration,
            trackWidth: trackWidth,
            thresholdPoints: 6.0
        )
        XCTAssertEqual(moved.time, 40.0, accuracy: 1e-6)
        XCTAssertEqual(moved.snappedTo, 50.0)
    }

    // MARK: - 4. SRT Codec Seam Round-Trip (Backed by SpeechKit.SRTCodec)

    func testSRTCodecRoundTripsBilingualAndHandlesBOMAndCRLF() {
        let rawSRT = "\u{FEFF}1\r\n00:00:01,250 --> 00:00:03,500\r\nHello world\r\n你好世界\r\n\r\n2\r\n00:00:04,000 --> 00:00:06,200\r\nSecond cue\r\n"
        let parsed = SRTCodecSeam.default.parse(rawSRT)

        XCTAssertEqual(parsed.count, 2)
        XCTAssertEqual(parsed[0].startTime, 1.25, accuracy: 1e-4)
        XCTAssertEqual(parsed[0].endTime, 3.5, accuracy: 1e-4)
        XCTAssertEqual(parsed[0].primaryText, "Hello world")
        XCTAssertEqual(parsed[0].secondaryText, "你好世界")
        XCTAssertEqual(parsed[1].primaryText, "Second cue")
        XCTAssertNil(parsed[1].secondaryText)

        let bilingualOut = SRTCodecSeam.default.serialize(parsed, true)
        XCTAssertTrue(bilingualOut.contains("Hello world\n你好世界"))

        let monoOut = SRTCodecSeam.default.serialize(parsed, false)
        XCTAssertFalse(monoOut.contains("你好世界"))
    }

    // MARK: - 5. MotionKit Built-In Templates & Custom HTML Validation

    func testMotionKitTemplatesHasSixTemplatesAndParsesCustomParamsAndExternalURLs() throws {
        XCTAssertEqual(BuiltInMotionTemplates.all.count, 6)
        let ids = Set(BuiltInMotionTemplates.all.map(\.id))
        XCTAssertEqual(ids, ["title-card", "lower-third", "callout-badge", "step-indicator", "command-banner", "end-card"])

        let customHTML = """
        <!doctype html>
        <html>
        <head>
          <script id="capso-params" type="application/json">
          [
            {"key":"headline","label":"Headline","kind":"text","defaultValue":"Launch Day"},
            {"key":"accent","label":"Accent","kind":"color","defaultValue":"#FF5500"},
            {"key":"size","label":"Size","kind":"number","defaultValue":24,"minValue":12,"maxValue":48,"step":2}
          ]
          </script>
          <link rel="stylesheet" href="https://cdn.example.com/font.css" />
        </head>
        <body><div data-var-text="headline">Launch Day</div></body>
        </html>
        """

        let violations = HTMLMotionValidator.violations(in: customHTML)
        XCTAssertFalse(violations.isEmpty)
        XCTAssertTrue(violations.contains(where: { $0.matchedSnippet.contains("https://cdn.example.com/font.css") }))

        let schema = try HTMLMotionContract.parseSchema(from: customHTML)
        XCTAssertEqual(schema.count, 3)
        XCTAssertEqual(schema[0].key, "headline")
        XCTAssertEqual(schema[2].maxValue, 48)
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
}
