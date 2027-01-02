import CoreMedia
import Foundation
import Testing
@testable import RecordingKit

@Suite("Pause timeline")
struct PauseTimelineTests {
    private func ms(_ value: Int64) -> CMTime { CMTime(value: value, timescale: 1000) }

    private func timeline(_ pauses: [(Int64, Int64?)]) -> PauseTimeline {
        let timeline = PauseTimeline()
        for (start, end) in pauses {
            timeline.pause(at: ms(start))
            if let end { timeline.resume(at: ms(end)) }
        }
        return timeline
    }

    /// 100 samples, 1 ms each.
    private func segments(_ timeline: PauseTimeline, at pts: Int64) -> [PauseTimeline.AudioSegment] {
        timeline.audioSegments(pts: ms(pts), duration: ms(100), sampleCount: 100)
    }

    @Test("Without pauses nothing changes")
    func noPause() {
        #expect(timeline([]).adjustedTime(for: ms(500)) == ms(500))
        #expect(segments(timeline([]), at: 0) == [.init(sampleRange: 0..<100, presentationTime: ms(0))])
    }

    @Test("A pause drops its own time, includes its start and excludes its end")
    func singlePause() {
        let timeline = timeline([(1000, 3000)])
        #expect(timeline.adjustedTime(for: ms(999)) == ms(999))
        #expect(timeline.adjustedTime(for: ms(1000)) == nil)
        #expect(timeline.adjustedTime(for: ms(2999)) == nil)
        #expect(timeline.adjustedTime(for: ms(3000)) == ms(1000))
        #expect(timeline.adjustedTime(for: ms(3500)) == ms(1500))
    }

    @Test("Several pauses add up, and an open one drops everything after it")
    func multiplePauses() {
        let timeline = timeline([(1000, 2000), (3000, 3500), (5000, nil)])
        #expect(timeline.adjustedTime(for: ms(2500)) == ms(1500))
        #expect(timeline.adjustedTime(for: ms(4000)) == ms(2500))
        #expect(timeline.adjustedTime(for: ms(60_000)) == nil)
    }

    @Test("Repeated pause and resume calls are ignored")
    func idempotent() {
        let timeline = PauseTimeline()
        timeline.resume(at: ms(500))
        timeline.pause(at: ms(1000))
        timeline.pause(at: ms(1500))
        timeline.resume(at: ms(2000))
        timeline.resume(at: ms(9000))
        #expect(timeline.adjustedTime(for: ms(3000)) == ms(2000))
    }

    @Test("Resuming before the pause started removes nothing")
    func resumeBeforePause() {
        let timeline = timeline([(1000, 500)])
        #expect(timeline.adjustedTime(for: ms(1000)) == ms(1000))
        #expect(segments(timeline, at: 950) == [.init(sampleRange: 0..<100, presentationTime: ms(950))])
    }

    @Test("The injected clock is used when no time is given")
    func injectedClock() {
        let timeline = PauseTimeline(now: { CMTime(value: 7, timescale: 1) })
        timeline.pause()
        #expect(!timeline.isPaused(at: 6.9))
        #expect(timeline.isPaused(at: 7))
    }

    @Test("Paused duration counts a pause in progress")
    func pausedDuration() {
        let timeline = timeline([(1000, 2000), (3000, nil)])
        #expect(timeline.totalPausedDuration(upTo: 0.5) == 0)
        #expect(timeline.totalPausedDuration(upTo: 1.5) == 0.5)
        #expect(timeline.totalPausedDuration(upTo: 2.5) == 1)
        #expect(timeline.totalPausedDuration(upTo: 5) == 3)
        #expect(!timeline.isPaused(at: 2))
        #expect(timeline.isPaused(at: 3))
    }

    @Test("Audio is cut where the pause starts and where it ends")
    func audioAcrossOneBoundary() {
        let timeline = timeline([(1030, 2040)])
        #expect(segments(timeline, at: 1000) == [.init(sampleRange: 0..<30, presentationTime: ms(1000))])
        #expect(segments(timeline, at: 1500).isEmpty)
        #expect(segments(timeline, at: 2000) == [.init(sampleRange: 40..<100, presentationTime: ms(1030))])
        #expect(segments(timeline, at: 2100) == [.init(sampleRange: 0..<100, presentationTime: ms(1090))])
    }

    @Test("Pauses inside one buffer leave the samples around them, back to back")
    func audioWithPausesInside() {
        let timeline = timeline([(1020, 1050), (1070, 1080)])
        #expect(segments(timeline, at: 1000) == [
            .init(sampleRange: 0..<20, presentationTime: ms(1000)),
            .init(sampleRange: 50..<70, presentationTime: ms(1020)),
            .init(sampleRange: 80..<100, presentationTime: ms(1040)),
        ])
    }

    @Test("An open pause keeps only the audio before it")
    func audioIntoOpenPause() {
        let timeline = timeline([(1060, nil)])
        #expect(segments(timeline, at: 1000).map(\.sampleRange) == [0..<60])
        #expect(segments(timeline, at: 1100).isEmpty)
    }

    @Test("A boundary between two samples rounds down")
    func audioRoundsDown() {
        let timeline = PauseTimeline()
        timeline.pause(at: CMTime(value: 10_700, timescale: 1_000_000))
        let segments = timeline.audioSegments(
            pts: .zero, duration: CMTime(value: 960, timescale: 48_000), sampleCount: 960
        )
        #expect(segments.map(\.sampleRange) == [0..<513]) // 10.7 ms × 48 = 513.6
    }

    @Test("Empty or invalid buffers give nothing")
    func invalidAudio() {
        let timeline = timeline([])
        #expect(timeline.audioSegments(pts: .zero, duration: ms(10), sampleCount: 0).isEmpty)
        #expect(timeline.audioSegments(pts: .zero, duration: .invalid, sampleCount: 10).isEmpty)
    }
}

extension PauseTimelineTests {
    @Test func waitForPresentationAfterWindowDisappears() {
        var fence = ResumeFence()
        #expect(fence.ready(visible: true, lastPresentation: 1, nextPresentation: 1.01) == false)
        #expect(fence.ready(visible: false, lastPresentation: 1.01, nextPresentation: 1.05) == false)
        #expect(fence.ready(visible: true, lastPresentation: 1.05, nextPresentation: 1.06) == false)
        #expect(fence.ready(visible: false, lastPresentation: 1.06, nextPresentation: 1.08) == false)
        #expect(fence.ready(visible: false, lastPresentation: 1.07, nextPresentation: 1.08) == false)
        #expect(fence.ready(visible: false, lastPresentation: 1.08, nextPresentation: 1.10) == true)
    }
}

extension PauseTimelineTests {
    @MainActor
    @Test func ordinaryResumeIsImmediateAndStillRejectsPausedFrames() {
        let recorder = ScreenRecorder()
        recorder.recordingConfig = RecordingConfig(captureRect: .zero, displayID: 1)
        recorder.state = .recording
        recorder.pause()
        let paused = CMClockGetTime(CMClockGetHostTimeClock())
        recorder.resume()
        let resumed = CMClockGetTime(CMClockGetHostTimeClock())
        #expect(recorder.state == .recording)
        #expect(!recorder.resumePending)
        let timeline = recorder.pauseTimeline
        #expect(timeline.adjustedVideoTime(for: resumed, displayedAt: paused, receivedAt: resumed) == nil)
        #expect(timeline.adjustedVideoTime(for: resumed, displayedAt: resumed, receivedAt: resumed) != nil)
        recorder.pause()
    }

    @MainActor
    @Test func missingRefreshResumesOnceAndInvalidationCancelsIt() async throws {
        var resumes = 0
        let start = ContinuousClock.now
        let pending = ResumeDisplayLink(screen: nil, windowNumber: nil) { resumes += 1 }
        let cancelled = ResumeDisplayLink(screen: nil, windowNumber: nil) { resumes += 10 }
        defer { pending.invalidate(); cancelled.invalidate() }
        cancelled.invalidate()
        try await Task.sleep(for: .milliseconds(250))
        #expect(resumes == 0)
        while resumes == 0 && ContinuousClock.now < start + .seconds(1) {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(ContinuousClock.now >= start + .milliseconds(500))
        #expect(resumes == 1)
    }

    @Test func suspectDisplayTimeNeverOverridesPTSOrReceipt() {
        let timeline = timeline([(10_000, 12_000)])
        func video(_ display: CMTime?, pts: Int64 = 12_010, receipt: Int64 = 12_020) -> CMTime? {
            timeline.adjustedVideoTime(for: ms(pts), displayedAt: display, receivedAt: ms(receipt))
        }
        for display in [nil, CMTime.invalid, .zero, ms(100), ms(100_000), ms(10_009)] {
            #expect(video(display) == ms(10_010))
            #expect(video(display, pts: 11_999) == nil)
            #expect(video(display, receipt: 11_999) == nil)
        }
        // The compositor can still be displaying the prompt despite a newer PTS.
        #expect(video(ms(11_977)) == nil)
        #expect(video(ms(10_010)) == nil)
        #expect(video(ms(12_000)) == ms(10_010))
    }
}
