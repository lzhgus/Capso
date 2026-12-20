import EditorKit
import ExportKit
import Foundation
import MotionKit
import SpeechKit
import TranslationKit

extension EditorCoordinator {
    /// Only the live recording workflow uses these additional labels. Imported files
    /// keep their existing editor vocabulary, including names supplied by the user.
    func recordingText(_ key: String, _ arguments: CVarArg...) -> String {
        let format: String
        if project.ownsSourceFile {
            let shared = Bundle.main.localizedString(forKey: key, value: key, table: nil)
            format = Bundle.main.localizedString(forKey: key, value: shared, table: "RecordingEditor")
        } else {
            format = key
        }
        let locale = project.ownsSourceFile ? Locale.current : nil
        return arguments.isEmpty ? format : String(format: format, locale: locale, arguments: arguments)
    }

    func editorErrorMessage(_ error: Error) -> String {
        guard project.ownsSourceFile else { return error.localizedDescription }

        func languageName(_ code: String) -> String {
            Locale.current.localizedString(forIdentifier: code) ?? code
        }

        switch error {
        case SpeechTranscriptionError.noAudioTrack, AcousticAnalysisError.noAudioTrack:
            return recordingText("This recording has no audio track.")
        case EditorServiceError.speechPermissionDenied, SpeechTranscriptionError.permissionDenied:
            return recordingText("Allow speech recognition in System Settings → Privacy & Security → Speech Recognition.")
        case SpeechTranscriptionError.unsupportedLocale(let id), SpeechTranscriptionError.recognizerUnavailable(let id):
            return recordingText("Speech recognition is unavailable for %@.", languageName(id))
        case SpeechTranscriptionError.onDeviceRecognitionUnavailable(let id):
            return recordingText("Download the speech model for %@ in System Settings or choose another language.", languageName(id))
        case SpeechTranscriptionError.audioExtractionFailed, AcousticAnalysisError.audioReadFailed:
            return recordingText("Could not read the recording’s audio.")
        case SpeechTranscriptionError.recognitionFailed:
            return recordingText("Could not transcribe the audio. Check the language and try again.")
        case SpeechTranscriptionError.cancelled:
            return recordingText("Transcription was canceled.")
        case TranslationError.sourceEqualsTarget(let code):
            return recordingText("This text is already in %@. Choose another target language.", languageName(code))
        case TranslationError.sourceUnsupported(let code):
            return recordingText("Translation is unavailable for %@.", languageName(code))
        case TranslationError.needsLanguagePackDownloadOffline:
            return recordingText("Download the required languages in System Settings to translate subtitles offline.")
        case TranslationError.translationCountMismatch, TranslationError.sessionFailed:
            return recordingText("Could not translate all subtitles. Try again.")
        case HTMLMotionValidationError.externalResourcesDisallowed(let violations):
            let references = violations.prefix(3).map(\.matchedSnippet).joined(separator: ", ")
            return recordingText("Remove external references from the HTML template: %@", references)
        case HTMLMotionContractError.invalidSchemaJSON:
            return recordingText("Check the JSON in the template’s capso-params block.")
        case HTMLMotionContractError.duplicateParameterKey(let key):
            return recordingText("Duplicate template parameter: %@", key)
        case HTMLMotionContractError.emptyParameterKey:
            return recordingText("Template parameter names cannot be empty.")
        case is HTMLMotionRasterizerError, is BuiltInMotionTemplateError,
             HTMLMotionContractError.invalidParameterSerialization, HTMLMotionValidationError.contentRuleListCompilationFailed:
            return recordingText("Could not render the motion template. Check the template and try again.")
        case ExportError.sourceFileNotFound:
            return recordingText("The original recording could not be found.")
        case ExportError.exportSessionFailed:
            return recordingText("Could not export the recording. Check the save location and available space.")
        case ExportError.frameExtractionFailed:
            return recordingText("Could not extract a frame from the recording.")
        case ExportError.gifCreationFailed:
            return recordingText("Could not create the GIF.")
        case ExportError.cancelled:
            return recordingText("Export was canceled.")
        default:
            return error.localizedDescription
        }
    }

    func effectMultiplier(_ value: Double, importedFormat: String) -> String {
        guard project.ownsSourceFile else { return String(format: importedFormat, value) }
        return value.formatted(.number.precision(.fractionLength(0...2))) + "x"
    }

    static let stickerChoices: [(id: String, title: String)] = [
        ("badge.star", "Star"),
        ("badge.arrow", "Arrow"),
        ("badge.check", "Checkmark"),
        ("badge.sparkle", "Sparkle"),
        ("badge.warning", "Warning"),
        ("badge.new", "New"),
        ("badge.tip", "Tip")
    ]

    func stickerName(for payload: StickerEffectPayload) -> String {
        let id = payload.assetIdentifier
        guard project.ownsSourceFile else { return id.isEmpty ? "Sticker" : id }
        if let path = payload.customImagePath, !path.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return recordingText("Custom Image")
        }
        guard !id.isEmpty else { return recordingText("Sticker") }
        return Self.stickerChoices.first { $0.id == id }.map { recordingText($0.title) } ?? id
    }

    func motionTemplateName(for payload: HTMLOverlayPayload) -> String {
        if project.ownsSourceFile, payload.nonBlankCustomHTML != nil { return payload.templateID }
        return BuiltInMotionTemplates.template(id: payload.templateID)
            .map { recordingText($0.name) } ?? payload.templateID
    }

    /// The playhead and frame steps on a recording use source time; the timeline reports output time.
    var playbackDuration: TimeInterval {
        project.ownsSourceFile ? duration : effectiveOutputDuration
    }

    var videoSaveFormat: EditorOutputFormat {
        outputFormat == .m4a ? .mp4 : outputFormat
    }

    var exportMessage: String {
        recordingText(exportStatusMessage ?? "Exporting…")
    }

    func completionMessage(for banner: ExportCompletionBanner) -> String {
        if banner.copiedToClipboard {
            return recordingText("%@ copied to clipboard", banner.format.displayName)
        }
        return recordingText("Exported %@", banner.url.lastPathComponent)
    }

    /// Pre-export notice shown when GIF memory-budget limits adjust output resolution or frame rate.
    var gifBudgetAdjustmentNotice: String? {
        guard let plan = gifBudgetConstrainedPlan else { return nil }
        return gifBudgetAdjustmentMessage(for: plan)
    }

    func gifBudgetAdjustmentMessage(for plan: GIFExportPlan) -> String {
        let fpsText: String
        if project.ownsSourceFile {
            fpsText = plan.targetFps.formatted(.number.precision(.fractionLength(0...1)))
        } else {
            let rounded = plan.targetFps.rounded()
            if abs(plan.targetFps - rounded) < 0.05 {
                fpsText = String(format: "%.0f", rounded)
            } else {
                fpsText = String(format: "%.1f", plan.targetFps)
            }
        }
        return recordingText(
            "GIF output will be adjusted to %lld×%lld at %@ fps to fit the memory limit.",
            plan.targetWidth,
            plan.targetHeight,
            fpsText
        )
    }
}
