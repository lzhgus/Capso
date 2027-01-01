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
        XCTAssertEqual(initial.foundRanges, [3..<8, 12..<17])
        editor.keepFoundBlur()
        XCTAssertEqual(editor.project.effectSegments.count, 2)
        XCTAssertFalse(editor.project.effectSegments.contains { $0.contains(8) })
        XCTAssertEqual(editor.currentTime, 8)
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
        XCTAssertEqual(warning.duration, 10)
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
        project.trimRegions = [.init(startTime: 0, endTime: 2)]
        let warning = try XCTUnwrap(BlurExportWarning(project, defaults: defaults))
        XCTAssertEqual(warning.time, 2)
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
}
