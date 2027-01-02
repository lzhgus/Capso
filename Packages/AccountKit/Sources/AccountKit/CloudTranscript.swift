import Foundation

extension CloudAccount {
    /// Match the complete URL, never a client-provided path component. Hold
    /// one session generation across pages, even if the user signs in again.
    public func transcriptFile(for link: URL, accountID: UUID, knownID: UUID? = nil) async throws -> CloudFilePage.Item? {
        guard self.accountID == accountID, status?.storage?.supportsTranscript == true else {
            throw UploadError.accessRequired
        }
        let owner = try await session.uploadOwner()
        guard owner.id == accountID else { throw UploadError.notSignedIn }
        func fetch(after cursor: UUID?) async throws -> CloudFilePage {
            guard status?.storage?.supportsTranscript == true else { throw UploadError.accessRequired }
            return try await session.forUpload(owner) { [cloud] in
                try await cloud.files(cursor: cursor, token: $0, reportMissingCursor: true)
            }
        }
        func matches(_ item: CloudFilePage.Item) -> Bool {
            guard item.type.hasPrefix("video/") else { return false }
            return item.link == link || (item.link == nil && item.id == knownID)
        }

        // The cursor excludes the anchor itself. Use the preceding page's
        // cursor, never the target ID. A moved or deleted anchor is harmless.
        if let hint = transcriptCursors[link], hint.owner == accountID,
           knownID == nil || knownID == hint.file {
            do {
                let page = try await fetch(after: hint.cursor)
                if let match = page.items.first(where: { $0.id == hint.file && matches($0) }) { return match }
            } catch UploadError.invalidFile {
                // The anchor is no longer available. Restart from the first page.
            }
            transcriptCursors[link] = nil
        }
        var cursor: UUID?
        var seen = Set<UUID>()
        repeat {
            let page = try await fetch(after: cursor)
            if let item = page.items.first(where: { matches($0) }) {
                if let cursor { transcriptCursors[link] = (accountID, item.id, cursor) }
                return item
            }
            cursor = page.nextCursor
            if let cursor, !seen.insert(cursor).inserted { throw UploadError.invalidResponse }
        } while cursor != nil
        return nil
    }

    /// A nil document withdraws an existing transcript, including after expiry.
    public func setTranscript(_ document: Data?, for link: URL, fileID: UUID?, accountID: UUID) async throws -> UUID? {
        func checkAccess() throws {
            guard self.accountID == accountID, status?.storage?.supportsTranscript == true,
                  document == nil || status?.availableUntil != nil else { throw UploadError.accessRequired }
        }
        try checkAccess()
        guard !cloud.http.offline() else { throw UploadError.offlineMode }
        let owner = try await session.uploadOwner()
        guard owner.id == accountID else { throw UploadError.notSignedIn }
        let id: UUID
        if let fileID {
            id = fileID
        } else if let file = try await transcriptFile(for: link, accountID: accountID) {
            id = file.id
        } else {
            // Only a complete, successful listing can establish absence.
            // Missing pages, stale cursors and account changes must propagate.
            try Task.checkCancellation()
            try checkAccess()
            guard document == nil else { throw UploadError.invalidFile }
            return nil
        }
        try checkAccess()
        try await session.forUpload(owner) { [cloud] in
            try await cloud.setTranscript(document, fileID: id, token: $0)
        }
        return id
    }
}

private extension CloudClient {
    func setTranscript(_ document: Data?, fileID: UUID, token: String) async throws {
        let url = config.server.appending(path: "files").appending(path: fileID.uuidString).appending(path: "transcript")
        let reply: (Data, Int)
        do {
            reply = try await http.request(document == nil ? .removeTranscript : .saveTranscript,
                                           url: url, token: token, document: document)
        } catch let limit as CloudHTTP.RateLimit {
            throw UploadError.rateLimited(retryAfter: limit.retryAfter)
        }
        switch reply.1 {
        case 401: throw Unauthorized()
        case 403: throw UploadError.accessRequired
        case 404 where document == nil:
            // A route-level 404 says nothing about the published file.
            struct Missing: Decodable { let code: String }
            guard (try? JSONDecoder().decode(Missing.self, from: reply.0))?.code == "not_found" else {
                throw UploadError.unavailable
            }
        case 200:
            struct Result: Decodable { let saved, deleted: Bool? }
            let result = try JSONDecoder().decode(Result.self, from: reply.0)
            guard (document == nil ? result.deleted : result.saved) == true else { throw UploadError.invalidResponse }
        default: throw UploadError.unavailable
        }
    }
}
