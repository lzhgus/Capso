import AVFoundation
import ExportKit
import SharedKit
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

    func testShortenAndReviewEveryOutsideEdge() throws {
        let editor = editor(track())
        let original = editor.project
        let initial = try XCTUnwrap(editor.selectedEffectSegment)
        XCTAssertEqual(initial.foundRanges, [2..<9, 11..<18])
        editor.keepFoundBlur()
        XCTAssertEqual(editor.project.effectSegments.count, 2)
        XCTAssertFalse(editor.project.effectSegments.contains { $0.contains(9) })
        XCTAssertEqual(editor.currentTime, 9)
        XCTAssertTrue(editor.project.effectSegments.allSatisfy { $0.blurTrack != nil })
        XCTAssertNil(BlurExportWarning(editor.project))
        for index in 0..<4 {
            var review = try XCTUnwrap(editor.blurFollow.review)
            XCTAssertEqual(review.index, index)
            XCTAssertFalse(editor.project.effectSegments.contains { $0.contains(editor.currentTime) })
            review.index += 1
            editor.showBlurEdge(review)
        }
        XCTAssertNil(editor.blurFollow.review)
        editor.undo()
        XCTAssertEqual(editor.project, original)
        editor.redo()
        XCTAssertEqual(editor.project.effectSegments.count, 2)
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
        editor.keepFoundBlur()
        let second = try XCTUnwrap(editor.project.effectSegments.last)
        editor.selectedEffectSegmentID = second.id
        editor.resizeEffectSegment(id: second.id, newEnd: 23)
        editor.seek(to: 22)
        let expected = editor.project
        editor.blurFollow.analyze = { _, target, interval, reference, _ in
            XCTAssertEqual(target, previous.target)
            XCTAssertEqual(interval, 6...23)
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
        XCTAssertTrue(editor.blurFollow.playheadOutside)
        XCTAssertNil(editor.blurFollow.failure)
        XCTAssertNil(editor.blurFollow.task)
        editor.seek(to: 1)
        editor.followBlur()
        XCTAssertFalse(editor.blurFollow.playheadOutside)
        XCTAssertNotNil(editor.blurFollow.task)
        editor.blurFollow.reset()
    }

    func testKeepFoundIncludesBothBoundaryFrames() throws {
        for ticks in [[0, 1, 2, 3, 4, 5, 6, 7], [0, 1, 4, 5, 9, 15, 16, 18]] {
            for sightings in [[2, 3, 4, 5], [1, 3, 4, 5, 6]] {
                let frames = ticks.enumerated().map { index, tick in
                    let seen = sightings.contains(index)
                    return BlurFollowTrack.Frame(time: Double(tick), span: seen ? 37..<54 : 0..<100,
                                                 state: seen ? .visible : .unknown)
                }
                let track = BlurFollowTrack(axis: .vertical, target: target, interval: 0...20,
                                            length: 100, breadth: 200, frames: frames)
                let saved = try JSONDecoder().decode(BlurFollowTrack.self, from: JSONEncoder().encode(track))
                let editor = editor(saved)
                let original = editor.project
                editor.keepFoundBlur()
                let kept = ticks.indices.filter { i in
                    editor.project.effectSegments.contains { $0.contains(Double(ticks[i])) }
                }
                XCTAssertEqual(kept, sightings)
                for i in sightings where !sightings.contains(i - 1) || !sightings.contains(i + 1) {
                    let time = Double(ticks[i])
                    XCTAssertEqual(saved.state(at: time), .lost)
                    XCTAssertEqual(saved.rect(at: time, sampleTime: time), saved.strip)
                }
                editor.undo()
                XCTAssertEqual(editor.project, original)
            }
        }
    }

    func testPageChangeAfterShorteningInExport() async throws {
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
            let editor = EditorCoordinator(project: project, outputFormat: .mp4)
            defer { editor.prepareForClose() }
            editor.selectedEffectSegmentID = project.effectSegments[0].id
            editor.keepFoundBlur()
            let segment = try XCTUnwrap(editor.selectedEffectSegment)
            XCTAssertEqual(segment.startTime, Double(ticks[2]) / 30, accuracy: 0.0001)
            XCTAssertEqual(segment.endTime, Double(ticks[6]) / 30, accuracy: 0.0001)
            let output = try await RecordingProjectExporter(project: editor.project).export(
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
