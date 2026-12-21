import Testing
import Foundation
import os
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
    func enoughSpace() async throws {
        let (recorder, reports) = makeRecorder(freeBytes: DiskSpace.minimumToKeepRecording)
        for second in stride(from: 0.0, through: 60, by: 0.5) {
            recorder.scheduleDiskSpaceCheckIfDue(elapsed: second)
        }
        try await Task.sleep(for: .milliseconds(50))
        #expect(reports() == 0)
    }

    @Test("Low space is reported once, on the first check after the interval")
    func lowSpaceReportedOnce() async throws {
        let (recorder, reports) = makeRecorder(freeBytes: DiskSpace.minimumToKeepRecording - 1)

        recorder.scheduleDiskSpaceCheckIfDue(elapsed: ScreenRecorder.diskSpaceCheckInterval - 0.1)
        try await Task.sleep(for: .milliseconds(30))
        #expect(reports() == 0)

        recorder.scheduleDiskSpaceCheckIfDue(elapsed: ScreenRecorder.diskSpaceCheckInterval)
        try await Task.sleep(for: .milliseconds(50))
        recorder.scheduleDiskSpaceCheckIfDue(elapsed: ScreenRecorder.diskSpaceCheckInterval * 3)
        try await Task.sleep(for: .milliseconds(50))
        #expect(reports() == 1)
    }

    @Test("Paused recordings and unknown free space are not reported")
    func pausedOrUnknown() async throws {
        let (paused, pausedReports) = makeRecorder(freeBytes: 0)
        paused.state = .paused
        paused.scheduleDiskSpaceCheckIfDue(elapsed: 60)
        try await Task.sleep(for: .milliseconds(50))
        #expect(pausedReports() == 0)

        let (unknown, unknownReports) = makeRecorder(freeBytes: nil)
        unknown.scheduleDiskSpaceCheckIfDue(elapsed: 60)
        try await Task.sleep(for: .milliseconds(50))
        #expect(unknownReports() == 0)
    }

    @Test("Free space of the boot volume can be read")
    func readsRealVolume() {
        let available = DiskSpace.availableBytes(at: ScreenRecorder.recordingDirectory)
        #expect((available ?? 0) > 0)
    }

    @Test("Background disk space check runs off-main and ignores stale sessions")
    func backgroundDiskSpaceCheckGuardsSessionID() async throws {
        let recorder = ScreenRecorder()
        recorder.state = .recording
        let started = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let ranOffMain = OSAllocatedUnfairLock(initialState: false)
        recorder.availableDiskBytes = { _ in
            ranOffMain.withLock { $0 = !Thread.isMainThread }
            started.signal()
            _ = release.wait(timeout: .now() + 2)
            return DiskSpace.minimumToKeepRecording - 1
        }
        var reports = 0
        recorder.onDiskSpaceLow = { reports += 1 }

        recorder.scheduleDiskSpaceCheckIfDue(elapsed: ScreenRecorder.diskSpaceCheckInterval)
        // Wait for background check to start without blocking async executor.
        let startedOK: Bool = await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(returning: started.wait(timeout: .now() + 2) == .success)
            }
        }
        #expect(startedOK)

        // End recording before background check finishes -> stale callback must be ignored.
        recorder.state = .idle
        release.signal()
        try await Task.sleep(for: .milliseconds(50))

        #expect(ranOffMain.withLock { $0 })
        #expect(reports == 0)
    }
}
