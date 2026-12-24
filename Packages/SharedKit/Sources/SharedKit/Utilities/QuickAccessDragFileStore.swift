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
        let canonicalPath: String
        let format: ScreenshotOutputFormat
        let quality: Double
        var lastAccessedAt: Date
    }

    private final class InFlightOperation: @unchecked Sendable {
        private let condition = NSCondition()
        private var result: Result<URL, QuickAccessDragFileStoreError>?
        private var asyncWaiters: [UUID: CheckedContinuation<URL, Error>] = [:]
        private var syncWaiterCount = 0
        private var removed = false

        var waiterCount: Int {
            condition.lock()
            defer { condition.unlock() }
            return asyncWaiters.count + syncWaiterCount
        }

        var isMarkedRemoved: Bool {
            condition.lock()
            defer { condition.unlock() }
            return removed
        }

        func markRemoved() {
            condition.lock()
            removed = true
            condition.unlock()
        }

        func waitAsync() async throws -> URL {
            try Task.checkCancellation()
            let waiterID = UUID()
            return try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    let immediate: Result<URL, Error>? = {
                        condition.lock()
                        defer { condition.unlock() }
                        if let result {
                            return result.mapError { $0 as Error }
                        }
                        if Task.isCancelled {
                            return .failure(CancellationError())
                        }
                        asyncWaiters[waiterID] = continuation
                        return nil
                    }()
                    if let immediate {
                        continuation.resume(with: immediate)
                    }
                }
            } onCancel: {
                self.cancelWaiter(id: waiterID)
            }
        }

        private func cancelWaiter(id: UUID) {
            let continuation: CheckedContinuation<URL, Error>? = {
                condition.lock()
                defer { condition.unlock() }
                return asyncWaiters.removeValue(forKey: id)
            }()
            continuation?.resume(throwing: CancellationError())
        }

        func waitSync() throws -> URL {
            condition.lock()
            syncWaiterCount += 1
            while result == nil {
                condition.wait()
            }
            syncWaiterCount -= 1
            let finalResult = result!
            condition.unlock()
            return try finalResult.get()
        }

        func complete(with finalResult: Result<URL, QuickAccessDragFileStoreError>) {
            let waiters: [CheckedContinuation<URL, Error>] = {
                condition.lock()
                defer { condition.unlock() }
                guard result == nil else { return [] }
                result = finalResult
                let pending = Array(asyncWaiters.values)
                asyncWaiters.removeAll()
                condition.broadcast()
                return pending
            }()
            for waiter in waiters {
                waiter.resume(with: finalResult)
            }
        }
    }

    private enum LookupOutcome {
        case cached(URL)
        case join(InFlightOperation)
        case produce(InFlightOperation, shouldAutoPrune: Bool)
    }

    /// Protects only in-memory metadata (`cachedEntries`, `inFlightOperations`,
    /// `reservedPaths`, `lastAutoPruneDate`). Never held across disk I/O, symlink
    /// resolution, or encoding.
    private let lock = NSLock()
    /// Dedicated serial queue for urgent drag-file writes and explicit removals.
    private let fileIOQueue = DispatchQueue(
        label: "com.lifeisgoodlabs.Capso.QuickAccessDragFileStore.fileIO",
        qos: .userInitiated
    )
    /// Dedicated low-priority serial queue for stale-file directory scans so
    /// background pruning never head-of-line blocks urgent drag writes.
    private let pruneQueue = DispatchQueue(
        label: "com.lifeisgoodlabs.Capso.QuickAccessDragFileStore.prune",
        qos: .utility
    )
    private let fileManager: FileManager
    private let encoder: Encoder?
    private let onPruneDirectoryScan: (@Sendable () -> Void)?
    private var cachedEntries: [UUID: CachedEntry] = [:]
    private var inFlightOperations: [CacheKey: InFlightOperation] = [:]
    private var reservedPaths: Set<String> = []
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
        self.onPruneDirectoryScan = nil
    }

    init(
        directory: URL,
        staleFileAge: TimeInterval = QuickAccessDragFileStore.defaultStaleFileAge,
        fileManager: FileManager = .default,
        encoder: Encoder? = nil,
        onPruneDirectoryScan: (@Sendable () -> Void)?
    ) {
        self.directory = directory
        self.staleFileAge = staleFileAge
        self.fileManager = fileManager
        self.encoder = encoder
        self.onPruneDirectoryScan = onPruneDirectoryScan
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

    /// Returns an already-cached readable file URL if present, without starting
    /// an encode or blocking on in-flight work.
    public func cachedFileURL(
        for id: UUID,
        output: ScreenshotOutputOptions = ScreenshotOutputOptions(format: .png, quality: 0.85)
    ) -> URL? {
        let candidate: URL? = lock.withLock {
            guard var cached = cachedEntries[id],
                  cached.format == output.format,
                  cached.quality == output.quality else {
                return nil
            }
            cached.lastAccessedAt = Date()
            cachedEntries[id] = cached
            return cached.url
        }
        guard let candidate else { return nil }
        if fileManager.isReadableFile(atPath: candidate.path) {
            return candidate
        }
        lock.withLock {
            if cachedEntries[id]?.url == candidate {
                cachedEntries.removeValue(forKey: id)
            }
        }
        return nil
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
        pixelScale: CGFloat = 1,
        priority: TaskPriority = .userInitiated
    ) async throws -> URL {
        try Task.checkCancellation()
        if let preferredFileURL,
           Self.fileURLMatchesOutput(preferredFileURL, output: output, fileManager: fileManager) {
            return preferredFileURL
        }

        let key = CacheKey(id: id, format: output.format, quality: output.quality)
        switch lookupOrStartOperation(for: id, key: key, output: output) {
        case .cached(let cachedURL):
            return cachedURL
        case .join(let operation):
            return try await operation.waitAsync()
        case .produce(let operation, let shouldAutoPrune):
            Task.detached(priority: priority) { [self] in
                await self.produceFileAsync(
                    operation: operation,
                    key: key,
                    image: image,
                    id: id,
                    output: output,
                    date: date,
                    sourceAppName: sourceAppName,
                    sourceWindowTitle: sourceWindowTitle,
                    template: template,
                    preEncodedData: preEncodedData,
                    pixelScale: pixelScale,
                    shouldAutoPrune: shouldAutoPrune
                )
            }
            return try await operation.waitAsync()
        }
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
        preEncodedData: Data? = nil,
        pixelScale: CGFloat = 1
    ) throws -> URL {
        if let preferredFileURL,
           Self.fileURLMatchesOutput(preferredFileURL, output: output, fileManager: fileManager) {
            return preferredFileURL
        }

        let key = CacheKey(id: id, format: output.format, quality: output.quality)
        switch lookupOrStartOperation(for: id, key: key, output: output) {
        case .cached(let cachedURL):
            return cachedURL
        case .join(let operation):
            return try operation.waitSync()
        case .produce(let operation, let shouldAutoPrune):
            return try produceFileSync(
                operation: operation,
                key: key,
                image: image,
                id: id,
                output: output,
                date: date,
                sourceAppName: sourceAppName,
                sourceWindowTitle: sourceWindowTitle,
                template: template,
                preEncodedData: preEncodedData,
                pixelScale: pixelScale,
                shouldAutoPrune: shouldAutoPrune
            )
        }
    }

    /// Asynchronously removes the store-managed file for `id` on `fileIOQueue`
    /// without blocking the Swift concurrency cooperative thread pool.
    public func removeFileAsync(for id: UUID) async throws {
        markInFlightOperationsRemoved(for: id)
        try await runOnFileIOQueue {
            try self.removeCachedFileOnIOQueue(for: id)
        }
    }

    private func markInFlightOperationsRemoved(for id: UUID) {
        let matching: [InFlightOperation] = lock.withLock {
            inFlightOperations.compactMap { key, operation in
                key.id == id ? operation : nil
            }
        }
        for operation in matching {
            operation.markRemoved()
        }
    }

    internal func debugInFlightWaiterCount(for itemID: UUID) -> Int {
        let matching: [InFlightOperation] = lock.withLock {
            inFlightOperations.compactMap { key, operation in
                key.id == itemID ? operation : nil
            }
        }
        return matching.reduce(0) { $0 + $1.waiterCount }
    }

    private func removeCachedFileOnIOQueue(for id: UUID) throws {
        let removedURL: URL? = lock.withLock {
            cachedEntries.removeValue(forKey: id)?.url
        }
        guard let removedURL else { return }
        if fileManager.fileExists(atPath: removedURL.path) {
            do {
                try fileManager.removeItem(at: removedURL)
            } catch CocoaError.fileNoSuchFile {
                // Already deleted externally; nothing left to remove.
            }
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

    @discardableResult
    internal func pruneStaleFiles(referenceDate: Date = Date()) throws -> [URL] {
        try pruneQueue.sync {
            try pruneStaleFilesOnPruneQueue(referenceDate: referenceDate)
        }
    }

    private static let prunableExtensions: Set<String> = Set(
        ScreenshotOutputFormat.allCases.map { $0.fileFormat.rawValue }
    ).union(["jpg"])

    private func lookupOrStartOperation(
        for id: UUID,
        key: CacheKey,
        output: ScreenshotOutputOptions
    ) -> LookupOutcome {
        while true {
            let candidate: URL? = lock.withLock {
                guard var cached = cachedEntries[id],
                      cached.format == output.format,
                      cached.quality == output.quality else {
                    return nil
                }
                cached.lastAccessedAt = Date()
                cachedEntries[id] = cached
                return cached.url
            }
            if let candidate {
                if fileManager.isReadableFile(atPath: candidate.path) {
                    return .cached(candidate)
                }
                lock.withLock {
                    if cachedEntries[id]?.url == candidate {
                        cachedEntries.removeValue(forKey: id)
                    }
                }
            }

            let decision: LookupOutcome? = lock.withLock {
                if let cached = cachedEntries[id],
                   cached.format == output.format,
                   cached.quality == output.quality {
                    return nil // Re-verify readability outside the lock.
                }
                if let existing = inFlightOperations[key] {
                    return .join(existing)
                }
                let operation = InFlightOperation()
                inFlightOperations[key] = operation
                let now = Date()
                let shouldAutoPrune = lastAutoPruneDate.map {
                    now.timeIntervalSince($0) >= Self.autoPruneInterval
                } ?? true
                if shouldAutoPrune {
                    lastAutoPruneDate = now
                }
                return .produce(operation, shouldAutoPrune: shouldAutoPrune)
            }
            if let decision {
                return decision
            }
        }
    }

    private func produceFileAsync(
        operation: InFlightOperation,
        key: CacheKey,
        image: CGImage,
        id: UUID,
        output: ScreenshotOutputOptions,
        date: Date,
        sourceAppName: String?,
        sourceWindowTitle: String?,
        template: String?,
        preEncodedData: Data?,
        pixelScale: CGFloat,
        shouldAutoPrune: Bool
    ) async {
        var producedResult: Result<URL, QuickAccessDragFileStoreError> = .failure(.storageUnavailable)
        defer {
            lock.withLock {
                if inFlightOperations[key] === operation {
                    _ = inFlightOperations.removeValue(forKey: key)
                }
            }
            operation.complete(with: producedResult)
        }

        do {
            let directoryExisted = try await runOnFileIOQueue {
                try self.ensureDirectoryExistsOnIOQueue()
            }

            guard !operation.isMarkedRemoved else {
                producedResult = .failure(.storageUnavailable)
                return
            }

            guard let data = preEncodedData ?? encodedData(from: image, output: output, pixelScale: pixelScale) else {
                producedResult = .failure(.encodingFailed)
                return
            }

            guard !operation.isMarkedRemoved else {
                producedResult = .failure(.storageUnavailable)
                return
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

            let writtenURL = try await runOnFileIOQueue {
                try self.writeFileOnIOQueue(
                    data: data,
                    id: id,
                    output: output,
                    preferredURL: preferredURL,
                    operation: operation
                )
            }
            producedResult = .success(writtenURL)
            if shouldAutoPrune && directoryExisted {
                scheduleBackgroundAutoPrune()
            }
        } catch let storeError as QuickAccessDragFileStoreError {
            producedResult = .failure(storeError)
        } catch {
            producedResult = .failure(.storageUnavailable)
        }
    }

    private func produceFileSync(
        operation: InFlightOperation,
        key: CacheKey,
        image: CGImage,
        id: UUID,
        output: ScreenshotOutputOptions,
        date: Date,
        sourceAppName: String?,
        sourceWindowTitle: String?,
        template: String?,
        preEncodedData: Data?,
        pixelScale: CGFloat,
        shouldAutoPrune: Bool
    ) throws -> URL {
        var producedResult: Result<URL, QuickAccessDragFileStoreError> = .failure(.storageUnavailable)
        defer {
            lock.withLock {
                if inFlightOperations[key] === operation {
                    _ = inFlightOperations.removeValue(forKey: key)
                }
            }
            operation.complete(with: producedResult)
        }

        do {
            let directoryExisted = try fileIOQueue.sync {
                try ensureDirectoryExistsOnIOQueue()
            }

            guard !operation.isMarkedRemoved else {
                producedResult = .failure(.storageUnavailable)
                throw QuickAccessDragFileStoreError.storageUnavailable
            }

            guard let data = preEncodedData ?? encodedData(from: image, output: output, pixelScale: pixelScale) else {
                producedResult = .failure(.encodingFailed)
                throw QuickAccessDragFileStoreError.encodingFailed
            }

            guard !operation.isMarkedRemoved else {
                producedResult = .failure(.storageUnavailable)
                throw QuickAccessDragFileStoreError.storageUnavailable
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

            let writtenURL = try fileIOQueue.sync {
                try writeFileOnIOQueue(
                    data: data,
                    id: id,
                    output: output,
                    preferredURL: preferredURL,
                    operation: operation
                )
            }
            producedResult = .success(writtenURL)
            if shouldAutoPrune && directoryExisted {
                scheduleBackgroundAutoPrune()
            }
            return writtenURL
        } catch let storeError as QuickAccessDragFileStoreError {
            producedResult = .failure(storeError)
            throw storeError
        } catch {
            producedResult = .failure(.storageUnavailable)
            throw QuickAccessDragFileStoreError.storageUnavailable
        }
    }

    private func runOnFileIOQueue<T: Sendable>(
        _ work: @escaping @Sendable () throws -> T
    ) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            fileIOQueue.async {
                do {
                    continuation.resume(returning: try work())
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    private func scheduleBackgroundAutoPrune() {
        let now = Date()
        pruneQueue.async { [self] in
            _ = try? self.pruneStaleFilesOnPruneQueue(referenceDate: now)
        }
    }

    @discardableResult
    private func ensureDirectoryExistsOnIOQueue() throws -> Bool {
        let existed = fileManager.fileExists(atPath: directory.path)
        do {
            try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
            return existed
        } catch {
            throw QuickAccessDragFileStoreError.storageUnavailable
        }
    }

    private static func canonicalFilePath(for url: URL) -> String {
        let parent = url.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL
        return parent.appendingPathComponent(url.lastPathComponent, isDirectory: false).path
    }

    private func writeFileOnIOQueue(
        data: Data,
        id: UUID,
        output: ScreenshotOutputOptions,
        preferredURL: URL,
        operation: InFlightOperation
    ) throws -> URL {
        guard !operation.isMarkedRemoved else {
            throw QuickAccessDragFileStoreError.storageUnavailable
        }

        if let existing = cachedFileURL(for: id, output: output) {
            return existing
        }

        let reservedSnapshot = lock.withLock { reservedPaths }
        let fileURL = availableFileURLOnIOQueue(for: preferredURL, reservedPaths: reservedSnapshot)
        let canonicalPath = Self.canonicalFilePath(for: fileURL)

        lock.withLock {
            _ = reservedPaths.insert(canonicalPath)
        }
        defer {
            lock.withLock {
                _ = reservedPaths.remove(canonicalPath)
            }
        }

        guard !operation.isMarkedRemoved else {
            throw QuickAccessDragFileStoreError.storageUnavailable
        }

        do {
            try data.write(to: fileURL, options: [.atomic])
        } catch {
            throw QuickAccessDragFileStoreError.storageUnavailable
        }

        let now = Date()
        lock.withLock {
            cachedEntries[id] = CachedEntry(
                url: fileURL,
                canonicalPath: canonicalPath,
                format: output.format,
                quality: output.quality,
                lastAccessedAt: now
            )
        }
        return fileURL
    }

    private func encodedData(from image: CGImage, output: ScreenshotOutputOptions, pixelScale: CGFloat) -> Data? {
        if let encoder {
            return encoder(image)
        }
        return ImageEncoders.default.encode(
            image, format: output.format, quality: output.quality, pixelScale: pixelScale
        )
    }

    private func availableFileURLOnIOQueue(
        for preferredURL: URL,
        reservedPaths: Set<String>
    ) -> URL {
        let directory = preferredURL.deletingLastPathComponent()
        let canonicalParent = directory.resolvingSymlinksInPath().standardizedFileURL.path

        func isAvailable(_ url: URL) -> Bool {
            let canonical = "\(canonicalParent)/\(url.lastPathComponent)"
            return !reservedPaths.contains(canonical)
                && !fileManager.fileExists(atPath: url.path)
        }

        if isAvailable(preferredURL) {
            return preferredURL
        }

        let baseName = preferredURL.deletingPathExtension().lastPathComponent
        let pathExtension = preferredURL.pathExtension

        var index = 2
        while true {
            let candidate = directory
                .appendingPathComponent("\(baseName) \(index)", isDirectory: false)
                .appendingPathExtension(pathExtension)
            if isAvailable(candidate) {
                return candidate
            }
            index += 1
        }
    }

    private func pruneStaleFilesOnPruneQueue(referenceDate: Date) throws -> [URL] {
        guard fileManager.fileExists(atPath: directory.path) else { return [] }

        let cutoff = referenceDate.addingTimeInterval(-staleFileAge)

        // Expire stale in-memory entries under the lock without performing disk I/O inside it.
        let activeCandidates: [(UUID, URL)] = lock.withLock {
            let activeInFlightIDs = Set(inFlightOperations.keys.map(\.id))
            cachedEntries = cachedEntries.filter { id, entry in
                activeInFlightIDs.contains(id) || entry.lastAccessedAt >= cutoff
            }
            return cachedEntries.map { ($0.key, $0.value.url) }
        }

        // Prune cache entries whose files disappeared on disk outside the lock.
        let missingEntries = activeCandidates.filter { !fileManager.fileExists(atPath: $0.1.path) }
        if !missingEntries.isEmpty {
            lock.withLock {
                for (id, url) in missingEntries where cachedEntries[id]?.url == url {
                    cachedEntries.removeValue(forKey: id)
                }
            }
        }

        // Only copy precomputed canonical path strings under the lock; never resolve symlinks inside it.
        let initialPreservedPaths: Set<String> = lock.withLock {
            var paths = reservedPaths
            for entry in cachedEntries.values {
                paths.insert(entry.canonicalPath)
            }
            return paths
        }

        let resolvedDirectory = directory.resolvingSymlinksInPath().standardizedFileURL
        let resolvedDirPath = resolvedDirectory.path
        let fileURLs = try fileManager.contentsOfDirectory(
            at: resolvedDirectory,
            includingPropertiesForKeys: [.contentModificationDateKey, .isRegularFileKey],
            options: [.skipsHiddenFiles]
        )
        onPruneDirectoryScan?()

        var staleCandidates: [(url: URL, canonicalPath: String)] = []
        staleCandidates.reserveCapacity(fileURLs.count)
        for fileURL in fileURLs where Self.prunableExtensions.contains(fileURL.pathExtension.lowercased()) {
            let canonicalPath = "\(resolvedDirPath)/\(fileURL.lastPathComponent)"
            guard !initialPreservedPaths.contains(canonicalPath) else { continue }

            let values = try fileURL.resourceValues(forKeys: [.contentModificationDateKey, .isRegularFileKey])
            guard values.isRegularFile == true,
                  let modificationDate = values.contentModificationDate,
                  modificationDate < cutoff else { continue }

            staleCandidates.append((fileURL, canonicalPath))
        }

        guard !staleCandidates.isEmpty else { return [] }

        return try fileIOQueue.sync { () -> [URL] in
            let currentPreserved: Set<String> = lock.withLock {
                var paths = reservedPaths
                for entry in cachedEntries.values {
                    paths.insert(entry.canonicalPath)
                }
                return paths
            }
            var removed: [URL] = []
            removed.reserveCapacity(staleCandidates.count)
            for candidate in staleCandidates {
                guard !currentPreserved.contains(candidate.canonicalPath) else { continue }
                do {
                    try fileManager.removeItem(at: candidate.url)
                    removed.append(candidate.url)
                } catch CocoaError.fileNoSuchFile {
                    continue
                }
            }
            return removed
        }
    }
}
