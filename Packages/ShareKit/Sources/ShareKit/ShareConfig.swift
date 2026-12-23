// Packages/ShareKit/Sources/ShareKit/ShareConfig.swift

import Foundation

public enum ShareProvider: String, CaseIterable, Sendable {
    case r2 = "r2"
    case s3 = "s3"
    case tencentCOS = "tencentCOS"
    case aliyunOSS = "aliyunOSS"

    public var displayName: String {
        switch self {
        case .r2:
            return "Cloudflare R2"
        case .s3:
            return "Amazon S3"
        case .tencentCOS:
            return "Tencent COS"
        case .aliyunOSS:
            return "Aliyun OSS"
        }
    }
}

public struct ShareConfig: Sendable {
    public let provider: ShareProvider
    public let urlPrefix: String  // normalized: no trailing slash
    public let bucket: String
    public let fields: [String: String]
    private let normalizedPathPrefix: String

    public init(provider: ShareProvider, urlPrefix: String, bucket: String, fields: [String: String]) {
        self.provider = provider
        self.urlPrefix = ShareConfig.normalizePrefix(urlPrefix)
        self.bucket = bucket
        let trimmedFields = fields.mapValues { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        self.fields = trimmedFields
        self.normalizedPathPrefix = ShareConfig.normalizePathPrefix(trimmedFields["pathPrefix"])
    }

    public var accountID: String {
        value("accountID")
    }

    public var region: String {
        value("region")
    }

    public var endpoint: String? {
        nonEmpty("endpoint")
    }

    public var pathPrefix: String? {
        nonEmpty("pathPrefix")
    }

    public func value(_ key: String) -> String {
        fields[key] ?? ""
    }

    public func nonEmpty(_ key: String) -> String? {
        guard let raw = fields[key], !raw.isEmpty else { return nil }
        return raw
    }

    public func validateForUpload() throws {
        try ShareConfig.validatePrefix(urlPrefix)
        guard !bucket.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw ShareError.notConfigured
        }
        for key in provider.requiredFields {
            guard nonEmpty(key) != nil else {
                throw ShareError.notConfigured
            }
        }
    }

    public func objectKey(for key: String) -> String {
        normalizedPathPrefix.isEmpty ? key : normalizedPathPrefix + key
    }

    public func publicURL(forObjectKey key: String) -> URL {
        let encoded = ShareConfig.encodeObjectKey(key)
        if let url = URL(string: "\(urlPrefix)/\(encoded)") {
            return url
        }
        // `urlPrefix` is validated via `validatePrefix`; this only guards against
        // an unexpectedly unparseable encoded key.
        return URL(string: urlPrefix) ?? URL(fileURLWithPath: "/")
    }

    public static func normalizePrefix(_ prefix: String) -> String {
        var result = prefix
        while result.hasSuffix("/") {
            result.removeLast()
        }
        return result
    }

    public static func validatePrefix(_ prefix: String) throws {
        guard prefix.hasPrefix("https://") else {
            throw ShareError.invalidURLPrefix(reason: "Must start with https://")
        }
        guard let url = URL(string: prefix), let host = url.host, !host.isEmpty else {
            throw ShareError.invalidURLPrefix(reason: "Must contain a valid hostname")
        }
        guard url.query == nil, url.fragment == nil else {
            throw ShareError.invalidURLPrefix(reason: "Must not contain query string or fragment")
        }
    }

    public static func normalizePathPrefix(_ raw: String?) -> String {
        guard var value = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else {
            return ""
        }
        while value.hasPrefix("/") {
            value.removeFirst()
        }
        while value.hasSuffix("/") {
            value.removeLast()
        }
        return value.isEmpty ? "" : "\(value)/"
    }

    /// Lookup table for ASCII bytes permitted unescaped in an object key (`[A-Za-z0-9\-._~/]`).
    private static let asciiObjectKeyAllowed: [UInt8] = {
        var table = [UInt8](repeating: 0, count: 128)
        for c in UInt8(ascii: "A")...UInt8(ascii: "Z") { table[Int(c)] = 1 }
        for c in UInt8(ascii: "a")...UInt8(ascii: "z") { table[Int(c)] = 1 }
        for c in UInt8(ascii: "0")...UInt8(ascii: "9") { table[Int(c)] = 1 }
        table[Int(UInt8(ascii: "-"))] = 1
        table[Int(UInt8(ascii: "."))] = 1
        table[Int(UInt8(ascii: "_"))] = 1
        table[Int(UInt8(ascii: "~"))] = 1
        table[Int(UInt8(ascii: "/"))] = 1
        return table
    }()

    private static let upperHexDigits: [UInt8] = Array("0123456789ABCDEF".utf8)

    public static func encodeObjectKey(_ key: String) -> String {
        let utf8 = key.utf8
        var extraBytes = 0
        var hasNonASCII = false
        for byte in utf8 {
            if byte >= 0x80 {
                hasNonASCII = true
                break
            }
            if asciiObjectKeyAllowed[Int(byte)] == 0 {
                extraBytes &+= 2
            }
        }

        if !hasNonASCII {
            // Zero-allocation fast path when every byte is already URL-safe ASCII or '/'.
            if extraBytes == 0 {
                return key
            }
            let outCount = utf8.count + extraBytes
            return String(unsafeUninitializedCapacity: outCount) { dst in
                var i = 0
                for byte in utf8 {
                    if asciiObjectKeyAllowed[Int(byte)] != 0 {
                        dst[i] = byte
                        i &+= 1
                    } else {
                        dst[i] = 0x25 /* '%' */
                        dst[i &+ 1] = upperHexDigits[Int(byte >> 4)]
                        dst[i &+ 2] = upperHexDigits[Int(byte & 0x0F)]
                        i &+= 3
                    }
                }
                return i
            }
        }

        return key.split(separator: "/", omittingEmptySubsequences: false)
            .map { String($0).sharePercentEncoded() }
            .joined(separator: "/")
    }
}

private extension ShareProvider {
    var requiredFields: [String] {
        switch self {
        case .r2:
            return ["accountID"]
        case .s3, .tencentCOS, .aliyunOSS:
            return ["region"]
        }
    }
}

extension String {
    private static let sharePercentAllowed: CharacterSet = {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return allowed
    }()

    func sharePercentEncoded() -> String {
        addingPercentEncoding(withAllowedCharacters: Self.sharePercentAllowed) ?? self
    }
}
