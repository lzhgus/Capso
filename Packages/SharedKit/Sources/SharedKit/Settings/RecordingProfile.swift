import CoreGraphics
import Foundation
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
            return Self.hardwareCapabilities.isSupported(.h264)
        case .hevc:
            return Self.isHardwareHEVCSupported
        }
    }

    /// Whether this Mac supports hardware-accelerated HEVC (H.265) encoding.
    public static var isHardwareHEVCSupported: Bool {
        hardwareCapabilities.isSupported(.hevc)
    }

    /// Thread-safe snapshot cache for VideoToolbox hardware encoder queries.
    /// Enumeration failures return conservative defaults without poisoning the cache.
    final class HardwareCapabilityCache: @unchecked Sendable {
        struct Snapshot: Equatable, Sendable {
            let h264: Bool
            let hevc: Bool
        }

        private let lock = NSLock()
        private var cached: Snapshot?
        private let loader: @Sendable () -> Snapshot?

        init(loader: @escaping @Sendable () -> Snapshot?) {
            self.loader = loader
        }

        func isSupported(_ codec: VideoCodec) -> Bool {
            if let existing = lock.withLock({ cached }) {
                return Self.value(for: codec, in: existing)
            }
            guard let loaded = loader() else {
                // Enumeration failed transiently — do not permanently cache `false`.
                return codec == .h264
            }
            let resolved = lock.withLock { () -> Snapshot in
                if let existing = cached {
                    return existing
                }
                cached = loaded
                return loaded
            }
            return Self.value(for: codec, in: resolved)
        }

        private static func value(for codec: VideoCodec, in snapshot: Snapshot) -> Bool {
            switch codec {
            case .h264: snapshot.h264
            case .hevc: snapshot.hevc
            }
        }
    }

    private static let hardwareCapabilities = HardwareCapabilityCache {
        queryHardwareEncoderSnapshot()
    }

    private static func queryHardwareEncoderSnapshot() -> HardwareCapabilityCache.Snapshot? {
        var encoderList: CFArray?
        let status = VTCopyVideoEncoderList(nil, &encoderList)
        guard status == noErr, let entries = encoderList as? [[String: Any]] else {
            return nil
        }
        let codecKey = kVTVideoEncoderList_CodecType as String
        let hardwareKey = kVTVideoEncoderList_IsHardwareAccelerated as String
        var hasH264 = false
        var hasHEVC = false
        for entry in entries {
            guard let entryCodec = entry[codecKey] as? NSNumber else { continue }
            let isHardware = (entry[hardwareKey] as? NSNumber)?.boolValue ?? false
            guard isHardware else { continue }
            switch CMVideoCodecType(entryCodec.uint32Value) {
            case kCMVideoCodecType_H264:
                hasH264 = true
            case kCMVideoCodecType_HEVC:
                hasHEVC = true
            default:
                break
            }
            if hasH264 && hasHEVC { break }
        }
        return HardwareCapabilityCache.Snapshot(h264: hasH264, hevc: hasHEVC)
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
