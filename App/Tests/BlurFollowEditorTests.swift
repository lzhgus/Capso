import AVFoundation
import ExportKit
import SharedKit
import SwiftUI
import Vision
import XCTest
@testable import EditorKit
@testable import Capso

@MainActor
final class BlurFollowEditorTests: XCTestCase {
    private let target = NormalizedRect(x: 0.2, y: 0.4, width: 0.3, height: 0.1)

    private func track(unknown: Bool = true) -> BlurFollowTrack {
        let frames: [BlurFollowTrack.Frame] = (0...20).map { i in
            let missing = unknown && (i < 2 || (9...10).contains(i) || i >= 18)
            return .init(time: Double(i), span: missing ? 0..<100 : 37..<54,
                         state: missing ? .unknown : (i == 4 ? .lost : .visible))
        }
        return BlurFollowTrack(axis: .vertical, target: target, interval: 0...20, length: 100,
                               breadth: 200, frames: frames, referenceTime: 6)
    }

    private func editor(_ follow: BlurFollowTrack? = nil) -> EditorCoordinator {
        let blur = follow.map { BlurEffectPayload(follow: $0) } ?? BlurEffectPayload(rect: target)
        var project = RecordingProject(sourceVideoURL: URL(fileURLWithPath: "fixture.mov"),
                                       videoDuration: 24, videoSize: .zero, recordingAreaSize: .zero)
        project.effectSegments = [.init(startTime: 0, endTime: 20, payload: .blur(blur))]
        let editor = EditorCoordinator(project: project, outputFormat: .mp4)
        editor.selectedEffectSegmentID = project.effectSegments.first?.id
        return editor
    }

    // Stay on the main actor until the action has been requested. Even when
    // the decoder is fast it cannot install the result before the assertions.
    private func startAnalysis(_ editor: EditorCoordinator, missing: Bool = false, fail: Bool = false) {
        let result = track(unknown: missing)
        editor.blurFollow.analyze = { _, _, _, _, progress in
            progress(0.25)
            if fail { throw BlurFollowAnalyzer.Failure.noTrackableContent }
            return result
        }
        editor.followBlur()
        XCTAssertNotNil(editor.blurFollow.progress)
    }

    func testSaveAndCopyWaitForInstalledTrack() async {
        for destination in [BlurExportPrompt.Destination.save, .copy] {
            let editor = editor()
            startAnalysis(editor)
            var exports: [RecordingProject] = []
            editor.requestExport(destination) { exports.append($0.project) }
            XCTAssertTrue(exports.isEmpty)
            XCTAssertEqual(editor.blurFollow.exportPrompt?.destination, destination)
            await editor.blurFollow.task?.value
            XCTAssertEqual(exports.count, 1)
            XCTAssertEqual(exports.first?.effectSegments.first?.blurTrack, track(unknown: false))
            XCTAssertNil(editor.blurFollow.exportPrompt)
        }
    }

    func testCancelWaitOnlyCancelsTheExport() async {
        let editor = editor()
        startAnalysis(editor)
        editor.requestExport(.save) { _ in XCTFail("Cancelled export started") }
        editor.blurFollow.exportPrompt = nil
        await editor.blurFollow.task?.value
        XCTAssertNotNil(editor.selectedEffectSegment?.blurTrack)
        XCTAssertNil(editor.blurFollow.exportPrompt)
    }

    func testFailureAndCancelledAnalysisNeverResumeExport() async {
        for cancel in [false, true] {
            let editor = editor()
            startAnalysis(editor, fail: !cancel)
            let task = editor.blurFollow.task
            editor.requestExport(.copy) { _ in XCTFail("Exported a fixed blur") }
            if cancel { editor.blurFollow.reset() }
            await task?.value
            XCTAssertNil(editor.selectedEffectSegment?.blurTrack)
            XCTAssertNil(editor.blurFollow.exportPrompt)
            if !cancel { XCTAssertEqual(editor.blurFollow.failure, .noTrackableContent) }
        }
    }

    func testWaitingExportStillRequiresReview() async throws {
        let editor = editor()
        startAnalysis(editor, missing: true)
        editor.requestExport(.save) { _ in XCTFail("Skipped warning") }
        await editor.blurFollow.task?.value
        let warning = try XCTUnwrap(editor.blurFollow.exportPrompt?.warning)
        XCTAssertEqual(warning.count, 3)
        XCTAssertEqual(warning.segmentID, editor.selectedEffectSegmentID)
        editor.reviewBlur(id: warning.segmentID, time: warning.time)
        XCTAssertEqual(editor.currentTime, warning.time)
    }

    func testCloseAndQuitNeedConsentWhileFollowing() {
        for quit in [false, true] {
            let editor = editor()
            let window = RecordingEditorWindow(coordinator: editor)
            window.orderFront(nil)
            defer {
                editor.blurFollow.reset()
                if window.isVisible { window.close() }
            }
            // AppKit may spin a nested run loop while ordering a window.
            // Keep the worker suspended until consent cancels the request.
            let gate = AsyncStream<Void>.makeStream()
            defer { gate.continuation.finish() }
            editor.blurFollow.analyze = { _, _, _, _, _ in
                for await _ in gate.stream { break }
                throw CancellationError()
            }
            editor.followBlur()
            var allow = false
            var prompts = 0
            window.confirmUnfinishedFollow = {
                prompts += 1
                return allow
            }
            let app = AppDelegate()
            if quit {
                XCTAssertEqual(app.applicationShouldTerminate(NSApp), .terminateCancel)
            } else {
                window.performClose(nil)
            }
            XCTAssertEqual(prompts, 1)
            XCTAssertTrue(window.isVisible)
            XCTAssertNotNil(editor.blurFollow.progress)
            allow = true
            if quit {
                XCTAssertEqual(app.applicationShouldTerminate(NSApp), .terminateNow)
            } else {
                window.close()
                XCTAssertFalse(window.isVisible)
            }
            XCTAssertEqual(prompts, 2)
            XCTAssertNil(editor.blurFollow.progress)
        }
    }

    func testReferenceFollowsCreationAndLastBoxEditAcrossSave() async throws {
        for edit in [false, true] {
            let original = editor()
            original.seek(to: 0.3)
            if edit {
                let id = try XCTUnwrap(original.selectedEffectSegmentID)
                original.setBlurRect(id: id, rect: .init(x: 0.1, y: 0.2, width: 0.4, height: 0.2))
                original.seek(to: 1.2)
                original.setBlurRadius(id: id, radius: 21)
            } else {
                original.addBlurEffect(at: original.currentTime)
            }
            let id = try XCTUnwrap(original.selectedEffectSegmentID)
            let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: file) }
            try original.project.save(to: file)
            let saved = try RecordingProject.load(from: file)
            let reopened = EditorCoordinator(project: saved, outputFormat: .mp4)
            reopened.selectedEffectSegmentID = id
            for editor in [original, reopened] {
                editor.seek(to: 2.5)
                editor.blurFollow.analyze = { _, _, _, reference, _ in
                    XCTAssertEqual(reference, 0.3, accuracy: 0.00001)
                    throw BlurFollowAnalyzer.Failure.noTrackableContent
                }
                editor.followBlur()
                XCTAssertEqual(editor.currentTime, 0.3, accuracy: 0.00001)
                await editor.blurFollow.task?.value
                XCTAssertEqual(editor.blurFollow.failure, .noTrackableContent)
            }
        }
    }

    func testConfirmedMoveUsesDragTimeRatherThanConfirmationTime() async throws {
        let editor = editor(track())
        let id = try XCTUnwrap(editor.selectedEffectSegmentID)
        editor.seek(to: 2.5)
        editor.setBlurRect(id: id, rect: target, at: 0.3)
        editor.blurFollow.analyze = { _, _, _, reference, _ in
            XCTAssertEqual(reference, 0.3, accuracy: 0.00001)
            throw BlurFollowAnalyzer.Failure.noTrackableContent
        }
        editor.followBlur()
        XCTAssertEqual(editor.currentTime, 0.3, accuracy: 0.00001)
        await editor.blurFollow.task?.value
    }

    func testLegacyReferenceUsesPlayheadButTrimmedReferenceNeedsNewBox() async throws {
        let editor = editor()
        editor.seek(to: 2.5)
        editor.blurFollow.analyze = { _, _, _, reference, _ in
            XCTAssertEqual(reference, 2.5)
            throw BlurFollowAnalyzer.Failure.noTrackableContent
        }
        editor.followBlur()
        await editor.blurFollow.task?.value
        XCTAssertEqual(editor.blurFollow.failure, .noTrackableContent)
        let id = try XCTUnwrap(editor.selectedEffectSegmentID)
        editor.setBlurRect(id: id, rect: .init(x: 0.1, y: 0.1, width: 0.2, height: 0.2))
        editor.resizeEffectSegment(id: id, newStart: 4)
        editor.seek(to: 6)
        editor.blurFollow.analyze = { _, _, _, _, _ in throw BlurFollowAnalyzer.Failure.noTrackableContent }
        editor.followBlur()
        XCTAssertEqual(editor.blurFollow.outsideReference, .box)
        XCTAssertNil(editor.blurFollow.task)
        await editor.blurFollow.task?.value
    }

    /// Render just the tested control, independent of system accessibility permissions.
    private func labels<V: View>(_ view: V) throws -> String {
        let root = view.environment(\.locale, Locale(identifier: "en"))
            .environment(\.colorScheme, .light)
            .frame(width: 400).fixedSize().background(Color.white)
        let host = NSHostingView(rootView: root)
        host.appearance = NSAppearance(named: .aqua)
        host.setFrameSize(host.fittingSize)
        host.layoutSubtreeIfNeeded()
        let bitmap = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(host.bounds.width * 3),
            pixelsHigh: Int(host.bounds.height * 3), bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
            isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        bitmap.size = host.bounds.size
        host.cacheDisplay(in: host.bounds, to: bitmap)
        let request = VNRecognizeTextRequest()
        request.recognitionLanguages = ["en-US"]
        let handler = VNImageRequestHandler(cgImage: try XCTUnwrap(bitmap.cgImage))
        try handler.perform([request])
        return (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }.joined(separator: " ")
    }

    func testWeakFollowHintUsesOneFifthOfTheSegmentWithAHalfSecondMinimum() {
        XCTAssertTrue(BlurFollowControls.shouldSuggestAnotherFrame(following: 1.1, duration: 20))
        XCTAssertTrue(BlurFollowControls.shouldSuggestAnotherFrame(following: 3.99, duration: 20))
        XCTAssertFalse(BlurFollowControls.shouldSuggestAnotherFrame(following: 4, duration: 20))
        XCTAssertTrue(BlurFollowControls.shouldSuggestAnotherFrame(following: 0.4, duration: 1))
        XCTAssertFalse(BlurFollowControls.shouldSuggestAnotherFrame(following: 0.5, duration: 1))
    }

    func testShortBlurOnlySuggestsAnotherFrameWhenSomeTimeWasMissed() {
        XCTAssertFalse(BlurFollowControls.shouldSuggestAnotherFrame(following: 0.3, duration: 0.3))
        XCTAssertTrue(BlurFollowControls.shouldSuggestAnotherFrame(following: 0.29, duration: 0.3))
    }

    func testTrimmedTrackReferenceAlsoNeedsANewBox() throws {
        let editor = editor(track())
        let id = try XCTUnwrap(editor.selectedEffectSegmentID)
        editor.resizeEffectSegment(id: id, newStart: 8)
        editor.seek(to: 10)
        editor.followBlur()
        XCTAssertEqual(editor.blurFollow.outsideReference, .box)
        XCTAssertNil(editor.blurFollow.task)
    }

    func testMissingRunRetainsNavigationWithoutOfferingAutomaticCuts() throws {
        let editor = editor(track())
        let segment = try XCTUnwrap(editor.selectedEffectSegment)
        let panel = try labels(BlurFollowControls(coordinator: editor, segment: segment))
        XCTAssertTrue(panel.contains("Not found"), panel)
        XCTAssertFalse(panel.localizedCaseInsensitiveContains("Only Where Found"), panel)
        XCTAssertTrue(panel.localizedCaseInsensitiveContains("drag the ends of this blur"), panel)
        XCTAssertTrue(panel.contains("0:06.0"), panel)
    }

    func testWarningExplainsWhatTheStripCannotCover() throws {
        let warning = try XCTUnwrap(BlurExportWarning(editor(track()).project))
        let text = try labels(BlurWarningPopover(warning: warning, review: {}, proceed: {}))
        XCTAssertTrue(text.contains("Export Anyway"), text)
        XCTAssertTrue(text.localizedCaseInsensitiveContains("moved out of the strip is not covered"), text)
    }

    func testOnlyUnreviewedUnknownIntervalsWarn() throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        var project = editor(track()).project
        let warning = try XCTUnwrap(BlurExportWarning(project, defaults: defaults))
        XCTAssertEqual(warning.count, 3)
        XCTAssertEqual(warning.duration, 6)
        XCTAssertNotNil(BlurExportWarning(project, defaults: defaults))
        warning.accept(defaults: defaults)
        XCTAssertNil(BlurExportWarning(project, defaults: defaults))
        project.effectSegments.append(.init(startTime: 0, endTime: 3, payload: .blur(.init())))
        XCTAssertNil(BlurExportWarning(project, defaults: defaults))
        project.effectSegments[0].endTime = 21
        XCTAssertNotNil(BlurExportWarning(project, defaults: defaults))
        project.trimRegions = [.init(startTime: 0, endTime: 3), .init(startTime: 8, endTime: 12),
                               .init(startTime: 17, endTime: 21)]
        XCTAssertNil(BlurExportWarning(project, defaults: defaults))
        let wider = editor(track(unknown: false))
        XCTAssertNil(BlurExportWarning(wider.project, defaults: defaults))
        wider.resizeEffectSegment(id: try XCTUnwrap(wider.selectedEffectSegmentID), newEnd: 22)
        XCTAssertEqual(BlurExportWarning(wider.project, defaults: defaults)?.duration, 2)
    }

    func testOnlyNewlyExposedMissingTimeReopensTheWarning() throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        var project = editor(track()).project
        project.trimRegions = [.init(startTime: 0, endTime: 1)]
        let warning = try XCTUnwrap(BlurExportWarning(project, defaults: defaults))
        XCTAssertEqual(warning.time, 1)
        warning.accept(defaults: defaults)
        project.trimRegions.append(.init(startTime: 9, endTime: 10))
        XCTAssertNil(BlurExportWarning(project, defaults: defaults))
        project.trimRegions.removeFirst()
        XCTAssertEqual(BlurExportWarning(project, defaults: defaults)?.time, 0)
    }

    func testApplyStopAndUndo() async throws {
        let editor = editor()
        let result = track()
        editor.blurFollow.analyze = { _, _, _, _, progress in
            progress(0.3)
            return result
        }
        editor.followBlur()
        await editor.blurFollow.task?.value
        XCTAssertEqual(editor.selectedEffectSegment?.blurTrack, result)
        editor.stopFollowingBlur()
        XCTAssertNil(editor.selectedEffectSegment?.blurTrack)
        guard case .blur(let payload) = editor.selectedEffectSegment?.payload else { return XCTFail() }
        XCTAssertEqual(payload.rect, target)
        editor.undo()
        XCTAssertEqual(editor.selectedEffectSegment?.blurTrack, result)
        editor.undo()
        XCTAssertNil(editor.selectedEffectSegment?.blurTrack)
    }

    func testReanalysisOfExtendedPartUsesSavedSourceFrame() async throws {
        let previous = try JSONDecoder().decode(BlurFollowTrack.self, from: JSONEncoder().encode(track()))
        let editor = editor(previous)
        let id = try XCTUnwrap(editor.selectedEffectSegmentID)
        editor.resizeEffectSegment(id: id, newEnd: 23)
        editor.seek(to: 22)
        let expected = editor.project
        editor.blurFollow.analyze = { _, target, interval, reference, _ in
            XCTAssertEqual(target, previous.target)
            XCTAssertEqual(interval, 0...23)
            XCTAssertEqual(reference, 6)
            throw BlurFollowAnalyzer.Failure.unreadableVideo
        }
        editor.followBlur()
        await editor.blurFollow.task?.value
        XCTAssertEqual(editor.blurFollow.failure, .unreadableVideo)
        XCTAssertEqual(editor.project, expected)
        XCTAssertEqual(editor.selectedEffectSegment?.blurRuns.last?.state, .unknown)
    }

    func testChangingRadiusPreservesTrackAndMovingBoxCanBeUndone() throws {
        let previous = track()
        let editor = editor(previous)
        let id = try XCTUnwrap(editor.selectedEffectSegmentID)
        editor.setBlurRadius(id: id, radius: 22)
        XCTAssertEqual(editor.selectedEffectSegment?.blurTrack, previous)
        editor.setBlurRect(id: id, rect: .init(x: 0.1, y: 0.1, width: 0.2, height: 0.2))
        XCTAssertNil(editor.selectedEffectSegment?.blurTrack)
        editor.undo()
        XCTAssertEqual(editor.selectedEffectSegment?.blurTrack, previous)
        editor.redo()
        XCTAssertNil(editor.selectedEffectSegment?.blurTrack)
    }

    func testStaleAnalysisCannotOverwriteLaterEdits() async throws {
        for operation in 0...4 {
            let editor = editor()
            let id = try XCTUnwrap(editor.selectedEffectSegmentID)
            let result = track()
            editor.blurFollow.analyze = { _, _, _, _, progress in
                progress(0.5)
                return result
            }
            editor.followBlur()
            let task = try XCTUnwrap(editor.blurFollow.task)
            switch operation {
            case 0: editor.blurFollow.reset()
            case 1: editor.prepareForClose()
            case 2: editor.removeEffectSegment(id: id)
            case 3: editor.undo()
            default: editor.resizeEffectSegment(id: id, newEnd: 15)
            }
            await task.value
            XCTAssertTrue(task.isCancelled)
            XCTAssertNil(editor.blurFollow.progress)
            XCTAssertTrue(editor.project.effectSegments.allSatisfy { $0.blurTrack == nil })
        }
    }

    func testFailureKeepsOriginalAndJumpsToCompetingCopy() async {
        let editor = editor()
        let original = editor.project
        let other = BlurFollowAnalyzer.Duplicate(time: 6, rect: .init(x: 0.2, y: 0.1, width: 0.3, height: 0.1))
        editor.blurFollow.analyze = { _, _, _, _, _ in throw other }
        editor.followBlur()
        await editor.blurFollow.task?.value
        XCTAssertEqual(editor.currentTime, 6)
        XCTAssertEqual(editor.blurFollow.duplicate, other)
        XCTAssertEqual(editor.project, original)
        XCTAssertFalse(editor.canUndo)
    }

    func testOutsideSegmentAsksForPlayheadInsteadOfRedrawing() throws {
        let editor = editor()
        editor.seek(to: 21)
        editor.followBlur()
        XCTAssertEqual(editor.blurFollow.outsideReference, .playhead)
        XCTAssertNil(editor.blurFollow.failure)
        XCTAssertNil(editor.blurFollow.task)
        editor.seek(to: 1)
        editor.followBlur()
        XCTAssertNil(editor.blurFollow.outsideReference)
        XCTAssertNotNil(editor.blurFollow.task)
        editor.blurFollow.reset()
    }

    func testFullLengthBlurSurvivesPageChangesAtFixedAndVariableFrameRates() async throws {
        for ticks in [[0, 1, 2, 3, 4, 5, 6, 7], [0, 1, 4, 5, 9, 15, 16, 18]] {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: root) }
            let url = root.appendingPathComponent("pages.mov")
            try await writePages(url, ticks: ticks)
            let duration = try await AVURLAsset(url: url).load(.duration).seconds
            let size = CGSize(width: 320, height: 240)
            var project = RecordingProject(sourceVideoURL: url, showsCursor: false, videoDuration: duration,
                                           videoSize: size, recordingAreaSize: size,
                                           backgroundStyle: .init(enabled: false))
            let box = NormalizedRect(x: 0.25, y: 0.4, width: 0.5, height: 0.2)
            let track = try await BlurFollowAnalyzer.analyze(source: url, target: box, interval: 0...duration,
                                                             referenceTime: Double(ticks[3]) / 30)
            project.effectSegments = [.init(startTime: 0, endTime: duration, payload: .blur(.init(follow: track)))]
            let output = try await RecordingProjectExporter(project: project).export(
                format: .mp4, quality: .maximum, codec: .h264, destination: root.appendingPathComponent("pages.mp4"),
                progress: { _ in }, status: { _ in })
            try await checkPages(url, ticks: ticks, blurred: false)
            try await checkPages(output, ticks: ticks, blurred: true)
        }
    }

    private func writePages(_ url: URL, ticks: [Int]) async throws {
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 320, AVVideoHeightKey: 240,
            AVVideoCompressionPropertiesKey: [AVVideoAllowFrameReorderingKey: false]
        ])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input)
        writer.add(input)
        XCTAssertTrue(writer.startWriting())
        writer.startSession(atSourceTime: .zero)
        for (index, tick) in ticks.enumerated() {
            var buffer: CVPixelBuffer?
            CVPixelBufferCreate(nil, 320, 240, kCVPixelFormatType_32BGRA, nil, &buffer)
            let frame = try XCTUnwrap(buffer)
            CVPixelBufferLockBaseAddress(frame, [])
            let base = try XCTUnwrap(CVPixelBufferGetBaseAddress(frame))
            memset(base, (2...5).contains(index) ? 224 : 40, CVPixelBufferGetDataSize(frame))
            if (2...5).contains(index) {
                for y in 96..<144 {
                    let row = base.advanced(by: y * CVPixelBufferGetBytesPerRow(frame))
                    for x in 80..<240 {
                        let value = (x / 4 * 7 + y / 4 * 13 + x / 4 * y / 4) % 17 < 8 ? 12 : 244
                        memset(row.advanced(by: x * 4), Int32(value), 3)
                    }
                }
            }
            CVPixelBufferUnlockBaseAddress(frame, [])
            while !input.isReadyForMoreMediaData && writer.status == .writing {
                try await Task.sleep(for: .milliseconds(1))
            }
            XCTAssertTrue(adaptor.append(frame, withPresentationTime: CMTime(value: Int64(tick), timescale: 30)))
        }
        input.markAsFinished()
        await writer.finishWriting()
        XCTAssertEqual(writer.status, .completed)
    }

    private func checkPages(_ url: URL, ticks: [Int], blurred: Bool) async throws {
        let asset = AVURLAsset(url: url)
        let tracks = try await asset.loadTracks(withMediaType: .video)
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: try XCTUnwrap(tracks.first), outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA
        ])
        reader.add(output)
        XCTAssertTrue(reader.startReading())
        var seen = Set<Int>()
        while let sample = output.copyNextSampleBuffer() {
            let pts = sample.presentationTimeStamp.seconds
            let index = try XCTUnwrap(ticks.lastIndex { Double($0) / 30 <= pts + 0.0001 })
            seen.insert(index)
            let frame = try XCTUnwrap(sample.imageBuffer)
            guard CVPixelBufferGetWidth(frame) == 320, CVPixelBufferGetHeight(frame) == 240 else {
                return XCTFail("Unexpected output size")
            }
            CVPixelBufferLockBaseAddress(frame, .readOnly)
            defer { CVPixelBufferUnlockBaseAddress(frame, .readOnly) }
            let base = try XCTUnwrap(CVPixelBufferGetBaseAddress(frame))
            let stride = CVPixelBufferGetBytesPerRow(frame)
            var low = UInt8.max, high = UInt8.min
            for y in 96..<144 {
                for x in 80..<240 {
                    let value = base.load(fromByteOffset: stride * y + x * 4, as: UInt8.self)
                    low = min(low, value)
                    high = max(high, value)
                }
            }
            if !(2...5).contains(index) {
                XCTAssertLessThan(high, 70)
            } else if blurred {
                XCTAssertLessThan(high - low, 110, "Sharp pattern at source frame \(index)")
                XCTAssertGreaterThan(high, 100)
            } else {
                XCTAssertGreaterThan(high - low, 180)
            }
        }
        XCTAssertEqual(reader.status, .completed)
        XCTAssertEqual(seen, Set(ticks.indices))
    }
}
