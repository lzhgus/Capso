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
    case speechPermissionDenied

    var errorDescription: String? {
        switch self {
        case .serviceUnavailable(let detail):
            return detail
        case .invalidInput(let detail):
            return detail
        case .speechPermissionDenied:
            return "Speech Recognition permission is required for on-device transcription."
        }
    }
}

typealias SpeechTranscriberHandler = @Sendable (URL, Locale, SpeechTranscriptionSource) async throws -> SpeechTranscriptionResult
typealias AcousticAnalyzerHandler = @Sendable (URL, [TranscriptWord], AcousticAnalysisOptions) async throws -> [AcousticCutCandidate]
typealias BilingualTranslatorHandler = @Sendable ([SubtitleCue], String, String?) async throws -> [SubtitleCue]
typealias LiveAudioMixBuilderHandler = @Sendable (AVAsset, AudioMixSettings) async -> AVAudioMix?

// MARK: - SRT Codec Seam (Backed by W6 SpeechKit.SRTCodec)

struct SRTCodecSeam: Sendable {
    let parse: @Sendable (String) -> [SubtitleCue]
    let serialize: @Sendable ([SubtitleCue], Bool) -> String

    static let `default` = SRTCodecSeam(
        parse: { content in
            SRTCodec.parse(content, options: SRTImportOptions(parseBilingualLines: true))
        },
        serialize: { cues, includeBilingual in
            SRTCodec.serialize(
                cues,
                options: SRTExportOptions(mode: includeBilingual ? .bilingualStacked : .primaryOnly)
            )
        }
    )
}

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
        let mergedPeaks = combineWaveformPeaks(from: analysis.waveforms)
        return TimelineMediaData(
            thumbnails: thumbnails,
            waveformPeaks: mergedPeaks,
            audioTrackCount: analysis.waveforms.count
        )
    }

    private static func combineWaveformPeaks(from tracks: [AudioWaveformTrack]) -> [Float] {
        guard !tracks.isEmpty else { return [] }
        if tracks.count == 1 {
            return tracks[0].peaks
        }
        let count = tracks.map(\.peaks.count).max() ?? 0
        guard count > 0 else { return [] }
        var combined = [Float](repeating: 0, count: count)
        for track in tracks {
            for idx in 0..<min(count, track.peaks.count) {
                combined[idx] = max(combined[idx], track.peaks[idx])
            }
        }
        return combined
    }

    /// Builds a live `AVAudioMix` applying per-track gain, mute, and W4 `AudioDuckingPlanner`
    /// ramps via W3 `AudioMixHelper`.
    static func buildLiveAudioMix(asset: AVAsset, settings: AudioMixSettings) async -> AVAudioMix? {
        guard let tracks = try? await asset.loadTracks(withMediaType: .audio), !tracks.isEmpty else {
            return nil
        }

        let duration = (try? await asset.load(.duration).seconds) ?? 0
        let duckingRamps = await AudioMixHelper.resolveDuckingRamps(
            asset: asset,
            audioTracks: tracks,
            settings: settings
        )

        let built = AudioMixHelper.buildAudioMix(
            for: tracks,
            settings: settings,
            duckingRamps: duckingRamps,
            totalDuration: duration > 0 ? duration : nil
        )
        return built.audioMix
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
    var speechTranscriber: SpeechTranscriberHandler
    var acousticAnalyzer: AcousticAnalyzerHandler
    var bilingualTranslator: BilingualTranslatorHandler
    var srtCodec: SRTCodecSeam
    var liveAudioMixBuilder: LiveAudioMixBuilderHandler
    var htmlFrameRasterizer: (any HTMLFrameRasterizing)?

    init(
        mediaLoader: @escaping TimelineMediaLoaderHandler = { url, duration in
            await DefaultEditorServices.loadTimelineMedia(url: url, duration: duration)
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
        srtCodec: SRTCodecSeam = .default,
        liveAudioMixBuilder: @escaping LiveAudioMixBuilderHandler = { asset, settings in
            await DefaultEditorServices.buildLiveAudioMix(asset: asset, settings: settings)
        },
        htmlFrameRasterizer: (any HTMLFrameRasterizing)? = HTMLMotionRasterizer()
    ) {
        self.mediaLoader = mediaLoader
        self.speechTranscriber = speechTranscriber
        self.acousticAnalyzer = acousticAnalyzer
        self.bilingualTranslator = bilingualTranslator
        self.srtCodec = srtCodec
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

    static let `default` = EditorServiceContainer()
}
