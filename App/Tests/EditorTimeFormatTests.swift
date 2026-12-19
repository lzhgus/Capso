import EditorKit
import XCTest
@testable import Capso

@MainActor
final class EditorTimeFormatTests: XCTestCase {
    func testRoundsToTheNearestTenthAndCarries() {
        let coordinator = EditorCoordinator(
            project: RecordingProject(
                sourceVideoURL: URL(fileURLWithPath: "/nonexistent.mov"),
                videoDuration: 60,
                videoSize: CGSize(width: 160, height: 120),
                recordingAreaSize: CGSize(width: 160, height: 120)
            ),
            outputFormat: .mp4
        )
        XCTAssertEqual(coordinator.formatTime(0), "0:00.0")
        XCTAssertEqual(coordinator.formatTime(0.9999999999999998), "0:01.0")
        XCTAssertEqual(coordinator.formatTime(59.99), "1:00.0")
        XCTAssertEqual(coordinator.formatTime(75.3), "1:15.3")
    }
}
