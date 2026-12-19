import ExportKit
import RecordingKit
import UniformTypeIdentifiers

enum EditorOutputFormat: String, CaseIterable, Equatable, Hashable, Sendable, Identifiable {
    case mp4
    case gif
    case m4a

    var id: String { rawValue }

    init(recordingFormat: RecordingKit.RecordingFormat) {
        self = recordingFormat == .gif ? .gif : .mp4
    }

    var displayName: String {
        switch self {
        case .mp4: "MP4"
        case .gif: "GIF"
        case .m4a: "M4A"
        }
    }

    var exportFormat: ExportFormat {
        switch self {
        case .mp4: .mp4
        case .gif: .gif
        case .m4a: .m4a
        }
    }

    var contentType: UTType {
        switch self {
        case .mp4: .mpeg4Movie
        case .gif: .gif
        case .m4a: .mpeg4Audio
        }
    }

    var fileExtension: String {
        switch self {
        case .mp4: "mp4"
        case .gif: "gif"
        case .m4a: "m4a"
        }
    }

    var defaultFilename: String {
        "Recording.\(fileExtension)"
    }

    var supportsVideoCodecSelection: Bool {
        self == .mp4
    }

    var supportsQualitySelection: Bool {
        self != .m4a
    }
}
