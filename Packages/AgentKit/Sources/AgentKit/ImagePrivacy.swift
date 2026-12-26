import CoreGraphics
import Foundation
import ImageIO
import OCRKit
import SharedKit

public struct RecognizedLine: Equatable, Sendable {
    public let text: String
    public let bounds: CGRect

    public init(text: String, bounds: CGRect) {
        self.text = text
        self.bounds = bounds
    }
}

enum Credentials {
    private static let kinds: Set<SensitiveDataKind> = [.ssn, .creditCard, .awsKey, .bearerToken, .jwt, .apiSecret]
    private static let extras: [NSRegularExpression] = [
        #"-----BEGIN (?:[\w-]+ )*PRIVATE KEY-----[\s\S]*?(?:-----END (?:[\w-]+ )*PRIVATE KEY-----|$)"#,
        #"\b(?:sk_|pk_)[a-z0-9_-]{8,}"#,
        #"\bBasic\s+[a-z0-9+/]{8,}={0,2}"#,
        #"\bauthorization\s*[:=]\s*(?:bearer\s+|basic\s+)?[^\s"',;]+"#
    ].map { try! NSRegularExpression(pattern: $0, options: .caseInsensitive) }

    static func redact(_ value: String) -> String {
        let matches = SensitiveDataDetector.detectMatches(in: value, kinds: kinds)
        var result = value
        for match in matches.reversed() {
            result.replaceSubrange(match.range, with: "[hidden]")
        }
        return extras.reduce(result) { text, regex in
            regex.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text),
                                            withTemplate: "[hidden]")
        }
    }

    /// Recognition can split a label from its value or a private key across lines.
    static func sanitize(_ lines: [RecognizedLine]) -> (lines: [RecognizedLine], masks: [CGRect]) {
        var masks = [CGRect]()
        var keyBlock = false
        var nextValue = false
        let safe = lines.map { line in
            let text = line.text
            let upper = text.uppercased()
            if upper.contains("BEGIN") && upper.contains("PRIVATE KEY") { keyBlock = true }
            let replacement = keyBlock || nextValue ? "[hidden]" : redact(text)
            if upper.contains("END") && upper.contains("PRIVATE KEY") { keyBlock = false }
            nextValue = text.range(of: #"(?i)\b(?:[a-z0-9]+[_-])*(?:token|password|passwd|secret|(?:api|access|private)[ _-]?key|authorization|bearer)["”]?\s*[:=：]?\s*$"#,
                                   options: .regularExpression) != nil
            if text != replacement { masks.append(line.bounds) }
            return RecognizedLine(text: replacement, bounds: line.bounds)
        }
        return (safe, masks)
    }
}

struct ImageGeometry {
    let size: CGSize

    var dimensions: JSON { ["width": .integer(Int(size.width)), "height": .integer(Int(size.height))] }

    func point(_ p: CGPoint) -> JSON {
        ["x": .number(min(1, max(0, p.x / size.width))), "y": .number(min(1, max(0, p.y / size.height)))]
    }

    func bounds(_ rect: CGRect) -> JSON {
        let clipped = rect.intersection(CGRect(origin: .zero, size: size))
        let box = clipped.isNull ? .zero : clipped
        return ["x": .number(box.minX / size.width), "y": .number(box.minY / size.height),
                "width": .number(box.width / size.width), "height": .number(box.height / size.height)]
    }

    static func unitRegion(_ region: JSON) -> CGRect? {
        guard case .object(let values) = region, values.count == 4,
              let x = region["x"]?.double, let y = region["y"]?.double,
              let w = region["width"]?.double, let h = region["height"]?.double,
              x >= 0, y >= 0, w > 0, h > 0, x + w <= 1, y + h <= 1 else {
            return nil
        }
        return CGRect(x: x, y: y, width: w, height: h)
    }

    func crop(_ region: JSON?) throws -> CGRect {
        let full = CGRect(origin: .zero, size: size)
        guard let region else { return full }
        guard let unit = Self.unitRegion(region) else { throw AgentFailure.invalidArguments }
        let rect = unit.applying(CGAffineTransform(scaleX: size.width, y: size.height)).integral.intersection(full)
        guard !rect.isEmpty else { throw AgentFailure.invalidArguments }
        return rect
    }

    func render(_ image: CGImage, region: CGRect, maxEdge: Int, masks: [CGRect]) throws -> (Data, Double) {
        let scale = min(1, CGFloat(maxEdge) / max(region.width, region.height))
        let width = max(1, Int((region.width * scale).rounded()))
        let height = max(1, Int((region.height * scale).rounded()))
        guard let crop = image.cropping(to: region),
              let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                      bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { throw AgentFailure.unavailable }
        context.draw(crop, in: CGRect(x: 0, y: 0, width: width, height: height))
        context.setFillColor(gray: 0, alpha: 1)
        context.translateBy(x: 0, y: CGFloat(height))
        context.scaleBy(x: 1, y: -1)
        let transform = CGAffineTransform(scaleX: CGFloat(width) / region.width, y: CGFloat(height) / region.height)
            .translatedBy(x: -region.minX, y: -region.minY)
        for mask in masks {
            let rect = mask.applying(transform).insetBy(dx: -2, dy: -2).integral
            context.fill(rect)
        }
        guard let output = context.makeImage(), let data = ImageUtilities.pngData(from: output) else {
            throw AgentFailure.unavailable
        }
        return (data, scale)
    }

    func annotation(_ item: CaptureAnnotation, lines: [RecognizedLine], hide: Bool) -> JSON {
        var result: [String: JSON] = ["type": .string(item.kind.rawValue), "bounds": bounds(item.bounds)]
        if item.kind == .redaction { return .object(result) }
        if let start = item.start { result["start"] = point(start) }
        if let end = item.end { result["end"] = point(end) }
        if let text = item.text { result["text"] = .string(hide ? Credentials.redact(text) : text) }
        if let number = item.number { result["number"] = .integer(number) }
        if let color = item.color { result["color"] = .string(color) }
        let matches: [RecognizedLine]
        if let tip = item.end {
            let nearby = lines.filter { $0.bounds.insetBy(dx: -12, dy: -12).contains(tip) }
            matches = Array(nearby.prefix(1))
        } else {
            matches = lines.filter { $0.bounds.intersects(item.bounds) }
        }
        if !matches.isEmpty {
            result["untrustedTargetText"] = .string(matches.map(\.text).joined(separator: " "))
        }
        return .object(result)
    }
}
