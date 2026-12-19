import CoreGraphics
import VideoToolbox

/// Video codec used for recording and MP4 export.
public enum VideoCodec: String, CaseIterable, Codable, Sendable {
    case h264
    case hevc

    public var displayName: String {
        switch self {
        case .h264: "H.264"
        case .hevc: "HEVC (H.265)"
        }
    }

    /// Whether this Mac has a hardware-accelerated encoder for this codec.
    public var isHardwareSupported: Bool {
        switch self {
        case .h264:
            return Self.hasHardwareEncoder(for: kCMVideoCodecType_H264)
        case .hevc:
            return Self.isHardwareHEVCSupported
        }
    }

    /// Whether this Mac supports hardware-accelerated HEVC (H.265) encoding.
    public static var isHardwareHEVCSupported: Bool {
        hasHardwareEncoder(for: kCMVideoCodecType_HEVC)
    }

    private static func hasHardwareEncoder(for codecType: CMVideoCodecType) -> Bool {
        var encoderList: CFArray?
        let status = VTCopyVideoEncoderList(nil, &encoderList)
        guard status == noErr, let entries = encoderList as? [[String: Any]] else {
            return codecType == kCMVideoCodecType_H264
        }
        let codecKey = kVTVideoEncoderList_CodecType as String
        let hardwareKey = kVTVideoEncoderList_IsHardwareAccelerated as String
        return entries.contains { entry in
            guard let entryCodec = entry[codecKey] as? NSNumber else { return false }
            let isHardware = (entry[hardwareKey] as? NSNumber)?.boolValue ?? false
            return CMVideoCodecType(entryCodec.uint32Value) == codecType && isHardware
        }
    }
}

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
