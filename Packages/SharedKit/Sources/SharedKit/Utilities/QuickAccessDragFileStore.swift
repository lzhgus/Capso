// Packages/SharedKit/Sources/SharedKit/Utilities/QuickAccessDragFileStore.swift
import CoreGraphics
import Foundation

public enum QuickAccessDragFileStoreError: Error, Equatable {
    case encodingFailed
    case storageUnavailable
}

public final class QuickAccessDragFileStore: @unchecked Sendable {
    public typealias Encoder = @Sendable (CGImage) -> Data?

    /// Process-wide shared store so the 300-second stale-file prune throttle
    /// and in-flight deduplication apply across all Quick Access cards and
    /// clipboard temporary-file requests.
    public static let shared = QuickAccessDragFileStore()

    public static let defaultStaleFileAge: TimeInterval = 24 * 60 * 60

    public let directory: URL
    public let staleFileAge: TimeInterval

    private static let autoPruneInterval: TimeInterval = 300

    private struct CacheKey: Hashable {
        let id: UUID
        let format: ScreenshotOutputFormat
        let quality: Double
    }

    private struct CachedEntry {
        let url: URL
        let format: ScreenshotOutputFormat
        let quality: Double
        var lastAccessedAt: Date
    }

    private final class InFlightOperation: @unchecked Sendable {
        let completionLock = NSLock()
        var result: Result<URL, QuickAccessDragFileStoreError>?
    }

    private let lock = NSLock()
    private let fileManager: FileManager
    private let encoder: Encoder?
    private var cachedEntries: [UUID: CachedEntry] = [:]
    private var inFlightOperations: [CacheKey: InFlightOperation] = [:]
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

    /// Returns `true` when `fileURL` points to an existing readable file whose
    /// extension matches `output.format`, allowing callers to reuse an
    /// Auto-Save file without re-encoding or writing a temporary copy.
    public static func fileURLMatchesOutput(
        _ fileURL: URL,
        output: ScreenshotOutputOptions,
        fileManager: FileManager = .default
    ) -> Bool {
        guard fileURL.isFileURL,
              fileManager.isReadableFile(atPath: fileURL.path) else {
            return false
        }
        let ext = fileURL.pathExtension.lowercased()
        switch output.format {
        case .png:
            return ext == "png"
        case .jpeg:
            return ext == "jpeg" || ext == "jpg"
        case .heic:
            return ext == "heic" || ext == "heif"
        }
    }

    public func prepareFileURL(
        for image: CGImage,
        id: UUID,
        output: ScreenshotOutputOptions = ScreenshotOutputOptions(format: .png, quality: 0.85),
        date: Date = Date(),
        sourceAppName: String? = nil,
        sourceWindowTitle: String? = nil,
        template: String? = nil,
        preferredFileURL: URL? = nil,
        preEncodedData: Data? = nil,
        priority: TaskPriority = .userInitiated
    ) async throws -> URL {
        if let preferredFileURL,
           Self.fileURLMatchesOutput(preferredFileURL, output: output, fileManager: fileManager) {
            return preferredFileURL
        }
        return try await Task.detached(priority: priority) { [self] in
            try self.fileURL(
                for: image,
                id: id,
                output: output,
                date: date,
                sourceAppName: sourceAppName,
                sourceWindowTitle: sourceWindowTitle,
                template: template,
                preferredFileURL: preferredFileURL,
                preEncodedData: preEncodedData
            )
        }.value
    }

    public func fileURL(
        for image: CGImage,
        id: UUID,
        output: ScreenshotOutputOptions = ScreenshotOutputOptions(format: .png, quality: 0.85),
        date: Date = Date(),
        sourceAppName: String? = nil,
        sourceWindowTitle: String? = nil,
        template: String? = nil,
        preferredFileURL: URL? = nil,
        preEncodedData: Data? = nil
    ) throws -> URL {
        if let preferredFileURL,
           Self.fileURLMatchesOutput(preferredFileURL, output: output, fileManager: fileManager) {
            return preferredFileURL
        }

        let key = CacheKey(id: id, format: output.format, quality: output.quality)

        enum LookupOutcome {
            case cached(URL)
            case join(InFlightOperation)
            case produce(InFlightOperation)
        }

        let outcome: LookupOutcome = try lock.withLock {
            if var cached = cachedEntries[id],
               cached.format == output.format,
               cached.quality == output.quality,
               fileManager.isReadableFile(atPath: cached.url.path) {
                cached.lastAccessedAt = Date()
                cachedEntries[id] = cached
                return .cached(cached.url)
            }
            if let existing = inFlightOperations[key] {
                return .join(existing)
            }
            try prepareStorageLocked()
            let operation = InFlightOperation()
            operation.completionLock.lock()
            inFlightOperations[key] = operation
            return .produce(operation)
        }

        switch outcome {
        case .cached(let cachedURL):
            return cachedURL
        case .join(let operation):
            let result = operation.completionLock.withLock {
                operation.result
            }
            guard let result else {
                throw QuickAccessDragFileStoreError.storageUnavailable
            }
            return try result.get()
        case .produce(let operation):
            var producedResult: Result<URL, QuickAccessDragFileStoreError> = .failure(.storageUnavailable)
            defer {
                lock.withLock {
                    if inFlightOperations[key] === operation {
                        _ = inFlightOperations.removeValue(forKey: key)
                    }
                }
                operation.result = producedResult
                operation.completionLock.unlock()
            }

            guard let data = preEncodedData ?? encodedData(from: image, output: output) else {
                producedResult = .failure(.encodingFailed)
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

            do {
                let writtenURL = try lock.withLock { () throws -> URL in
                    let now = Date()
                    if var cached = cachedEntries[id],
                       cached.format == output.format,
                       cached.quality == output.quality,
                       fileManager.isReadableFile(atPath: cached.url.path) {
                        cached.lastAccessedAt = now
                        cachedEntries[id] = cached
                        return cached.url
                    }

                    let fileURL = availableFileURL(for: preferredURL)

                    do {
                        try data.write(to: fileURL, options: [.atomic])
                    } catch {
                        throw QuickAccessDragFileStoreError.storageUnavailable
                    }

                    cachedEntries[id] = CachedEntry(
                        url: fileURL,
                        format: output.format,
                        quality: output.quality,
                        lastAccessedAt: now
                    )
                    return fileURL
                }
                producedResult = .success(writtenURL)
                return writtenURL
            } catch let storeError as QuickAccessDragFileStoreError {
                producedResult = .failure(storeError)
                throw storeError
            } catch {
                producedResult = .failure(.storageUnavailable)
                throw QuickAccessDragFileStoreError.storageUnavailable
            }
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
            guard let entry = cachedEntries.removeValue(forKey: id),
                  fileManager.fileExists(atPath: entry.url.path) else { return }

            try fileManager.removeItem(at: entry.url)
        }
    }

    /// Relinquishes the in-memory cache pin for `id` without deleting the file
    /// on disk so receiving apps or the clipboard can continue reading it until
    /// normal `staleFileAge` pruning removes it.
    public func releaseCacheEntry(for id: UUID) {
        lock.withLock {
            _ = cachedEntries.removeValue(forKey: id)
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

        let cutoff = referenceDate.addingTimeInterval(-staleFileAge)
        let activeInFlightIDs = Set(inFlightOperations.keys.map(\.id))
        cachedEntries = cachedEntries.filter { id, entry in
            if activeInFlightIDs.contains(id) {
                return true
            }
            guard entry.lastAccessedAt >= cutoff else {
                return false
            }
            return fileManager.fileExists(atPath: entry.url.path)
        }

        let preservedURLs = Set(cachedEntries.values.map { $0.url.resolvingSymlinksInPath().standardizedFileURL })
        let fileURLs = try fileManager.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.contentModificationDateKey, .isRegularFileKey],
            options: [.skipsHiddenFiles]
        )

        var removed: [URL] = []
        for fileURL in fileURLs where Self.prunableExtensions.contains(fileURL.pathExtension.lowercased()) {
            let standardizedURL = fileURL.resolvingSymlinksInPath().standardizedFileURL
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
