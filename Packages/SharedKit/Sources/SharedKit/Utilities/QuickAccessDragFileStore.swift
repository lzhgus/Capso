// Packages/SharedKit/Sources/SharedKit/Utilities/QuickAccessDragFileStore.swift
import CoreGraphics
import Foundation

public enum QuickAccessDragFileStoreError: Error, Equatable {
    case encodingFailed
    case storageUnavailable
}

public final class QuickAccessDragFileStore: @unchecked Sendable {
    public typealias Encoder = @Sendable (CGImage) -> Data?

    public static let defaultStaleFileAge: TimeInterval = 24 * 60 * 60

    public let directory: URL
    public let staleFileAge: TimeInterval

    private static let autoPruneInterval: TimeInterval = 300

    private let lock = NSLock()
    private let fileManager: FileManager
    private let encoder: Encoder?
    private var cachedFileURLs: [UUID: URL] = [:]
    private var lastAutoPruneDate: Date?

    public init(
        directory: URL? = nil,
        staleFileAge: TimeInterval = QuickAccessDragFileStore.defaultStaleFileAge,
        fileManager: FileManager = .default,
        encoder: Encoder? = nil
    ) {
        self.directory = directory ?? fileManager.temporaryDirectory
            .appendingPathComponent("com.lifeisgoodlabs.Capso", isDirectory: true)
            .appendingPathComponent("QuickAccessDragFiles", isDirectory: true)
        self.staleFileAge = staleFileAge
        self.fileManager = fileManager
        self.encoder = encoder
    }

    public func fileURL(
        for image: CGImage,
        id: UUID,
        output: ScreenshotOutputOptions = ScreenshotOutputOptions(format: .png, quality: 0.85),
        date: Date = Date(),
        sourceAppName: String? = nil,
        sourceWindowTitle: String? = nil,
        template: String? = nil
    ) throws -> URL {
        if let cachedURL = try lock.withLock({ () throws -> URL? in
            if let cachedURL = cachedFileURLs[id], fileManager.isReadableFile(atPath: cachedURL.path) {
                return cachedURL
            }
            try prepareStorageLocked()
            return nil
        }) {
            return cachedURL
        }

        guard let data = encodedData(from: image, output: output) else {
            throw QuickAccessDragFileStoreError.encodingFailed
        }

        let preferredURL = FileNaming.generateFileURL(
            in: directory,
            type: .screenshot,
            format: output.format.fileFormat,
            date: date,
            sourceAppName: sourceAppName,
            sourceWindowTitle: sourceWindowTitle,
            template: template
        )

        return try lock.withLock {
            if let cachedURL = cachedFileURLs[id], fileManager.isReadableFile(atPath: cachedURL.path) {
                return cachedURL
            }

            let fileURL = availableFileURL(for: preferredURL)

            do {
                try data.write(to: fileURL, options: [.atomic])
            } catch {
                throw QuickAccessDragFileStoreError.storageUnavailable
            }

            cachedFileURLs[id] = fileURL
            return fileURL
        }
    }

    @discardableResult
    public func pruneStaleFiles(referenceDate: Date = Date()) throws -> [URL] {
        try lock.withLock {
            try pruneStaleFilesLocked(referenceDate: referenceDate)
        }
    }

    public func removeFile(for id: UUID) throws {
        try lock.withLock {
            guard let fileURL = cachedFileURLs.removeValue(forKey: id),
                  fileManager.fileExists(atPath: fileURL.path) else { return }

            try fileManager.removeItem(at: fileURL)
        }
    }

    private static let prunableExtensions: Set<String> = Set(
        ScreenshotOutputFormat.allCases.map { $0.fileFormat.rawValue }
    ).union(["jpg"])

    private func encodedData(from image: CGImage, output: ScreenshotOutputOptions) -> Data? {
        if let encoder {
            return encoder(image)
        }
        return ImageEncoders.default.encode(image, format: output.format, quality: output.quality)
    }

    private func availableFileURL(for preferredURL: URL) -> URL {
        guard fileManager.fileExists(atPath: preferredURL.path) else {
            return preferredURL
        }

        let directory = preferredURL.deletingLastPathComponent()
        let baseName = preferredURL.deletingPathExtension().lastPathComponent
        let pathExtension = preferredURL.pathExtension

        var index = 2
        while true {
            let candidate = directory
                .appendingPathComponent("\(baseName) \(index)", isDirectory: false)
                .appendingPathExtension(pathExtension)
            if !fileManager.fileExists(atPath: candidate.path) {
                return candidate
            }
            index += 1
        }
    }

    private func pruneStaleFilesLocked(referenceDate: Date) throws -> [URL] {
        guard fileManager.fileExists(atPath: directory.path) else { return [] }

        let preservedURLs = Set(cachedFileURLs.values.map { $0.standardizedFileURL })
        let cutoff = referenceDate.addingTimeInterval(-staleFileAge)
        let fileURLs = try fileManager.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.contentModificationDateKey, .isRegularFileKey],
            options: [.skipsHiddenFiles]
        )

        var removed: [URL] = []
        for fileURL in fileURLs where Self.prunableExtensions.contains(fileURL.pathExtension.lowercased()) {
            let standardizedURL = fileURL.standardizedFileURL
            guard !preservedURLs.contains(standardizedURL) else { continue }

            let values = try fileURL.resourceValues(forKeys: [.contentModificationDateKey, .isRegularFileKey])
            guard values.isRegularFile == true,
                  let modificationDate = values.contentModificationDate,
                  modificationDate < cutoff else { continue }

            try fileManager.removeItem(at: fileURL)
            removed.append(fileURL)
        }

        return removed
    }

    private func prepareStorageLocked() throws {
        do {
            try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
            let now = Date()
            if lastAutoPruneDate.map({ now.timeIntervalSince($0) >= Self.autoPruneInterval }) ?? true {
                _ = try pruneStaleFilesLocked(referenceDate: now)
                lastAutoPruneDate = now
            }
        } catch {
            throw QuickAccessDragFileStoreError.storageUnavailable
        }
    }
}
