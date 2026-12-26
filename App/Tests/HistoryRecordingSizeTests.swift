import HistoryKit
import RecordingKit
import SharedKit
import XCTest
@testable import Capso

@MainActor
final class HistoryRecordingSizeTests: XCTestCase {
    private func makeHistory() throws -> HistoryCoordinator {
        let suite = UUID().uuidString
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        let settings = AppSettings(defaults: try XCTUnwrap(UserDefaults(suiteName: suite)))
        settings.historyEnabled = true
        addTeardownBlock {
            UserDefaults.standard.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }
        return HistoryCoordinator(settings: settings, store: try HistoryStore(directory: root))
    }

    private func checkSize(_ mode: HistoryCaptureMode, transform: CGAffineTransform,
                           width: Int, height: Int) async throws {
        let history = try makeHistory()
        let movie = try await DualAudioFixture.make(audioTrackCount: 0, durationSeconds: 0.1,
                                                    width: 960, height: 540, transform: transform)
        defer { try? FileManager.default.removeItem(at: movie) }
        let id = history.saveRecording(url: movie, mode: mode, info: HistoryRecordingInfo(
            showsCursor: false, recordingAreaWidth: 480, recordingAreaHeight: 270
        ))
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while history.entries.isEmpty && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        history.loadEntries()
        let entry = try XCTUnwrap(history.entries.first { $0.id == id })
        XCTAssertEqual(entry.captureMode, mode)
        XCTAssertNil(entry.agentName)
        XCTAssertNil(entry.sourceWindowTitle)
        XCTAssertEqual(entry.imageWidth, width)
        XCTAssertEqual(entry.imageHeight, height)
        XCTAssertEqual(HistoryItemView(entry: entry, coordinator: history).dimensionString, "\(width) × \(height)")
    }

    func testAgentRecordingUsesRecordedWindowEvenWithoutBundleID() async throws {
        let history = try makeHistory()
        let movie = try await DualAudioFixture.make(audioTrackCount: 0, durationSeconds: 0.1)
        defer { try? FileManager.default.removeItem(at: movie) }
        let source = AgentRecordingSource(agentName: "Atlas", appName: "Canvas",
                                          bundleID: nil, windowTitle: "Drawing")
        let id = history.saveRecording(url: movie, mode: .recording, agentSource: source)
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while history.entries.isEmpty && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        history.loadEntries()
        let entry = try XCTUnwrap(history.entries.first { $0.id == id })
        XCTAssertEqual(entry.agentName, source.agentName)
        XCTAssertEqual(entry.sourceAppName, source.appName)
        XCTAssertNil(entry.sourceAppBundleID)
        XCTAssertEqual(entry.sourceWindowTitle, source.windowTitle)
        XCTAssertEqual(entry.agentState, .unavailable)
    }

    func testVideoUsesPixelsInsteadOfPointsOrThumbnailSize() async throws {
        try await checkSize(.recording, transform: .identity, width: 960, height: 540)
    }

    func testGIFUsesOrientedVideoPixels() async throws {
        let rotation = CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: 540, ty: 0)
        try await checkSize(.gif, transform: rotation, width: 540, height: 960)
    }

    func testUpsideDownVideoHasPositiveDimensions() async throws {
        let rotation = CGAffineTransform(a: -1, b: 0, c: 0, d: -1, tx: 960, ty: 540)
        try await checkSize(.recording, transform: rotation, width: 960, height: 540)
    }

    func testOldCardsOmitUnknownDimensionsWithoutMedia() throws {
        let history = try makeHistory()
        for mode in [HistoryCaptureMode.recording, .gif] {
            let entry = HistoryEntry(captureMode: mode, imageWidth: 0, imageHeight: 0,
                                     thumbnailFileName: "thumbnail.jpg", fullImageFileName: "missing.mov", fileSize: 0)
            XCTAssertNil(HistoryItemView(entry: entry, coordinator: history).dimensionString)
        }
    }
}
