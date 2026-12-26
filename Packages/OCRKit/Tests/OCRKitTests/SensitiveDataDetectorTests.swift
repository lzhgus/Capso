import CoreGraphics
import CoreText
import XCTest
@testable import OCRKit

final class SensitiveDataDetectorTests: XCTestCase {
    private func found(_ text: String) -> [String] {
        SensitiveDataDetector.detectMatches(in: text).map { "\($0.kind.rawValue)|\($0.matchedText)" }
    }

    // Assembled at runtime so secret scanners don't flag this file.
    private let awsKey = "AKIA" + "IOSFODNN7EXAMPLE"
    private let jwt = "eyJ" + "hbGciOiJIUzI1NiJ9" + ".eyJ" + "zdWIiOiIxMjM0NTY3ODkwIn0" + ".dozjgNryP4J3jVmNHl0w5N"

    // MARK: - Kinds

    func testEmail() {
        XCTAssertEqual(found("Contact jane.doe+work@mail.example.co.uk."), ["email|jane.doe+work@mail.example.co.uk"])
        XCTAssertEqual(found("icon@2x.png and @mention"), [])
    }

    func testPhone() {
        for phone in [
            "+1 (415) 555-0132", "+8613812345678", "+44 20 7946 0958", "(415) 555-0132", "415-555-0132",
            "415.555.0132", "1-415-555-0132", "010-12345678", "020 7946 0958", "03-1234-5678", "138 1234 5678",
        ] {
            XCTAssertEqual(found("Call \(phone) now"), ["phone|\(phone)"], phone)
        }
        XCTAssertEqual(found("415-555-0132 415-555-0199").count, 2)
    }

    func testPlainNumbersAndTimestampsAreNotPhones() {
        for text in [
            "1700000000", "1700000000000", "13812345678", "2024-01-15 10:30:45", "2024-01-15T10:30:45+08:00",
            "2024-01-15 10:30:45 +0800", "Total 1,234,567.89", "+1.23456789", "Order 1234567890",
            "550e8400-e29b-41d4-a716-446655440000", "0123 4567 8901 2345",
        ] {
            XCTAssertEqual(found(text), [], text)
        }
    }

    func testSSN() {
        XCTAssertEqual(found("SSN 123-45-6789"), ["ssn|123-45-6789"])
        XCTAssertEqual(found("1234-45-6789"), [])
    }

    func testCreditCard() {
        for card in [
            "4111 1111 1111 1111", "4111-1111-1111-1111", "4111111111111111", "3782 822463 10005",
            "378282246310005", "5555555555554444", "2223003122003222", "4222222222222", "3056 930902 5904",
        ] {
            XCTAssertEqual(found("Card \(card)"), ["creditCard|\(card)"], card)
        }
        XCTAssertEqual(found("4111 1111 1111 1111 123"), ["creditCard|4111 1111 1111 1111"])
        XCTAssertEqual(found("1234 4111 1111 1111 1111"), ["creditCard|4111 1111 1111 1111"])
    }

    func testNumbersFailingLuhnAreNotCards() {
        for text in ["4111 1111 1111 1112", "1234 5678 9012 3456", "Order 4111111111111112", "20240115123045"] {
            XCTAssertEqual(found(text), [], text)
        }
        XCTAssertTrue(SensitiveDataDetector.passesLuhn([7, 9, 9, 2, 7, 3, 9, 8, 7, 1, 3]))
        XCTAssertFalse(SensitiveDataDetector.passesLuhn([7, 9, 9, 2, 7, 3, 9, 8, 7, 1, 4]))
    }

    func testIPv4() {
        XCTAssertEqual(found("Host 192.168.1.10:8080"), ["ipv4|192.168.1.10"])
        XCTAssertEqual(found("Server 192.168.1.10 replied"), ["ipv4|192.168.1.10"])
        XCTAssertEqual(found("http://10.0.0.255/a"), ["ipv4|10.0.0.255"])
        for text in ["v1.3.0", "1.3.0", "v1.2.3.4", "Version 1.2.3.4", "256.1.1.1", "1.2.3.4.5", "1.2.3.999"] {
            XCTAssertEqual(found(text), [], text)
        }
    }

    func testTokens() {
        XCTAssertEqual(found("id \(awsKey) ok"), ["awsKey|\(awsKey)"])
        XCTAssertEqual(found("x\(awsKey)"), [])
        XCTAssertEqual(found("Authorization: Bearer abc.DEF-123=="), ["bearerToken|Bearer abc.DEF-123=="])
        XCTAssertEqual(found("The bearer of bad news uses Bearer authentication"), [])
        XCTAssertEqual(found("jwt \(jwt)"), ["jwt|\(jwt)"])
    }

    func testSecretPrefixes() {
        for secret in [
            "sk-" + "proj_abcDEF1234567890", "gh" + "p_abcdefghijklmnopqrst1234", "gh" + "o_abcdefghijklmnopqrst1234",
            "github" + "_pat_11ABCDEFG0123456789_x", "xox" + "b-1234567890-abc", "AI" + "za" + String(repeating: "a1-_B", count: 7),
        ] {
            XCTAssertEqual(found("use \(secret) here"), ["apiSecret|\(secret)"], secret)
        }
        XCTAssertEqual(found("task-management-system-overview"), [])
    }

    func testKeyValueSecretsMatchOnlyTheValue() {
        let cases = [
            ("The admin password: hunter2 expires soon", "hunter2"),
            ("API_KEY=abc123, next", "abc123"),
            ("access-key = zzz", "zzz"),
            ("AWS_SECRET_ACCESS_KEY=wJalr/bPx", "wJalr/bPx"),
            (#"{"token": "a b,c"}"#, "a b,c"),
            ("passwd='p;w'", "p;w"),
            ("密码 password：秘密123", "秘密123"),
            ("secret == s3cr3t", "s3cr3t"),
        ]
        for (text, value) in cases {
            XCTAssertEqual(found(text), ["apiSecret|\(value)"], text)
        }
        XCTAssertEqual(found("Forgot your password? Tokens are refreshed daily."), [])
    }

    // MARK: - Merging

    func testKindSelectionPrecedesOverlapMerging() {
        let text = "token=person@example.com 123-45-6789"
        let matches = SensitiveDataDetector.detectMatches(in: text, kinds: [.apiSecret])
        XCTAssertEqual(matches.map(\.kind), [.apiSecret])
        XCTAssertEqual(matches.map(\.matchedText), ["person@example.com"])
        XCTAssertTrue(SensitiveDataDetector.detectMatches(in: text, kinds: []).isEmpty)
    }

    func testOverlapsMergeAndMatchesAreInOrder() {
        XCTAssertEqual(found("Bearer \(jwt)"), ["bearerToken|Bearer \(jwt)"])
        XCTAssertEqual(found("token=\(awsKey)").count, 1)

        let text = "10.0.0.1 a@b.com 123-45-6789"
        let matches = SensitiveDataDetector.detectMatches(in: text)
        XCTAssertEqual(matches.map(\.kind), [.ipv4, .email, .ssn])
        for match in matches { XCTAssertEqual(String(text[match.range]), match.matchedText) }
    }

    func testDuplicateBoxesMergeButNeighborsDoNot() {
        func region(_ rect: CGRect) -> SensitiveRegion {
            SensitiveRegion(kind: .email, matchedText: "a@b.com", boundingBox: rect)
        }
        let merged = SensitiveDataDetector.mergeDuplicates([
            region(CGRect(x: 0, y: 0, width: 100, height: 20)),
            region(CGRect(x: 2, y: 1, width: 100, height: 20)),
            region(CGRect(x: 0, y: 18, width: 100, height: 20)),
        ])
        XCTAssertEqual(merged.map(\.boundingBox), [
            CGRect(x: 0, y: 0, width: 102, height: 21),
            CGRect(x: 0, y: 18, width: 100, height: 20),
        ])
    }

    // MARK: - Boxes from recognized lines

    func testEstimatedBoxCoversTheSubstringOnly() throws {
        let line = TextRegion(
            text: "Contact: jane@example.com for details",
            boundingBox: CGRect(x: 100, y: 50, width: 370, height: 20), confidence: 1
        )
        let box = try XCTUnwrap(SensitiveDataDetector.detectRegions(
            from: [line], imageSize: CGSize(width: 800, height: 600)
        ).first).boundingBox
        // 10 pt per character: the address is characters 9..<25.
        XCTAssertLessThanOrEqual(box.minX, 186)
        XCTAssertGreaterThanOrEqual(box.maxX, 354)
        XCTAssertGreaterThan(box.minX, 150)
        XCTAssertLessThan(box.maxX, 390)
        XCTAssertEqual(box.minY, 48)
        XCTAssertEqual(box.maxY, 72)
    }

    func testEstimatedBoxAllowsForWideCharacters() throws {
        // Wide characters take two cells, so the address really spans cells 20..<27 of 37.
        let text = String(repeating: "中", count: 10) + "a@bcd.com" + String(repeating: "x", count: 8)
        let range = try XCTUnwrap(text.range(of: "a@bcd.com"))
        let box = SensitiveDataDetector.estimatedBox(
            for: range, in: text, lineBox: CGRect(x: 0, y: 0, width: 370, height: 20)
        )
        XCTAssertGreaterThan(box.maxX, 275)
    }

    func testBoxesStayInsideTheImage() {
        let size = CGSize(width: 120, height: 18)
        let regions = SensitiveDataDetector.detectRegions(
            from: [TextRegion(text: "a@example.com", boundingBox: CGRect(x: 0, y: 0, width: 120, height: 18), confidence: 1)],
            imageSize: size
        )
        XCTAssertEqual(regions.map(\.boundingBox), [CGRect(origin: .zero, size: size)])
    }

    // MARK: - Boxes from a real image

    func testDetectsOnlyTheSensitiveSubstringInAnImage() async throws {
        let size = CGSize(width: 900, height: 200)
        let context = try XCTUnwrap(CGContext(
            data: nil, width: 900, height: 200, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        context.fill(CGRect(origin: .zero, size: size))
        let text = "Contact jane.doe@example.com for further details"
        let font = CTFontCreateWithName("Helvetica" as CFString, 32, nil)
        let line = CTLineCreateWithAttributedString(NSAttributedString(
            string: text, attributes: [NSAttributedString.Key(kCTFontAttributeName as String): font]
        ))
        context.textPosition = CGPoint(x: 40, y: 100)
        CTLineDraw(line, context)
        let image = try XCTUnwrap(context.makeImage())

        let regions = try await SensitiveDataDetector.detectRegions(in: image, languages: ["en-US"])
        XCTAssertEqual(regions.map(\.kind), [.email])
        let box = try XCTUnwrap(regions.first).boundingBox
        XCTAssertLessThanOrEqual(box.minX, 40 + CTLineGetOffsetForStringIndex(line, 8, nil) + 2)
        XCTAssertGreaterThanOrEqual(box.maxX, 40 + CTLineGetOffsetForStringIndex(line, 28, nil) - 2)
        XCTAssertGreaterThan(box.minX, 40 + CTLineGetOffsetForStringIndex(line, 5, nil))
        XCTAssertLessThan(box.maxX, 40 + CTLineGetOffsetForStringIndex(line, 33, nil))
        XCTAssertTrue(CGRect(origin: .zero, size: size).contains(box))
    }
}
