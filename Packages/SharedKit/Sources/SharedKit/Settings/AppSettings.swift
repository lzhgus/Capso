import Foundation
import CoreGraphics
import os

// MARK: - Enums

public enum ScreenshotFormat: String, CaseIterable, Sendable { case png, jpeg }
public enum ScreenshotClipboardFormat: String, CaseIterable, Sendable { case png, jpeg, tiff }
public enum ScreenshotClipboardContent: String, CaseIterable, Sendable { case image, filePath }

/// The still-image format screenshots are written in.
public enum ScreenshotOutputFormat: String, CaseIterable, Sendable {
    case png, jpeg, heic

    public static let qualityPercentRange: ClosedRange<Int> = 30...100

    public init?(_ fileFormat: FileFormat) {
        switch fileFormat {
        case .png: self = .png
        case .jpeg: self = .jpeg
        case .heic: self = .heic
        case .mp4, .gif, .mov: return nil
        }
    }

    public var fileFormat: FileFormat {
        switch self {
        case .png: .png
        case .jpeg: .jpeg
        case .heic: .heic
        }
    }

    public var isLossy: Bool { self != .png }
    public var mimeType: String { fileFormat.contentType.preferredMIMEType ?? "image/png" }

    /// False when this Mac has no encoder for the format, as on Intel models lacking HEVC.
    public var isAvailable: Bool {
        ImageIOEncoder.writableTypeIdentifiers.contains(fileFormat.contentType.identifier)
    }
}

/// How screenshots are encoded: the format, plus the compression quality lossy formats use.
public struct ScreenshotOutputOptions: Equatable, Sendable {
    public let format: ScreenshotOutputFormat
    public let quality: Double

    public init(format: ScreenshotOutputFormat, quality: Double) {
        self.format = format
        self.quality = quality
    }
}

/// Superseded by `ScreenshotOutputFormat` plus a quality percentage; retained to migrate
/// defaults written by 1.0.1 and earlier and kept in sync for downgrade compatibility.
public enum ScreenshotOutputPreset: String, CaseIterable, Sendable {
    case losslessPNG, standardJPEG, compactJPEG

    public var fileFormat: FileFormat { self == .losslessPNG ? .png : .jpeg }
    public var jpegQuality: Double? {
        switch self {
        case .losslessPNG: nil
        case .standardJPEG: 0.85
        case .compactJPEG: 0.70
        }
    }
    var outputFormat: ScreenshotOutputFormat { self == .losslessPNG ? .png : .jpeg }
    var qualityPercent: Int { self == .compactJPEG ? 70 : 85 }
}

public enum QuickAccessCardSize: String, CaseIterable, Sendable { case small, `default` }
public enum QuickAccessPosition: String, CaseIterable, Sendable { case bottomLeft, centerScreen, bottomRight }
public enum RecordingFormat: String, CaseIterable, Sendable { case mp4, gif }

/// What Save does when annotating a file opened from disk (vs. a fresh capture).
public enum OpenedImageSaveBehavior: String, CaseIterable, Sendable {
    /// Prompt every time with "Overwrite Original" / "Save as New Copy".
    case ask
    /// Always overwrite the original file, preserving its format.
    case overwrite
    /// Always save a new file, exactly like a fresh capture.
    case copy
}

public enum TranslationCardPosition: String, CaseIterable, Sendable { case belowSelection, centerScreen, rememberLast }
public enum TranslationAutoDismiss: String, CaseIterable, Sendable { case manual, clickOutside, afterDelay }

public enum TranslationProviderKind: String, CaseIterable, Sendable {
    case apple, openAICompatible, deepSeek, openRouter, deepL, googleCloud, custom

    public var displayName: String { descriptor.displayName }
    public var defaultEndpoint: String { descriptor.defaultEndpoint }
    public var defaultModel: String { descriptor.defaultModel }
    public var requiresAPIKey: Bool { descriptor.showsAPIKey }
    public var supportsModel: Bool { descriptor.supportsModel }
    public var supportsEndpoint: Bool { descriptor.supportsEndpoint }
    public var supportsStreaming: Bool { descriptor.supportsStreaming }
    public var connectionSummary: String { descriptor.connectionSummary }

    /// DeepL uses an empty default until its API key determines the plan.
    public func resolvedEndpoint(_ configured: String) -> String {
        guard supportsEndpoint else { return "" }
        let endpoint = configured.trimmingCharacters(in: .whitespacesAndNewlines)
        return endpoint.isEmpty ? defaultEndpoint : endpoint
    }

    private var descriptor: TranslationProviderDescriptor {
        switch self {
        case .apple:
            .init(displayName: "Apple Translation", connectionSummary: "On-device · High-fidelity when available")
        case .openAICompatible:
            .init(displayName: "OpenAI", defaultEndpoint: "https://api.openai.com/v1/chat/completions", defaultModel: "gpt-4o-mini", showsAPIKey: true, supportsModel: true, supportsEndpoint: true, supportsStreaming: true, connectionSummary: "Cloud API · Streaming")
        case .deepSeek:
            .init(displayName: "DeepSeek", defaultEndpoint: "https://api.deepseek.com/chat/completions", defaultModel: "deepseek-v4-flash", showsAPIKey: true, supportsModel: true, supportsEndpoint: true, supportsStreaming: true, connectionSummary: "Cloud API · Streaming")
        case .openRouter:
            .init(displayName: "OpenRouter", defaultEndpoint: "https://openrouter.ai/api/v1/chat/completions", defaultModel: "openrouter/auto", showsAPIKey: true, supportsModel: true, supportsEndpoint: true, supportsStreaming: true, connectionSummary: "Cloud API · Streaming")
        case .deepL:
            .init(displayName: "DeepL", showsAPIKey: true, supportsEndpoint: true, connectionSummary: "Cloud API · Complete response")
        case .googleCloud:
            .init(displayName: "Google Cloud", defaultEndpoint: "https://translation.googleapis.com/language/translate/v2", showsAPIKey: true, supportsEndpoint: true, connectionSummary: "Cloud API · Complete response")
        case .custom:
            .init(displayName: "Custom", showsAPIKey: true, supportsModel: true, supportsEndpoint: true, connectionSummary: "Configured endpoint · Complete response")
        }
    }
}

private struct TranslationProviderDescriptor {
    let displayName: String
    var defaultEndpoint = ""
    var defaultModel = ""
    var showsAPIKey = false
    var supportsModel = false
    var supportsEndpoint = false
    var supportsStreaming = false
    let connectionSummary: String
}

public enum ExportQuality: String, CaseIterable, Sendable { case maximum, social, web }

public enum CameraShape: String, CaseIterable, Sendable {
    case circle, square, landscape, portrait

    /// Aspect ratio (width / height) for this shape.
    public var aspectRatio: CGFloat {
        switch self {
        case .circle, .square: 1.0
        case .landscape: 16.0 / 9.0
        case .portrait: 9.0 / 16.0
        }
    }
}

/// The most recent capture, persisted so the user can replay it via the
/// "Capture Previous Area" global shortcut (window mode intentionally excluded).
public enum StoredCaptureSelection: Codable, Sendable, Equatable {
    case area(x: Double, y: Double, width: Double, height: Double, screenID: UInt32)
    case fullscreen(screenID: UInt32)

    /// Convenience constructor flattening a `CGRect` into the case's fields.
    public static func area(rect: CGRect, screenID: UInt32) -> StoredCaptureSelection {
        .area(x: Double(rect.origin.x), y: Double(rect.origin.y), width: Double(rect.size.width), height: Double(rect.size.height), screenID: screenID)
    }
}

public enum CameraSize: String, CaseIterable, Sendable {
    case small, medium, large

    /// Length of the shorter dimension in points.
    public var shorterDimension: CGFloat {
        switch self {
        case .small: 100
        case .medium: 150
        case .large: 220
        }
    }
}

// MARK: - AppSettings

/// Holds every user-configurable setting with sensible defaults backed by `UserDefaults`.
public final class AppSettings: @unchecked Sendable {
    private let defaults: UserDefaults

    /// Thread-safe, notification-invalidated decode cache for JSON-encoded `Codable`
    /// preferences (`CFPreferences` already caches primitives in-process).
    private struct CachedOptional: Sendable { let value: (any Sendable)? }
    private struct CodableCacheState: Sendable {
        var generation: UInt64 = 0
        var entries: [String: CachedOptional] = [:]
        mutating func invalidateAll() { generation &+= 1; entries.removeAll(keepingCapacity: true) }
        mutating func invalidate(_ key: String) { generation &+= 1; entries.removeValue(forKey: key) }
    }

    private static let defaultDesktopURL: URL =
        FileManager.default.urls(for: .desktopDirectory, in: .userDomainMask).first!

    private let codableCache = OSAllocatedUnfairLock(initialState: CodableCacheState())
    private nonisolated(unsafe) let defaultsChangeObserver: NSObjectProtocol

    @propertyWrapper
    public struct Setting<Value: Sendable>: Sendable {
        private let key: String
        private let defaultValue: Value
        private let range: ClosedRange<Int>?
        private let notification: Notification.Name?
        private let read: @Sendable (AppSettings, Self) -> Value
        private let write: @Sendable (AppSettings, Self, Value) -> Void

        @available(*, unavailable, message: "Use on AppSettings instance properties")
        public var wrappedValue: Value {
            get { fatalError() }
            set { fatalError() }
        }

        public static subscript(
            _enclosingInstance instance: AppSettings,
            wrapped wrappedKeyPath: ReferenceWritableKeyPath<AppSettings, Value>,
            storage storageKeyPath: ReferenceWritableKeyPath<AppSettings, Self>
        ) -> Value {
            get { let s = instance[keyPath: storageKeyPath]; return s.read(instance, s) }
            set { let s = instance[keyPath: storageKeyPath]; s.write(instance, s, newValue) }
        }

        private init(
            _ key: String,
            default defaultValue: Value,
            range: ClosedRange<Int>? = nil,
            notify notification: Notification.Name? = nil,
            read: @escaping @Sendable (AppSettings, Self) -> Value,
            write: @escaping @Sendable (AppSettings, Self, Value) -> Void
        ) {
            self.key = key; self.defaultValue = defaultValue
            self.range = range; self.notification = notification
            self.read = read; self.write = write
        }

        private static func boolWriter(notify: Notification.Name?) -> @Sendable (AppSettings, Self, Bool) -> Void where Value == Bool {
            if notify != nil {
                return { s, p, v in
                    guard p.read(s, p) != v else { return }
                    s.defaults.set(v, forKey: p.key)
                    if let name = p.notification { NotificationCenter.default.post(name: name, object: s) }
                }
            }
            return { s, p, v in s.defaults.set(v, forKey: p.key) }
        }

        init(_ key: String, default defaultValue: Bool, notify: Notification.Name? = nil) where Value == Bool {
            self.init(
                key, default: defaultValue, notify: notify,
                read: { s, p in s.defaults.object(forKey: p.key) as? Bool ?? p.defaultValue },
                write: Self.boolWriter(notify: notify)
            )
        }

        init(coerced key: String, notify: Notification.Name? = nil) where Value == Bool {
            self.init(
                key, default: false, notify: notify,
                read: { s, p in s.defaults.bool(forKey: p.key) },
                write: Self.boolWriter(notify: notify)
            )
        }

        init(_ key: String, default defaultValue: Int, range: ClosedRange<Int>? = nil) where Value == Int {
            let clamp: @Sendable (Int, ClosedRange<Int>?) -> Int = { v, r in
                guard let r else { return v }
                return min(max(v, r.lowerBound), r.upperBound)
            }
            self.init(
                key, default: defaultValue, range: range,
                read: { s, p in clamp(s.defaults.object(forKey: p.key) as? Int ?? p.defaultValue, p.range) },
                write: { s, p, v in s.defaults.set(clamp(v, p.range), forKey: p.key) }
            )
        }

        init(_ key: String, default defaultValue: Double, range: ClosedRange<Double>? = nil) where Value == Double {
            let clamp: @Sendable (Double) -> Double = { v in
                guard let range else { return v }
                guard v.isFinite else { return defaultValue }
                return min(max(v, range.lowerBound), range.upperBound)
            }
            self.init(
                key, default: defaultValue,
                read: { s, p in clamp(s.defaults.object(forKey: p.key) as? Double ?? p.defaultValue) },
                write: { s, p, v in s.defaults.set(clamp(v), forKey: p.key) }
            )
        }

        init(_ key: String) where Value == Double? {
            self.init(
                key, default: nil,
                read: { s, p in s.defaults.object(forKey: p.key) != nil ? s.defaults.double(forKey: p.key) : nil },
                write: { s, p, v in if let v { s.defaults.set(v, forKey: p.key) } else { s.defaults.removeObject(forKey: p.key) } }
            )
        }

        init(_ key: String, default defaultValue: String) where Value == String {
            self.init(key, default: defaultValue, read: { s, p in s.defaults.string(forKey: p.key) ?? p.defaultValue }, write: { s, p, v in s.defaults.set(v, forKey: p.key) })
        }

        init(_ key: String) where Value == String? {
            self.init(key, default: nil, read: { s, p in s.defaults.string(forKey: p.key) }, write: { s, p, v in s.defaults.set(v, forKey: p.key) })
        }

        init(_ key: String) where Value == Data? {
            self.init(key, default: nil, read: { s, p in s.defaults.data(forKey: p.key) }, write: { s, p, v in s.defaults.set(v, forKey: p.key) })
        }

        init(_ key: String, default defaultValue: Value) where Value: RawRepresentable, Value.RawValue == String {
            self.init(
                key, default: defaultValue,
                read: { s, p in s.defaults.string(forKey: p.key).flatMap(Value.init(rawValue:)) ?? p.defaultValue },
                write: { s, p, v in s.defaults.set(v.rawValue, forKey: p.key) }
            )
        }

        init<T: Codable & Sendable>(codable key: String) where Value == T? {
            self.init(key, default: nil, read: { s, p in s.codable(T.self, forKey: p.key) }, write: { s, p, v in s.setCodable(v, forKey: p.key) })
        }

        init(codable key: String, default defaultValue: Value) where Value: Codable {
            self.init(key, default: defaultValue, read: { s, p in s.codable(Value.self, forKey: p.key) ?? p.defaultValue }, write: { s, p, v in s.setCodable(v, forKey: p.key) })
        }
    }

    // MARK: Internal Helpers

    private func codable<T: Decodable & Sendable>(_ type: T.Type, forKey key: String) -> T? {
        let lookup: (hit: Bool, value: T?, generation: UInt64) = codableCache.withLock { state in
            if let entry = state.entries[key] { return (true, entry.value as? T, state.generation) }
            return (false, nil, state.generation)
        }
        if lookup.hit { return lookup.value }
        let decoded: T? = defaults.data(forKey: key).flatMap { try? JSONDecoder().decode(type, from: $0) }
        codableCache.withLock { state in
            if state.generation == lookup.generation {
                state.entries[key] = CachedOptional(value: decoded)
            }
        }
        return decoded
    }

    private func setCodable<T: Encodable & Sendable>(_ value: T?, forKey key: String) {
        codableCache.withLock { $0.invalidate(key) }
        if let value, let data = try? JSONEncoder().encode(value) {
            defaults.set(data, forKey: key)
        } else {
            defaults.removeObject(forKey: key)
        }
        codableCache.withLock { $0.invalidate(key) }
    }

    private func coercedOptionalInt(_ key: String) -> Int? {
        defaults.object(forKey: key) != nil ? defaults.integer(forKey: key) : nil
    }

    // MARK: General
    @Setting("playShutterSound", default: true) public var playShutterSound: Bool
    @Setting("showMenuBarIcon", default: true) public var showMenuBarIcon: Bool
    @Setting("menuBarLeftClickAction", default: .showMenu) public var menuBarLeftClickAction: MenuBarClickAction
    @Setting("menuBarRightClickAction", default: .showMenu) public var menuBarRightClickAction: MenuBarClickAction
    @Setting("diagnosticLoggingEnabled", default: false) public var diagnosticLoggingEnabled: Bool
    @Setting("automationURLsEnabled", default: false) public var automationURLsEnabled: Bool
    @Setting(coerced: "automationURLsAsked") public var automationURLsAsked: Bool

    public var offlineMode: Bool {
        get { defaults.bool(forKey: NetworkPolicy.defaultsKey) }
        set {
            guard !isOfflineModeManaged else { return }
            defaults.set(newValue, forKey: NetworkPolicy.defaultsKey)
        }
    }

    public var isOfflineModeManaged: Bool {
        defaults.objectIsForced(forKey: NetworkPolicy.defaultsKey)
    }

    // MARK: Export
    @Setting("screenshotFormat", default: .png) public var screenshotFormat: ScreenshotFormat

    public var screenshotOutputFormat: ScreenshotOutputFormat {
        get {
            Self.resolvedOutputFormat(
                stored: defaults.string(forKey: "screenshotOutputFormat"),
                legacy: legacyOutputPreset,
                isAvailable: { $0.isAvailable }
            )
        }
        set {
            let qualityPercent = screenshotOutputQualityPercent
            if defaults.object(forKey: "screenshotOutputQualityPercent") as? Int == nil {
                defaults.set(qualityPercent, forKey: "screenshotOutputQualityPercent")
            }
            defaults.set(newValue.rawValue, forKey: "screenshotOutputFormat")
            writeLegacyOutputPreset(format: newValue, qualityPercent: qualityPercent)
            screenshotFormat = newValue == .png ? .png : .jpeg
        }
    }

    public var screenshotOutputQualityPercent: Int {
        get {
            guard let stored = defaults.object(forKey: "screenshotOutputQualityPercent") as? Int else {
                return legacyOutputPreset?.qualityPercent ?? Self.defaultOutputQualityPercent
            }
            return Self.clampedQualityPercent(stored)
        }
        set {
            let qualityPercent = Self.clampedQualityPercent(newValue)
            defaults.set(qualityPercent, forKey: "screenshotOutputQualityPercent")
            writeLegacyOutputPreset(format: screenshotOutputFormat, qualityPercent: qualityPercent)
        }
    }

    public var screenshotOutputOptions: ScreenshotOutputOptions {
        ScreenshotOutputOptions(format: screenshotOutputFormat, quality: Double(screenshotOutputQualityPercent) / 100)
    }

    /// Never returns a format this Mac cannot encode, so the setting can't silently
    /// produce bytes that disagree with the file's extension.
    static func resolvedOutputFormat(
        stored: String?,
        legacy: ScreenshotOutputPreset?,
        isAvailable: (ScreenshotOutputFormat) -> Bool
    ) -> ScreenshotOutputFormat {
        if let stored {
            guard let value = ScreenshotOutputFormat(rawValue: stored), isAvailable(value) else { return .png }
            return value
        }
        let migrated = legacy?.outputFormat ?? .png
        return isAvailable(migrated) ? migrated : .png
    }

    private static let defaultOutputQualityPercent = 85
    /// The midpoint between the two lossy presets supported by 1.0.1 and earlier.
    private static let standardJPEGDowngradeQualityThreshold = (
        ScreenshotOutputPreset.compactJPEG.qualityPercent + ScreenshotOutputPreset.standardJPEG.qualityPercent + 1
    ) / 2

    private static func clampedQualityPercent(_ value: Int) -> Int {
        min(max(value, ScreenshotOutputFormat.qualityPercentRange.lowerBound), ScreenshotOutputFormat.qualityPercentRange.upperBound)
    }

    private func writeLegacyOutputPreset(format: ScreenshotOutputFormat, qualityPercent: Int) {
        let preset: ScreenshotOutputPreset = format == .png
            ? .losslessPNG
            : (qualityPercent < Self.standardJPEGDowngradeQualityThreshold ? .compactJPEG : .standardJPEG)
        defaults.set(preset.rawValue, forKey: "screenshotOutputPreset")
    }

    private var legacyOutputPreset: ScreenshotOutputPreset? {
        if let raw = defaults.string(forKey: "screenshotOutputPreset"),
           let preset = ScreenshotOutputPreset(rawValue: raw) {
            return preset
        }
        return screenshotFormat == .jpeg ? .standardJPEG : nil
    }

    public static let teleprompterOpacityRange: ClosedRange<Double> = 0.30...0.95
    public static let defaultTeleprompterOpacity: Double = 0.78

    @Setting("recordingFormat", default: .mp4) public var recordingFormat: RecordingFormat
    @Setting("recordingVideoCodec", default: .h264) public var recordingVideoCodec: VideoCodec
    @Setting("teleprompterText", default: "") public var teleprompterText: String
    @Setting("teleprompterFontSize", default: 24.0) public var teleprompterFontSize: Double
    @Setting("teleprompterSpeed", default: 40.0) public var teleprompterSpeed: Double
    @Setting("teleprompterOpacity", default: AppSettings.defaultTeleprompterOpacity, range: AppSettings.teleprompterOpacityRange) public var teleprompterOpacity: Double

    public func recordingProfile(for format: RecordingFormat) -> RecordingProfile {
        let initial: RecordingResolution = switch (format, exportQuality) {
        case (.mp4, .maximum): .original
        case (.mp4, .social): .hd1080
        case (.mp4, .web): .hd720
        case (.gif, .maximum): .gif1920
        case (.gif, .social): .gif1080
        case (.gif, .web): .gif720
        }
        let stored = defaults.string(forKey: "recordingResolution.\(format.rawValue)")
        let storedFPS = coercedOptionalInt("recordingFPS.\(format.rawValue)")
            ?? (format == .mp4 ? coercedOptionalInt("recordingFPS") : nil)
            ?? 0
        return RecordingProfile(
            format: format,
            resolution: stored.flatMap(RecordingResolution.init(rawValue:)) ?? initial,
            fps: storedFPS
        )
    }

    public func saveRecordingProfile(_ profile: RecordingProfile) {
        recordingFormat = profile.format
        defaults.set(profile.resolution.rawValue, forKey: "recordingResolution.\(profile.format.rawValue)")
        defaults.set(profile.fps, forKey: "recordingFPS.\(profile.format.rawValue)")
        if profile.format == .mp4 {
            defaults.set(Self.validRecordingFPS(profile.fps), forKey: "recordingFPS")
        }
    }

    @Setting("recordingSystemAudioEnabled", default: true) public var recordingSystemAudioEnabled: Bool
    @Setting("exportQuality", default: .maximum) public var exportQuality: ExportQuality
    @Setting("videoExportCodec", default: .h264) public var videoExportCodec: VideoCodec

    // MARK: Quick Access
    @Setting("quickAccessCardSize", default: .default) public var quickAccessCardSize: QuickAccessCardSize
    @Setting("quickAccessPosition", default: .bottomLeft) public var quickAccessPosition: QuickAccessPosition
    @Setting(coerced: "quickAccessFollowsPointer", notify: .quickAccessPointerFollowingChanged) public var quickAccessFollowsPointer: Bool
    @Setting("quickAccessSwipeGestures", default: true) public var quickAccessSwipeGestures: Bool
    @Setting("quickAccessCloseAfterDrag", default: true) public var quickAccessCloseAfterDrag: Bool
    @Setting("quickAccessAutoClose", default: false) public var quickAccessAutoClose: Bool
    @Setting("quickAccessAutoCloseInterval", default: 5) public var quickAccessAutoCloseInterval: Int

    // MARK: Recording
    public static let supportedRecordingFPS = [30, 60]

    /// Frames per second for video recordings. Default `30`, synchronized with `recordingFPS.mp4`.
    public var recordingFPS: Int {
        get {
            if let mp4FPS = coercedOptionalInt("recordingFPS.mp4") { return Self.validRecordingFPS(mp4FPS) }
            return Self.validRecordingFPS(coercedOptionalInt("recordingFPS") ?? 0)
        }
        set {
            let valid = Self.validRecordingFPS(newValue)
            defaults.set(valid, forKey: "recordingFPS")
            defaults.set(valid, forKey: "recordingFPS.mp4")
        }
    }

    private static func validRecordingFPS(_ fps: Int) -> Int {
        supportedRecordingFPS.contains(fps) ? fps : 30
    }

    @Setting("showCursor", default: true) public var showCursor: Bool
    @Setting("highlightClicks", default: true) public var highlightClicks: Bool
    @Setting("showKeyPressesWhileRecording", default: false) public var showKeyPressesWhileRecording: Bool
    @Setting("keyPressOverlayOffsetX") public var keyPressOverlayOffsetX: Double?
    @Setting("keyPressOverlayOffsetY") public var keyPressOverlayOffsetY: Double?
    @Setting("showCountdown", default: true) public var showCountdown: Bool
    @Setting("rememberLastRecordingArea", default: false) public var rememberLastRecordingArea: Bool
    @Setting(codable: "lastRecordingArea") public var lastRecordingArea: StoredCaptureSelection?
    @Setting("recordingMicEnabled", default: false) public var recordingMicEnabled: Bool
    @Setting("recordingMicDeviceID") public var recordingMicDeviceID: String?
    @Setting("warnAboutMutedMicrophone", default: true) public var warnAboutMutedMicrophone: Bool
    @Setting(coerced: "hideDesktopIconsWhileRecording") public var hideDesktopIconsWhileRecording: Bool
    @Setting("warnAboutLowDiskSpace", default: true) public var warnAboutLowDiskSpace: Bool

    public var recordingCompletion: RecordingCompletion {
        get {
            defaults.string(forKey: "recordingCompletion").flatMap(RecordingCompletion.init(rawValue:))
                ?? (defaults.bool(forKey: "openEditorAfterRecording") ? .edit : .preview)
        }
        set { defaults.set(newValue.rawValue, forKey: "recordingCompletion") }
    }

    @Setting("recordingAutoCopy", default: false) public var recordingAutoCopy: Bool

    // MARK: Camera
    @Setting("cameraShape", default: .circle) public var cameraShape: CameraShape
    @Setting("cameraSize", default: .medium) public var cameraSize: CameraSize
    @Setting("cameraMirror", default: true) public var cameraMirror: Bool
    @Setting("cameraCustomSizePt", default: 0) public var cameraCustomSizePt: Double
    @Setting("cameraPiPFadeOnHover", default: false, notify: .cameraPiPHoverOptionsChanged) public var cameraPiPFadeOnHover: Bool
    @Setting("cameraPiPClickThrough", default: false, notify: .cameraPiPHoverOptionsChanged) public var cameraPiPClickThrough: Bool

    // MARK: Annotation toolbar
    public static let annotationHiddenToolsKey = "annotationHiddenTools"
    public static let annotationToolOrderKey = "annotationToolOrder"

    // MARK: Screenshots
    @Setting(coerced: "quickScreenshot") public var quickScreenshot: Bool
    @Setting("dimScreenWhileSelecting", default: true) public var dimScreenWhileSelecting: Bool
    @Setting("screenshotShowPreview", default: true) public var screenshotShowPreview: Bool
    @Setting("openEditorAfterCapture", default: false) public var openEditorAfterCapture: Bool
    @Setting("screenshotAutoCopy", default: false) public var screenshotAutoCopy: Bool
    @Setting("screenshotClipboardFormat", default: .png) public var screenshotClipboardFormat: ScreenshotClipboardFormat
    @Setting("screenshotClipboardContent", default: .image) public var screenshotClipboardContent: ScreenshotClipboardContent
    @Setting("screenshotAutoSave", default: false) public var screenshotAutoSave: Bool
    @Setting("screenshotMonthlyFolders", default: false) public var screenshotMonthlyFolders: Bool

    public var screenshotFilenameTemplate: String {
        get {
            let raw = defaults.string(forKey: "screenshotFilenameTemplate") ?? FileNaming.defaultScreenshotTemplate
            return raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? FileNaming.defaultScreenshotTemplate : raw
        }
        set { defaults.set(newValue, forKey: "screenshotFilenameTemplate") }
    }

    @Setting("screenshotShowsCursor", default: false) public var screenshotShowsCursor: Bool
    @Setting("autoBeautifyScreenshots", default: false) public var autoBeautifyScreenshots: Bool
    @Setting("beautifyStyle") public var beautifyStyle: Data?
    @Setting("screenshotTimestampEnabled", default: false) public var screenshotTimestampEnabled: Bool
    @Setting("screenshotTimestampPosition", default: .bottomRight) public var screenshotTimestampPosition: ScreenshotTimestampPosition
    @Setting("screenshotTimestampFormat", default: .dateTime) public var screenshotTimestampFormat: ScreenshotTimestampFormat

    public var screenshotTimestampColorHex: String {
        get { ScreenshotTimestampOptions.normalizedColorHex(defaults.string(forKey: "screenshotTimestampColorHex") ?? "#FFFFFF") ?? "#FFFFFF" }
        set { defaults.set(ScreenshotTimestampOptions.normalizedColorHex(newValue) ?? "#FFFFFF", forKey: "screenshotTimestampColorHex") }
    }

    @Setting("screenshotTimestampFontSize", default: 14, range: ScreenshotTimestampOptions.fontSizeRange) public var screenshotTimestampFontSize: Int

    public var screenshotTimestampOptions: ScreenshotTimestampOptions {
        ScreenshotTimestampOptions(
            isEnabled: screenshotTimestampEnabled,
            position: screenshotTimestampPosition,
            format: screenshotTimestampFormat,
            colorHex: screenshotTimestampColorHex,
            fontSize: screenshotTimestampFontSize
        )
    }

    @Setting("captureWindowShadow", default: true) public var captureWindowShadow: Bool
    @Setting("showMagnifier", default: true) public var showMagnifier: Bool
    @Setting("magnifierColorFormat", default: "hex") public var magnifierColorFormat: String
    @Setting(codable: "lastCaptureSelection") public var lastCaptureSelection: StoredCaptureSelection?

    // MARK: Self-Timer
    public static let selfTimerDurationRange: ClosedRange<Int> = 1...60

    @Setting("selfTimerDuration", default: 5, range: AppSettings.selfTimerDurationRange) public var selfTimerDurationSeconds: Int
    @Setting("selfTimerPlayTickSound", default: true) public var selfTimerPlayTickSound: Bool

    public var selfTimerHUDPosition: CGPoint? {
        get {
            guard let arr = defaults.array(forKey: "selfTimerHUDPosition") as? [Double], arr.count == 2 else { return nil }
            return CGPoint(x: arr[0], y: arr[1])
        }
        set {
            if let p = newValue {
                defaults.set([Double(p.x), Double(p.y)], forKey: "selfTimerHUDPosition")
            } else {
                defaults.removeObject(forKey: "selfTimerHUDPosition")
            }
        }
    }

    // MARK: Capture Presets
    @Setting("capturePresetsEnabled", default: true) public var capturePresetsEnabled: Bool

    public var capturePreset: CapturePreset {
        get { codable(CapturePreset.self, forKey: "capturePreset") ?? .freeform }
        set {
            defaults.removeObject(forKey: "capturePresetCustomIndex")
            setCodable(newValue, forKey: "capturePreset")
        }
    }

    @Setting(codable: "customCapturePresets", default: []) public var customCapturePresets: [CapturePreset]

    public func removeCustomCapturePreset(at index: Int, matching preset: CapturePreset) {
        var presets = customCapturePresets
        guard presets.indices.contains(index), presets[index] == preset else { return }
        let selected = capturePresetChoice
        presets.remove(at: index)
        customCapturePresets = presets

        guard let selectedIndex = selected.customIndex, selectedIndex >= index else { return }
        if selectedIndex == index {
            capturePresetChoice = visiblePresetChoices.first { $0.preset == preset } ?? .freeform
        } else {
            capturePresetChoice = .init(preset: selected.preset, customIndex: selectedIndex - 1)
        }
    }

    @Setting(codable: "hiddenBuiltinPresets", default: []) public var hiddenBuiltinPresets: Set<CapturePreset>

    public var visiblePresetChoices: [CapturePreset.Choice] {
        let hidden = hiddenBuiltinPresets
        return CapturePreset.allBuiltins.filter { !hidden.contains($0) }.map { .init(preset: $0, customIndex: nil) }
            + customCapturePresets.enumerated().map { .init(preset: $0.element, customIndex: $0.offset) }
    }

    /// Keep the original value for older settings. The index disambiguates identical menu items.
    public var capturePresetChoice: CapturePreset.Choice {
        get {
            let preset = capturePreset
            let choices = visiblePresetChoices.filter { $0.preset == preset }
            if let index = defaults.object(forKey: "capturePresetCustomIndex") as? Int,
               let custom = choices.first(where: { $0.customIndex == index }) ?? choices.first(where: { !$0.isBuiltIn }) {
                return custom
            }
            return choices.first ?? .init(preset: preset, customIndex: nil)
        }
        set {
            defaults.set(newValue.customIndex, forKey: "capturePresetCustomIndex")
            setCodable(newValue.preset, forKey: "capturePreset")
        }
    }

    /// Extra key that, with Shift, grows a 1:1 selection from the click center.
    public var squareCenterLockShortcut: SquareCenterLockShortcut {
        get {
            SquareCenterLockShortcut(
                storedKeyCode: defaults.object(forKey: "squareCenterLockKeyCode") as? Int,
                storedDisplayCharacter: defaults.string(forKey: "squareCenterLockDisplayCharacter")
            )
        }
        set {
            defaults.set(Int(newValue.keyCode), forKey: "squareCenterLockKeyCode")
            defaults.set(newValue.displayCharacter, forKey: "squareCenterLockDisplayCharacter")
        }
    }

    // MARK: OCR
    @Setting("ocrKeepLineBreaks", default: true) public var ocrKeepLineBreaks: Bool
    @Setting("ocrDetectLinks", default: true) public var ocrDetectLinks: Bool
    @Setting("ocrOnboardingShown", default: false) public var ocrOnboardingShown: Bool

    // MARK: Translation
    public var translationTargetLanguage: String {
        get { defaults.string(forKey: "translationTargetLanguage") ?? Self.systemDefaultLanguage() }
        set { defaults.set(newValue, forKey: "translationTargetLanguage") }
    }

    public var translationProvider: TranslationProviderKind {
        get { defaults.string(forKey: "translationProvider").flatMap(TranslationProviderKind.init(rawValue:)) ?? .apple }
        set {
            migrateLegacyTranslationProviderSettingsIfNeeded()
            defaults.set(newValue.rawValue, forKey: "translationProvider")
        }
    }

    public var translationProviderModel: String {
        get { translationProviderField("model", default: translationProvider.defaultModel) }
        set { setTranslationProviderField(newValue, for: "model") }
    }

    public var translationProviderEndpoint: String {
        get { translationProviderField("endpoint", default: translationProvider.defaultEndpoint) }
        set { setTranslationProviderField(newValue, for: "endpoint") }
    }

    private func translationProviderSettingKey(_ field: String) -> String {
        "translationProvider.\(translationProvider.rawValue).\(field)"
    }

    private func translationProviderField(_ field: String, default fallback: String) -> String {
        migrateLegacyTranslationProviderSettingsIfNeeded()
        return defaults.string(forKey: translationProviderSettingKey(field)) ?? fallback
    }

    private func setTranslationProviderField(_ value: String, for field: String) {
        migrateLegacyTranslationProviderSettingsIfNeeded()
        defaults.set(value, forKey: translationProviderSettingKey(field))
    }

    private func migrateLegacyTranslationProviderSettingsIfNeeded() {
        let migrationKey = "translationProviderSettingsMigrated"
        guard !defaults.bool(forKey: migrationKey) else { return }
        if let model = defaults.string(forKey: "translationProviderModel") {
            defaults.set(model, forKey: translationProviderSettingKey("model"))
        }
        if let endpoint = defaults.string(forKey: "translationProviderEndpoint") {
            defaults.set(endpoint, forKey: translationProviderSettingKey("endpoint"))
        }
        defaults.set(true, forKey: migrationKey)
    }

    @Setting("translationAutoCopy", default: true) public var translationAutoCopy: Bool
    @Setting("translationShowOriginal", default: true) public var translationShowOriginal: Bool
    @Setting("translationCardPosition", default: .centerScreen) public var translationCardPosition: TranslationCardPosition
    @Setting("translationAutoDismiss", default: .manual) public var translationAutoDismiss: TranslationAutoDismiss
    @Setting("translationAutoDismissDelay", default: 10) public var translationAutoDismissDelay: TimeInterval
    @Setting("translationOnboardingShown", default: false) public var translationOnboardingShown: Bool

    public static let translationKeychainService = "com.awesomemacapps.capso.translation"

    public static func translationAPIKey(
        for provider: TranslationProviderKind,
        keychainService: String = translationKeychainService
    ) -> String? {
        try? KeychainHelper(service: keychainService).get(account: provider.rawValue)
    }

    public func translationAPIKey(for provider: TranslationProviderKind) -> String? {
        Self.translationAPIKey(for: provider)
    }

    public func translationAPIKey() -> String? {
        translationAPIKey(for: translationProvider)
    }

    public static func setTranslationAPIKey(
        _ value: String?,
        for provider: TranslationProviderKind,
        keychainService: String = translationKeychainService
    ) throws {
        let keychain = KeychainHelper(service: keychainService)
        let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if trimmed.isEmpty {
            try keychain.delete(account: provider.rawValue)
        } else {
            try keychain.set(trimmed, account: provider.rawValue)
        }
    }

    public func setTranslationAPIKey(_ value: String?, for provider: TranslationProviderKind) throws {
        try Self.setTranslationAPIKey(value, for: provider)
    }

    public func setTranslationAPIKey(_ value: String?) throws {
        try setTranslationAPIKey(value, for: translationProvider)
    }

    private static let traditionalChineseRegions: Set<String> = ["TW", "HK", "MO"]
    private static let supportedSystemLanguages: Set<String> = [
        "ar", "de", "en", "es", "fr", "hi", "id", "it", "ja", "ko", "nl", "pl", "ru", "tr", "uk"
    ]

    /// Chosen at first launch; falls back to English for unsupported locales.
    private static func systemDefaultLanguage() -> String {
        let locale = Locale.current
        guard let code = locale.language.languageCode?.identifier else { return "en" }
        if code == "zh" {
            let script = locale.language.script?.identifier
            let region = locale.region?.identifier
            let isTraditional = script == "Hant"
                || (script == nil && region.map(traditionalChineseRegions.contains) == true)
            return isTraditional ? "zh-Hant" : "zh-Hans"
        }
        if code == "pt" { return "pt-BR" }
        return supportedSystemLanguages.contains(code) ? code : "en"
    }

    // MARK: Export Location
    public var exportLocation: URL { defaults.url(forKey: "exportLocation") ?? Self.defaultDesktopURL }
    public func setExportLocation(_ url: URL) { defaults.set(url, forKey: "exportLocation") }
    @Setting("openedImageSaveBehavior", default: .ask) public var openedImageSaveBehavior: OpenedImageSaveBehavior

    // MARK: Cloud Share
    @Setting("cloudShareProvider") public var cloudShareProvider: String?
    @Setting("cloudShareURLPrefix") public var cloudShareURLPrefix: String?
    @Setting("cloudShareAccountID") public var cloudShareAccountID: String?
    @Setting("cloudShareBucket") public var cloudShareBucket: String?
    @Setting("cloudShareRegion") public var cloudShareRegion: String?
    @Setting("cloudShareEndpoint") public var cloudShareEndpoint: String?
    @Setting("cloudSharePathPrefix") public var cloudSharePathPrefix: String?
    @Setting("cloudShareAutoUploadEnabled", default: false) public var cloudShareAutoUploadEnabled: Bool
    @Setting(coerced: "cloudShareCopyLinkWhenUploadStarts") public var cloudShareCopyLinkWhenUploadStarts: Bool

    public var isCloudShareConfigured: Bool {
        guard let provider = cloudShareProvider, cloudShareURLPrefix != nil, cloudShareBucket != nil else { return false }
        switch provider {
        case "r2": return cloudShareAccountID != nil
        case "s3", "tencentCOS", "aliyunOSS": return cloudShareRegion != nil
        default: return false
        }
    }

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        let cache = self.codableCache
        // Observe with `object: nil` so distinct `UserDefaults(suiteName:)` handles pointing at
        // the same suite invalidate cached Codable reads without leaking values across suites.
        self.defaultsChangeObserver = NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification,
            object: nil,
            queue: nil
        ) { _ in
            cache.withLock { $0.invalidateAll() }
        }
    }

    deinit { NotificationCenter.default.removeObserver(defaultsChangeObserver) }

    public func observeDefaultsChanges(
        _ handler: @escaping @MainActor @Sendable () -> Void
    ) -> DefaultsObservationToken {
        let observer = NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification,
            object: defaults,
            queue: nil
        ) { _ in
            if Thread.isMainThread { MainActor.assumeIsolated { handler() } }
            else { Task { @MainActor in handler() } }
        }
        return DefaultsObservationToken(observer: observer)
    }
}

/// Self-cancelling handle returned by ``AppSettings/observeDefaultsChanges(_:)``.
public final class DefaultsObservationToken: @unchecked Sendable {
    private let lock = NSLock()
    private var observer: NSObjectProtocol?

    init(observer: NSObjectProtocol) { self.observer = observer }

    public func invalidate() {
        let token = lock.withLock { () -> NSObjectProtocol? in
            let existing = observer
            observer = nil
            return existing
        }
        if let token { NotificationCenter.default.removeObserver(token) }
    }

    deinit { invalidate() }
}

// MARK: - Live settings notifications

public extension Notification.Name {
    static let cameraPiPHoverOptionsChanged = Notification.Name("cameraPiPHoverOptionsChanged")
    static let quickAccessPointerFollowingChanged = Notification.Name("quickAccessPointerFollowingChanged")
}
