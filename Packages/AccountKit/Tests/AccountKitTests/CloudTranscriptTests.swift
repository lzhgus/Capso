import Foundation
import Testing
@testable import AccountKit

@MainActor
struct CloudTranscriptTests {
    let link = URL(string: "https://share.invalid/s/abcdefghijklmnopqrstuv")!
    let id = UUID()
    let body = Data(#"{"v":1,"cc":true,"lang":"en","lines":[[0,1,"synthetic"]],"chapters":[]}"#.utf8)

    private func status(active: Bool = true, flag: String = "true") -> String {
        let base = active ? Fixture.active : Fixture.noAccess
        return base.dropLast() + #","storage":{"used_bytes":1,"reserved_bytes":0,"quota_bytes":2,"max_file_bytes":2,"supports_transcript":"# + flag + "}}"
    }

    @Test func unsupportedOrWrongAccountMakesNoTranscriptRequest() async throws {
        let f = Fixture()
        try f.seed()
        let account = f.account()
        f.enqueue("/auth/v1/token", 200, f.login())
        for reply in [Fixture.active, status(flag: "false"), status(flag: "null"), status(active: false), status()] {
            f.enqueue("/status", 200, reply)
            await account.refreshStatus()
            let before = f.paths
            let owner = reply == status() ? UUID() : f.uid
            await #expect(throws: UploadError.accessRequired) {
                try await account.setTranscript(body, for: link, fileID: nil, accountID: owner)
            }
            #expect(f.paths == before)
        }
    }

    @Test func publishReplaceAndWithdrawAfterExpiry() async throws {
        let f = Fixture()
        try f.seed()
        let account = f.account()
        f.enqueue("/auth/v1/token", 200, f.login())
        f.enqueue("/status", 200, status())
        await account.refreshStatus()
        f.enqueue("/files", 200, #"{"items":[],"next_cursor":null}"#)
        await #expect(throws: UploadError.invalidFile) {
            try await account.setTranscript(body, for: link, fileID: nil, accountID: f.uid)
        }
        f.enqueue("/files", 200, """
            {"items":[],"next_cursor":"\(UUID())"}
            """)
        f.enqueue("/files", 200, """
            {"items":[{"id":"\(id)","link":"\(link)","type":"video/mp4","bytes":1,"created_at":""}]}
            """)
        let path = "/files/\(id)/transcript"
        f.enqueue(path, 200, #"{"saved":true}"#)
        let resolved = try await account.setTranscript(body, for: link, fileID: nil, accountID: f.uid)
        #expect(resolved == id)
        #expect(f.requests.last?.httpMethod == "PUT")
        #expect(f.requests.last?.httpBody == body)
        #expect(f.requests.last?.value(forHTTPHeaderField: "Content-Type") == "application/json")
        f.enqueue(path, 429, "", retryAfter: 7)
        await #expect(throws: UploadError.rateLimited(retryAfter: 7)) {
            try await account.setTranscript(body, for: link, fileID: id, accountID: f.uid)
        }
        f.enqueue(path, 200, #"{"saved":false}"#)
        await #expect(throws: UploadError.invalidResponse) {
            try await account.setTranscript(body, for: link, fileID: id, accountID: f.uid)
        }
        f.enqueue("/status", 200, status(active: false))
        await account.refreshStatus()
        for published in [true, false] {
            let field = published ? #","transcript":true"# : ""
            f.enqueue("/files", 200, """
                {"items":[{"id":"\(id)","link":"\(link)","type":"video/mp4","bytes":1,"created_at":""\(field)}]}
                """)
            let item = try await account.transcriptFile(for: link, accountID: f.uid)
            #expect(item?.id == id)
            #expect((item?.transcript == true) == published)
        }
        f.enqueue(path, 200, #"{"deleted":true}"#)
        _ = try await account.setTranscript(nil, for: link, fileID: id, accountID: f.uid)
        #expect(f.requests.last?.httpMethod == "DELETE")
        #expect(f.requests.last?.httpBody == nil)
        #expect(!f.logs.contains("synthetic"))
    }

    @Test func onlyAnExplicitlyMissingVideoAcknowledgesAWithdrawal() async throws {
        let f = Fixture()
        try f.seed()
        let account = f.account()
        f.enqueue("/auth/v1/token", 200, f.login())
        f.enqueue("/status", 200, status())
        await account.refreshStatus()
        let path = "/files/\(id)/transcript"
        for reply in ["", "Not Found", #"{"code":"unknown"}"#] {
            f.enqueue(path, 404, reply)
            await #expect(throws: UploadError.unavailable) {
                try await account.setTranscript(nil, for: link, fileID: id, accountID: f.uid)
            }
        }
        f.enqueue(path, 404, #"{"code":"not_found"}"#)
        await #expect(throws: UploadError.unavailable) {
            try await account.setTranscript(body, for: link, fileID: id, accountID: f.uid)
        }
        f.enqueue(path, 404, #"{"code":"not_found"}"#)
        let removed = try await account.setTranscript(nil, for: link, fileID: id, accountID: f.uid)
        #expect(removed == id)
    }

    @Test func repeatedLookupReadsTheMatchingPageAndRechecksItsFlag() async throws {
        let f = Fixture()
        try f.seed()
        let account = f.account()
        f.enqueue("/auth/v1/token", 200, f.login())
        f.enqueue("/status", 200, status())
        await account.refreshStatus()
        let cursor = UUID()
        func enqueueMatch(_ flag: String) {
            f.enqueue("/files", 200, """
            {"items":[{"id":"\(id)","link":"\(link)","type":"video/mp4","bytes":1,"created_at":""\(flag)}],"next_cursor":"\(UUID())"}
            """)
        }
        f.enqueue("/files", 200, """
        {"items":[],"next_cursor":"\(cursor)"}
        """)
        enqueueMatch(#","transcript":true"#)
        let first = try await account.transcriptFile(for: link, accountID: f.uid)
        #expect(first?.transcript == true)
        #expect(f.paths.filter { $0 == "/files" }.count == 2)
        enqueueMatch("")
        let next = try await account.transcriptFile(for: link, accountID: f.uid)
        #expect(next?.id == id && next?.transcript == nil)
        #expect(f.requests.last?.url?.query == "cursor=\(cursor.uuidString)")
        f.enqueue("/files", 200, #"{"items":[]}"#)
        enqueueMatch(#","transcript":true"#)
        let moved = try await account.transcriptFile(for: link, accountID: f.uid)
        #expect(moved?.transcript == true)
        #expect(f.requests.last?.url?.query == nil)
    }

    @Test func withdrawalNeedsAnExhaustiveListingToConfirmAbsence() async throws {
        let f = Fixture()
        try f.seed()
        let account = f.account()
        f.enqueue("/auth/v1/token", 200, f.login())
        f.enqueue("/status", 200, status())
        await account.refreshStatus()
        let page = #"{"items":[],"next_cursor":"\#(UUID())"}"#
        for (code, response) in [(500, ""), (404, ""), (200, page), (200, "{}")] {
            f.enqueue("/files", 200, page)
            f.enqueue("/files", code, response)
            await #expect(throws: (any Error).self) {
                try await account.setTranscript(nil, for: link, fileID: nil, accountID: f.uid)
            }
        }
        f.enqueue("/files", 200, page)
        f.enqueue("/files", 200, #"{"items":[]}"#)
        let result: UUID? = try await account.setTranscript(nil, for: link, fileID: nil, accountID: f.uid)
        #expect(result == nil)
        #expect(f.paths.filter { $0 == "/files" }.count == 10)
        #expect(!f.requests.contains { $0.httpMethod == "DELETE" })
    }
}
