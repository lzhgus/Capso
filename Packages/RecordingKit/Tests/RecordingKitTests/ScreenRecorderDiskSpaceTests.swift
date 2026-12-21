import Testing
import Foundation
import os
@testable import RecordingKit

@Suite("ScreenRecorder disk space")
@MainActor
struct ScreenRecorderDiskSpaceTests {
    private func makeRecorder(freeBytes: Int64?) -> (
        recorder: ScreenRecorder,
        reports: () -> Int,
        checks: () -> Int
    ) {
        let recorder = ScreenRecorder()
        recorder.state = .recording
        let providerInvocations = OSAllocatedUnfairLock(initialState: 0)
        recorder.availableDiskBytes = { _ in
            providerInvocations.withLock { $0 += 1 }
            return freeBytes
        }
        var reports = 0
        recorder.onDiskSpaceLow = { reports += 1 }
        return (recorder, { reports }, { providerInvocations.withLock { $0 } })
    }

    @Test("Enough free space never stops the recording")
    func enoughSpace() async {
        let (recorder, reports, checks) = makeRecorder(freeBytes: DiskSpace.minimumToKeepRecording)
        for second in stride(from: 0.0, through: 60, by: 0.5) {
            recorder.scheduleDiskSpaceCheckIfDue(elapsed: second)
            await recorder.waitForPendingDiskSpaceCheckForTesting()
        }
        #expect(checks() == 6)
        #expect(reports() == 0)
    }

    @Test("Low space is reported once, on the first check after the interval")
    func lowSpaceReportedOnce() async {
        let (recorder, reports, checks) = makeRecorder(freeBytes: DiskSpace.minimumToKeepRecording - 1)

        recorder.scheduleDiskSpaceCheckIfDue(elapsed: ScreenRecorder.diskSpaceCheckInterval - 0.1)
        await recorder.waitForPendingDiskSpaceCheckForTesting()
        #expect(checks() == 0)
        #expect(reports() == 0)

        recorder.scheduleDiskSpaceCheckIfDue(elapsed: ScreenRecorder.diskSpaceCheckInterval)
        await recorder.waitForPendingDiskSpaceCheckForTesting()
        #expect(checks() == 1)
        #expect(reports() == 1)

        recorder.scheduleDiskSpaceCheckIfDue(elapsed: ScreenRecorder.diskSpaceCheckInterval * 3)
        await recorder.waitForPendingDiskSpaceCheckForTesting()
        #expect(checks() == 1)
        #expect(reports() == 1)
    }

    @Test("Paused recordings and unknown free space are not reported")
    func pausedOrUnknown() async {
        let (paused, pausedReports, pausedChecks) = makeRecorder(freeBytes: 0)
        paused.state = .paused
        paused.scheduleDiskSpaceCheckIfDue(elapsed: 60)
        await paused.waitForPendingDiskSpaceCheckForTesting()
        #expect(pausedChecks() == 0)
        #expect(pausedReports() == 0)

        let (unknown, unknownReports, unknownChecks) = makeRecorder(freeBytes: nil)
        unknown.scheduleDiskSpaceCheckIfDue(elapsed: 60)
        await unknown.waitForPendingDiskSpaceCheckForTesting()
        #expect(unknownChecks() == 1)
        #expect(unknownReports() == 0)
    }

    @Test("Free space of the boot volume can be read")
    func readsRealVolume() {
        let available = DiskSpace.availableBytes(at: ScreenRecorder.recordingDirectory)
        #expect((available ?? 0) > 0)
    }

    @Test("Background disk space check runs off-main and ignores stale sessions")
    func backgroundDiskSpaceCheckGuardsSessionID() async {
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
        await recorder.waitForPendingDiskSpaceCheckForTesting()

        #expect(ranOffMain.withLock { $0 })
        #expect(reports == 0)
    }
}
