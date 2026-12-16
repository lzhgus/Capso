import CoreGraphics

/// Video fits a landscape or portrait frame. GIF choices limit the longer edge.
public enum RecordingResolution: String, Sendable {
    case original, uhd4K, hd1080, hd720
    case gif1920, gif1080, gif720

    public var bounds: CGSize? {
        switch self {
        case .original: nil
        case .uhd4K: CGSize(width: 3840, height: 2160)
        case .hd1080: CGSize(width: 1920, height: 1080)
        case .hd720: CGSize(width: 1280, height: 720)
        case .gif1920: CGSize(width: 1920, height: 1920)
        case .gif1080: CGSize(width: 1080, height: 1080)
        case .gif720: CGSize(width: 720, height: 720)
        }
    }
}

public enum RecordingCompletion: String, CaseIterable, Sendable {
    case preview, save, edit
}

extension RecordingFormat {
    public var resolutions: [RecordingResolution] {
        switch self {
        case .mp4: [.original, .uhd4K, .hd1080, .hd720]
        case .gif: [.gif1920, .gif1080, .gif720]
        }
    }

    public var frameRates: [Int] {
        switch self {
        case .mp4: [15, 24, 30, 60]
        case .gif: [10, 15, 20, 25]
        }
    }
}

public struct RecordingProfile: Equatable, Sendable {
    public let format: RecordingFormat
    public var resolution: RecordingResolution
    public var fps: Int

    public init(format: RecordingFormat, resolution: RecordingResolution, fps: Int) {
        self.format = format
        self.resolution = format.resolutions.contains(resolution) ? resolution : format.resolutions[0]
        self.fps = format.frameRates.contains(fps) ? fps : (format == .mp4 ? 30 : 15)
    }
}
