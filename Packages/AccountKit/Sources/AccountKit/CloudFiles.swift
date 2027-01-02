import Foundation

public struct CloudFilePage: Decodable, Sendable {
    public struct Item: Identifiable, Decodable, Sendable {
        public let id: UUID
        public let type: String
        public let bytes: Int64
        public let createdAt: String
        public let link: URL?
        public internal(set) var transcript: Bool? = nil
    }
    public let items: [Item]
    public let nextCursor: UUID?
}

extension CloudAccount {
    public struct Storage: Equatable, Sendable {
        public internal(set) var supportsTranscript = false
        public let usedBytes: Int64
        public let reservedBytes: Int64
        public let quotaBytes: Int64
        public let maxFileBytes: Int64
        public let linksUntil: Date?
        public internal(set) var deleteAfter: Date? = nil
    }

    /// Read upload limits without changing the settings or checkout state.
    public func uploadStatus() async throws -> Status {
        guard !cloud.http.offline() else { throw UploadError.offlineMode }
        let owner = try await session.uploadOwner()
        return try await session.forUpload(owner) { [cloud] in try await cloud.status(token: $0) }
    }

    public func files(cursor: UUID? = nil) async throws -> CloudFilePage {
        guard !cloud.http.offline() else { throw UploadError.offlineMode }
        let owner = try await session.uploadOwner()
        return try await session.forUpload(owner) { [cloud] in try await cloud.files(cursor: cursor, token: $0) }
    }

    public func deleteFile(_ id: UUID) async throws {
        guard !cloud.http.offline() else { throw UploadError.offlineMode }
        let owner = try await session.uploadOwner()
        try await session.forUpload(owner) { [cloud] in try await cloud.deleteFile(id, token: $0) }
    }

    /// Older history entries only store a public link. Never treat its last
    /// component as an upload ID, or trust a URL from another destination.
    @discardableResult
    public func deleteFile(matching link: URL) async throws -> UUID {
        var deleted: UUID?
        try await deleteFiles(matching: [link]) { deleted = $0 }
        guard let deleted else { throw UploadError.invalidFile }
        return deleted
    }

    /// Look up the batch before deleting anything. Deleting a cursor file
    /// during pagination would invalidate the next page.
    public func deleteFiles(matching links: Set<URL>, onMissing: () throws -> Void = { throw UploadError.invalidFile },
                            didDelete: (UUID) -> Void) async throws {
        guard !links.isEmpty else { return }
        guard !cloud.http.offline() else { throw UploadError.offlineMode }
        let owner = try await session.uploadOwner()
        var remaining = links
        var ids: [UUID] = []
        var cursor: UUID?
        var seen = Set<UUID>()
        repeat {
            let after = cursor
            let page = try await session.forUpload(owner) { [cloud] in try await cloud.files(cursor: after, token: $0) }
            for file in page.items {
                if let link = file.link, remaining.remove(link) != nil { ids.append(file.id) }
            }
            cursor = page.nextCursor
            if !remaining.isEmpty, let cursor, !seen.insert(cursor).inserted { throw UploadError.invalidResponse }
        } while !remaining.isEmpty && cursor != nil

        var failure: Error?
        for id in ids {
            try Task.checkCancellation()
            do {
                try await session.forUpload(owner) { [cloud] in try await cloud.deleteFile(id, token: $0) }
                didDelete(id)
            } catch { failure = error }
        }
        if !remaining.isEmpty { try onMissing() }
        if let failure { throw failure }
    }
}
