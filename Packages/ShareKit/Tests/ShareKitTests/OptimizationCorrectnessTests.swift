import Foundation
import Testing
@testable import ShareKit

@Suite("ShareKit Optimization Correctness Regressions")
struct OptimizationCorrectnessTests {
    @Test("Lock-free RFC1123 and AMZ timestamps match DateFormatter across leap years, boundaries, and pre-1970 dates")
    func lockFreeDatesMatchDateFormatter() {
        let rfcFmt = DateFormatter()
        rfcFmt.locale = Locale(identifier: "en_US_POSIX")
        rfcFmt.timeZone = TimeZone(identifier: "GMT")
        rfcFmt.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"

        let amzFmt = DateFormatter()
        amzFmt.locale = Locale(identifier: "en_US_POSIX")
        amzFmt.timeZone = TimeZone(identifier: "GMT")
        amzFmt.dateFormat = "yyyyMMdd'T'HHmmss'Z'"

        let timestamps: [TimeInterval] = [
            0,                     // 1970-01-01 00:00:00 Thu
            -1,                    // 1969-12-31 23:59:59 Wed
            -86_400,               // 1969-12-31 00:00:00 Wed
            -0.5,                  // fractional negative -> floors to -1
            0.999,                 // fractional positive -> floors to 0
            951_782_400,           // 2000-02-29 00:00:00 (century leap day)
            951_868_799.9,         // 2000-02-29 23:59:59
            1_709_164_800,         // 2024-02-29 00:00:00 (leap day)
            1_709_251_199,         // 2024-02-29 23:59:59
            1_735_689_599,         // 2024-12-31 23:59:59
            1_735_689_600,         // 2025-01-01 00:00:00
            1_785_412_800,         // 2026-07-30 12:00:00
            4_107_542_400,         // 2100-03-01 00:00:00 (non-leap century)
        ]

        for ts in timestamps {
            let date = Date(timeIntervalSince1970: ts)
            #expect(ShareSigning.rfc1123Date(date) == rfcFmt.string(from: date), "rfc1123 mismatch at \(ts)")
            let expectedAmz = amzFmt.string(from: date)
            let (amz, stamp) = ShareSigning.amzTimestamps(date)
            #expect(amz == expectedAmz, "amz mismatch at \(ts)")
            #expect(stamp == String(expectedAmz.prefix(8)), "stamp mismatch at \(ts)")
        }
    }

    @Test("Fast-path ShareConfig.encodeObjectKey matches Foundation percent-encoding for ASCII, specials, and Unicode")
    func encodeObjectKeyMatchesFoundation() {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        func reference(_ key: String) -> String {
            key.split(separator: "/", omittingEmptySubsequences: false)
                .map { String($0).addingPercentEncoding(withAllowedCharacters: allowed) ?? String($0) }
                .joined(separator: "/")
        }

        let keys = [
            "",
            "ab3x9k2.png",
            "screenshots/2026/ab3x9k2.png",
            "a//b/c",
            "clips/demo one (final) + 100% #1?.mp4",
            "special/~-._/a=b&c=d",
            "截图/café résumé.png",
        ]
        for key in keys {
            #expect(ShareConfig.encodeObjectKey(key) == reference(key), "mismatch for \(key)")
        }
    }

    @Test("sha256File handles 0-byte empty file using emptyPayloadHash")
    func sha256EmptyFile() throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("capso-empty-\(UUID().uuidString).bin")
        try Data().write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }

        let result = try S3CompatibleHTTP.sha256File(url)
        #expect(result.size == 0)
        #expect(result.hash == S3CompatibleHTTP.emptyPayloadHash)
    }
}
