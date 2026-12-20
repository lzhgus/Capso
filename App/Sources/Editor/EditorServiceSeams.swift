@preconcurrency import AVFoundation
import CoreGraphics
import CoreImage
import EditorKit
import ExportKit
import Foundation
import MotionKit
import SharedKit
import SpeechKit
import TranslationKit

// MARK: - Timeline Media Data (W4 TimelineMediaAnalyzer)

struct TimelineThumbnailItem: Identifiable, Sendable {
    let id: UUID
    let time: TimeInterval
    let image: CGImage

    init(id: UUID = UUID(), time: TimeInterval, image: CGImage) {
        self.id = id
        self.time = time
        self.image = image
    }
}

struct TimelineMediaData: Sendable {
    let thumbnails: [TimelineThumbnailItem]
    let waveformPeaks: [Float]
    let audioTrackCount: Int

    static let empty = TimelineMediaData(thumbnails: [], waveformPeaks: [], audioTrackCount: 0)
}

typealias TimelineMediaLoaderHandler = @Sendable (URL, TimeInterval) async -> TimelineMediaData

// MARK: - Speech Transcription & Acoustic Smart Cut Adapters (W6 SpeechKit)

enum SpeechTranscriptionSource: String, CaseIterable, Identifiable, Sendable {
    case auto
    case microphone
    case system
    case mixed

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .auto: "Auto (Prefer Mic)"
        case .microphone: "Microphone"
        case .system: "System Audio"
        case .mixed: "Mixed Audio"
        }
    }

    var speechTrackSelection: AudioTrackSelection {
        switch self {
        case .auto, .microphone: .microphone
        case .system: .system
        case .mixed: .mixed
        }
    }
}

extension AcousticCutKind {
    var displayName: String {
        switch self {
        case .silencePause: "Silence Pause"
        case .fillerWord: "Filler Word"
        case .repeatedTake: "Repeated Take"
        }
    }

    var systemImage: String {
        switch self {
        case .silencePause: "waveform.path.ecg"
        case .fillerWord: "text.bubble"
        case .repeatedTake: "arrow.uturn.backward"
        }
    }
}

struct AcousticAnalysisOptions: Equatable, Sendable {
    var minPauseDuration: TimeInterval = 0.45
    var breathingBuffer: TimeInterval = 0.08
    var includeSilencePauses: Bool = true
    var includeFillerWords: Bool = true
    var includeRepeatedTakes: Bool = true

    func makeConfig(trackSelection: AudioTrackSelection = .microphone) -> AcousticAnalysisConfig {
        AcousticAnalysisConfig(
            minSilenceDuration: minPauseDuration,
            speechPadding: breathingBuffer,
            trackSelection: trackSelection
        )
    }
}

enum EditorServiceError: LocalizedError, Sendable {
    case serviceUnavailable(String)
    case invalidInput(String)
    case recordingExportChanged
    case speechPermissionDenied

    var errorDescription: String? {
        switch self {
        case .serviceUnavailable(let detail):
            return detail
        case .invalidInput(let detail):
            return detail
        case .recordingExportChanged:
            return String(localized: "The exported file changed or is no longer available. Save the recording again with a different name.")
        case .speechPermissionDenied:
            return String(
                localized: "Speech Recognition permission is required for on-device transcription. Enable it in System Settings → Privacy & Security → Speech Recognition."
            )
        }
    }
}

typealias SpeechPermissionRequesterHandler = @Sendable () async -> Bool
typealias SpeechTranscriberHandler = @Sendable (URL, Locale, SpeechTranscriptionSource) async throws -> SpeechTranscriptionResult
typealias AcousticAnalyzerHandler = @Sendable (URL, [TranscriptWord], AcousticAnalysisOptions) async throws -> [AcousticCutCandidate]
typealias BilingualTranslatorHandler = @Sendable ([SubtitleCue], String, String?) async throws -> [SubtitleCue]
typealias LiveAudioMixBuilderHandler = @Sendable (AVAsset, AudioMixSettings) async -> AVAudioMix?

// MARK: - MotionKit Built-In Template Presentation Metadata

extension BuiltInMotionTemplate {
    var iconName: String {
        switch id {
        case BuiltInMotionTemplates.titleCardID:
            return "text.justify.left"
        case BuiltInMotionTemplates.lowerThirdID:
            return "rectangle.bottomthird.inset.filled"
        case BuiltInMotionTemplates.calloutBadgeID:
            return "sparkles.rectangle.stack"
        case BuiltInMotionTemplates.stepIndicatorID:
            return "list.number"
        case BuiltInMotionTemplates.commandBannerID:
            return "command.square"
        case BuiltInMotionTemplates.endCardID:
            return "flag.checkered"
        default:
            return "sparkles"
        }
    }

    var accentHex: String {
        switch id {
        case BuiltInMotionTemplates.titleCardID:
            return "#38BDF8"
        case BuiltInMotionTemplates.lowerThirdID:
            return "#F59E0B"
        case BuiltInMotionTemplates.calloutBadgeID:
            return "#10B981"
        case BuiltInMotionTemplates.stepIndicatorID:
            return "#8B5CF6"
        case BuiltInMotionTemplates.commandBannerID:
            return "#EC4899"
        case BuiltInMotionTemplates.endCardID:
            return "#06B6D4"
        default:
            return "#38BDF8"
        }
    }
}

// MARK: - Live Service Implementations (W3 + W4 + W6 + W7 + TranslationKit)

enum DefaultEditorServices {
    private static let mediaAnalyzer = TimelineMediaAnalyzer()

    /// Extracts filmstrip thumbnails and normalized audio waveform peaks via W4 `TimelineMediaAnalyzer`.
    static func loadTimelineMedia(url: URL, duration: TimeInterval) async -> TimelineMediaData {
        let options = TimelineMediaAnalysisOptions(
            thumbnailCount: TimelineMediaAnalyzer.recommendedThumbnailCount(forDuration: duration),
            thumbnailMaxSize: CGSize(width: 240, height: 135),
            waveformBucketCount: TimelineMediaAnalyzer.recommendedWaveformBucketCount(forDuration: duration)
        )
        guard let analysis = try? await mediaAnalyzer.analyze(url: url, options: options) else {
            return .empty
        }

        let thumbnails = analysis.thumbnails.map {
            TimelineThumbnailItem(time: $0.time, image: $0.image)
        }
        let mergedPeaks = TimelineMediaAnalyzer.combineWaveformPeaks(from: analysis.waveforms)
        return TimelineMediaData(
            thumbnails: thumbnails,
            waveformPeaks: mergedPeaks,
            audioTrackCount: analysis.waveforms.count
        )
    }

    /// Requests macOS Speech Recognition permission via `SharedKit.PermissionManager`.
    @MainActor
    static func requestSpeechRecognitionPermission() async -> Bool {
        let permissionManager = PermissionManager()
        return await permissionManager.requestSpeechRecognitionPermission()
    }

    /// Builds a live `AVAudioMix` applying per-track gain, mute, W4 `AudioDuckingPlanner`
    /// ramps, and optional loudness normalization via W3 `AudioMixHelper`, using
    /// metadata-resolved track roles so single-track microphone / camera-only recordings
    /// match export behavior.
    static func buildLiveAudioMix(asset: AVAsset, settings: AudioMixSettings) async -> AVAudioMix? {
        guard let tracks = try? await asset.loadTracks(withMediaType: .audio), !tracks.isEmpty else {
            return nil
        }

        let duration = (try? await asset.load(.duration).seconds) ?? 0
        let totalDuration = duration > 0 ? duration : nil
        let trackRoles = await AudioMixHelper.resolveTrackRoles(for: tracks)
        let duckingRamps = await AudioMixHelper.resolveDuckingRamps(
            asset: asset,
            audioTracks: tracks,
            trackRoles: trackRoles,
            settings: settings
        )

        let loudnessGainDB: Double?
        if settings.normalizeLoudness {
            guard !Task.isCancelled else { return nil }
            let prelim = AudioMixHelper.buildAudioMix(
                for: tracks,
                trackRoles: trackRoles,
                settings: settings,
                duckingRamps: duckingRamps,
                loudnessGainDB: nil,
                totalDuration: totalDuration,
                applyPostMixGainTap: false
            )
            loudnessGainDB = await AudioMixHelper.measureLoudnessGainDB(
                asset: asset,
                audioTracks: tracks,
                audioMix: prelim.audioMix,
                targetDBFS: settings.targetLoudnessDBFS,
                preGain: prelim.postMixGain
            )
            guard !Task.isCancelled else { return nil }
        } else {
            loudnessGainDB = nil
        }

        return AudioMixHelper.buildLivePreviewAudioMix(
            for: tracks,
            trackRoles: trackRoles,
            settings: settings,
            duckingRamps: duckingRamps,
            loudnessGainDB: loudnessGainDB,
            totalDuration: totalDuration
        )
    }

    /// Transcribes recording audio on-device via W6 `SpeechKit.LocalSpeechTranscriber`.
    static func transcribeSpeech(
        url: URL,
        locale: Locale,
        source: SpeechTranscriptionSource
    ) async throws -> SpeechTranscriptionResult {
        let transcriber = LocalSpeechTranscriber()
        let options = SpeechTranscriptionOptions(
            localeIdentifier: locale.identifier,
            trackSelection: source.speechTrackSelection,
            requireOnDevice: true,
            addsPunctuation: true
        )
        return try await transcriber.transcribe(mediaURL: url, options: options)
    }

    /// Analyzes recording audio + optional transcript words via W6 `SpeechKit.AcousticEditAnalyzer`.
    static func analyzeAcousticCuts(
        url: URL,
        words: [TranscriptWord],
        options: AcousticAnalysisOptions
    ) async throws -> [AcousticCutCandidate] {
        let analyzer = AcousticEditAnalyzer()
        let result = try await analyzer.analyze(
            mediaURL: url,
            words: words,
            config: options.makeConfig()
        )
        return result.candidates.filter { candidate in
            switch candidate.kind {
            case .silencePause: return options.includeSilencePauses
            case .fillerWord: return options.includeFillerWords
            case .repeatedTake: return options.includeRepeatedTakes
            }
        }
    }

    /// Batch-translates subtitles offline via W6 `SpeechKit.SubtitleTranslator` backed by
    /// Capso's native macOS `AppleTranslationSession` (`TranslationKit.TranslationSessioning`).
    static func translateSubtitles(
        cues: [SubtitleCue],
        targetLanguage: String,
        sourceLanguage: String?,
        bridge: AppleTranslationSessionBridge
    ) async throws -> [SubtitleCue] {
        let session = AppleTranslationSession(bridge: bridge)
        let translator = SubtitleTranslator(session: session)
        let result = try await translator.translate(
            cues: cues,
            from: sourceLanguage,
            to: targetLanguage
        )
        return result.cues
    }
}

// MARK: - Service Container

/// Live dependency container wiring Editor UI to real `EditorKit`, `ExportKit`, `SpeechKit`,
/// `MotionKit`, and native `TranslationKit` implementations (while remaining injectable for tests).
struct EditorServiceContainer: Sendable {
    var mediaLoader: TimelineMediaLoaderHandler
    var speechPermissionRequester: SpeechPermissionRequesterHandler
    var speechTranscriber: SpeechTranscriberHandler
    var acousticAnalyzer: AcousticAnalyzerHandler
    var bilingualTranslator: BilingualTranslatorHandler
    var liveAudioMixBuilder: LiveAudioMixBuilderHandler
    var htmlFrameRasterizer: (any HTMLFrameRasterizing)?

    init(
        mediaLoader: @escaping TimelineMediaLoaderHandler = { url, duration in
            await DefaultEditorServices.loadTimelineMedia(url: url, duration: duration)
        },
        speechPermissionRequester: @escaping SpeechPermissionRequesterHandler = {
            await DefaultEditorServices.requestSpeechRecognitionPermission()
        },
        speechTranscriber: @escaping SpeechTranscriberHandler = { url, locale, source in
            try await DefaultEditorServices.transcribeSpeech(url: url, locale: locale, source: source)
        },
        acousticAnalyzer: @escaping AcousticAnalyzerHandler = { url, words, options in
            try await DefaultEditorServices.analyzeAcousticCuts(url: url, words: words, options: options)
        },
        bilingualTranslator: @escaping BilingualTranslatorHandler = { cues, target, source in
            let bridge = await MainActor.run { AppleTranslationSessionBridge() }
            return try await DefaultEditorServices.translateSubtitles(
                cues: cues,
                targetLanguage: target,
                sourceLanguage: source,
                bridge: bridge
            )
        },
        liveAudioMixBuilder: @escaping LiveAudioMixBuilderHandler = { asset, settings in
            await DefaultEditorServices.buildLiveAudioMix(asset: asset, settings: settings)
        },
        htmlFrameRasterizer: (any HTMLFrameRasterizing)? = HTMLMotionRasterizer()
    ) {
        self.mediaLoader = mediaLoader
        self.speechPermissionRequester = speechPermissionRequester
        self.speechTranscriber = speechTranscriber
        self.acousticAnalyzer = acousticAnalyzer
        self.bilingualTranslator = bilingualTranslator
        self.liveAudioMixBuilder = liveAudioMixBuilder
        self.htmlFrameRasterizer = htmlFrameRasterizer
    }

    @MainActor
    static func live(translationBridge: AppleTranslationSessionBridge) -> EditorServiceContainer {
        EditorServiceContainer(
            bilingualTranslator: { cues, target, source in
                try await DefaultEditorServices.translateSubtitles(
                    cues: cues,
                    targetLanguage: target,
                    sourceLanguage: source,
                    bridge: translationBridge
                )
            },
            htmlFrameRasterizer: HTMLMotionRasterizer()
        )
    }
}
