import Foundation
import SharedKit
import Testing
@testable import ExportKit

struct ForegroundMediaTests {
    @Test func regularExportAlwaysSignalsForegroundWorkAndKeepsTheDestinationOnFailure() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data([1]).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        do {
            try await ExportStaging.write(to: url) { stage in
                #expect(ForegroundMedia.active)
                try Data([2]).write(to: stage)
                throw CancellationError()
            }
            Issue.record("Expected cancellation")
        } catch is CancellationError {}
        #expect(try Data(contentsOf: url) == Data([1]))
        try await ForegroundMedia.$backgroundExport.withValue(true) {
            try await ExportStaging.write(to: url) { stage in
                #expect(ForegroundMedia.backgroundExport)
                try Data([3]).write(to: stage)
            }
        }
        #expect(!ForegroundMedia.backgroundExport)
        #expect(try Data(contentsOf: url) == Data([3]))
    }
}
