// Packages/EditorKit/Tests/EditorKitTests/ProjectReconciliationTests.swift

import CoreGraphics
import Foundation
import Testing
@testable import EditorKit

@Suite("ProjectReconciliation")
struct ProjectReconciliationTests {
    private func makeProject(
        backgroundAspectRatio: VideoAspectRatio = .auto,
        aspectRatio: CanvasAspectRatio = .auto,
        cursorScale: Double = 1.0,
        cursorStyleScale: Double = 1.0,
        audioMix: AudioMixSettings = .default,
        audioTracks: [AudioTrackMix] = [],
        normalizeAudio: Bool = false,
        subtitleCues: [SubtitleCue] = [],
        subtitleStyle: SubtitleStyle = .default,
        captions: [CaptionCue] = [],
        captionStyle: CaptionStyle = .default
    ) -> RecordingProject {
        RecordingProject(
            sourceVideoURL: URL(fileURLWithPath: "/tmp/test.mov"),
            cursorScale: cursorScale,
            videoDuration: 12.0,
            videoSize: CGSize(width: 1920, height: 1080),
            recordingAreaSize: CGSize(width: 1920, height: 1080),
            backgroundStyle: BackgroundStyle(enabled: true, aspectRatio: backgroundAspectRatio),
            aspectRatio: aspectRatio,
            cursorStyle: CursorStyleConfig(scale: cursorStyleScale),
            audioMix: audioMix,
            subtitleCues: subtitleCues,
            subtitleStyle: subtitleStyle,
            audioTracks: audioTracks,
            normalizeAudio: normalizeAudio,
            captions: captions,
            captionStyle: captionStyle,
            createdAt: Date(timeIntervalSince1970: 1_700_000_000)
        )
    }

    // MARK: - Legacy Captions -> Subtitle Cues Migration

    @Test("Migrates legacy captions into empty subtitleCues, maps captionStyle, and clears captions")
    func migratesLegacyCaptionsWhenSubtitlesEmpty() {
        let cue1 = CaptionCue(startTime: 3.0, endTime: 5.0, text: "Second line")
        let cue2 = CaptionCue(startTime: 0.5, endTime: 2.0, text: "First line")
        let blank = CaptionCue(startTime: 5.5, endTime: 6.0, text: "   ")
        let invalidTiming = CaptionCue(startTime: 7.0, endTime: 7.0, text: "Zero duration")

        var project = makeProject(
            captions: [cue1, cue2, blank, invalidTiming],
            captionStyle: CaptionStyle(enabled: false, position: .top, size: .large, appearance: .outline)
        )

        let didMigrate = project.migrateLegacyCaptionsToSubtitles()
        #expect(didMigrate)
        #expect(project.captions.isEmpty)
        #expect(project.captionStyle == .default)
        #expect(project.subtitleCues.count == 2)
        #expect(project.subtitleCues[0].id == cue2.id)
        #expect(project.subtitleCues[0].primaryText == "First line")
        #expect(project.subtitleCues[0].startTime == 0.5)
        #expect(project.subtitleCues[0].endTime == 2.0)
        #expect(project.subtitleCues[1].id == cue1.id)
        #expect(project.subtitleCues[1].primaryText == "Second line")

        #expect(project.subtitleStyle.enabled == false)
        #expect(project.subtitleStyle.position == .top)
        #expect(project.subtitleStyle.fontSize == 48.0)
        #expect(project.subtitleStyle.backgroundEnabled == false)
        #expect(project.subtitleStyle.strokeWidth >= 3.0)

        // Idempotent second call
        let didMigrateAgain = project.migrateLegacyCaptionsToSubtitles()
        #expect(didMigrateAgain == false)
    }

    @Test("Maps default CaptionStyle to default SubtitleStyle and light appearance cleanly")
    func mapsCaptionStyleAppearances() {
        #expect(RecordingProject.subtitleStyle(migratingFrom: .default) == .default)

        let lightStyle = RecordingProject.subtitleStyle(
            migratingFrom: CaptionStyle(enabled: true, position: .bottom, size: .small, appearance: .light)
        )
        #expect(lightStyle.enabled)
        #expect(lightStyle.position == .bottom)
        #expect(lightStyle.fontSize == 28.0)
        #expect(lightStyle.backgroundEnabled)
        #expect(lightStyle.backgroundColor.red > 0.9)
        #expect(lightStyle.textColor.red < 0.2)
        #expect(lightStyle.strokeWidth == 0.0)
    }

    @Test("Merges legacy captions into non-empty subtitleCues without duplicates and preserves existing subtitleStyle")
    func mergesLegacyCaptionsWithoutDuplicates() {
        let sharedID = UUID()
        let existing = [
            SubtitleCue(id: sharedID, startTime: 1.0, endTime: 2.5, primaryText: "Already here"),
            SubtitleCue(startTime: 4.0, endTime: 6.0, primaryText: "Same timing and text"),
        ]
        var customStyle = SubtitleStyle.default
        customStyle.fontSize = 42.0
        customStyle.position = .center

        let legacy = [
            CaptionCue(id: sharedID, startTime: 1.0, endTime: 2.5, text: "Duplicate by ID"),
            CaptionCue(startTime: 4.01, endTime: 5.99, text: " Same timing and text "),
            CaptionCue(startTime: 2.6, endTime: 3.8, text: "Unique legacy cue"),
        ]

        var project = makeProject(
            subtitleCues: existing,
            subtitleStyle: customStyle,
            captions: legacy,
            captionStyle: CaptionStyle(enabled: false, position: .top, size: .small, appearance: .outline)
        )

        let didMigrate = project.migrateLegacyCaptionsToSubtitles()
        #expect(didMigrate)
        #expect(project.captions.isEmpty)
        #expect(project.subtitleCues.map(\.primaryText) == [
            "Already here",
            "Unique legacy cue",
            "Same timing and text",
        ])
        #expect(project.subtitleStyle == customStyle)
    }

    @Test("Migration returns false when captions is already empty")
    func migrationNoOpWhenEmpty() {
        var project = makeProject()
        let didMigrate = project.migrateLegacyCaptionsToSubtitles()
        #expect(didMigrate == false)
        #expect(project.subtitleCues.isEmpty)
    }

    // MARK: - Unified Aspect Ratio Reconciliation

    @Test("Reconciles all legacy VideoAspectRatio values and clears legacy ratio on update")
    func unifiedAspectRatioReconciliation() {
        #expect(VideoAspectRatio.auto.asCanvasAspectRatio == .auto)
        #expect(VideoAspectRatio.widescreen16x9.asCanvasAspectRatio == .ratio16x9)
        #expect(VideoAspectRatio.vertical9x16.asCanvasAspectRatio == .ratio9x16)
        #expect(VideoAspectRatio.square1x1.asCanvasAspectRatio == .ratio1x1)
        #expect(VideoAspectRatio.portrait4x5.asCanvasAspectRatio == .custom(width: 4, height: 5))
        #expect(VideoAspectRatio.classic4x3.asCanvasAspectRatio == .ratio4x3)

        var project = makeProject(backgroundAspectRatio: .portrait4x5, aspectRatio: .auto)
        #expect(project.unifiedAspectRatio == .custom(width: 4, height: 5))

        let changedTo16x9 = project.setUnifiedAspectRatio(.ratio16x9)
        #expect(changedTo16x9)
        #expect(project.aspectRatio == .ratio16x9)
        #expect(project.backgroundStyle.aspectRatio == .auto)
        #expect(project.unifiedAspectRatio == .ratio16x9)
        let repeated16x9 = project.setUnifiedAspectRatio(.ratio16x9)
        #expect(repeated16x9 == false)

        // Explicit aspectRatio takes precedence over legacy backgroundStyle.aspectRatio
        project.backgroundStyle.aspectRatio = .square1x1
        #expect(project.unifiedAspectRatio == .ratio16x9)
        // Setting same ratio still clears stale legacy backgroundStyle.aspectRatio
        let clearedLegacy = project.setUnifiedAspectRatio(.ratio16x9)
        #expect(clearedLegacy)
        #expect(project.backgroundStyle.aspectRatio == .auto)

        let changedToAuto = project.setUnifiedAspectRatio(.auto)
        #expect(changedToAuto)
        #expect(project.aspectRatio == .auto)
        #expect(project.backgroundStyle.aspectRatio == .auto)
    }

    // MARK: - Unified Cursor Scale Reconciliation

    @Test("Reconciles cursorScale and legacy cursorStyle.scale with clamping")
    func unifiedCursorScaleReconciliation() {
        var project = makeProject(cursorScale: 1.2, cursorStyleScale: 1.5)
        #expect(abs(project.unifiedCursorScale - 1.8) < 1e-6)

        // Clamps product above upper bound
        project.cursorScale = 2.0
        project.cursorStyle.scale = 2.0
        #expect(project.unifiedCursorScale == RecordingProject.cursorScaleRange.upperBound)

        let changed = project.setUnifiedCursorScale(1.75)
        #expect(changed)
        #expect(abs(project.cursorScale - 1.75) < 1e-6)
        #expect(project.cursorStyle.scale == 1.0)
        let repeated = project.setUnifiedCursorScale(1.75)
        #expect(repeated == false)

        // Clamps below lower bound
        let clampedLow = project.setUnifiedCursorScale(0.1)
        #expect(clampedLow)
        #expect(project.cursorScale == RecordingProject.cursorScaleRange.lowerBound)
    }

    // MARK: - Unified Audio Channel Volume / Mute & Loudness Reconciliation

    @Test("Reconciles role audio volume, mute, and loudness with legacy overrides")
    func unifiedAudioReconciliation() {
        var project = makeProject(
            audioMix: AudioMixSettings(systemVolume: 1.2, systemMuted: false, microphoneVolume: 0.8, microphoneMuted: false),
            audioTracks: [
                AudioTrackMix(id: 0, label: "System Audio", volume: 0.5, isMuted: false),
                AudioTrackMix(id: 1, label: "Microphone", volume: 1.0, isMuted: true),
            ],
            normalizeAudio: true
        )

        #expect(abs(project.effectiveAudioChannelVolume(role: .system, trackID: 0) - 0.6) < 1e-6)
        #expect(project.effectiveAudioChannelMuted(role: .microphone, trackID: 1) == true)
        #expect(project.unifiedNormalizeLoudness == true)

        // Setting volume migrates legacy track volume back to 1.0 and clamps to 0...2.0
        let volumeChanged = project.setUnifiedAudioChannelVolume(role: .system, trackID: 0, volume: 2.5)
        #expect(volumeChanged)
        #expect(project.audioMix.systemVolume == 2.0)
        #expect(project.audioTracks[0].volume == 1.0)
        let volumeRepeated = project.setUnifiedAudioChannelVolume(role: .system, trackID: 0, volume: 2.0)
        #expect(volumeRepeated == false)

        // Toggling mute unmutes legacy muted track cleanly
        let unmuted = project.toggleUnifiedAudioChannelMute(role: .microphone, trackID: 1)
        #expect(unmuted)
        #expect(project.audioMix.microphoneMuted == false)
        #expect(project.audioTracks[1].isMuted == false)
        #expect(project.effectiveAudioChannelMuted(role: .microphone, trackID: 1) == false)

        // Toggling again mutes via audioMix
        let remuted = project.toggleUnifiedAudioChannelMute(role: .microphone, trackID: 1)
        #expect(remuted)
        #expect(project.audioMix.microphoneMuted == true)

        // Setting loudness off clears legacy normalizeAudio
        let loudnessOff = project.setUnifiedNormalizeLoudness(false)
        #expect(loudnessOff)
        #expect(project.audioMix.normalizeLoudness == false)
        #expect(project.normalizeAudio == false)
        let loudnessRepeated = project.setUnifiedNormalizeLoudness(false)
        #expect(loudnessRepeated == false)
    }

    // MARK: - Multi-Track Role Assignment

    @Test("Resolves audio channels across empty, single, reversed, unlabeled, and 3+ track layouts")
    func multiTrackRoleAssignment() {
        // Empty tracks with no audio -> empty
        #expect(RecordingProject.resolveAudioChannels(audioTracks: [], hasAudio: false).isEmpty)

        // Empty tracks with audio -> default system + microphone role slots
        let fallbackChannels = RecordingProject.resolveAudioChannels(audioTracks: [], hasAudio: true)
        #expect(fallbackChannels == [
            ResolvedAudioMixChannel(id: "role-system", kind: .role(.system, trackID: nil, label: nil)),
            ResolvedAudioMixChannel(id: "role-mic", kind: .role(.microphone, trackID: nil, label: nil)),
        ])

        // Single mic-only track is NOT misassigned to system
        let micOnly = RecordingProject.resolveAudioChannels(audioTracks: [
            AudioTrackMix(id: 0, label: "Built-in Microphone"),
        ])
        #expect(micOnly == [
            ResolvedAudioMixChannel(id: "track-0-mic", kind: .role(.microphone, trackID: 0, label: "Built-in Microphone")),
        ])

        // Reversed explicit 2-track order preserves 1-to-1 role controls
        let reversedTwoTrack = RecordingProject.resolveAudioChannels(audioTracks: [
            AudioTrackMix(id: 0, label: "Microphone"),
            AudioTrackMix(id: 1, label: "System Audio"),
        ])
        #expect(reversedTwoTrack == [
            ResolvedAudioMixChannel(id: "track-0-mic", kind: .role(.microphone, trackID: 0, label: "Microphone")),
            ResolvedAudioMixChannel(id: "track-1-system", kind: .role(.system, trackID: 1, label: "System Audio")),
        ])

        // Reversed explicit order + 3rd untagged track: pipeline maps both track 0 and track 2
        // to .microphone, so both stay isolated per-track while unique System Audio keeps .role(.system).
        let micTrack = AudioTrackMix(id: 0, label: "Microphone")
        let extraTrack = AudioTrackMix(id: 2, label: "Audio Track 3", volume: 0.7)
        let multiTrack = RecordingProject.resolveAudioChannels(audioTracks: [
            micTrack,
            AudioTrackMix(id: 1, label: "System Audio"),
            extraTrack,
        ])
        #expect(multiTrack == [
            ResolvedAudioMixChannel(id: "track-0-extra", kind: .extraTrack(micTrack)),
            ResolvedAudioMixChannel(id: "track-1-system", kind: .role(.system, trackID: 1, label: "System Audio")),
            ResolvedAudioMixChannel(id: "track-2-extra", kind: .extraTrack(extraTrack)),
        ])

        // 3 untagged tracks: track 0 is uniquely .system; tracks 1 & 2 share fallback .microphone
        // in AudioMixHelper.resolveTrackRoles, so both must remain isolated per-track controls.
        let trackB = AudioTrackMix(id: 1, label: "Track B")
        let trackC = AudioTrackMix(id: 2, label: "Track C")
        let positional = RecordingProject.resolveAudioChannels(audioTracks: [
            AudioTrackMix(id: 0, label: "Track A"),
            trackB,
            trackC,
        ])
        #expect(positional == [
            ResolvedAudioMixChannel(id: "track-0-system", kind: .role(.system, trackID: 0, label: "Track A")),
            ResolvedAudioMixChannel(id: "track-1-extra", kind: .extraTrack(trackB)),
            ResolvedAudioMixChannel(id: "track-2-extra", kind: .extraTrack(trackC)),
        ])
    }

    @Test("Isolated multi-track edits stay scoped to the selected track and materialize shared role state")
    func isolatedMultiTrackScopingAndLegacyMaterialization() {
        var project = makeProject(
            audioMix: AudioMixSettings(systemVolume: 1.0, systemMuted: false, microphoneVolume: 1.0, microphoneMuted: false),
            audioTracks: [
                AudioTrackMix(id: 0, label: "Track A", volume: 1.0, isMuted: false),
                AudioTrackMix(id: 1, label: "Track B", volume: 1.0, isMuted: false),
                AudioTrackMix(id: 2, label: "Track C", volume: 1.0, isMuted: false),
            ]
        )

        // Muting Track B writes only Track B and leaves audioMix.microphoneMuted false so Track C stays unmuted.
        let mutedTrackB = project.setIsolatedAudioTrackMuted(id: 1, isMuted: true)
        #expect(mutedTrackB)
        #expect(project.audioMix.microphoneMuted == false)
        #expect(project.effectiveIsolatedAudioTrackMuted(id: 1) == true)
        #expect(project.effectiveIsolatedAudioTrackMuted(id: 2) == false)

        // If a legacy project has shared microphoneMuted = true and boosted microphoneVolume = 2.0,
        // both shared-role tracks reflect it; unmuting Track C pushes only mute down onto Track B
        // and preserves the boosted 200% gain on both tracks.
        project.audioMix.microphoneMuted = true
        project.audioMix.microphoneVolume = 2.0
        project.audioTracks[1].isMuted = false
        project.audioTracks[2].isMuted = false
        #expect(project.effectiveIsolatedAudioTrackMuted(id: 1) == true)
        #expect(project.effectiveIsolatedAudioTrackMuted(id: 2) == true)
        #expect(abs(project.effectiveIsolatedAudioTrackVolume(id: 1) - 2.0) < 1e-6)
        #expect(abs(project.effectiveIsolatedAudioTrackVolume(id: 2) - 2.0) < 1e-6)

        let unmutedTrackC = project.setIsolatedAudioTrackMuted(id: 2, isMuted: false)
        #expect(unmutedTrackC)
        #expect(project.audioMix.microphoneMuted == false)
        #expect(abs(project.audioMix.microphoneVolume - 2.0) < 1e-6)
        #expect(project.effectiveIsolatedAudioTrackMuted(id: 1) == true)
        #expect(project.effectiveIsolatedAudioTrackMuted(id: 2) == false)
        #expect(abs(project.effectiveIsolatedAudioTrackVolume(id: 1) - 2.0) < 1e-6)
        #expect(abs(project.effectiveIsolatedAudioTrackVolume(id: 2) - 2.0) < 1e-6)

        // Adjusting Track B volume to 0.6 keeps Track C at 200% (factorized via microphoneVolume = 2.0).
        let loweredTrackB = project.setIsolatedAudioTrackVolume(id: 1, volume: 0.6)
        #expect(loweredTrackB)
        #expect(abs(project.audioMix.microphoneVolume - 2.0) < 1e-6)
        #expect(abs(project.audioTracks[1].volume - 0.3) < 1e-6)
        #expect(abs(project.audioTracks[2].volume - 1.0) < 1e-6)
        #expect(abs(project.effectiveIsolatedAudioTrackVolume(id: 1) - 0.6) < 1e-6)
        #expect(abs(project.effectiveIsolatedAudioTrackVolume(id: 2) - 2.0) < 1e-6)

        // Lowering Track C to 0.8 drops shared microphoneVolume back to 1.0 while preserving Track B at 0.6.
        let loweredTrackC = project.setIsolatedAudioTrackVolume(id: 2, volume: 0.8)
        #expect(loweredTrackC)
        #expect(abs(project.audioMix.microphoneVolume - 1.0) < 1e-6)
        #expect(abs(project.audioTracks[1].volume - 0.6) < 1e-6)
        #expect(abs(project.audioTracks[2].volume - 0.8) < 1e-6)
        #expect(abs(project.effectiveIsolatedAudioTrackVolume(id: 1) - 0.6) < 1e-6)
        #expect(abs(project.effectiveIsolatedAudioTrackVolume(id: 2) - 0.8) < 1e-6)
    }
}
