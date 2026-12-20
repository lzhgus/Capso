import AVFoundation
import EditorKit
import EffectsKit
import ExportKit
import ImageIO
import MotionKit
import SpeechKit
import SwiftUI
import XCTest
@testable import Capso

@MainActor
final class RecordingEditorPresentationTests: XCTestCase {
    private func makeEditor(
        source: URL, duration: TimeInterval, recording: Bool, services: EditorServiceContainer? = nil
    ) -> EditorCoordinator {
        let size = CGSize(width: 160, height: 120)
        let project = RecordingProject(
            sourceVideoURL: source, videoDuration: duration, videoSize: size,
            recordingAreaSize: size, ownsSourceFile: recording
        )
        return EditorCoordinator(project: project, outputFormat: .mp4, services: services)
    }

    func testRecordingCountsUseLocalizedFormsWithoutChangingImportedVideo() throws {
        let source = try EditorVideoFixture.make()
        defer { try? FileManager.default.removeItem(at: source) }
        let recording = makeEditor(source: source, duration: 5, recording: true)
        let imported = makeEditor(source: source, duration: 5, recording: false)
        defer {
            recording.closeEditor()
            imported.closeEditor()
        }
        XCTAssertEqual(imported.recordingText("%lld cuts", 1), "1 cuts")
        XCTAssertEqual(imported.recordingText("%lld markers", 1), "1 markers")
        XCTAssertEqual(imported.recordingText("%lld speed · %lld freeze", 2, 1), "2 speed · 1 freeze")
        for count in [0, 1, 2, 5, 21] {
            let label = recording.recordingText("%lld markers", count)
            XCTAssertTrue(label.contains(String(count)))
            if Bundle.main.preferredLocalizations.first == "en" {
                XCTAssertEqual(label, count == 1 ? "1 marker" : "\(count) markers")
                XCTAssertEqual(recording.recordingText("%lld cuts", count), count == 1 ? "1 cut" : "\(count) cuts")
            }
        }
    }

    func testRecordingStickerLabelsUseThePickerNamesAndKeepImportedAssetIDs() throws {
        let source = try EditorVideoFixture.make()
        defer { try? FileManager.default.removeItem(at: source) }
        let recording = makeEditor(source: source, duration: 5, recording: true)
        let imported = makeEditor(source: source, duration: 5, recording: false)
        defer {
            recording.closeEditor()
            imported.closeEditor()
        }

        for choice in EditorCoordinator.stickerChoices {
            let sticker = StickerEffectPayload(assetIdentifier: choice.id)
            XCTAssertEqual(recording.stickerName(for: sticker), recording.recordingText(choice.title))
            XCTAssertEqual(imported.stickerName(for: sticker), choice.id)
        }
        let custom = StickerEffectPayload(assetIdentifier: "badge.new", customImagePath: "/tmp/自定义.png")
        XCTAssertEqual(recording.stickerName(for: custom), recording.recordingText("Custom Image"))
        XCTAssertEqual(imported.stickerName(for: custom), "badge.new")
        XCTAssertEqual(recording.stickerName(for: .init(assetIdentifier: "用户 100% %@")), "用户 100% %@")
        XCTAssertEqual(recording.stickerName(for: .init()), recording.recordingText("Sticker"))
    }

    func testRecordingMultipliersKeepQuarterStepsAndUseTheLocalDecimalSeparator() throws {
        let source = try EditorVideoFixture.make()
        defer { try? FileManager.default.removeItem(at: source) }
        let recording = makeEditor(source: source, duration: 5, recording: true)
        let imported = makeEditor(source: source, duration: 5, recording: false)
        defer {
            recording.closeEditor()
            imported.closeEditor()
        }

        let separator = Locale.current.decimalSeparator ?? "."
        for format in ["%.1fx", "%.2gx", "%.2fx"] {
            XCTAssertEqual(recording.effectMultiplier(1.25, importedFormat: format), "1\(separator)25x")
            XCTAssertEqual(recording.effectMultiplier(1.75, importedFormat: format), "1\(separator)75x")
            XCTAssertEqual(imported.effectMultiplier(1.25, importedFormat: format), String(format: format, 1.25))
        }
    }

    func testDraggingFreezePinTracksThePointerAcrossRelayoutAndUndoesInOneStep() throws {
        let source = try EditorVideoFixture.make()
        defer { try? FileManager.default.removeItem(at: source) }
        for recording in [true, false] {
            let editor = makeEditor(source: source, duration: 10, recording: recording)
            defer { editor.closeEditor() }
            editor.addFreezeFrame(at: 5, duration: 10)

            let host = NSHostingView(rootView: EffectsTrackView(coordinator: editor))
            host.sizingOptions = []
            // Six points of padding on each side leave a 600 pt track, or 60 pt per second.
            let panel = NSPanel(
                contentRect: NSRect(x: -6000, y: -6000, width: 612, height: 148),
                styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false
            )
            panel.contentView = host
            panel.orderFrontRegardless()
            defer { panel.orderOut(nil) }
            host.layoutSubtreeIfNeeded()

            func send(_ type: NSEvent.EventType, at second: Int) throws {
                let event = try XCTUnwrap(NSEvent.mouseEvent(
                    with: type, location: NSPoint(x: 6 + 60 * second, y: 130), modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: panel.windowNumber,
                    context: nil, eventNumber: 1, clickCount: 1, pressure: type == .leftMouseUp ? 0 : 1
                ))
                panel.sendEvent(event)
                RunLoop.main.run(until: Date().addingTimeInterval(0.025))
                host.layoutSubtreeIfNeeded()
            }

            try send(.leftMouseDown, at: 5)
            for second in [6, 8, 10, 9, 6, 3, 0, 2] {
                try send(.leftMouseDragged, at: second)
                let time = try XCTUnwrap(editor.project.freezeFrameSegments.first?.sourceTime)
                XCTAssertEqual(time, Double(second), accuracy: 0.02, "recording = \(recording)")
            }
            try send(.leftMouseUp, at: 2)
            XCTAssertNil(editor.activeSnapGuideTime)
            editor.undo()
            XCTAssertEqual(editor.project.freezeFrameSegments.first?.sourceTime, 5)
        }
    }

    func testCustomMotionTemplateKeepsItsNameAndEmptySchemaWhenItMatchesABuiltInID() throws {
        let source = try EditorVideoFixture.make()
        defer { try? FileManager.default.removeItem(at: source) }
        let editor = makeEditor(source: source, duration: 5, recording: true)
        defer { editor.closeEditor() }
        let template = try XCTUnwrap(BuiltInMotionTemplates.all.first)
        let builtIn = template.makeDefaultPayload()
        XCTAssertEqual(editor.motionTemplateName(for: builtIn), editor.recordingText(template.name))
        XCTAssertFalse(editor.paramSchema(for: builtIn).isEmpty)

        for blank in ["", " \t\n"] {
            let empty = HTMLOverlayPayload(templateID: template.id, customHTMLContent: blank)
            let rendered = try BuiltInMotionTemplates.resolveHTML(for: empty)
            XCTAssertEqual(editor.motionTemplateName(for: empty), editor.motionTemplateName(for: builtIn))
            XCTAssertEqual(editor.paramSchema(for: empty), rendered.schema)
        }

        let custom = HTMLOverlayPayload(templateID: template.id, customHTMLContent: "<html></html>")
        XCTAssertEqual(editor.motionTemplateName(for: custom), template.id)
        XCTAssertTrue(editor.paramSchema(for: custom).isEmpty)
    }

    func testAudioAndSubtitleErrorsAreLocalizedOnlyForRecordings() async throws {
        let source = try EditorVideoFixture.make()
        defer { try? FileManager.default.removeItem(at: source) }
        let services = EditorServiceContainer(
            mediaLoader: { _, _ in .empty },
            speechPermissionRequester: { true },
            speechTranscriber: { _, _, _ in throw SpeechTranscriptionError.noAudioTrack },
            acousticAnalyzer: { _, _, _ in throw AcousticAnalysisError.noAudioTrack },
            htmlFrameRasterizer: nil
        )
        let invalidSRT = source.deletingPathExtension().appendingPathExtension("srt")
        try "No timestamps".write(to: invalidSRT, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: invalidSRT) }
        for recording in [true, false] {
            let editor = makeEditor(source: source, duration: 5, recording: recording, services: services)
            defer { editor.closeEditor() }
            await editor.transcribeAudio()
            await editor.analyzeAcousticCuts()
            let noAudio = editor.recordingText("This recording has no audio track.")
            XCTAssertEqual(editor.acousticAnalysisError, recording ? noAudio : AcousticAnalysisError.noAudioTrack.localizedDescription)
            XCTAssertEqual(editor.transcriptionError, recording ? noAudio : SpeechTranscriptionError.noAudioTrack.localizedDescription)
            XCTAssertThrowsError(try editor.importSRT(from: invalidSRT)) { error in
                let expected = recording ? editor.recordingText("The SRT file contains no valid subtitles.")
                                         : "No valid subtitle cues found in SRT file."
                XCTAssertEqual(error.localizedDescription, expected)
            }
            XCTAssertTrue(editor.project.subtitleCues.isEmpty)
        }
    }

    func testAudioExportExplainsMissingTrackWithoutChangingImportedVideoErrors() async throws {
        let source = try EditorVideoFixture.make()
        let destination = source.deletingPathExtension().appendingPathExtension("m4a")
        defer {
            try? FileManager.default.removeItem(at: source)
            try? FileManager.default.removeItem(at: destination)
        }
        for recording in [true, false] {
            let editor = makeEditor(source: source, duration: 5, recording: recording)
            defer { editor.closeEditor() }
            do {
                _ = try await editor.exportVideo(format: .m4a, quality: .maximum, destination: destination)
                XCTFail("The video fixture has no audio track")
            } catch {
                if recording {
                    XCTAssertEqual(error.localizedDescription, editor.recordingText("This recording has no audio track."))
                    XCTAssertTrue(editor.needsRecordingSave)
                } else {
                    guard case ExportError.exportSessionFailed = error else {
                        return XCTFail("Expected the original exporter error, got \(error)")
                    }
                }
            }
            XCTAssertFalse(editor.isExporting)
            XCTAssertNil(editor.lastExportBanner)
            XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
        }
    }

    func testMotionImportErrorsPreserveUserReferences() throws {
        let source = try EditorVideoFixture.make()
        defer { try? FileManager.default.removeItem(at: source) }
        let editor = makeEditor(source: source, duration: 5, recording: true)
        let imported = makeEditor(source: source, duration: 5, recording: false)
        defer {
            editor.closeEditor()
            imported.closeEditor()
        }
        let reference = "https://example.invalid/image%20one.png"
        XCTAssertThrowsError(try HTMLMotionValidator.validate(html: "<img src='\(reference)'>")) { error in
            XCTAssertEqual(editor.editorErrorMessage(error),
                           editor.recordingText("Remove external references from the HTML template: %@", reference))
            XCTAssertEqual(imported.editorErrorMessage(error), error.localizedDescription)
        }
        let key = "Título 100% %@"
        XCTAssertTrue(editor.editorErrorMessage(HTMLMotionContractError.duplicateParameterKey(key)).contains(key))
    }

    func testLongSegmentedPickerMovesBelowItsLabelInTheRecordingInspector() throws {
        let source = try EditorVideoFixture.make()
        defer { try? FileManager.default.removeItem(at: source) }
        let editor = makeEditor(source: source, duration: 5, recording: true)
        defer { editor.closeEditor() }
        let row = SubtitlePanelView(coordinator: editor).inspectorPicker(
            Text(verbatim: "Положение"), width: 150, style: .segmented
        ) {
            Picker("", selection: .constant(0)) {
                Text(verbatim: "Сверху").tag(0)
                Text(verbatim: "По центру").tag(1)
                Text(verbatim: "Снизу").tag(2)
            }
        }
        let narrow = NSHostingView(rootView: row.frame(width: 254)).fittingSize
        let wide = NSHostingView(rootView: row.frame(width: 420)).fittingSize
        XCTAssertGreaterThan(narrow.height - wide.height, 10)
    }

    func testPlaybackRowFitsEveryFormatAtMinimumIntermediateAndDefaultWidths() throws {
        let source = try EditorVideoFixture.make()
        defer { try? FileManager.default.removeItem(at: source) }
        for duration in [5.0, 4427.4] {
            let editor = makeEditor(source: source, duration: duration, recording: true)
            defer { editor.closeEditor() }
            editor.seek(to: duration - 0.4)
            for format in EditorOutputFormat.allCases {
                editor.outputFormat = format
                let row = NSHostingController(rootView: EditorPlaybackControls(coordinator: editor))
                for width in [880, 960, 1080] {
                    // The inspector, divider and horizontal insets take 343 pt.
                    let available = CGFloat(width - 343)
                    let size = row.sizeThatFits(in: CGSize(width: available, height: 100))
                    XCTAssertLessThanOrEqual(size.width, available + 0.5, "\(format) at \(width)")
                    XCTAssertLessThanOrEqual(size.height, 30, "\(format) at \(width)")
                }
            }
        }
    }

    func testSourceTimeAndMarkerIdentitySurviveEditing() throws {
        let source = try EditorVideoFixture.make()
        defer { try? FileManager.default.removeItem(at: source) }
        let editor = makeEditor(source: source, duration: 4427.4, recording: true)
        defer { editor.closeEditor() }
        XCTAssertEqual(editor.formatTime(editor.playbackDuration), "1:13:47.4")
        editor.addCut(at: 10)
        XCTAssertLessThan(editor.effectiveOutputDuration, editor.playbackDuration)
        editor.addMarker(at: 6)
        editor.addMarker(at: 4, label: "Motion")
        editor.addMarker(at: 2)
        let markers = editor.project.markers
        XCTAssertEqual(markers.map(\.time), [2, 4, 6])
        XCTAssertEqual(markers.map(\.label), [String(localized: "Marker \(3)"), "Motion", String(localized: "Marker \(1)")])
        for marker in markers {
            editor.seek(to: marker.time)
            XCTAssertEqual(editor.currentTime, marker.time)
        }
    }

    func testSavingCannotReplaceTheTemporaryRecording() async throws {
        let source = try EditorVideoFixture.make()
        defer { try? FileManager.default.removeItem(at: source) }
        let editor = makeEditor(source: source, duration: 5, recording: true)
        defer { editor.closeEditor() }
        let original = try Data(contentsOf: source)
        do {
            _ = try await editor.exportVideo(format: .mp4, quality: .maximum, destination: source.resolvingSymlinksInPath())
            XCTFail("Closing the editor would remove the only export")
        } catch CocoaError.fileWriteFileExists {
            XCTAssertTrue(editor.needsRecordingSave)
            XCTAssertFalse(editor.isExporting)
            XCTAssertNil(editor.lastExportBanner)
            XCTAssertEqual(try Data(contentsOf: source), original)
        }
    }

    func testReplacementBeforeExportResumesCannotAuthorizeClosingTheFirstEditor() async throws {
        let source = try EditorVideoFixture.make()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer {
            try? FileManager.default.removeItem(at: source)
            try? FileManager.default.removeItem(at: directory)
        }
        for format in [ExportFormat.mp4, .gif] {
            let destination = directory.appendingPathComponent("result." + format.rawValue)
            let editor = makeEditor(source: source, duration: 0.4, recording: true)
            defer { editor.closeEditor() }
            // Exercise both the first save and replacement of a previous successful save.
            if format == .gif {
                _ = try await editor.exportVideo(format: format, quality: .maximum, destination: destination)
                XCTAssertFalse(editor.hasUnsavedRecording)
            }
            editor.publishRecording = { staging in
                try staging.commit()
                // A different writer replaces the file before the publishing task can return.
                let bytes = try Data(contentsOf: staging.destination)
                try bytes.write(to: staging.destination, options: .atomic)
            }

            do {
                _ = try await editor.exportVideo(format: format, quality: .maximum, destination: destination)
                XCTFail("The destination no longer contains this recording")
            } catch EditorServiceError.recordingExportChanged {}
            XCTAssertTrue(editor.hasUnsavedRecording)
            XCTAssertTrue(editor.needsRecordingSave)
            XCTAssertNil(editor.lastExportBanner)
            XCTAssertFalse(editor.isExporting)
            XCTAssertTrue(FileManager.default.fileExists(atPath: source.path))
            try FileManager.default.removeItem(at: destination)
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path), [])
        }
    }

    func testExportAndCloseProtectionUseTheSameEditWhileTelemetryLoads() async throws {
        try await checkExportWhileEditing(format: .mp4)
        try await checkExportWhileEditing(format: .gif)
    }

    private func checkExportWhileEditing(format: ExportFormat) async throws {
        let source = try EditorVideoFixture.make(frames: (0..<30).map { (Int64($0), 0x44) })
        let output = source.deletingPathExtension().appendingPathExtension(format.rawValue)
        let gate = DispatchSemaphore(value: 0)
        defer {
            gate.signal()
            try? FileManager.default.removeItem(at: source)
            try? FileManager.default.removeItem(at: output)
        }
        let size = CGSize(width: 160, height: 120)
        let project = RecordingProject(
            sourceVideoURL: source, cursorTelemetryURL: source.appendingPathExtension("json"),
            showsCursor: true, videoDuration: 2, videoSize: size,
            recordingAreaSize: size, ownsSourceFile: true
        )
        let editor = EditorCoordinator(project: project, outputFormat: .mp4, telemetryLoader: { _ in
            guard gate.wait(timeout: .now() + 5) == .success else { throw CancellationError() }
            return CursorTelemetryData(recordingAreaWidth: 160, recordingAreaHeight: 120, events: [])
        })
        defer { editor.closeEditor() }
        let export = Task { try await editor.exportVideo(format: format, quality: .maximum, destination: output) }
        for _ in 0..<100 where !editor.isExporting { await Task.yield() }
        XCTAssertTrue(editor.isExporting)
        editor.addCut(at: 0.5)
        gate.signal()
        let url = try await export.value
        if format == .gif {
            let gif = try XCTUnwrap(CGImageSourceCreateWithURL(url as CFURL, nil))
            var seconds: Double = 0
            for index in 0..<CGImageSourceGetCount(gif) {
                let properties = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(gif, index, nil) as? [CFString: Any])
                let metadata = try XCTUnwrap(properties[kCGImagePropertyGIFDictionary] as? [CFString: Any])
                seconds += try XCTUnwrap(metadata[kCGImagePropertyGIFUnclampedDelayTime] as? Double)
            }
            XCTAssertEqual(seconds, 2, accuracy: 0.1)
        } else {
            let duration = try await AVURLAsset(url: url).load(.duration)
            XCTAssertEqual(duration.seconds, 2, accuracy: 0.1)
        }
        XCTAssertTrue(editor.needsRecordingSave)
        editor.undo()
        XCTAssertFalse(editor.needsRecordingSave)
    }

    func testImportedVideoKeepsOriginalLabelsTimeAndCloseBehavior() throws {
        let source = try EditorVideoFixture.make()
        defer { try? FileManager.default.removeItem(at: source) }
        let editor = makeEditor(source: source, duration: 3900, recording: false)
        let window = RecordingEditorWindow(coordinator: editor)
        defer { window.close() }
        XCTAssertEqual(editor.recordingText("Frame"), "Frame")
        XCTAssertEqual(editor.formatTime(3900), "65:00.0")
        editor.addMarker(at: 4)
        XCTAssertEqual(editor.project.markers.first?.label, "")
        editor.addCut(at: 3)
        XCTAssertEqual(editor.playbackDuration, editor.effectiveOutputDuration)
        XCTAssertFalse(editor.needsRecordingSave)
        XCTAssertTrue(window.windowShouldClose(window))
    }
}
