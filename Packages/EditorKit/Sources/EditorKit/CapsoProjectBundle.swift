import Foundation

public enum CapsoProjectError: Error, Sendable, Equatable {
    case missingManifest
    case missingMedia(String)
    /// The project was written by a newer version of the app.
    case unsupportedSchemaVersion(Int)
    case invalidBundle
}

/// Everything the editor needs to reopen a project, as stored in `project.json`.
public struct CapsoProjectManifest: Codable, Sendable, Equatable {
    public static let currentSchemaVersion = 1

    public var schemaVersion: Int
    /// `"mp4"` or `"gif"`.
    public var outputFormat: String
    public var exportQualityRawValue: String?
    public var videoCodecRawValue: String?
    /// File names inside a project bundle. `nil` when the media lives elsewhere.
    public var mediaFileName: String?
    public var cursorTelemetryFileName: String?
    public var project: RecordingProject

    public init(
        schemaVersion: Int = Self.currentSchemaVersion,
        outputFormat: String,
        exportQualityRawValue: String? = nil,
        videoCodecRawValue: String? = nil,
        mediaFileName: String? = nil,
        cursorTelemetryFileName: String? = nil,
        project: RecordingProject
    ) {
        self.schemaVersion = schemaVersion
        self.outputFormat = outputFormat
        self.exportQualityRawValue = exportQualityRawValue
        self.videoCodecRawValue = videoCodecRawValue
        self.mediaFileName = mediaFileName
        self.cursorTelemetryFileName = cursorTelemetryFileName
        self.project = project
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        // Checked first: the rest of a newer file may not decode at all.
        schemaVersion = try c.decodeIfPresent(Int.self, forKey: .schemaVersion) ?? Self.currentSchemaVersion
        guard schemaVersion <= Self.currentSchemaVersion else {
            throw CapsoProjectError.unsupportedSchemaVersion(schemaVersion)
        }
        outputFormat = try c.decodeIfPresent(String.self, forKey: .outputFormat) ?? "mp4"
        exportQualityRawValue = try c.decodeIfPresent(String.self, forKey: .exportQualityRawValue)
        videoCodecRawValue = try c.decodeIfPresent(String.self, forKey: .videoCodecRawValue)
        mediaFileName = try c.decodeIfPresent(String.self, forKey: .mediaFileName)
        cursorTelemetryFileName = try c.decodeIfPresent(String.self, forKey: .cursorTelemetryFileName)
        // A file written by `RecordingProject.save(to:)` is the project itself.
        project = try c.decodeIfPresent(RecordingProject.self, forKey: .project)
            ?? RecordingProject(from: decoder)
    }
}

/// Reads and writes projects, either as a bare `project.json` next to a recording
/// or as a self-contained `.capso` package that can be moved between Macs.
public enum CapsoProjectBundle {
    public static let fileExtension = "capso"
    public static let manifestFileName = "project.json"
    public static let cursorFileName = "cursor.json"
    public static let utiIdentifier = "com.awesomemacapps.capso.project"

    // MARK: - Manifest

    public static func saveManifest(_ manifest: CapsoProjectManifest, to manifestURL: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(manifest)
        try FileManager.default.createDirectory(
            at: manifestURL.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        try data.write(to: manifestURL, options: .atomic)
    }

    /// The stored media locations are ignored, so the project still opens after its folder moved.
    public static func loadManifest(
        from manifestURL: URL,
        rebindingVideoURL videoURL: URL,
        cursorTelemetryURL: URL?
    ) throws -> CapsoProjectManifest {
        var manifest = try readManifest(at: manifestURL)
        manifest.project.sourceVideoURL = videoURL
        manifest.project.cursorTelemetryURL = cursorTelemetryURL
        return manifest
    }

    private static func readManifest(at url: URL) throws -> CapsoProjectManifest {
        guard fileExists(url) else { throw CapsoProjectError.missingManifest }
        let data = try Data(contentsOf: url)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        do {
            return try decoder.decode(CapsoProjectManifest.self, from: data)
        } catch is DecodingError {
            throw CapsoProjectError.invalidBundle
        }
    }

    // MARK: - Bundle

    /// Only rewrites the manifest when the project's video already lives in `bundleURL`.
    /// Otherwise the whole package is built beside the destination and swapped in, so a
    /// failed save leaves an existing package untouched.
    public static func saveBundle(_ manifest: CapsoProjectManifest, to bundleURL: URL) throws {
        let source = manifest.project.sourceVideoURL
        guard fileExists(source) else {
            throw CapsoProjectError.missingMedia(source.lastPathComponent)
        }

        if isFile(source, directlyInside: bundleURL) {
            try writeContents(of: manifest, mediaFileName: source.lastPathComponent, into: bundleURL)
            return
        }

        let fm = FileManager.default
        let staging = bundleURL.deletingLastPathComponent()
            .appendingPathComponent(".capso-project-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: staging, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: staging) }

        let mediaExtension = source.pathExtension.isEmpty ? "mov" : source.pathExtension
        let mediaFileName = "media.\(mediaExtension)"
        try fm.copyItem(
            at: source.resolvingSymlinksInPath(), to: staging.appendingPathComponent(mediaFileName)
        )
        try writeContents(of: manifest, mediaFileName: mediaFileName, into: staging)

        if fileExists(bundleURL) {
            _ = try fm.replaceItemAt(bundleURL, withItemAt: staging)
        } else {
            try fm.moveItem(at: staging, to: bundleURL)
        }
    }

    public static func loadBundle(at bundleURL: URL) throws -> CapsoProjectManifest {
        var manifest = try readManifest(at: bundleURL.appendingPathComponent(manifestFileName))
        guard let mediaFileName = manifest.mediaFileName, isPlainFileName(mediaFileName) else {
            throw CapsoProjectError.invalidBundle
        }
        let mediaURL = bundleURL.appendingPathComponent(mediaFileName)
        guard fileExists(mediaURL) else { throw CapsoProjectError.missingMedia(mediaFileName) }

        manifest.project.sourceVideoURL = mediaURL
        manifest.project.cursorTelemetryURL = manifest.cursorTelemetryFileName
            .flatMap { isPlainFileName($0) ? bundleURL.appendingPathComponent($0) : nil }
            .flatMap { fileExists($0) ? $0 : nil }
        return manifest
    }

    /// Writes the cursor data and manifest for media already present in `directory`.
    private static func writeContents(
        of manifest: CapsoProjectManifest,
        mediaFileName: String,
        into directory: URL
    ) throws {
        var stored = manifest
        stored.mediaFileName = mediaFileName
        stored.cursorTelemetryFileName = nil
        if let cursor = manifest.project.cursorTelemetryURL,
           FileManager.default.isReadableFile(atPath: cursor.path) {
            if isFile(cursor, directlyInside: directory) {
                stored.cursorTelemetryFileName = cursor.lastPathComponent
            } else {
                try Data(contentsOf: cursor)
                    .write(to: directory.appendingPathComponent(cursorFileName), options: .atomic)
                stored.cursorTelemetryFileName = cursorFileName
            }
        }
        // The package may be shared, so it must not carry this Mac's paths.
        stored.project.sourceVideoURL = relativeURL(mediaFileName)
        stored.project.cursorTelemetryURL = stored.cursorTelemetryFileName.map(relativeURL)
        try saveManifest(stored, to: directory.appendingPathComponent(manifestFileName))
    }

    // MARK: - Files

    private static func fileExists(_ url: URL) -> Bool {
        FileManager.default.fileExists(atPath: url.path)
    }

    private static func isFile(_ file: URL, directlyInside directory: URL) -> Bool {
        canonicalPath(file.deletingLastPathComponent()) == canonicalPath(directory)
    }

    private static func canonicalPath(_ url: URL) -> String {
        url.standardizedFileURL.resolvingSymlinksInPath().path
    }

    /// Rejects names that would reach outside the package.
    private static func isPlainFileName(_ name: String) -> Bool {
        !name.isEmpty && name != "." && name != ".." && !name.contains("/")
    }

    private static func relativeURL(_ fileName: String) -> URL {
        var components = URLComponents()
        components.path = fileName
        return components.url ?? URL(fileURLWithPath: "/")
    }
}
