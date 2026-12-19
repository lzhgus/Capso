import Accelerate
@preconcurrency import AVFoundation
import CoreGraphics
import CoreImage
import EditorKit
import Foundation
import SharedKit

// MARK: - Timeline Media Seams (W4)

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

// MARK: - Speech Transcription & Acoustic Smart Cut Seams (W6)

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
}

struct SpeechTranscriptionResult: Sendable, Equatable {
    let cues: [SubtitleCue]
    let words: [TranscriptWord]
    let localeIdentifier: String

    init(cues: [SubtitleCue], words: [TranscriptWord] = [], localeIdentifier: String = Locale.current.identifier) {
        self.cues = cues
        self.words = words
        self.localeIdentifier = localeIdentifier
    }
}

enum AcousticCutKind: String, CaseIterable, Codable, Sendable {
    case silencePause
    case fillerWord
    case repeatedTake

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

struct AcousticCutCandidate: Identifiable, Equatable, Sendable {
    let id: UUID
    var startTime: TimeInterval
    var endTime: TimeInterval
    var kind: AcousticCutKind
    var reason: String
    var confidence: Float
    var isSelected: Bool

    init(
        id: UUID = UUID(),
        startTime: TimeInterval,
        endTime: TimeInterval,
        kind: AcousticCutKind,
        reason: String,
        confidence: Float = 0.9,
        isSelected: Bool = true
    ) {
        self.id = id
        self.startTime = startTime
        self.endTime = endTime
        self.kind = kind
        self.reason = reason
        self.confidence = confidence
        self.isSelected = isSelected
    }

    var duration: TimeInterval {
        max(0, endTime - startTime)
    }
}

struct AcousticAnalysisOptions: Equatable, Sendable {
    var minPauseDuration: TimeInterval = 0.45
    var breathingBuffer: TimeInterval = 0.08
    var includeSilencePauses: Bool = true
    var includeFillerWords: Bool = true
    var includeRepeatedTakes: Bool = true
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

// MARK: - SRT Codec Seam (W6 compatible)

struct SRTCodecSeam: Sendable {
    let parse: @Sendable (String) -> [SubtitleCue]
    let serialize: @Sendable ([SubtitleCue], Bool) -> String

    static let `default` = SRTCodecSeam(
        parse: { content in
            DefaultSRTCodec.parse(content)
        },
        serialize: { cues, includeBilingual in
            DefaultSRTCodec.serialize(cues: cues, includeBilingual: includeBilingual)
        }
    )
}

enum DefaultSRTCodec {
    static func parse(_ rawContent: String) -> [SubtitleCue] {
        let stripped = rawContent.hasPrefix("\u{FEFF}") ? String(rawContent.dropFirst()) : rawContent
        let normalized = stripped.replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let blocks = normalized.components(separatedBy: "\n\n")
        var cues: [SubtitleCue] = []

        for block in blocks {
            let lines = block
                .split(separator: "\n", omittingEmptySubsequences: false)
                .map { String($0).trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }
            guard !lines.isEmpty else { continue }

            guard let timeLineIndex = lines.firstIndex(where: { $0.contains("-->") }) else { continue }
            let timeParts = lines[timeLineIndex].components(separatedBy: "-->")
            guard timeParts.count == 2,
                  let start = parseTimestamp(timeParts[0]),
                  let end = parseTimestamp(timeParts[1]),
                  end > start else {
                continue
            }

            let textLines = Array(lines.dropFirst(timeLineIndex + 1))
            guard !textLines.isEmpty else { continue }
            let primary = textLines[0]
            let secondary = textLines.count > 1 ? textLines.dropFirst().joined(separator: "\n") : nil
            cues.append(SubtitleCue(startTime: start, endTime: end, primaryText: primary, secondaryText: secondary))
        }

        return cues.sorted { $0.startTime < $1.startTime }
    }

    static func serialize(cues: [SubtitleCue], includeBilingual: Bool) -> String {
        let sorted = cues.sorted { $0.startTime < $1.startTime }
        return sorted.enumerated().map { idx, cue in
            var lines: [String] = [
                "\(idx + 1)",
                "\(formatTimestamp(cue.startTime)) --> \(formatTimestamp(cue.endTime))",
                cue.primaryText,
            ]
            if includeBilingual, let secondary = cue.secondaryText, !secondary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                lines.append(secondary)
            }
            return lines.joined(separator: "\n")
        }.joined(separator: "\n\n") + (sorted.isEmpty ? "" : "\n")
    }

    static func parseTimestamp(_ raw: String) -> TimeInterval? {
        let cleaned = raw.trimmingCharacters(in: .whitespaces)
            .replacingOccurrences(of: ".", with: ",")
        let commaParts = cleaned.split(separator: ",")
        guard commaParts.count == 2,
              let millis = Double(commaParts[1].prefix(3)) else { return nil }
        let hms = commaParts[0].split(separator: ":")
        guard hms.count == 3,
              let hours = Double(hms[0]),
              let minutes = Double(hms[1]),
              let seconds = Double(hms[2]) else { return nil }
        return hours * 3600 + minutes * 60 + seconds + millis / 1000.0
    }

    static func formatTimestamp(_ seconds: TimeInterval) -> String {
        let clamped = max(0, seconds)
        let totalMillis = Int((clamped * 1000.0).rounded())
        let ms = totalMillis % 1000
        let totalSeconds = totalMillis / 1000
        let secs = totalSeconds % 60
        let mins = (totalSeconds / 60) % 60
        let hours = totalSeconds / 3600
        return String(format: "%02d:%02d:%02d,%03d", hours, mins, secs, ms)
    }
}

// MARK: - Scene Presets Seam (W5 compatible)

struct EditorScenePreset: Identifiable, Equatable, Sendable {
    let id: String
    let name: String
    let subtitle: String
    let previewSwatchHex: String
    let backgroundStyle: BackgroundStyle
    let deviceFrame: DeviceFrameStyle
    let aspectRatio: CanvasAspectRatio

    static let builtInPresets: [EditorScenePreset] = [
        EditorScenePreset(
            id: "clean-studio",
            name: "Clean Studio",
            subtitle: "Warm stone backdrop & subtle shadow",
            previewSwatchHex: "#3D3731",
            backgroundStyle: BackgroundStyle(
                enabled: true,
                colorType: .solid,
                solidColor: .stone,
                padding: 36,
                cornerRadius: 28,
                shadowEnabled: true,
                shadowRadius: 18,
                shadowOpacity: 0.45
            ),
            deviceFrame: DeviceFrameStyle(kind: .none),
            aspectRatio: .auto
        ),
        EditorScenePreset(
            id: "macos-window",
            name: "macOS Chrome",
            subtitle: "Window titlebar over muted dusk",
            previewSwatchHex: "#4A5775",
            backgroundStyle: BackgroundStyle(
                enabled: true,
                colorType: .solid,
                solidColor: .dusk,
                padding: 44,
                cornerRadius: 24,
                shadowEnabled: true,
                shadowRadius: 22,
                shadowOpacity: 0.52
            ),
            deviceFrame: DeviceFrameStyle(kind: .macOSWindow, appearance: .dark, title: "Capso Demo"),
            aspectRatio: .ratio16x9
        ),
        EditorScenePreset(
            id: "browser-demo",
            name: "Web Demo",
            subtitle: "Minimal browser frame on warm mist",
            previewSwatchHex: "#E8E5DF",
            backgroundStyle: BackgroundStyle(
                enabled: true,
                colorType: .solid,
                solidColor: .mist,
                padding: 40,
                cornerRadius: 20,
                shadowEnabled: true,
                shadowRadius: 16,
                shadowOpacity: 0.25
            ),
            deviceFrame: DeviceFrameStyle(kind: .minimalBrowser, appearance: .light, urlText: "app.example.com"),
            aspectRatio: .ratio16x9
        ),
        EditorScenePreset(
            id: "liquid-glass",
            name: "Liquid Glass",
            subtitle: "Blurred video bloom backdrop",
            previewSwatchHex: "#6B8E9B",
            backgroundStyle: BackgroundStyle(
                enabled: true,
                colorType: .liquidGlass,
                padding: 48,
                cornerRadius: 32,
                shadowEnabled: true,
                shadowRadius: 24,
                shadowOpacity: 0.55
            ),
            deviceFrame: DeviceFrameStyle(kind: .none),
            aspectRatio: .auto
        ),
        EditorScenePreset(
            id: "social-vertical",
            name: "Vertical 9:16",
            subtitle: "Shorts & Reels framing on deep ink",
            previewSwatchHex: "#1A1814",
            backgroundStyle: BackgroundStyle(
                enabled: true,
                colorType: .gradient,
                gradientFrom: .ink,
                gradientTo: .dusk,
                gradientAngle: 145,
                padding: 32,
                cornerRadius: 28,
                shadowEnabled: true,
                shadowRadius: 20,
                shadowOpacity: 0.5
            ),
            deviceFrame: DeviceFrameStyle(kind: .bezel, appearance: .dark),
            aspectRatio: .ratio9x16
        ),
    ]
}

// MARK: - HTML Motion Template Catalog & Validation Seam (W7 compatible)

struct HTMLMotionTemplateDescriptor: Identifiable, Equatable, Sendable {
    let id: String
    let name: String
    let subtitle: String
    let iconName: String
    let accentHex: String
    let defaultDuration: TimeInterval
    let defaultRect: NormalizedRect
    let parameters: [HTMLParamSchema]

    func defaultParameterValues() -> [String: HTMLParamValue] {
        var result: [String: HTMLParamValue] = [:]
        for param in parameters {
            result[param.key] = param.defaultValue
        }
        return result
    }
}

struct HTMLValidationResult: Equatable, Sendable {
    let isOfflineSafe: Bool
    let externalURLs: [String]
    let parsedSchema: [HTMLParamSchema]
}

enum HTMLTemplateCatalog {
    static let builtInTemplates: [HTMLMotionTemplateDescriptor] = [
        HTMLMotionTemplateDescriptor(
            id: "title-card",
            name: "Title Card",
            subtitle: "Chapter headline + animated accent rule",
            iconName: "text.justify.left",
            accentHex: "#38BDF8",
            defaultDuration: 3.0,
            defaultRect: NormalizedRect(x: 0.12, y: 0.30, width: 0.76, height: 0.40),
            parameters: [
                HTMLParamSchema(key: "title", label: "Title", kind: .text, defaultValue: .string("Chapter 01")),
                HTMLParamSchema(key: "subtitle", label: "Subtitle", kind: .text, defaultValue: .string("Getting started with Capso")),
                HTMLParamSchema(key: "accentColor", label: "Accent Color", kind: .color, defaultValue: .string("#38BDF8")),
                HTMLParamSchema(key: "scale", label: "Scale", kind: .number, defaultValue: .number(1.0), minValue: 0.6, maxValue: 1.6, step: 0.05),
                HTMLParamSchema(key: "showRule", label: "Accent Line", kind: .boolean, defaultValue: .bool(true)),
            ]
        ),
        HTMLMotionTemplateDescriptor(
            id: "lower-third",
            name: "Lower Third",
            subtitle: "Speaker name plate & role tag",
            iconName: "rectangle.bottomthird.inset.filled",
            accentHex: "#F59E0B",
            defaultDuration: 4.0,
            defaultRect: NormalizedRect(x: 0.05, y: 0.74, width: 0.48, height: 0.18),
            parameters: [
                HTMLParamSchema(key: "name", label: "Name", kind: .text, defaultValue: .string("Alex Rivera")),
                HTMLParamSchema(key: "role", label: "Role / Tag", kind: .text, defaultValue: .string("Product Engineer")),
                HTMLParamSchema(key: "accentColor", label: "Accent Color", kind: .color, defaultValue: .string("#F59E0B")),
                HTMLParamSchema(key: "theme", label: "Theme", kind: .select, defaultValue: .string("dark"), options: ["dark", "light", "glass"]),
            ]
        ),
        HTMLMotionTemplateDescriptor(
            id: "callout-badge",
            name: "Callout Badge",
            subtitle: "Highlighted tip card with icon",
            iconName: "sparkles.rectangle.stack",
            accentHex: "#10B981",
            defaultDuration: 3.0,
            defaultRect: NormalizedRect(x: 0.56, y: 0.10, width: 0.38, height: 0.22),
            parameters: [
                HTMLParamSchema(key: "headline", label: "Headline", kind: .text, defaultValue: .string("Pro Tip")),
                HTMLParamSchema(key: "body", label: "Message", kind: .text, defaultValue: .string("Press Space to pause & review")),
                HTMLParamSchema(key: "accentColor", label: "Accent Color", kind: .color, defaultValue: .string("#10B981")),
                HTMLParamSchema(key: "rounded", label: "Corner Radius", kind: .number, defaultValue: .number(14), minValue: 0, maxValue: 32, step: 2),
            ]
        ),
        HTMLMotionTemplateDescriptor(
            id: "step-indicator",
            name: "Step Indicator",
            subtitle: "Numbered progress badge (01 / 04)",
            iconName: "list.number",
            accentHex: "#8B5CF6",
            defaultDuration: 3.0,
            defaultRect: NormalizedRect(x: 0.05, y: 0.06, width: 0.42, height: 0.14),
            parameters: [
                HTMLParamSchema(key: "step", label: "Current Step", kind: .number, defaultValue: .number(1), minValue: 1, maxValue: 20, step: 1),
                HTMLParamSchema(key: "total", label: "Total Steps", kind: .number, defaultValue: .number(4), minValue: 1, maxValue: 20, step: 1),
                HTMLParamSchema(key: "label", label: "Step Label", kind: .text, defaultValue: .string("Configure workspace")),
                HTMLParamSchema(key: "accentColor", label: "Accent Color", kind: .color, defaultValue: .string("#8B5CF6")),
            ]
        ),
        HTMLMotionTemplateDescriptor(
            id: "command-banner",
            name: "Command Banner",
            subtitle: "Keyboard shortcut or terminal command",
            iconName: "command.square",
            accentHex: "#EC4899",
            defaultDuration: 2.5,
            defaultRect: NormalizedRect(x: 0.20, y: 0.76, width: 0.60, height: 0.15),
            parameters: [
                HTMLParamSchema(key: "command", label: "Command / Keys", kind: .text, defaultValue: .string("⌘ + ⇧ + 4")),
                HTMLParamSchema(key: "caption", label: "Caption", kind: .text, defaultValue: .string("Capture selected region")),
                HTMLParamSchema(key: "accentColor", label: "Accent Color", kind: .color, defaultValue: .string("#EC4899")),
                HTMLParamSchema(key: "mono", label: "Monospace", kind: .boolean, defaultValue: .bool(true)),
            ]
        ),
        HTMLMotionTemplateDescriptor(
            id: "end-card",
            name: "End Card",
            subtitle: "Closing CTA with headline & URL",
            iconName: "flag.checkered",
            accentHex: "#06B6D4",
            defaultDuration: 4.0,
            defaultRect: NormalizedRect(x: 0.10, y: 0.22, width: 0.80, height: 0.56),
            parameters: [
                HTMLParamSchema(key: "title", label: "Headline", kind: .text, defaultValue: .string("Thanks for watching")),
                HTMLParamSchema(key: "subtitle", label: "Subheadline", kind: .text, defaultValue: .string("Try Capso on macOS today")),
                HTMLParamSchema(key: "url", label: "URL", kind: .text, defaultValue: .string("capso.app")),
                HTMLParamSchema(key: "accentColor", label: "Accent Color", kind: .color, defaultValue: .string("#06B6D4")),
            ]
        ),
    ]

    static func template(for id: String) -> HTMLMotionTemplateDescriptor? {
        builtInTemplates.first { $0.id == id }
    }

    /// Parses `<script id="capso-params" type="application/json">...</script>` from custom HTML
    /// and inspects for external network references (`http://`, `https://`, `//`).
    static func validateAndParseCustomHTML(_ html: String) -> HTMLValidationResult {
        let schema = parseParamsSchema(from: html)
        let externalURLs = findExternalURLs(in: html)
        return HTMLValidationResult(
            isOfflineSafe: externalURLs.isEmpty,
            externalURLs: externalURLs,
            parsedSchema: schema
        )
    }

    static func parseParamsSchema(from html: String) -> [HTMLParamSchema] {
        let pattern = #"<script[^>]*id\s*=\s*["']capso-params["'][^>]*>([\s\S]*?)</script>"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]),
              let match = regex.firstMatch(in: html, range: NSRange(html.startIndex..., in: html)),
              let contentRange = Range(match.range(at: 1), in: html) else {
            return []
        }

        let jsonString = String(html[contentRange]).trimmingCharacters(in: .whitespacesAndNewlines)
        guard let data = jsonString.data(using: .utf8) else { return [] }

        if let directArray = try? JSONDecoder().decode([HTMLParamSchema].self, from: data) {
            return directArray
        }

        struct WrappedSchema: Decodable {
            let params: [HTMLParamSchema]?
            let parameters: [HTMLParamSchema]?
        }
        if let wrapped = try? JSONDecoder().decode(WrappedSchema.self, from: data) {
            return wrapped.params ?? wrapped.parameters ?? []
        }
        return []
    }

    static func findExternalURLs(in html: String) -> [String] {
        // Ignore the JSON params script block when scanning for external asset URLs.
        let strippedPattern = #"<script[^>]*id\s*=\s*["']capso-params["'][^>]*>[\s\S]*?</script>"#
        let scanSource: String
        if let regex = try? NSRegularExpression(pattern: strippedPattern, options: [.caseInsensitive]) {
            scanSource = regex.stringByReplacingMatches(
                in: html,
                range: NSRange(html.startIndex..., in: html),
                withTemplate: ""
            )
        } else {
            scanSource = html
        }

        let urlPattern = #"(?:src|href|url)\s*[=:(]\s*["']?(https?://[^\s"')>]+|//[^\s"')>]+)"#
        guard let regex = try? NSRegularExpression(pattern: urlPattern, options: [.caseInsensitive]) else {
            return []
        }
        let matches = regex.matches(in: scanSource, range: NSRange(scanSource.startIndex..., in: scanSource))
        var urls: [String] = []
        for match in matches {
            if let range = Range(match.range(at: 1), in: scanSource) {
                let candidate = String(scanSource[range])
                if !urls.contains(candidate) {
                    urls.append(candidate)
                }
            }
        }
        return urls
    }
}

// MARK: - Default Service Implementations

enum DefaultEditorServices {
    /// Extracts filmstrip thumbnails and normalized audio waveform peaks off the main actor.
    static func loadTimelineMedia(url: URL, duration: TimeInterval) async -> TimelineMediaData {
        let asset = AVURLAsset(url: url)
        async let thumbnailsTask = extractThumbnails(asset: asset, duration: duration, targetCount: 16)
        async let waveformTask = extractWaveform(asset: asset, bucketCount: 240)
        let (thumbnails, waveformResult) = await (thumbnailsTask, waveformTask)
        return TimelineMediaData(
            thumbnails: thumbnails,
            waveformPeaks: waveformResult.peaks,
            audioTrackCount: waveformResult.trackCount
        )
    }

    private static func extractThumbnails(
        asset: AVURLAsset,
        duration: TimeInterval,
        targetCount: Int
    ) async -> [TimelineThumbnailItem] {
        guard duration > 0, targetCount > 0 else { return [] }
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 160, height: 90)
        generator.requestedTimeToleranceBefore = CMTime(seconds: 0.25, preferredTimescale: 600)
        generator.requestedTimeToleranceAfter = CMTime(seconds: 0.25, preferredTimescale: 600)

        var items: [TimelineThumbnailItem] = []
        items.reserveCapacity(targetCount)

        for i in 0..<targetCount {
            if Task.isCancelled { break }
            let fraction = (Double(i) + 0.5) / Double(targetCount)
            let time = max(0, min(duration, fraction * duration))
            let cmTime = CMTime(seconds: time, preferredTimescale: 600)
            if let cgImage = try? await generator.image(at: cmTime).image {
                items.append(TimelineThumbnailItem(time: time, image: cgImage))
            }
        }
        return items
    }

    private static func extractWaveform(
        asset: AVURLAsset,
        bucketCount: Int
    ) async -> (peaks: [Float], trackCount: Int) {
        guard bucketCount > 0 else { return ([], 0) }
        guard let audioTracks = try? await asset.loadTracks(withMediaType: .audio),
              !audioTracks.isEmpty else {
            return ([], 0)
        }

        let trackCount = audioTracks.count
        guard let reader = try? AVAssetReader(asset: asset) else {
            return ([], trackCount)
        }

        let outputSettings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
            AVNumberOfChannelsKey: 1,
            AVSampleRateKey: 8000,
        ]
        let output = AVAssetReaderAudioMixOutput(audioTracks: audioTracks, audioSettings: outputSettings)
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { return ([], trackCount) }
        reader.add(output)
        guard reader.startReading() else { return ([], trackCount) }

        var allSamples: [Float] = []
        allSamples.reserveCapacity(8000 * 15)

        while reader.status == .reading {
            if Task.isCancelled {
                reader.cancelReading()
                return ([], trackCount)
            }
            guard let sampleBuffer = output.copyNextSampleBuffer() else { break }
            guard let blockBuffer = CMSampleBufferGetDataBuffer(sampleBuffer) else { continue }
            var length = 0
            var dataPointer: UnsafeMutablePointer<Int8>?
            let status = CMBlockBufferGetDataPointer(
                blockBuffer,
                atOffset: 0,
                lengthAtOffsetOut: nil,
                totalLengthOut: &length,
                dataPointerOut: &dataPointer
            )
            guard status == kCMBlockBufferNoErr, let ptr = dataPointer, length >= MemoryLayout<Float>.size else {
                continue
            }
            let floatCount = length / MemoryLayout<Float>.size
            ptr.withMemoryRebound(to: Float.self, capacity: floatCount) { floats in
                allSamples.append(contentsOf: UnsafeBufferPointer(start: floats, count: floatCount))
            }
        }

        guard !allSamples.isEmpty else { return ([], trackCount) }

        let samplesPerBucket = max(1, allSamples.count / bucketCount)
        var peaks: [Float] = []
        peaks.reserveCapacity(bucketCount)
        var globalMax: Float = 0.0001

        for bucket in 0..<bucketCount {
            let start = bucket * samplesPerBucket
            if start >= allSamples.count {
                peaks.append(0)
                continue
            }
            let end = min(allSamples.count, start + samplesPerBucket)
            let count = end - start
            var maxMag: Float = 0
            allSamples.withUnsafeBufferPointer { buffer in
                if let base = buffer.baseAddress {
                    vDSP_maxmgv(base.advanced(by: start), 1, &maxMag, vDSP_Length(count))
                }
            }
            peaks.append(maxMag)
            if maxMag > globalMax {
                globalMax = maxMag
            }
        }

        let normalized = peaks.map { min(1.0, max(0.0, $0 / globalMax)) }
        return (normalized, trackCount)
    }

    /// Builds a live `AVAudioMix` applying per-track volume/mute settings for real-time preview.
    static func buildLiveAudioMix(asset: AVAsset, settings: AudioMixSettings) async -> AVAudioMix? {
        guard let tracks = try? await asset.loadTracks(withMediaType: .audio), !tracks.isEmpty else {
            return nil
        }

        let mix = AVMutableAudioMix()
        var paramsList: [AVMutableAudioMixInputParameters] = []

        for (index, track) in tracks.enumerated() {
            let params = AVMutableAudioMixInputParameters(track: track)
            // Capso's multi-track recorder writes system audio on track 0 and microphone on track 1.
            // If only a single audio track is present, treat it as the primary voice/system track.
            let isMicTrack = tracks.count > 1 && index >= 1
            let volume: Float
            if isMicTrack {
                volume = settings.microphoneMuted ? 0 : Float(max(0, min(2.0, settings.microphoneVolume)))
            } else {
                let baseSystem = settings.systemMuted ? 0 : Float(max(0, min(2.0, settings.systemVolume)))
                if tracks.count == 1 && settings.microphoneMuted && !settings.systemMuted {
                    volume = baseSystem
                } else {
                    volume = baseSystem
                }
            }
            params.setVolume(volume, at: .zero)
            paramsList.append(params)
        }

        mix.inputParameters = paramsList
        return mix
    }

    /// Local acoustic silence pause + filler/repeat candidate detector so Smart Cut works
    /// out-of-the-box before W6's SpeechKit implementation is wired in W9.
    static func analyzeAcousticCuts(
        url: URL,
        words: [TranscriptWord],
        options: AcousticAnalysisOptions
    ) async throws -> [AcousticCutCandidate] {
        var candidates: [AcousticCutCandidate] = []

        if options.includeSilencePauses {
            let silenceCandidates = try await detectSilencePauses(url: url, options: options)
            candidates.append(contentsOf: silenceCandidates)
        }

        if options.includeFillerWords && !words.isEmpty {
            let fillerSet: Set<String> = [
                "um", "uh", "erm", "hmm", "like", "you know",
                "嗯", "呃", "啊", "那个", "就是", "然后",
            ]
            for word in words {
                let normalized = word.text
                    .trimmingCharacters(in: .punctuationCharacters.union(.whitespacesAndNewlines))
                    .lowercased()
                if fillerSet.contains(normalized), word.duration >= 0.08 {
                    candidates.append(
                        AcousticCutCandidate(
                            startTime: word.startTime,
                            endTime: word.endTime,
                            kind: .fillerWord,
                            reason: "Filler word \"\(word.text)\"",
                            confidence: max(0.5, word.confidence),
                            isSelected: false
                        )
                    )
                }
            }
        }

        if options.includeRepeatedTakes && words.count >= 2 {
            for idx in 1..<words.count {
                let prev = words[idx - 1].text.trimmingCharacters(in: .punctuationCharacters).lowercased()
                let curr = words[idx].text.trimmingCharacters(in: .punctuationCharacters).lowercased()
                guard !prev.isEmpty, prev == curr else { continue }
                let gap = words[idx].startTime - words[idx - 1].endTime
                if gap >= 0 && gap <= 0.6 {
                    candidates.append(
                        AcousticCutCandidate(
                            startTime: words[idx - 1].startTime,
                            endTime: words[idx - 1].endTime,
                            kind: .repeatedTake,
                            reason: "Repeated word \"\(words[idx - 1].text)\"",
                            confidence: 0.75,
                            isSelected: false
                        )
                    )
                }
            }
        }

        return candidates.sorted { $0.startTime < $1.startTime }
    }

    private static func detectSilencePauses(
        url: URL,
        options: AcousticAnalysisOptions
    ) async throws -> [AcousticCutCandidate] {
        let asset = AVURLAsset(url: url)
        guard let tracks = try? await asset.loadTracks(withMediaType: .audio), !tracks.isEmpty else {
            return []
        }

        let reader = try AVAssetReader(asset: asset)
        let sampleRate: Double = 16_000
        let outputSettings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
            AVNumberOfChannelsKey: 1,
            AVSampleRateKey: sampleRate,
        ]
        // Prefer microphone track when multiple audio tracks exist
        let targetTracks = tracks.count > 1 ? [tracks[1]] : tracks
        let output = AVAssetReaderAudioMixOutput(audioTracks: targetTracks, audioSettings: outputSettings)
        guard reader.canAdd(output) else { return [] }
        reader.add(output)
        guard reader.startReading() else { return [] }

        let windowSamples = Int(sampleRate * 0.01) // 10ms RMS steps
        var rmsDBValues: [Float] = []
        var sampleBufferAccum: [Float] = []
        sampleBufferAccum.reserveCapacity(windowSamples * 4)

        while reader.status == .reading {
            if Task.isCancelled {
                reader.cancelReading()
                return []
            }
            guard let sb = output.copyNextSampleBuffer(),
                  let bb = CMSampleBufferGetDataBuffer(sb) else { continue }
            var length = 0
            var ptr: UnsafeMutablePointer<Int8>?
            guard CMBlockBufferGetDataPointer(
                bb,
                atOffset: 0,
                lengthAtOffsetOut: nil,
                totalLengthOut: &length,
                dataPointerOut: &ptr
            ) == kCMBlockBufferNoErr, let ptr else { continue }

            let count = length / MemoryLayout<Float>.size
            ptr.withMemoryRebound(to: Float.self, capacity: count) { floats in
                sampleBufferAccum.append(contentsOf: UnsafeBufferPointer(start: floats, count: count))
            }

            while sampleBufferAccum.count >= windowSamples {
                var rms: Float = 0
                sampleBufferAccum.withUnsafeBufferPointer { buf in
                    if let base = buf.baseAddress {
                        vDSP_rmsqv(base, 1, &rms, vDSP_Length(windowSamples))
                    }
                }
                let db = 20.0 * log10(max(rms, 1e-6))
                rmsDBValues.append(db)
                sampleBufferAccum.removeFirst(windowSamples)
            }
        }

        guard !rmsDBValues.isEmpty else { return [] }

        // Adaptive noise floor: 15th percentile + 6 dB (clamped between -52 dB and -28 dB)
        let sortedDB = rmsDBValues.sorted()
        let percentileIdx = min(sortedDB.count - 1, max(0, Int(Double(sortedDB.count) * 0.15)))
        let adaptiveThreshold = min(-28.0, max(-52.0, sortedDB[percentileIdx] + 6.0))

        let stepSeconds = 0.01
        var results: [AcousticCutCandidate] = []
        var silenceStartIndex: Int?

        for idx in 0...rmsDBValues.count {
            let isSilent = idx < rmsDBValues.count ? rmsDBValues[idx] < adaptiveThreshold : false
            if isSilent {
                if silenceStartIndex == nil {
                    silenceStartIndex = idx
                }
            } else if let startIdx = silenceStartIndex {
                let rawStart = Double(startIdx) * stepSeconds
                let rawEnd = Double(idx) * stepSeconds
                let rawDur = rawEnd - rawStart
                if rawDur >= options.minPauseDuration {
                    let bufferedStart = rawStart + options.breathingBuffer
                    let bufferedEnd = rawEnd - options.breathingBuffer
                    if bufferedEnd - bufferedStart >= 0.2 {
                        results.append(
                            AcousticCutCandidate(
                                startTime: bufferedStart,
                                endTime: bufferedEnd,
                                kind: .silencePause,
                                reason: String(format: "%.2fs pause", rawDur),
                                confidence: 0.95,
                                isSelected: true
                            )
                        )
                    }
                }
                silenceStartIndex = nil
            }
        }

        return results
    }
}

// MARK: - Service Container

/// Dependency container isolating W8 Editor UI from W4/W6/W7 concrete package implementations.
/// W9 injects real `SpeechKit`, `MotionKit`, and `EditorKit` services here.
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
        speechTranscriber: @escaping SpeechTranscriberHandler = { _, _, _ in
            throw EditorServiceError.serviceUnavailable(
                "On-device SpeechKit transcription engine will be connected in integration."
            )
        },
        acousticAnalyzer: @escaping AcousticAnalyzerHandler = { url, words, options in
            try await DefaultEditorServices.analyzeAcousticCuts(url: url, words: words, options: options)
        },
        bilingualTranslator: @escaping BilingualTranslatorHandler = { _, _, _ in
            throw EditorServiceError.serviceUnavailable(
                "macOS Native Bilingual Subtitle Translator will be connected in integration."
            )
        },
        srtCodec: SRTCodecSeam = .default,
        liveAudioMixBuilder: @escaping LiveAudioMixBuilderHandler = { asset, settings in
            await DefaultEditorServices.buildLiveAudioMix(asset: asset, settings: settings)
        },
        htmlFrameRasterizer: (any HTMLFrameRasterizing)? = nil
    ) {
        self.mediaLoader = mediaLoader
        self.speechTranscriber = speechTranscriber
        self.acousticAnalyzer = acousticAnalyzer
        self.bilingualTranslator = bilingualTranslator
        self.srtCodec = srtCodec
        self.liveAudioMixBuilder = liveAudioMixBuilder
        self.htmlFrameRasterizer = htmlFrameRasterizer
    }

    static let `default` = EditorServiceContainer()
}
