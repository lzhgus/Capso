import CapsoTestSupport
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
    func backgroundDiskSpaceCheckGuardsSessionID() async throws {
        let recorder = ScreenRecorder()
        recorder.state = .recording
        let started = AsyncSignal()
        let release = DispatchSemaphore(value: 0)
        var didRelease = false
        defer { if !didRelease { release.signal() } }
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
        #expect(try await started.wait(timeout: .seconds(2)))

        // End recording before background check finishes -> stale callback must be ignored.
        recorder.state = .idle
        didRelease = true
        release.signal()
        await recorder.waitForPendingDiskSpaceCheckForTesting()

        #expect(ranOffMain.withLock { $0 })
        #expect(reports == 0)
    }

    @Test("A full export or recording volume stops the recording", arguments: [true, false])
    func eitherVolumeFull(exportVolumeIsFull: Bool) async {
        let export = URL(fileURLWithPath: "/Volumes/Export")
        let (recorder, reports, _) = makeRecorder(freeBytes: nil)
        var config = RecordingConfig(
            target: .window(windowID: 1),
            profile: .init(format: .mp4, resolution: .original, fps: 30),
            captureSystemAudio: false,
            captureMicrophone: false,
            showCursor: true
        )
        config.exportDirectoryURL = export
        recorder.recordingConfig = config
        recorder.availableDiskBytes = { ($0 == export) == exportVolumeIsFull ? 0 : .max }

        recorder.scheduleDiskSpaceCheckIfDue(elapsed: 60)
        await recorder.waitForPendingDiskSpaceCheckForTesting()
        #expect(reports() == 1)
    }

    @Test("A directory that doesn't exist yet uses the volume of its parent")
    func missingDirectory() throws {
        try withTemporaryDirectory(prefix: "capso-disk-missing") { dir in
            let missing = dir.url(named: "a/b")
            #expect((DiskSpace.availableBytes(at: missing) ?? 0) > 0)
        }
    }

    @Test("Recordings fall back to the temporary directory when theirs can't be created")
    func directoryFallback() throws {
        try withTemporaryDirectory(prefix: "capso-disk-fallback") { dir in
            let usable = dir.url(named: "Capso/InProgress")
            #expect(ScreenRecorder.recordingDirectory(preferred: usable) == usable)
            #expect(FileManager.default.fileExists(atPath: usable.path))

            let file = dir.url(named: "file")
            try Data().write(to: file)
            #expect(
                ScreenRecorder.recordingDirectory(preferred: file.appendingPathComponent("InProgress"))
                    == FileManager.default.temporaryDirectory
            )
        }
    }

    @Test("Only old leftovers are deleted")
    func staleFiles() throws {
        try withTemporaryDirectory(prefix: "capso-stale-files") { dir in
            let old = dir.url(named: "old.mov"), new = dir.url(named: "new.mov")
            try Data().write(to: old)
            try Data().write(to: new)
            try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -1000)], ofItemAtPath: old.path)

            ScreenRecorder.removeStaleRecordings(in: dir.url, before: Date(timeIntervalSinceNow: -500))
            #expect(try FileManager.default.contentsOfDirectory(atPath: dir.url.path) == ["new.mov"])
        }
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
