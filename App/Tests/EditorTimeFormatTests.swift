import EditorKit
import XCTest
@testable import Capso

@MainActor
final class EditorTimeFormatTests: XCTestCase {
    private func makeCoordinator(
        duration: TimeInterval = 60, trimRegions: [TrimRegion] = []
    ) -> EditorCoordinator {
        EditorCoordinator(
            project: RecordingProject(
                sourceVideoURL: URL(fileURLWithPath: "/nonexistent.mov"),
                videoDuration: duration,
                videoSize: CGSize(width: 160, height: 120),
                recordingAreaSize: CGSize(width: 160, height: 120),
                trimRegions: trimRegions
            ),
            outputFormat: .mp4
        )
    }

    private func assertEffectiveTime(
        _ expected: TimeInterval, at time: TimeInterval, in coordinator: EditorCoordinator,
        line: UInt = #line
    ) {
        coordinator.seek(to: time)
        XCTAssertEqual(coordinator.effectiveCurrentTime, expected, accuracy: 1e-9, line: line)
    }

    func testEffectiveTimeMatchesSourceTimeWithoutTrims() {
        let coordinator = makeCoordinator(duration: 6.5)
        for time in [0, 3, 6.5] { assertEffectiveTime(time, at: time, in: coordinator) }
    }

    func testEffectiveTimeStartsAtZeroAfterAHeadTrim() {
        let coordinator = makeCoordinator(
            duration: 10, trimRegions: [TrimRegion(startTime: 0, endTime: 2)]
        )
        XCTAssertEqual(coordinator.currentTime, 0)
        XCTAssertEqual(coordinator.effectiveCurrentTime, 0)
        assertEffectiveTime(0, at: 2, in: coordinator)
        assertEffectiveTime(3, at: 5, in: coordinator)
        assertEffectiveTime(8, at: 10, in: coordinator)
    }

    func testEffectiveTimeHoldsStillInsideACut() {
        let coordinator = makeCoordinator(duration: 6.5)
        coordinator.seek(to: 2.5)
        // Unlike `addCut`, this leaves the playhead inside the cut.
        coordinator.mutateProject { $0.trimRegions = [TrimRegion(startTime: 2, endTime: 3)] }
        XCTAssertEqual(coordinator.currentTime, 2.5)
        XCTAssertEqual(coordinator.effectiveCurrentTime, 2)

        assertEffectiveTime(1, at: 1, in: coordinator)
        assertEffectiveTime(3, at: 4, in: coordinator)
        assertEffectiveTime(5.5, at: 6.5, in: coordinator)
        XCTAssertEqual(coordinator.formatTime(coordinator.effectiveCurrentTime), "0:05.5")
    }

    func testEffectiveTimeEndsAtTheEffectiveDuration() {
        // Head trim, overlapping cuts, another cut and a tail trim.
        let coordinator = makeCoordinator(duration: 20, trimRegions: [
            TrimRegion(startTime: 0, endTime: 1),
            TrimRegion(startTime: 4, endTime: 6),
            TrimRegion(startTime: 5, endTime: 7),
            TrimRegion(startTime: 10, endTime: 12),
            TrimRegion(startTime: 18, endTime: 20),
        ])
        assertEffectiveTime(6, at: 10, in: coordinator)
        assertEffectiveTime(coordinator.project.effectiveDuration, at: 18, in: coordinator)
        assertEffectiveTime(coordinator.project.effectiveDuration, at: 20, in: coordinator)
    }

    func testRoundsToTheNearestTenthAndCarries() {
        let coordinator = makeCoordinator()
        XCTAssertEqual(coordinator.formatTime(0), "0:00.0")
        XCTAssertEqual(coordinator.formatTime(0.9999999999999998), "0:01.0")
        XCTAssertEqual(coordinator.formatTime(59.99), "1:00.0")
        XCTAssertEqual(coordinator.formatTime(75.3), "1:15.3")
    }

    func testFormatTimeHandlesNonFiniteNegativeHoursAnd64BitValuesWithoutTruncating() {
        let owned = makeCoordinator()
        XCTAssertEqual(owned.formatTime(-5), "0:00.0")
        XCTAssertEqual(owned.formatTime(.nan), "0:00.0")
        XCTAssertEqual(owned.formatTime(.infinity), "0:00.0")
        XCTAssertEqual(owned.formatTime(-.infinity), "0:00.0")
        XCTAssertEqual(owned.formatTime(3665.2), "1:01:05.2")

        // > 32-bit hours value must not truncate via %d.
        let threeBillionHours = 3_000_000_000.0 * 3600.0
        XCTAssertEqual(owned.formatTime(threeBillionHours), "3000000000:00:00.0")

        // Extreme finite Double clamps cleanly without trapping.
        XCTAssertFalse(owned.formatTime(.greatestFiniteMagnitude).isEmpty)

        // Imported video (ownsSourceFile == false) formats >= 60m as total minutes without truncating 64-bit mins.
        let imported = EditorCoordinator(
            project: RecordingProject(
                sourceVideoURL: URL(fileURLWithPath: "/nonexistent.mov"),
                videoDuration: 7200,
                videoSize: CGSize(width: 160, height: 120),
                recordingAreaSize: CGSize(width: 160, height: 120),
                ownsSourceFile: false
            ),
            outputFormat: .mp4
        )
        XCTAssertEqual(imported.formatTime(3665.2), "61:05.2")
        XCTAssertEqual(imported.formatTime(3_000_000_000.0 * 60.0), "3000000000:00.0")
    }
}
