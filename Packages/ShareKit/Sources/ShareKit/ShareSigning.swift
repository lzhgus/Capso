import CryptoKit
import Foundation
import SharedKit

enum ShareSigning {
    static func hmacSHA1(key: String, message: String) -> Data {
        let signature = HMAC<Insecure.SHA1>.authenticationCode(
            for: Data(message.utf8),
            using: SymmetricKey(data: Data(key.utf8))
        )
        return Data(signature)
    }

    static func sha1Hex(_ text: String) -> String {
        hex(Data(Insecure.SHA1.hash(data: Data(text.utf8))))
    }

    private static let hexDigits: [UInt8] = Array("0123456789abcdef".utf8)
    private static let rfc1123Lock = NSLock()
    private static let rfc1123Formatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "GMT")
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
        return formatter
    }()

    static func hex(_ data: Data) -> String {
        var bytes = [UInt8]()
        bytes.reserveCapacity(data.count * 2)
        for byte in data {
            bytes.append(hexDigits[Int(byte >> 4)])
            bytes.append(hexDigits[Int(byte & 0x0F)])
        }
        return String(decoding: bytes, as: UTF8.self)
    }

    static func base64(_ data: Data) -> String {
        data.base64EncodedString()
    }

    static func rfc1123Date(_ date: Date = Date()) -> String {
        rfc1123Lock.withLock { rfc1123Formatter.string(from: date) }
    }
}

enum ShareHTTP {
    static let defaultRequestTimeout: TimeInterval = 60
    static let defaultResourceTimeout: TimeInterval = 600

    static let defaultSession: URLSession = makeSession()

    static func makeSession(
        requestTimeout: TimeInterval = defaultRequestTimeout,
        resourceTimeout: TimeInterval = defaultResourceTimeout
    ) -> URLSession {
        let configuration = URLSessionConfiguration.default
        configuration.timeoutIntervalForRequest = requestTimeout
        configuration.timeoutIntervalForResource = resourceTimeout
        configuration.waitsForConnectivity = false
        return URLSession(configuration: configuration)
    }

    static func upload(
        request: URLRequest,
        file: URL,
        session: URLSession = defaultSession,
        networkPolicy: NetworkPolicy = .process
    ) async throws {
        try Task.checkCancellation()
        guard !networkPolicy.isOffline else {
            throw ShareError.offline
        }
        do {
            let (_, response) = try await session.upload(for: request, fromFile: file)
            try validate(response: response)
        } catch is CancellationError {
            throw CancellationError()
        } catch let urlError as URLError where urlError.code == .cancelled {
            throw CancellationError()
        }
    }

    static func data(
        request: URLRequest,
        session: URLSession = defaultSession,
        networkPolicy: NetworkPolicy = .process
    ) async throws {
        try Task.checkCancellation()
        guard !networkPolicy.isOffline else {
            throw ShareError.offline
        }
        do {
            let (_, response) = try await session.data(for: request)
            try validate(response: response)
        } catch is CancellationError {
            throw CancellationError()
        } catch let urlError as URLError where urlError.code == .cancelled {
            throw CancellationError()
        }
    }

    private static func validate(response: URLResponse) throws {
        guard let http = response as? HTTPURLResponse else {
            throw ShareError.network(underlying: "Missing HTTP response")
        }
        guard (200..<300).contains(http.statusCode) else {
            switch http.statusCode {
            case 401, 403:
                throw ShareError.invalidCredentials
            case 413, 507:
                throw ShareError.quotaExceeded
            default:
                throw ShareError.unknown("HTTP \(http.statusCode)")
            }
        }
    }
}
