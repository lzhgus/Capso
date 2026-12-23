import Foundation
import CoreGraphics
import os

// MARK: - Enums

public enum ScreenshotFormat: String, CaseIterable, Sendable {
    case png
    case jpeg
}

public enum ScreenshotClipboardFormat: String, CaseIterable, Sendable {
    case png
    case jpeg
    case tiff
}

public enum ScreenshotClipboardContent: String, CaseIterable, Sendable {
    case image
    case filePath
}

/// The still-image format screenshots are written in.
public enum ScreenshotOutputFormat: String, CaseIterable, Sendable {
    case png
    case jpeg
    case heic

    public static let qualityPercentRange: ClosedRange<Int> = 30...100

    public init?(_ fileFormat: FileFormat) {
        switch fileFormat {
        case .png:
            self = .png
        case .jpeg:
            self = .jpeg
        case .heic:
            self = .heic
        case .mp4, .gif, .mov:
            return nil
        }
    }

    public var fileFormat: FileFormat {
        switch self {
        case .png:
            return .png
        case .jpeg:
            return .jpeg
        case .heic:
            return .heic
        }
    }

    public var isLossy: Bool {
        self != .png
    }

    public var mimeType: String {
        fileFormat.contentType.preferredMIMEType ?? "image/png"
    }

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
    case losslessPNG
    case standardJPEG
    case compactJPEG

    public var fileFormat: FileFormat {
        switch self {
        case .losslessPNG:
            return .png
        case .standardJPEG, .compactJPEG:
            return .jpeg
        }
    }

    public var jpegQuality: Double? {
        switch self {
        case .losslessPNG:
            return nil
        case .standardJPEG:
            return 0.85
        case .compactJPEG:
            return 0.70
        }
    }

    var outputFormat: ScreenshotOutputFormat {
        switch self {
        case .losslessPNG:
            return .png
        case .standardJPEG, .compactJPEG:
            return .jpeg
        }
    }

    var qualityPercent: Int {
        switch self {
        case .losslessPNG, .standardJPEG:
            return 85
        case .compactJPEG:
            return 70
        }
    }
}

public enum QuickAccessCardSize: String, CaseIterable, Sendable {
    case small
    case `default`
}

public enum QuickAccessPosition: String, CaseIterable, Sendable {
    case bottomLeft
    case centerScreen
    case bottomRight
}

public enum RecordingFormat: String, CaseIterable, Sendable {
    case mp4
    case gif
}

/// What Save does when annotating a file opened from disk (vs. a fresh capture).
public enum OpenedImageSaveBehavior: String, CaseIterable, Sendable {
    /// Prompt every time with "Overwrite Original" / "Save as New Copy".
    case ask
    /// Always overwrite the original file, preserving its format.
    case overwrite
    /// Always save a new file, exactly like a fresh capture.
    case copy
}

public enum TranslationCardPosition: String, CaseIterable, Sendable {
    case belowSelection
    case centerScreen
    case rememberLast
}

public enum TranslationAutoDismiss: String, CaseIterable, Sendable {
    case manual
    case clickOutside
    case afterDelay
}

public enum TranslationProviderKind: String, CaseIterable, Sendable {
    case apple
    case openAICompatible
    case deepSeek
    case openRouter
    case deepL
    case googleCloud
    case custom

    public var displayName: String {
        descriptor.displayName
    }

    public var defaultEndpoint: String {
        descriptor.defaultEndpoint
    }

    /// DeepL uses an empty default until its API key determines the plan.
    public func resolvedEndpoint(_ configured: String) -> String {
        guard supportsEndpoint else { return "" }
        let endpoint = configured.trimmingCharacters(in: .whitespacesAndNewlines)
        return endpoint.isEmpty ? defaultEndpoint : endpoint
    }

    public var defaultModel: String {
        descriptor.defaultModel
    }

    public var requiresAPIKey: Bool {
        descriptor.showsAPIKey
    }

    public var supportsModel: Bool {
        descriptor.supportsModel
    }

    public var supportsEndpoint: Bool {
        descriptor.supportsEndpoint
    }

    public var supportsStreaming: Bool {
        descriptor.supportsStreaming
    }

    public var connectionSummary: String {
        descriptor.connectionSummary
    }

    private var descriptor: TranslationProviderDescriptor {
        switch self {
        case .apple:
            return TranslationProviderDescriptor(
                displayName: "Apple Translation",
                connectionSummary: "On-device · High-fidelity when available"
            )
        case .openAICompatible:
            return TranslationProviderDescriptor(
                displayName: "OpenAI",
                defaultEndpoint: "https://api.openai.com/v1/chat/completions",
                defaultModel: "gpt-4o-mini",
                showsAPIKey: true,
                supportsModel: true,
                supportsEndpoint: true,
                supportsStreaming: true,
                connectionSummary: "Cloud API · Streaming"
            )
        case .deepSeek:
            return TranslationProviderDescriptor(
                displayName: "DeepSeek",
                defaultEndpoint: "https://api.deepseek.com/chat/completions",
                defaultModel: "deepseek-v4-flash",
                showsAPIKey: true,
                supportsModel: true,
                supportsEndpoint: true,
                supportsStreaming: true,
                connectionSummary: "Cloud API · Streaming"
            )
        case .openRouter:
            return TranslationProviderDescriptor(
                displayName: "OpenRouter",
                defaultEndpoint: "https://openrouter.ai/api/v1/chat/completions",
                defaultModel: "openrouter/auto",
                showsAPIKey: true,
                supportsModel: true,
                supportsEndpoint: true,
                supportsStreaming: true,
                connectionSummary: "Cloud API · Streaming"
            )
        case .deepL:
            return TranslationProviderDescriptor(
                displayName: "DeepL",
                showsAPIKey: true,
                supportsEndpoint: true,
                connectionSummary: "Cloud API · Complete response"
            )
        case .googleCloud:
            return TranslationProviderDescriptor(
                displayName: "Google Cloud",
                defaultEndpoint: "https://translation.googleapis.com/language/translate/v2",
                showsAPIKey: true,
                supportsEndpoint: true,
                connectionSummary: "Cloud API · Complete response"
            )
        case .custom:
            return TranslationProviderDescriptor(
                displayName: "Custom",
                showsAPIKey: true,
                supportsModel: true,
                supportsEndpoint: true,
                connectionSummary: "Configured endpoint · Complete response"
            )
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

public enum ExportQuality: String, CaseIterable, Sendable {
    case maximum
    case social
    case web
}

public enum CameraShape: String, CaseIterable, Sendable {
    case circle
    case square     // 1:1 with rounded corners
    case landscape  // 16:9
    case portrait   // 9:16

    /// Aspect ratio (width / height) for this shape.
    public var aspectRatio: CGFloat {
        switch self {
        case .circle, .square: return 1.0
        case .landscape: return 16.0 / 9.0
        case .portrait: return 9.0 / 16.0
        }
    }
}

/// The most recent capture, persisted so the user can replay it via the
/// "Capture Previous Area" global shortcut. Each case carries the
/// `CGDirectDisplayID` of the display the capture targeted.
///
/// Window mode is intentionally excluded. A saved `CGWindowID` is fragile:
/// the underlying window can move (Stage Manager, full-screen toggle,
/// virtual desktop), be reassigned to a different window after close, or
/// have its rendered size changed by the system out from under us. Replay
/// would silently produce a result that doesn't match the original capture.
/// Replay is limited to area and fullscreen, which are anchored to display
/// geometry rather than to a particular live window instance.
public enum StoredCaptureSelection: Codable, Sendable, Equatable {
    case area(x: Double, y: Double, width: Double, height: Double, screenID: UInt32)
    case fullscreen(screenID: UInt32)

    /// Convenience constructor flattening a `CGRect` into the case's fields.
    public static func area(rect: CGRect, screenID: UInt32) -> StoredCaptureSelection {
        .area(
            x: Double(rect.origin.x),
            y: Double(rect.origin.y),
            width: Double(rect.size.width),
            height: Double(rect.size.height),
            screenID: screenID
        )
    }
}

public enum CameraSize: String, CaseIterable, Sendable {
    case small   // 100pt shorter dimension
    case medium  // 150pt
    case large   // 220pt

    /// Length of the shorter dimension in points.
    public var shorterDimension: CGFloat {
        switch self {
        case .small: return 100
        case .medium: return 150
        case .large: return 220
        }
    }
}

// MARK: - AppSettings

/// Holds every user-configurable setting with sensible defaults.
/// Backed by `UserDefaults` so all settings are persisted automatically.
/// Pass a custom `UserDefaults` suite (e.g. `UserDefaults(suiteName: "test")`) in tests
/// to avoid polluting real user preferences.
public final class AppSettings: @unchecked Sendable {
    private let defaults: UserDefaults

    /// Notification-invalidated in-memory snapshot cache covering hot primitive
    /// (`Bool`/`Int`/`Double`/`String`/`URL`) and JSON-encoded `Codable`
    /// preferences. Guarded by `OSAllocatedUnfairLock` and automatically cleared
    /// on local writes and any `UserDefaults.didChangeNotification` (`object: nil`)
    /// so distinct `UserDefaults(suiteName:)` handles pointing at the same suite
    /// never observe stale cached values.
    private struct CachedOptional<Value: Sendable>: Sendable {
        let value: Value?
    }

    private struct CacheState: Sendable {
        var generation: UInt64 = 0
        var objectBools: [String: CachedOptional<Bool>] = [:]
        var coercedBools: [String: Bool] = [:]
        var objectInts: [String: CachedOptional<Int>] = [:]
        var coercedInts: [String: CachedOptional<Int>] = [:]
        var objectDoubles: [String: CachedOptional<Double>] = [:]
        var coercedDoubles: [String: CachedOptional<Double>] = [:]
        var strings: [String: CachedOptional<String>] = [:]
        var urls: [String: CachedOptional<URL>] = [:]
        var codables: [String: CachedOptional<any Sendable>] = [:]

        mutating func invalidateAll() {
            generation &+= 1
            objectBools.removeAll(keepingCapacity: true)
            coercedBools.removeAll(keepingCapacity: true)
            objectInts.removeAll(keepingCapacity: true)
            coercedInts.removeAll(keepingCapacity: true)
            objectDoubles.removeAll(keepingCapacity: true)
            coercedDoubles.removeAll(keepingCapacity: true)
            strings.removeAll(keepingCapacity: true)
            urls.removeAll(keepingCapacity: true)
            codables.removeAll(keepingCapacity: true)
        }

        mutating func invalidateKey(_ key: String) {
            generation &+= 1
            objectBools.removeValue(forKey: key)
            coercedBools.removeValue(forKey: key)
            objectInts.removeValue(forKey: key)
            coercedInts.removeValue(forKey: key)
            objectDoubles.removeValue(forKey: key)
            coercedDoubles.removeValue(forKey: key)
            strings.removeValue(forKey: key)
            urls.removeValue(forKey: key)
            codables.removeValue(forKey: key)
        }
    }

    private static let defaultDesktopURL: URL =
        FileManager.default.urls(for: .desktopDirectory, in: .userDomainMask).first!

    private let cache = OSAllocatedUnfairLock<CacheState>(initialState: CacheState())
    private nonisolated(unsafe) let defaultsChangeObserver: NSObjectProtocol

    private func writeDefault(forKey key: String, _ mutation: () -> Void) {
        cache.withLock { $0.invalidateKey(key) }
        mutation()
        cache.withLock { $0.invalidateKey(key) }
    }

    private func setBool(_ value: Bool, forKey key: String) {
        writeDefault(forKey: key) {
            defaults.set(value, forKey: key)
        }
    }

    private func setInt(_ value: Int, forKey key: String) {
        writeDefault(forKey: key) {
            defaults.set(value, forKey: key)
        }
    }

    private func setOptionalInt(_ value: Int?, forKey key: String) {
        writeDefault(forKey: key) {
            defaults.set(value, forKey: key)
        }
    }

    private func setDouble(_ value: Double, forKey key: String) {
        writeDefault(forKey: key) {
            defaults.set(value, forKey: key)
        }
    }

    private func setString(_ value: String?, forKey key: String) {
        writeDefault(forKey: key) {
            defaults.set(value, forKey: key)
        }
    }

    private func removeDefault(forKey key: String) {
        writeDefault(forKey: key) {
            defaults.removeObject(forKey: key)
        }
    }

    private func bool(_ key: String, default defaultValue: Bool) -> Bool {
        let lookup: (hit: Bool, value: Bool?, generation: UInt64) = cache.withLock { state in
            if let entry = state.objectBools[key] {
                return (true, entry.value, state.generation)
            }
            return (false, nil, state.generation)
        }
        if lookup.hit {
            return lookup.value ?? defaultValue
        }
        let fresh = defaults.object(forKey: key) as? Bool
        cache.withLock { state in
            if state.generation == lookup.generation {
                state.objectBools[key] = CachedOptional(value: fresh)
            }
        }
        return fresh ?? defaultValue
    }

    private func coercedBool(_ key: String) -> Bool {
        let lookup: (hit: Bool, value: Bool, generation: UInt64) = cache.withLock { state in
            if let entry = state.coercedBools[key] {
                return (true, entry, state.generation)
            }
            return (false, false, state.generation)
        }
        if lookup.hit {
            return lookup.value
        }
        let fresh = defaults.bool(forKey: key)
        cache.withLock { state in
            if state.generation == lookup.generation {
                state.coercedBools[key] = fresh
            }
        }
        return fresh
    }

    private func optionalInt(_ key: String) -> Int? {
        let lookup: (hit: Bool, value: Int?, generation: UInt64) = cache.withLock { state in
            if let entry = state.objectInts[key] {
                return (true, entry.value, state.generation)
            }
            return (false, nil, state.generation)
        }
        if lookup.hit {
            return lookup.value
        }
        let fresh = defaults.object(forKey: key) as? Int
        cache.withLock { state in
            if state.generation == lookup.generation {
                state.objectInts[key] = CachedOptional(value: fresh)
            }
        }
        return fresh
    }

    private func coercedOptionalInt(_ key: String) -> Int? {
        let lookup: (hit: Bool, value: Int?, generation: UInt64) = cache.withLock { state in
            if let entry = state.coercedInts[key] {
                return (true, entry.value, state.generation)
            }
            return (false, nil, state.generation)
        }
        if lookup.hit {
            return lookup.value
        }
        let fresh: Int? = defaults.object(forKey: key) != nil ? defaults.integer(forKey: key) : nil
        cache.withLock { state in
            if state.generation == lookup.generation {
                state.coercedInts[key] = CachedOptional(value: fresh)
            }
        }
        return fresh
    }

    private func double(_ key: String, default defaultValue: Double) -> Double {
        let lookup: (hit: Bool, value: Double?, generation: UInt64) = cache.withLock { state in
            if let entry = state.objectDoubles[key] {
                return (true, entry.value, state.generation)
            }
            return (false, nil, state.generation)
        }
        if lookup.hit {
            return lookup.value ?? defaultValue
        }
        let fresh = defaults.object(forKey: key) as? Double
        cache.withLock { state in
            if state.generation == lookup.generation {
                state.objectDoubles[key] = CachedOptional(value: fresh)
            }
        }
        return fresh ?? defaultValue
    }

    private func string(_ key: String) -> String? {
        let lookup: (hit: Bool, value: String?, generation: UInt64) = cache.withLock { state in
            if let entry = state.strings[key] {
                return (true, entry.value, state.generation)
            }
            return (false, nil, state.generation)
        }
        if lookup.hit {
            return lookup.value
        }
        let fresh = defaults.string(forKey: key)
        cache.withLock { state in
            if state.generation == lookup.generation {
                state.strings[key] = CachedOptional(value: fresh)
            }
        }
        return fresh
    }

    private func cachedURL(_ key: String) -> URL? {
        let lookup: (hit: Bool, value: URL?, generation: UInt64) = cache.withLock { state in
            if let entry = state.urls[key] {
                return (true, entry.value, state.generation)
            }
            return (false, nil, state.generation)
        }
        if lookup.hit {
            return lookup.value
        }
        let fresh = defaults.url(forKey: key)
        cache.withLock { state in
            if state.generation == lookup.generation {
                state.urls[key] = CachedOptional(value: fresh)
            }
        }
        return fresh
    }

    private func enumValue<T: RawRepresentable>(_ key: String, default defaultValue: T) -> T where T.RawValue == String {
        string(key).flatMap(T.init(rawValue:)) ?? defaultValue
    }

    private func codable<T: Decodable & Sendable>(_ type: T.Type, forKey key: String) -> T? {
        let lookup: (hit: Bool, value: T?, generation: UInt64) = cache.withLock { state in
            if let entry = state.codables[key] {
                return (true, entry.value as? T, state.generation)
            }
            return (false, nil, state.generation)
        }
        if lookup.hit {
            return lookup.value
        }
        let decoded: T? = defaults.data(forKey: key).flatMap { try? JSONDecoder().decode(type, from: $0) }
        cache.withLock { state in
            if state.generation == lookup.generation {
                state.codables[key] = CachedOptional(value: decoded)
            }
        }
        return decoded
    }

    private func setCodable<T: Encodable & Sendable>(_ value: T?, forKey key: String) {
        if let value, let data = try? JSONEncoder().encode(value) {
            writeDefault(forKey: key) {
                defaults.set(data, forKey: key)
            }
        } else {
            removeDefault(forKey: key)
        }
    }

    private func optionalDouble(_ key: String) -> Double? {
        let lookup: (hit: Bool, value: Double?, generation: UInt64) = cache.withLock { state in
            if let entry = state.coercedDoubles[key] {
                return (true, entry.value, state.generation)
            }
            return (false, nil, state.generation)
        }
        if lookup.hit {
            return lookup.value
        }
        let fresh: Double? = defaults.object(forKey: key) != nil ? defaults.double(forKey: key) : nil
        cache.withLock { state in
            if state.generation == lookup.generation {
                state.coercedDoubles[key] = CachedOptional(value: fresh)
            }
        }
        return fresh
    }

    private func setOptionalDouble(_ value: Double?, forKey key: String) {
        if let value {
            setDouble(value, forKey: key)
        } else {
            removeDefault(forKey: key)
        }
    }

    private func clampedInt(_ key: String, default defaultValue: Int, range: ClosedRange<Int>) -> Int {
        let raw = optionalInt(key) ?? defaultValue
        return min(max(raw, range.lowerBound), range.upperBound)
    }

    private func setClampedInt(_ value: Int, forKey key: String, range: ClosedRange<Int>) {
        setInt(min(max(value, range.lowerBound), range.upperBound), forKey: key)
    }

    // MARK: General
    public var playShutterSound: Bool {
        get { bool("playShutterSound", default: true) }
        set { setBool(newValue, forKey: "playShutterSound") }
    }

    public var showMenuBarIcon: Bool {
        get { bool("showMenuBarIcon", default: true) }
        set { setBool(newValue, forKey: "showMenuBarIcon") }
    }

    /// What a left click on the menu bar icon does. Shows the menu by default.
    public var menuBarLeftClickAction: MenuBarClickAction {
        get { MenuBarClickAction(storedValue: string("menuBarLeftClickAction")) }
        set { setString(newValue.rawValue, forKey: "menuBarLeftClickAction") }
    }

    /// What a right click (or Control-click) on the menu bar icon does.
    /// Shows the menu by default.
    public var menuBarRightClickAction: MenuBarClickAction {
        get { MenuBarClickAction(storedValue: string("menuBarRightClickAction")) }
        set { setString(newValue.rawValue, forKey: "menuBarRightClickAction") }
    }

    public var diagnosticLoggingEnabled: Bool {
        get { bool("diagnosticLoggingEnabled", default: false) }
        set { setBool(newValue, forKey: "diagnosticLoggingEnabled") }
    }

    public var automationURLsEnabled: Bool {
        get { bool("automationURLsEnabled", default: false) }
        set { setBool(newValue, forKey: "automationURLsEnabled") }
    }

    /// Whether the user has already answered the prompt shown the first time
    /// another app sends a `capso://` command while Automation URLs are off.
    public var automationURLsAsked: Bool {
        get { coercedBool("automationURLsAsked") }
        set { setBool(newValue, forKey: "automationURLsAsked") }
    }

    public var offlineMode: Bool {
        get { coercedBool(NetworkPolicy.defaultsKey) }
        set {
            guard !isOfflineModeManaged else { return }
            setBool(newValue, forKey: NetworkPolicy.defaultsKey)
        }
    }

    public var isOfflineModeManaged: Bool {
        defaults.objectIsForced(forKey: NetworkPolicy.defaultsKey)
    }

    // MARK: Export
    public var screenshotFormat: ScreenshotFormat {
        get { enumValue("screenshotFormat", default: .png) }
        set { setString(newValue.rawValue, forKey: "screenshotFormat") }
    }

    public var screenshotOutputFormat: ScreenshotOutputFormat {
        get {
            Self.resolvedOutputFormat(
                stored: string("screenshotOutputFormat"),
                legacy: legacyOutputPreset,
                isAvailable: { $0.isAvailable }
            )
        }
        set {
            let qualityPercent = screenshotOutputQualityPercent
            if optionalInt("screenshotOutputQualityPercent") == nil {
                setInt(qualityPercent, forKey: "screenshotOutputQualityPercent")
            }
            setString(newValue.rawValue, forKey: "screenshotOutputFormat")
            writeLegacyOutputPreset(format: newValue, qualityPercent: qualityPercent)
            screenshotFormat = newValue == .png ? .png : .jpeg
        }
    }

    public var screenshotOutputQualityPercent: Int {
        get {
            guard let stored = optionalInt("screenshotOutputQualityPercent") else {
                return legacyOutputPreset?.qualityPercent ?? Self.defaultOutputQualityPercent
            }
            return Self.clampedQualityPercent(stored)
        }
        set {
            let qualityPercent = Self.clampedQualityPercent(newValue)
            setInt(qualityPercent, forKey: "screenshotOutputQualityPercent")
            writeLegacyOutputPreset(
                format: screenshotOutputFormat,
                qualityPercent: qualityPercent
            )
        }
    }

    public var screenshotOutputOptions: ScreenshotOutputOptions {
        ScreenshotOutputOptions(
            format: screenshotOutputFormat,
            quality: Double(screenshotOutputQualityPercent) / 100
        )
    }

    /// Never returns a format this Mac cannot encode, so the setting can't silently
    /// produce bytes that disagree with the file's extension.
    static func resolvedOutputFormat(
        stored: String?,
        legacy: ScreenshotOutputPreset?,
        isAvailable: (ScreenshotOutputFormat) -> Bool
    ) -> ScreenshotOutputFormat {
        if let stored {
            guard let value = ScreenshotOutputFormat(rawValue: stored), isAvailable(value) else {
                return .png
            }
            return value
        }
        let migrated = legacy?.outputFormat ?? .png
        return isAvailable(migrated) ? migrated : .png
    }

    private static let defaultOutputQualityPercent = 85

    private static func clampedQualityPercent(_ value: Int) -> Int {
        min(
            max(value, ScreenshotOutputFormat.qualityPercentRange.lowerBound),
            ScreenshotOutputFormat.qualityPercentRange.upperBound
        )
    }

    private static func downgradeOutputPreset(
        format: ScreenshotOutputFormat,
        qualityPercent: Int
    ) -> ScreenshotOutputPreset {
        guard format != .png else { return .losslessPNG }
        return qualityPercent < standardJPEGDowngradeQualityThreshold
            ? .compactJPEG
            : .standardJPEG
    }

    /// The midpoint between the two lossy presets supported by 1.0.1 and earlier.
    private static let standardJPEGDowngradeQualityThreshold = (
        ScreenshotOutputPreset.compactJPEG.qualityPercent
            + ScreenshotOutputPreset.standardJPEG.qualityPercent
            + 1
    ) / 2

    private func writeLegacyOutputPreset(
        format: ScreenshotOutputFormat,
        qualityPercent: Int
    ) {
        setString(
            Self.downgradeOutputPreset(format: format, qualityPercent: qualityPercent).rawValue,
            forKey: "screenshotOutputPreset"
        )
    }

    /// Defaults written by 1.0.1 and earlier, also maintained as a downgrade projection.
    private var legacyOutputPreset: ScreenshotOutputPreset? {
        if let raw = string("screenshotOutputPreset"),
           let preset = ScreenshotOutputPreset(rawValue: raw) {
            return preset
        }
        return screenshotFormat == .jpeg ? .standardJPEG : nil
    }

    public var recordingFormat: RecordingFormat {
        get { enumValue("recordingFormat", default: .mp4) }
        set { setString(newValue.rawValue, forKey: "recordingFormat") }
    }

    public var recordingVideoCodec: VideoCodec {
        get { enumValue("recordingVideoCodec", default: .h264) }
        set { setString(newValue.rawValue, forKey: "recordingVideoCodec") }
    }

    public var teleprompterText: String {
        get { string("teleprompterText") ?? "" }
        set { setString(newValue, forKey: "teleprompterText") }
    }

    public var teleprompterFontSize: Double {
        get { double("teleprompterFontSize", default: 24.0) }
        set { setDouble(newValue, forKey: "teleprompterFontSize") }
    }

    public var teleprompterSpeed: Double {
        get { double("teleprompterSpeed", default: 40.0) }
        set { setDouble(newValue, forKey: "teleprompterSpeed") }
    }

    public func recordingProfile(for format: RecordingFormat) -> RecordingProfile {
        let initial: RecordingResolution = switch (format, exportQuality) {
        case (.mp4, .maximum): .original
        case (.mp4, .social): .hd1080
        case (.mp4, .web): .hd720
        case (.gif, .maximum): .gif1920
        case (.gif, .social): .gif1080
        case (.gif, .web): .gif720
        }
        let stored = string("recordingResolution.\(format.rawValue)")
        let fpsKey = "recordingFPS.\(format.rawValue)"
        let storedFPS: Int
        if let perFormatFPS = coercedOptionalInt(fpsKey) {
            storedFPS = perFormatFPS
        } else if format == .mp4, let legacyFPS = coercedOptionalInt("recordingFPS") {
            storedFPS = legacyFPS
        } else {
            storedFPS = 0
        }
        return RecordingProfile(
            format: format,
            resolution: stored.flatMap(RecordingResolution.init(rawValue:)) ?? initial,
            fps: storedFPS
        )
    }

    public func saveRecordingProfile(_ profile: RecordingProfile) {
        recordingFormat = profile.format
        setString(profile.resolution.rawValue, forKey: "recordingResolution.\(profile.format.rawValue)")
        setInt(profile.fps, forKey: "recordingFPS.\(profile.format.rawValue)")
        if profile.format == .mp4 {
            setInt(Self.validRecordingFPS(profile.fps), forKey: "recordingFPS")
        }
    }

    public var recordingSystemAudioEnabled: Bool {
        get { bool("recordingSystemAudioEnabled", default: true) }
        set { setBool(newValue, forKey: "recordingSystemAudioEnabled") }
    }

    public var exportQuality: ExportQuality {
        get { enumValue("exportQuality", default: .maximum) }
        set { setString(newValue.rawValue, forKey: "exportQuality") }
    }

    public var videoExportCodec: VideoCodec {
        get { enumValue("videoExportCodec", default: .h264) }
        set { setString(newValue.rawValue, forKey: "videoExportCodec") }
    }

    // MARK: Quick Access
    public var quickAccessCardSize: QuickAccessCardSize {
        get { enumValue("quickAccessCardSize", default: .default) }
        set { setString(newValue.rawValue, forKey: "quickAccessCardSize") }
    }

    public var quickAccessPosition: QuickAccessPosition {
        get { enumValue("quickAccessPosition", default: .bottomLeft) }
        set { setString(newValue.rawValue, forKey: "quickAccessPosition") }
    }

    public var quickAccessFollowsPointer: Bool {
        get { coercedBool("quickAccessFollowsPointer") }
        set {
            guard quickAccessFollowsPointer != newValue else { return }
            setBool(newValue, forKey: "quickAccessFollowsPointer")
            NotificationCenter.default.post(name: .quickAccessPointerFollowingChanged, object: self)
        }
    }

    /// Two-finger trackpad swipes over a preview. Default `true`.
    public var quickAccessSwipeGestures: Bool {
        get { defaults.object(forKey: "quickAccessSwipeGestures") as? Bool ?? true }
        set { defaults.set(newValue, forKey: "quickAccessSwipeGestures") }
    }

    /// Close the preview once its file has been dropped into another app. Default `true`.
    public var quickAccessCloseAfterDrag: Bool {
        get { bool("quickAccessCloseAfterDrag", default: true) }
        set { setBool(newValue, forKey: "quickAccessCloseAfterDrag") }
    }

    public var quickAccessAutoClose: Bool {
        get { bool("quickAccessAutoClose", default: false) }
        set { setBool(newValue, forKey: "quickAccessAutoClose") }
    }

    public var quickAccessAutoCloseInterval: Int {
        get { optionalInt("quickAccessAutoCloseInterval") ?? 5 }
        set { setInt(newValue, forKey: "quickAccessAutoCloseInterval") }
    }

    // MARK: Recording
    public static let supportedRecordingFPS = [30, 60]

    /// Frames per second for video recordings. Default `30`.
    /// Synchronized with the MP4 recording profile (`recordingFPS.mp4`) so Settings and the
    /// recording toolbar always agree.
    public var recordingFPS: Int {
        get {
            if let mp4FPS = coercedOptionalInt("recordingFPS.mp4") {
                return Self.validRecordingFPS(mp4FPS)
            }
            return Self.validRecordingFPS(coercedOptionalInt("recordingFPS") ?? 0)
        }
        set {
            let valid = Self.validRecordingFPS(newValue)
            setInt(valid, forKey: "recordingFPS")
            setInt(valid, forKey: "recordingFPS.mp4")
        }
    }

    private static func validRecordingFPS(_ fps: Int) -> Int {
        supportedRecordingFPS.contains(fps) ? fps : 30
    }

    public var showCursor: Bool {
        get { bool("showCursor", default: true) }
        set { setBool(newValue, forKey: "showCursor") }
    }

    public var highlightClicks: Bool {
        get { bool("highlightClicks", default: true) }
        set { setBool(newValue, forKey: "highlightClicks") }
    }

    /// When `true`, show a KeyCastr-style keystroke overlay while recording.
    /// Opt-in (default off). Requires Input Monitoring permission.
    public var showKeyPressesWhileRecording: Bool {
        get { bool("showKeyPressesWhileRecording", default: false) }
        set { setBool(newValue, forKey: "showKeyPressesWhileRecording") }
    }

    /// Last dragged offset of the key-press overlay from the recording frame origin
    /// (AppKit bottom-left). `nil` means default bottom-leading placement inside the capture.
    public var keyPressOverlayOffsetX: Double? {
        get { optionalDouble("keyPressOverlayOffsetX") }
        set { setOptionalDouble(newValue, forKey: "keyPressOverlayOffsetX") }
    }

    public var keyPressOverlayOffsetY: Double? {
        get { optionalDouble("keyPressOverlayOffsetY") }
        set { setOptionalDouble(newValue, forKey: "keyPressOverlayOffsetY") }
    }

    public var showCountdown: Bool {
        get { bool("showCountdown", default: true) }
        set { setBool(newValue, forKey: "showCountdown") }
    }

    public var rememberLastRecordingArea: Bool {
        get { bool("rememberLastRecordingArea", default: false) }
        set { setBool(newValue, forKey: "rememberLastRecordingArea") }
    }

    public var lastRecordingArea: StoredCaptureSelection? {
        get { codable(StoredCaptureSelection.self, forKey: "lastRecordingArea") }
        set { setCodable(newValue, forKey: "lastRecordingArea") }
    }

    /// Whether the microphone was enabled in the recording toolbar the last
    /// time the user changed it. Restored the next time the toolbar opens so
    /// long recordings don't silently start without audio. Default `false`.
    public var recordingMicEnabled: Bool {
        get { bool("recordingMicEnabled", default: false) }
        set { setBool(newValue, forKey: "recordingMicEnabled") }
    }

    /// `AVCaptureDevice.uniqueID` of the microphone last picked in the
    /// recording toolbar, or `nil` when none was picked.
    public var recordingMicDeviceID: String? {
        get { string("recordingMicDeviceID") }
        set { setString(newValue, forKey: "recordingMicDeviceID") }
    }

    /// Warn during a recording when the microphone picks up nothing. Default `true`.
    public var warnAboutMutedMicrophone: Bool {
        get { bool("warnAboutMutedMicrophone", default: true) }
        set { setBool(newValue, forKey: "warnAboutMutedMicrophone") }
    }

    /// Cover desktop icons with the wallpaper while recording. Default `false`.
    public var hideDesktopIconsWhileRecording: Bool {
        get { coercedBool("hideDesktopIconsWhileRecording") }
        set { setBool(newValue, forKey: "hideDesktopIconsWhileRecording") }
    }

    /// Warn before recording when the disk is almost full. Default `true`.
    public var warnAboutLowDiskSpace: Bool {
        get { bool("warnAboutLowDiskSpace", default: true) }
        set { setBool(newValue, forKey: "warnAboutLowDiskSpace") }
    }

    public var recordingCompletion: RecordingCompletion {
        get {
            if let value = string("recordingCompletion").flatMap(RecordingCompletion.init(rawValue:)) {
                return value
            }
            return coercedBool("openEditorAfterRecording") ? .edit : .preview
        }
        set { setString(newValue.rawValue, forKey: "recordingCompletion") }
    }

    /// When `true`, the finished recording is exported to the selected MP4/GIF
    /// format and placed on the pasteboard as a file URL.
    /// Default is `false` so existing recording workflows remain unchanged.
    public var recordingAutoCopy: Bool {
        get { bool("recordingAutoCopy", default: false) }
        set { setBool(newValue, forKey: "recordingAutoCopy") }
    }

    // MARK: Camera
    public var cameraShape: CameraShape {
        get { enumValue("cameraShape", default: .circle) }
        set { setString(newValue.rawValue, forKey: "cameraShape") }
    }

    public var cameraSize: CameraSize {
        get { enumValue("cameraSize", default: .medium) }
        set { setString(newValue.rawValue, forKey: "cameraSize") }
    }

    public var cameraMirror: Bool {
        get { bool("cameraMirror", default: true) }
        set { setBool(newValue, forKey: "cameraMirror") }
    }

    /// Custom size (shorter dimension in points). 0 means use the cameraSize preset.
    /// Set when the user drags the corner resize handle.
    public var cameraCustomSizePt: Double {
        get { double("cameraCustomSizePt", default: 0) }
        set { setDouble(newValue, forKey: "cameraCustomSizePt") }
    }

    /// When `true`, the camera PiP becomes nearly transparent while the pointer is over it
    /// (so content behind it is readable without moving the window). Idle stays fully solid.
    /// Presentation / fullscreen mode always stays opaque. Off by default.
    /// Recorded output matches on-screen opacity.
    public var cameraPiPFadeOnHover: Bool {
        get { bool("cameraPiPFadeOnHover", default: false) }
        set {
            guard cameraPiPFadeOnHover != newValue else { return }
            setBool(newValue, forKey: "cameraPiPFadeOnHover")
            NotificationCenter.default.post(name: .cameraPiPHoverOptionsChanged, object: self)
        }
    }

    /// When `true`, mouse clicks pass through the small camera PiP to whatever is behind it
    /// while the pointer is over it. Independent of fade-on-hover. Off by default.
    /// Never applies in fullscreen / presentation mode (PiP stays interactive there).
    public var cameraPiPClickThrough: Bool {
        get { bool("cameraPiPClickThrough", default: false) }
        set {
            guard cameraPiPClickThrough != newValue else { return }
            setBool(newValue, forKey: "cameraPiPClickThrough")
            NotificationCenter.default.post(name: .cameraPiPHoverOptionsChanged, object: self)
        }
    }

    // MARK: Annotation toolbar

    /// UserDefaults key for the tools hidden from the Annotate window toolbar,
    /// stored as comma-separated `AnnotationTool` raw values (empty: none).
    /// Read and written via `@AppStorage` and `ToolbarItemLayout`, so every
    /// toolbar updates live.
    public static let annotationHiddenToolsKey = "annotationHiddenTools"

    /// UserDefaults key for the order of the Annotate window toolbar tools,
    /// stored as comma-separated `AnnotationTool` raw values (empty: default
    /// order). Tools missing from the list are appended in default order; see
    /// `ToolbarItemLayout`.
    public static let annotationToolOrderKey = "annotationToolOrder"

    // MARK: Screenshots
    public var quickScreenshot: Bool {
        get { coercedBool("quickScreenshot") }
        set { setBool(newValue, forKey: "quickScreenshot") }
    }

    public var dimScreenWhileSelecting: Bool {
        get { bool("dimScreenWhileSelecting", default: true) }
        set { setBool(newValue, forKey: "dimScreenWhileSelecting") }
    }

    public var screenshotShowPreview: Bool {
        get { bool("screenshotShowPreview", default: true) }
        set { setBool(newValue, forKey: "screenshotShowPreview") }
    }

    /// When `true`, every regular screenshot opens in the annotation editor
    /// instead of the usual flow, like Capture Area & Annotate: Quick Access,
    /// auto-copy, auto-save and cloud auto-upload are skipped, and the user
    /// copies or saves from the editor. Captures started through a `capso://`
    /// URL are not affected. Default is `false` to preserve existing behaviour.
    public var openEditorAfterCapture: Bool {
        get { bool("openEditorAfterCapture", default: false) }
        set { setBool(newValue, forKey: "openEditorAfterCapture") }
    }

    public var screenshotAutoCopy: Bool {
        get { bool("screenshotAutoCopy", default: false) }
        set { setBool(newValue, forKey: "screenshotAutoCopy") }
    }

    public var screenshotClipboardFormat: ScreenshotClipboardFormat {
        get { enumValue("screenshotClipboardFormat", default: .png) }
        set { setString(newValue.rawValue, forKey: "screenshotClipboardFormat") }
    }

    public var screenshotClipboardContent: ScreenshotClipboardContent {
        get { enumValue("screenshotClipboardContent", default: .image) }
        set { setString(newValue.rawValue, forKey: "screenshotClipboardContent") }
    }

    public var screenshotAutoSave: Bool {
        get { bool("screenshotAutoSave", default: false) }
        set { setBool(newValue, forKey: "screenshotAutoSave") }
    }

    public var screenshotMonthlyFolders: Bool {
        get { bool("screenshotMonthlyFolders", default: false) }
        set { setBool(newValue, forKey: "screenshotMonthlyFolders") }
    }

    public var screenshotFilenameTemplate: String {
        get {
            let raw = string("screenshotFilenameTemplate") ?? FileNaming.defaultScreenshotTemplate
            return raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? FileNaming.defaultScreenshotTemplate
                : raw
        }
        set { setString(newValue, forKey: "screenshotFilenameTemplate") }
    }

    public var screenshotShowsCursor: Bool {
        get { bool("screenshotShowsCursor", default: false) }
        set { setBool(newValue, forKey: "screenshotShowsCursor") }
    }

    public var autoBeautifyScreenshots: Bool {
        get { bool("autoBeautifyScreenshots", default: false) }
        set { setBool(newValue, forKey: "autoBeautifyScreenshots") }
    }

    /// The editor's last Beautify style, applied by `autoBeautifyScreenshots`.
    public var beautifyStyle: Data? {
        get { defaults.data(forKey: "beautifyStyle") }
        set {
            writeDefault(forKey: "beautifyStyle") {
                defaults.set(newValue, forKey: "beautifyStyle")
            }
        }
    }

    public var screenshotTimestampEnabled: Bool {
        get { bool("screenshotTimestampEnabled", default: false) }
        set { setBool(newValue, forKey: "screenshotTimestampEnabled") }
    }

    public var screenshotTimestampPosition: ScreenshotTimestampPosition {
        get { enumValue("screenshotTimestampPosition", default: .bottomRight) }
        set { setString(newValue.rawValue, forKey: "screenshotTimestampPosition") }
    }

    public var screenshotTimestampFormat: ScreenshotTimestampFormat {
        get { enumValue("screenshotTimestampFormat", default: .dateTime) }
        set { setString(newValue.rawValue, forKey: "screenshotTimestampFormat") }
    }

    public var screenshotTimestampColorHex: String {
        get {
            let raw = string("screenshotTimestampColorHex") ?? "#FFFFFF"
            return ScreenshotTimestampOptions.normalizedColorHex(raw) ?? "#FFFFFF"
        }
        set {
            let normalized = ScreenshotTimestampOptions.normalizedColorHex(newValue) ?? "#FFFFFF"
            setString(normalized, forKey: "screenshotTimestampColorHex")
        }
    }

    public var screenshotTimestampFontSize: Int {
        get { clampedInt("screenshotTimestampFontSize", default: 14, range: ScreenshotTimestampOptions.fontSizeRange) }
        set { setClampedInt(newValue, forKey: "screenshotTimestampFontSize", range: ScreenshotTimestampOptions.fontSizeRange) }
    }

    public var screenshotTimestampOptions: ScreenshotTimestampOptions {
        ScreenshotTimestampOptions(
            isEnabled: screenshotTimestampEnabled,
            position: screenshotTimestampPosition,
            format: screenshotTimestampFormat,
            colorHex: screenshotTimestampColorHex,
            fontSize: screenshotTimestampFontSize
        )
    }

    public var captureWindowShadow: Bool {
        get { bool("captureWindowShadow", default: true) }
        set { setBool(newValue, forKey: "captureWindowShadow") }
    }

    public var showMagnifier: Bool {
        get { bool("showMagnifier", default: true) }
        set { setBool(newValue, forKey: "showMagnifier") }
    }

    /// Raw value of CaptureKit's `MagnifierColorFormat`.
    public var magnifierColorFormat: String {
        get { string("magnifierColorFormat") ?? "hex" }
        set { setString(newValue, forKey: "magnifierColorFormat") }
    }

    public var lastCaptureSelection: StoredCaptureSelection? {
        get { codable(StoredCaptureSelection.self, forKey: "lastCaptureSelection") }
        set { setCodable(newValue, forKey: "lastCaptureSelection") }
    }

    // MARK: Self-Timer

    /// Allowed range for the self-timer duration in seconds. Anything stored
    /// outside this range is clamped on read so the UI / countdown loop
    /// never has to defend against zero or absurd values.
    public static let selfTimerDurationRange: ClosedRange<Int> = 1...60

    /// Default countdown duration in seconds. The setter clamps into
    /// `selfTimerDurationRange`. Stored as `Int` (raw seconds) so users can
    /// pick any value in range — the previous 3/5/10 enum values still
    /// round-trip cleanly because they're plain ints.
    public var selfTimerDurationSeconds: Int {
        get { clampedInt("selfTimerDuration", default: 5, range: Self.selfTimerDurationRange) }
        set { setClampedInt(newValue, forKey: "selfTimerDuration", range: Self.selfTimerDurationRange) }
    }

    /// Play a per-second tick sound during the self-timer countdown.
    /// Independent of `playShutterSound`: some users want the shutter
    /// sound but find the ticking distracting (or vice versa).
    public var selfTimerPlayTickSound: Bool {
        get { bool("selfTimerPlayTickSound", default: true) }
        set { setBool(newValue, forKey: "selfTimerPlayTickSound") }
    }

    /// Last screen position of the Self-Timer HUD. `nil` means "use the
    /// default top-center placement of the active screen". Persisted as
    /// `[Double]` (x, y) — only written when the user drags the HUD.
    public var selfTimerHUDPosition: CGPoint? {
        get {
            guard let arr = defaults.array(forKey: "selfTimerHUDPosition") as? [Double],
                  arr.count == 2 else { return nil }
            return CGPoint(x: arr[0], y: arr[1])
        }
        set {
            if let p = newValue {
                writeDefault(forKey: "selfTimerHUDPosition") {
                    defaults.set([Double(p.x), Double(p.y)], forKey: "selfTimerHUDPosition")
                }
            } else {
                removeDefault(forKey: "selfTimerHUDPosition")
            }
        }
    }

    // MARK: Capture Presets

    public var capturePresetsEnabled: Bool {
        get { bool("capturePresetsEnabled", default: true) }
        set { setBool(newValue, forKey: "capturePresetsEnabled") }
    }

    public var capturePreset: CapturePreset {
        get { codable(CapturePreset.self, forKey: "capturePreset") ?? .freeform }
        set {
            removeDefault(forKey: "capturePresetCustomIndex")
            setCodable(newValue, forKey: "capturePreset")
        }
    }

    public var customCapturePresets: [CapturePreset] {
        get { codable([CapturePreset].self, forKey: "customCapturePresets") ?? [] }
        set { setCodable(newValue, forKey: "customCapturePresets") }
    }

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

    public var hiddenBuiltinPresets: Set<CapturePreset> {
        get { codable(Set<CapturePreset>.self, forKey: "hiddenBuiltinPresets") ?? [] }
        set { setCodable(newValue, forKey: "hiddenBuiltinPresets") }
    }

    public var visiblePresetChoices: [CapturePreset.Choice] {
        let hidden = hiddenBuiltinPresets
        let builtins = CapturePreset.allBuiltins.filter { !hidden.contains($0) }
        return builtins.map { .init(preset: $0, customIndex: nil) }
            + customCapturePresets.enumerated().map { .init(preset: $0.element, customIndex: $0.offset) }
    }

    /// Keep the original value for older settings. The index disambiguates identical menu items.
    public var capturePresetChoice: CapturePreset.Choice {
        get {
            let preset = capturePreset
            let choices = visiblePresetChoices.filter { $0.preset == preset }
            if let index = optionalInt("capturePresetCustomIndex"),
               let custom = choices.first(where: { $0.customIndex == index }) ?? choices.first(where: { !$0.isBuiltIn }) {
                return custom
            }
            return choices.first ?? .init(preset: preset, customIndex: nil)
        }
        set {
            setOptionalInt(newValue.customIndex, forKey: "capturePresetCustomIndex")
            setCodable(newValue.preset, forKey: "capturePreset")
        }
    }

    /// Extra key that, with Shift, grows a 1:1 selection from the click center.
    /// Shift itself is not stored and cannot be changed.
    public var squareCenterLockShortcut: SquareCenterLockShortcut {
        get {
            SquareCenterLockShortcut(
                storedKeyCode: optionalInt("squareCenterLockKeyCode"),
                storedDisplayCharacter: string("squareCenterLockDisplayCharacter")
            )
        }
        set {
            setInt(Int(newValue.keyCode), forKey: "squareCenterLockKeyCode")
            setString(newValue.displayCharacter, forKey: "squareCenterLockDisplayCharacter")
        }
    }

    // MARK: OCR
    public var ocrKeepLineBreaks: Bool {
        get { bool("ocrKeepLineBreaks", default: true) }
        set { setBool(newValue, forKey: "ocrKeepLineBreaks") }
    }

    public var ocrDetectLinks: Bool {
        get { bool("ocrDetectLinks", default: true) }
        set { setBool(newValue, forKey: "ocrDetectLinks") }
    }

    public var ocrOnboardingShown: Bool {
        get { bool("ocrOnboardingShown", default: false) }
        set { setBool(newValue, forKey: "ocrOnboardingShown") }
    }

    // MARK: Translation
    public var translationTargetLanguage: String {
        get { string("translationTargetLanguage") ?? Self.systemDefaultLanguage() }
        set { setString(newValue, forKey: "translationTargetLanguage") }
    }

    public var translationProvider: TranslationProviderKind {
        get { enumValue("translationProvider", default: .apple) }
        set {
            migrateLegacyTranslationProviderSettingsIfNeeded()
            setString(newValue.rawValue, forKey: "translationProvider")
        }
    }

    public var translationProviderModel: String {
        get {
            migrateLegacyTranslationProviderSettingsIfNeeded()
            return string(translationProviderSettingKey("model"))
                ?? translationProvider.defaultModel
        }
        set {
            migrateLegacyTranslationProviderSettingsIfNeeded()
            setString(newValue, forKey: translationProviderSettingKey("model"))
        }
    }

    public var translationProviderEndpoint: String {
        get {
            migrateLegacyTranslationProviderSettingsIfNeeded()
            return string(translationProviderSettingKey("endpoint"))
                ?? translationProvider.defaultEndpoint
        }
        set {
            migrateLegacyTranslationProviderSettingsIfNeeded()
            setString(newValue, forKey: translationProviderSettingKey("endpoint"))
        }
    }

    private func translationProviderSettingKey(_ field: String) -> String {
        "translationProvider.\(translationProvider.rawValue).\(field)"
    }

    private func migrateLegacyTranslationProviderSettingsIfNeeded() {
        let migrationKey = "translationProviderSettingsMigrated"
        guard !coercedBool(migrationKey) else { return }

        if let model = string("translationProviderModel") {
            setString(model, forKey: translationProviderSettingKey("model"))
        }
        if let endpoint = string("translationProviderEndpoint") {
            setString(endpoint, forKey: translationProviderSettingKey("endpoint"))
        }
        setBool(true, forKey: migrationKey)
    }

    public var translationAutoCopy: Bool {
        get { bool("translationAutoCopy", default: true) }
        set { setBool(newValue, forKey: "translationAutoCopy") }
    }

    public var translationShowOriginal: Bool {
        get { bool("translationShowOriginal", default: true) }
        set { setBool(newValue, forKey: "translationShowOriginal") }
    }

    public var translationCardPosition: TranslationCardPosition {
        get { enumValue("translationCardPosition", default: .centerScreen) }
        set { setString(newValue.rawValue, forKey: "translationCardPosition") }
    }

    public var translationAutoDismiss: TranslationAutoDismiss {
        get { enumValue("translationAutoDismiss", default: .manual) }
        set { setString(newValue.rawValue, forKey: "translationAutoDismiss") }
    }

    public var translationAutoDismissDelay: TimeInterval {
        get { double("translationAutoDismissDelay", default: 10) }
        set { setDouble(newValue, forKey: "translationAutoDismissDelay") }
    }

    public var translationOnboardingShown: Bool {
        get { bool("translationOnboardingShown", default: false) }
        set { setBool(newValue, forKey: "translationOnboardingShown") }
    }

    public static let translationKeychainService = "com.awesomemacapps.capso.translation"

    public static func translationAPIKey(
        for provider: TranslationProviderKind,
        keychainService: String = translationKeychainService
    ) -> String? {
        try? KeychainHelper(service: keychainService)
            .get(account: provider.rawValue)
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
        let account = provider.rawValue
        let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if trimmed.isEmpty {
            try keychain.delete(account: account)
        } else {
            try keychain.set(trimmed, account: account)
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
        "ar", "de", "en", "es", "fr", "hi", "id", "it", "ja", "ko",
        "nl", "pl", "ru", "tr", "uk"
    ]

    /// Chosen at first launch; falls back to English for unsupported locales.
    /// Kept here (rather than in TranslationKit) so SharedKit has no extra dependency.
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

    public var exportLocation: URL {
        if let custom = cachedURL("exportLocation") {
            return custom
        }
        return Self.defaultDesktopURL
    }

    public func setExportLocation(_ url: URL) {
        writeDefault(forKey: "exportLocation") {
            defaults.set(url, forKey: "exportLocation")
        }
    }

    public var openedImageSaveBehavior: OpenedImageSaveBehavior {
        get { enumValue("openedImageSaveBehavior", default: .ask) }
        set { setString(newValue.rawValue, forKey: "openedImageSaveBehavior") }
    }

    // MARK: Cloud Share

    public var cloudShareProvider: String? {
        get { string("cloudShareProvider") }
        set { setString(newValue, forKey: "cloudShareProvider") }
    }

    public var cloudShareURLPrefix: String? {
        get { string("cloudShareURLPrefix") }
        set { setString(newValue, forKey: "cloudShareURLPrefix") }
    }

    public var cloudShareAccountID: String? {
        get { string("cloudShareAccountID") }
        set { setString(newValue, forKey: "cloudShareAccountID") }
    }

    public var cloudShareBucket: String? {
        get { string("cloudShareBucket") }
        set { setString(newValue, forKey: "cloudShareBucket") }
    }

    public var cloudShareRegion: String? {
        get { string("cloudShareRegion") }
        set { setString(newValue, forKey: "cloudShareRegion") }
    }

    public var cloudShareEndpoint: String? {
        get { string("cloudShareEndpoint") }
        set { setString(newValue, forKey: "cloudShareEndpoint") }
    }

    public var cloudSharePathPrefix: String? {
        get { string("cloudSharePathPrefix") }
        set { setString(newValue, forKey: "cloudSharePathPrefix") }
    }

    public var cloudShareAutoUploadEnabled: Bool {
        get { bool("cloudShareAutoUploadEnabled", default: false) }
        set { setBool(newValue, forKey: "cloudShareAutoUploadEnabled") }
    }

    /// Copy the share link as soon as an upload starts instead of when it finishes.
    public var cloudShareCopyLinkWhenUploadStarts: Bool {
        get { coercedBool("cloudShareCopyLinkWhenUploadStarts") }
        set { setBool(newValue, forKey: "cloudShareCopyLinkWhenUploadStarts") }
    }

    public var isCloudShareConfigured: Bool {
        guard
            let provider = cloudShareProvider,
            cloudShareURLPrefix != nil,
            cloudShareBucket != nil
        else {
            return false
        }

        switch provider {
        case "r2":
            return cloudShareAccountID != nil
        case "s3", "tencentCOS", "aliyunOSS":
            return cloudShareRegion != nil
        default:
            return false
        }
    }

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        let cache = self.cache
        // Observe with `object: nil` because two `UserDefaults(suiteName:)` handles
        // targeting the same suite are distinct NSObject instances; invalidating on any
        // `UserDefaults.didChangeNotification` keeps multi-handle same-suite reads coherent
        // while never leaking values across suites (each instance only reads `self.defaults`).
        self.defaultsChangeObserver = NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification,
            object: nil,
            queue: nil
        ) { _ in
            cache.withLock { $0.invalidateAll() }
        }
    }

    deinit {
        NotificationCenter.default.removeObserver(defaultsChangeObserver)
    }

    public func observeDefaultsChanges(
        _ handler: @escaping @MainActor @Sendable () -> Void
    ) -> DefaultsObservationToken {
        let observer = NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification,
            object: defaults,
            queue: nil
        ) { _ in
            if Thread.isMainThread {
                MainActor.assumeIsolated { handler() }
            } else {
                Task { @MainActor in handler() }
            }
        }
        return DefaultsObservationToken(observer: observer)
    }
}

/// Self-cancelling handle returned by ``AppSettings/observeDefaultsChanges(_:)``.
/// Removes its `NotificationCenter` observer on ``invalidate()`` or deallocation.
public final class DefaultsObservationToken: @unchecked Sendable {
    private let lock = NSLock()
    private var observer: NSObjectProtocol?

    init(observer: NSObjectProtocol) {
        self.observer = observer
    }

    public func invalidate() {
        let token: NSObjectProtocol? = lock.withLock {
            let existing = observer
            observer = nil
            return existing
        }
        if let token {
            NotificationCenter.default.removeObserver(token)
        }
    }

    deinit {
        invalidate()
    }
}

// MARK: - Live settings notifications

public extension Notification.Name {
    /// Posted when `cameraPiPFadeOnHover` or `cameraPiPClickThrough` changes,
    /// so a live PiP can re-apply opacity / click-through without observing all UserDefaults writes.
    static let cameraPiPHoverOptionsChanged = Notification.Name("cameraPiPHoverOptionsChanged")
    static let quickAccessPointerFollowingChanged = Notification.Name("quickAccessPointerFollowingChanged")
}
