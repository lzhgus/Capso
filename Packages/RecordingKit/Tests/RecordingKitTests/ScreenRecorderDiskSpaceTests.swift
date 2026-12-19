import Testing
import Foundation
@testable import RecordingKit

@Suite("ScreenRecorder disk space")
@MainActor
struct ScreenRecorderDiskSpaceTests {
    private func makeRecorder(freeBytes: Int64?) -> (ScreenRecorder, () -> Int) {
        let recorder = ScreenRecorder()
        recorder.state = .recording
        recorder.availableDiskBytes = { _ in freeBytes }
        var reports = 0
        recorder.onDiskSpaceLow = { reports += 1 }
        return (recorder, { reports })
    }

    @Test("Enough free space never stops the recording")
    func enoughSpace() {
        let (recorder, reports) = makeRecorder(freeBytes: DiskSpace.minimumToKeepRecording)
        for second in stride(from: 0.0, through: 60, by: 0.5) {
            recorder.checkDiskSpaceIfDue(elapsed: second)
        }
        #expect(reports() == 0)
    }

    @Test("Low space is reported once, on the first check after the interval")
    func lowSpaceReportedOnce() {
        let (recorder, reports) = makeRecorder(freeBytes: DiskSpace.minimumToKeepRecording - 1)

        recorder.checkDiskSpaceIfDue(elapsed: ScreenRecorder.diskSpaceCheckInterval - 0.1)
        #expect(reports() == 0)

        recorder.checkDiskSpaceIfDue(elapsed: ScreenRecorder.diskSpaceCheckInterval)
        recorder.checkDiskSpaceIfDue(elapsed: ScreenRecorder.diskSpaceCheckInterval * 3)
        #expect(reports() == 1)
    }

    @Test("Paused recordings and unknown free space are not reported")
    func pausedOrUnknown() {
        let (paused, pausedReports) = makeRecorder(freeBytes: 0)
        paused.state = .paused
        paused.checkDiskSpaceIfDue(elapsed: 60)
        #expect(pausedReports() == 0)

        let (unknown, unknownReports) = makeRecorder(freeBytes: nil)
        unknown.checkDiskSpaceIfDue(elapsed: 60)
        #expect(unknownReports() == 0)
    }

    @Test("Free space of the boot volume can be read")
    func readsRealVolume() {
        let available = DiskSpace.availableBytes(at: ScreenRecorder.recordingDirectory)
        #expect((available ?? 0) > 0)
    }

    @Test("A full export or recording volume stops the recording", arguments: [true, false])
    func eitherVolumeFull(exportVolumeIsFull: Bool) {
        let export = URL(fileURLWithPath: "/Volumes/Export")
        let (recorder, reports) = makeRecorder(freeBytes: nil)
        var config = RecordingConfig(windowID: 1)
        config.exportDirectoryURL = export
        recorder.recordingConfig = config
        recorder.availableDiskBytes = { ($0 == export) == exportVolumeIsFull ? 0 : .max }

        recorder.checkDiskSpaceIfDue(elapsed: 60)
        #expect(reports() == 1)
    }

    @Test("A directory that doesn't exist yet uses the volume of its parent")
    func missingDirectory() {
        let missing = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString)/a/b")
        #expect((DiskSpace.availableBytes(at: missing) ?? 0) > 0)
    }

    @Test("Recordings fall back to the temporary directory when theirs can't be created")
    func directoryFallback() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let usable = root.appendingPathComponent("Capso/InProgress")
        #expect(ScreenRecorder.recordingDirectory(preferred: usable) == usable)
        #expect(FileManager.default.fileExists(atPath: usable.path))

        let file = root.appendingPathComponent("file")
        try Data().write(to: file)
        #expect(
            ScreenRecorder.recordingDirectory(preferred: file.appendingPathComponent("InProgress"))
                == FileManager.default.temporaryDirectory
        )
    }

    @Test("Only old leftovers are deleted")
    func staleFiles() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let old = dir.appendingPathComponent("old.mov"), new = dir.appendingPathComponent("new.mov")
        try Data().write(to: old)
        try Data().write(to: new)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -1000)], ofItemAtPath: old.path)

        ScreenRecorder.removeStaleRecordings(in: dir, before: Date(timeIntervalSinceNow: -500))
        #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path) == ["new.mov"])
    }

    @Test("Pausing and resuming report the same host time the video is cut at")
    func pauseNotifications() {
        let recorder = ScreenRecorder()
        recorder.state = .recording
        var changes: [(Bool, TimeInterval)] = []
        recorder.onPauseChanged = { changes.append(($0, $1)) }

        recorder.pause()
        recorder.pause()
        #expect(recorder.pauseTimeline.isPaused(at: changes[0].1))
        recorder.resume()

        #expect(changes.map(\.0) == [true, false])
        #expect(!recorder.pauseTimeline.isPaused(at: changes[1].1))
        #expect(abs(recorder.pauseTimeline.totalPausedDuration(upTo: .infinity) - (changes[1].1 - changes[0].1)) < 1e-6)
    }
}
