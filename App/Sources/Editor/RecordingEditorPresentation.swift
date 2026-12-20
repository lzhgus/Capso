import EditorKit
import Foundation
import MotionKit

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

    func motionTemplateName(for payload: HTMLOverlayPayload) -> String {
        if project.ownsSourceFile, payload.customHTMLContent != nil { return payload.templateID }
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
}
