// Packages/EditorKit/Tests/EditorKitTests/AudioDuckingPlannerTests.swift

import AVFoundation
import Foundation
import Testing
@testable import EditorKit

@Suite("AudioDuckingPlanner")
struct AudioDuckingPlannerTests {

    @Test("Disabled ducking, muted system, or muted microphone produces no ramps")
    func disabledOrMutedProducesNoRamps() {
        let loudBuckets = [Float](repeating: 0.5, count: 100)

        var disabled = AudioMixSettings.default
        disabled.duckingEnabled = false
        let planDisabled = AudioDuckingPlanner.planDucking(
            microphoneBuckets: loudBuckets,
            duration: 5.0,
            settings: disabled
        )
        #expect(planDisabled.volumeRamps.isEmpty)
        #expect(abs(planDisabled.baseVolume - 1.0) < 1e-6)

        var mutedMic = AudioMixSettings.default
        mutedMic.duckingEnabled = true
        mutedMic.microphoneMuted = true
        let planMutedMic = AudioDuckingPlanner.planDucking(
            microphoneBuckets: loudBuckets,
            duration: 5.0,
            settings: mutedMic
        )
        #expect(planMutedMic.volumeRamps.isEmpty)

        var mutedSys = AudioMixSettings.default
        mutedSys.duckingEnabled = true
        mutedSys.systemMuted = true
        let planMutedSys = AudioDuckingPlanner.planDucking(
            microphoneBuckets: loudBuckets,
            duration: 5.0,
            settings: mutedSys
        )
        #expect(planMutedSys.volumeRamps.isEmpty)
        #expect(planMutedSys.baseVolume == 0.0)
    }

    @Test("Single speech window produces 120ms attack, ducked hold, and 300ms release ramps")
    func singleSpeechWindowRamps() throws {
        // 6.0 seconds, 300 buckets -> 20ms per bucket.
        // Silence everywhere except [2.0s, 4.0s] (buckets 100..<200) at amplitude 0.25 (~ -12 dBFS).
        var buckets = [Float](repeating: 0.001, count: 300)
        for i in 100..<200 {
            buckets[i] = 0.25
        }

        var settings = AudioMixSettings.default
        settings.duckingEnabled = true
        settings.systemVolume = 1.0
        settings.duckingAttenuationDB = -12.0
        settings.duckingAttackDuration = 0.12
        settings.duckingReleaseDuration = 0.30

        let plan = AudioDuckingPlanner.planDucking(
            microphoneBuckets: buckets,
            duration: 6.0,
            settings: settings
        )

        #expect(plan.speechWindows.count == 1)
        #expect(abs(plan.speechWindows[0].startTime - 2.0) < 1e-6)
        #expect(abs(plan.speechWindows[0].endTime - 4.0) < 1e-6)

        let expectedDucked = AudioDuckingPlanner.linearGain(fromDecibels: -12.0) // ~0.2512
        #expect(abs(plan.duckedVolume - expectedDucked) < 1e-5)

        // Attack [1.88, 2.00], hold [2.00, 4.00], release [4.00, 4.30]
        #expect(plan.volumeRamps.count == 3)
        let attack = plan.volumeRamps[0]
        let hold = plan.volumeRamps[1]
        let release = plan.volumeRamps[2]

        #expect(abs(attack.startTime - 1.88) < 1e-6)
        #expect(abs(attack.endTime - 2.00) < 1e-6)
        #expect(abs(attack.startVolume - 1.0) < 1e-6)
        #expect(abs(attack.endVolume - expectedDucked) < 1e-5)

        #expect(abs(hold.startTime - 2.00) < 1e-6)
        #expect(abs(hold.endTime - 4.00) < 1e-6)
        #expect(abs(hold.startVolume - expectedDucked) < 1e-5)
        #expect(abs(hold.endVolume - expectedDucked) < 1e-5)

        #expect(abs(release.startTime - 4.00) < 1e-6)
        #expect(abs(release.endTime - 4.30) < 1e-6)
        #expect(abs(release.startVolume - expectedDucked) < 1e-5)
        #expect(abs(release.endVolume - 1.0) < 1e-6)

        // Evaluate continuous volume curve
        #expect(abs(plan.volume(at: 1.0) - 1.0) < 1e-5)
        let midAttack = plan.volume(at: 1.94)
        #expect(abs(midAttack - (1.0 + expectedDucked) * 0.5) < 1e-4)
        #expect(abs(plan.volume(at: 3.0) - expectedDucked) < 1e-5)
        let midRelease = plan.volume(at: 4.15)
        #expect(abs(midRelease - (1.0 + expectedDucked) * 0.5) < 1e-4)
        #expect(abs(plan.volume(at: 5.0) - 1.0) < 1e-5)

        // Applying to AVMutableAudioMixInputParameters succeeds cleanly
        let params = AVMutableAudioMixInputParameters(track: nil)
        plan.apply(to: params)
    }

    @Test("Closely spaced speech windows merge to prevent overlapping ramps")
    func closeWindowsMergeWithoutRampOverlap() {
        // 10.0 seconds, 500 buckets -> 20ms per bucket.
        // Burst 1: [1.0, 2.0], Burst 2: [2.2, 3.2] (gap 0.2s < attack+release 0.42s -> must merge!)
        // Burst 3: [6.0, 7.0] (well separated -> distinct ramp group)
        var buckets = [Float](repeating: 0.0, count: 500)
        for i in 50..<100 { buckets[i] = 0.3 }
        for i in 110..<160 { buckets[i] = 0.3 }
        for i in 300..<350 { buckets[i] = 0.3 }

        var settings = AudioMixSettings.default
        settings.duckingEnabled = true

        let plan = AudioDuckingPlanner.planDucking(
            microphoneBuckets: buckets,
            duration: 10.0,
            settings: settings
        )

        #expect(plan.speechWindows.count == 2)
        #expect(abs(plan.speechWindows[0].startTime - 1.0) < 1e-6)
        #expect(abs(plan.speechWindows[0].endTime - 3.2) < 1e-6)
        #expect(abs(plan.speechWindows[1].startTime - 6.0) < 1e-6)
        #expect(abs(plan.speechWindows[1].endTime - 7.0) < 1e-6)

        // Verify ramps are strictly ordered and non-overlapping
        for i in 1..<plan.volumeRamps.count {
            #expect(plan.volumeRamps[i].startTime >= plan.volumeRamps[i - 1].endTime - 1e-9)
        }
        // System stays ducked across the 0.2s gap between burst 1 and burst 2
        #expect(abs(plan.volume(at: 2.1) - plan.duckedVolume) < 1e-5)
        // System returns to base volume between burst 2 and burst 3
        #expect(abs(plan.volume(at: 4.5) - plan.baseVolume) < 1e-5)
    }

    @Test("Transient clicks shorter than minimumSpeechDuration are ignored and boundary ramps clamp")
    func transientFilteredAndBoundaryClamped() {
        // 5.0 seconds, 500 buckets -> 10ms per bucket.
        // 20ms click at [1.0, 1.02] (< 80ms minimum) -> ignored.
        // Speech right at start [0.0, 0.5] and right at end [4.6, 5.0] -> clamped within [0, 5.0].
        var buckets = [Float](repeating: 0.0, count: 500)
        for i in 0..<50 { buckets[i] = 0.4 }
        for i in 100..<102 { buckets[i] = 0.8 } // transient 20ms click
        for i in 460..<500 { buckets[i] = 0.4 }

        var settings = AudioMixSettings.default
        settings.duckingEnabled = true

        let plan = AudioDuckingPlanner.planDucking(
            microphoneBuckets: buckets,
            duration: 5.0,
            settings: settings
        )

        #expect(plan.speechWindows.count == 2)
        for ramp in plan.volumeRamps {
            #expect(ramp.startTime >= 0.0)
            #expect(ramp.endTime <= 5.0 + 1e-9)
            #expect(ramp.endTime > ramp.startTime)
        }
        // Transient click at t=1.01 did not trigger ducking
        #expect(abs(plan.volume(at: 1.01) - plan.baseVolume) < 1e-5)
    }

    @Test("AudioWaveformTrack overload uses RMS buckets when present")
    func waveformTrackOverload() {
        var rms = [Float](repeating: 0.0005, count: 200)
        for i in 80..<120 { rms[i] = 0.2 }

        let track = AudioWaveformTrack(
            trackID: 2,
            trackIndex: 1,
            duration: 4.0,
            peaks: [Float](repeating: 1.0, count: 200),
            rawPeaks: rms,
            rms: rms
        )
        var settings = AudioMixSettings.default
        settings.duckingEnabled = true

        let plan = AudioDuckingPlanner.planDucking(microphoneTrack: track, settings: settings)
        #expect(plan.speechWindows.count == 1)
        #expect(abs(plan.speechWindows[0].startTime - 1.6) < 1e-6)
        #expect(abs(plan.speechWindows[0].endTime - 2.4) < 1e-6)
    }
}
