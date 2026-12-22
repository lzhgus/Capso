import CryptoKit
import Foundation
import SharedKit

enum ShareSigning {
    private static let hexDigits: [UInt8] = Array("0123456789abcdef".utf8)
    private static let weekdayBytes: [UInt8] = Array("SunMonTueWedThuFriSat".utf8)
    private static let monthBytes: [UInt8] = Array("JanFebMarAprMayJunJulAugSepOctNovDec".utf8)

    static func hmacSHA1(key: String, message: String) -> Data {
        var keyStr = key
        var msgStr = message
        return keyStr.withUTF8 { keyBuf in
            msgStr.withUTF8 { msgBuf in
                let signature = HMAC<Insecure.SHA1>.authenticationCode(
                    for: msgBuf,
                    using: SymmetricKey(data: keyBuf)
                )
                return Data(signature)
            }
        }
    }

    static func hmacSHA1Hex(key: String, message: String) -> String {
        var keyStr = key
        var msgStr = message
        return keyStr.withUTF8 { keyBuf in
            msgStr.withUTF8 { msgBuf in
                let signature = HMAC<Insecure.SHA1>.authenticationCode(
                    for: msgBuf,
                    using: SymmetricKey(data: keyBuf)
                )
                return hex(signature)
            }
        }
    }

    static func hmacSHA1Base64(key: String, message: String) -> String {
        var keyStr = key
        var msgStr = message
        return keyStr.withUTF8 { keyBuf in
            msgStr.withUTF8 { msgBuf in
                let signature = HMAC<Insecure.SHA1>.authenticationCode(
                    for: msgBuf,
                    using: SymmetricKey(data: keyBuf)
                )
                return signature.withUnsafeBytes { raw in
                    Data(bytesNoCopy: UnsafeMutableRawPointer(mutating: raw.baseAddress!), count: raw.count, deallocator: .none)
                        .base64EncodedString()
                }
            }
        }
    }

    static func sha1Hex(_ text: String) -> String {
        var copy = text
        return copy.withUTF8 { buf in
            hex(Insecure.SHA1.hash(data: buf))
        }
    }

    static func hex<B: ContiguousBytes>(_ bytes: B) -> String {
        bytes.withUnsafeBytes { raw in
            let count = raw.count
            guard count > 0, let src = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else {
                return ""
            }
            return String(unsafeUninitializedCapacity: count * 2) { dst in
                for i in 0..<count {
                    let byte = src[i]
                    dst[i &* 2] = hexDigits[Int(byte >> 4)]
                    dst[i &* 2 &+ 1] = hexDigits[Int(byte & 0x0F)]
                }
                return count * 2
            }
        }
    }

    static func hex(_ data: Data) -> String {
        data.withUnsafeBytes { raw in
            let count = raw.count
            guard count > 0, let src = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else {
                return ""
            }
            return String(unsafeUninitializedCapacity: count * 2) { dst in
                for i in 0..<count {
                    let byte = src[i]
                    dst[i &* 2] = hexDigits[Int(byte >> 4)]
                    dst[i &* 2 &+ 1] = hexDigits[Int(byte & 0x0F)]
                }
                return count * 2
            }
        }
    }

    static func base64(_ data: Data) -> String {
        data.base64EncodedString()
    }

    /// Lock-free UTC civil-date decomposition (Howard Hinnant's Gregorian algorithm).
    struct UTCComponents {
        let year: Int
        let month: Int    // 1...12
        let day: Int      // 1...31
        let hour: Int     // 0...23
        let minute: Int   // 0...59
        let second: Int   // 0...59
        let weekday: Int  // 0=Sun...6=Sat
    }

    @inline(__always)
    static func utcComponents(for date: Date) -> UTCComponents {
        let seconds = Int64(date.timeIntervalSince1970.rounded(.down))
        let days = seconds >= 0 ? seconds / 86_400 : (seconds - 86_399) / 86_400
        let rem = Int(seconds - days * 86_400)
        let hour = rem / 3600
        let minute = (rem % 3600) / 60
        let second = rem % 60
        let weekday = Int(((days + 4) % 7 + 7) % 7)

        let z = days + 719_468
        let era = (z >= 0 ? z : z - 146_096) / 146_097
        let doe = UInt64(z - era * 146_097)
        let yoe = (doe - doe / 1460 + doe / 36_524 - doe / 146_096) / 365
        let y = Int64(yoe) + era * 400
        let doy = doe - (365 * yoe + yoe / 4 - yoe / 100)
        let mp = (5 * doy + 2) / 153
        let day = Int(doy - (153 * mp + 2) / 5 + 1)
        let month = Int(mp < 10 ? mp + 3 : mp - 9)
        let year = Int(y + (month <= 2 ? 1 : 0))
        return UTCComponents(year: year, month: month, day: day, hour: hour, minute: minute, second: second, weekday: weekday)
    }

    @inline(__always)
    private static func writeTwoDigits(_ value: Int, into buf: UnsafeMutableBufferPointer<UInt8>, at offset: Int) {
        buf[offset] = 0x30 &+ UInt8(value / 10)
        buf[offset &+ 1] = 0x30 &+ UInt8(value % 10)
    }

    @inline(__always)
    private static func writeFourDigits(_ value: Int, into buf: UnsafeMutableBufferPointer<UInt8>, at offset: Int) {
        let v = max(0, min(9999, value))
        buf[offset] = 0x30 &+ UInt8(v / 1000)
        buf[offset &+ 1] = 0x30 &+ UInt8((v / 100) % 10)
        buf[offset &+ 2] = 0x30 &+ UInt8((v / 10) % 10)
        buf[offset &+ 3] = 0x30 &+ UInt8(v % 10)
    }

    /// Lock-free RFC 1123 GMT date (`EEE, dd MMM yyyy HH:mm:ss GMT`), 29 ASCII bytes.
    static func rfc1123Date(_ date: Date = Date()) -> String {
        let c = utcComponents(for: date)
        let wOff = c.weekday &* 3
        let mOff = (c.month &- 1) &* 3
        return String(unsafeUninitializedCapacity: 29) { buf in
            buf[0] = weekdayBytes[wOff]; buf[1] = weekdayBytes[wOff &+ 1]; buf[2] = weekdayBytes[wOff &+ 2]
            buf[3] = 0x2C /* ',' */
            buf[4] = 0x20 /* ' ' */
            writeTwoDigits(c.day, into: buf, at: 5)
            buf[7] = 0x20
            buf[8] = monthBytes[mOff]; buf[9] = monthBytes[mOff &+ 1]; buf[10] = monthBytes[mOff &+ 2]
            buf[11] = 0x20
            writeFourDigits(c.year, into: buf, at: 12)
            buf[16] = 0x20
            writeTwoDigits(c.hour, into: buf, at: 17)
            buf[19] = 0x3A /* ':' */
            writeTwoDigits(c.minute, into: buf, at: 20)
            buf[22] = 0x3A /* ':' */
            writeTwoDigits(c.second, into: buf, at: 23)
            buf[25] = 0x20
            buf[26] = 0x47 /* 'G' */
            buf[27] = 0x4D /* 'M' */
            buf[28] = 0x54 /* 'T' */
            return 29
        }
    }

    /// Lock-free AWS SigV4 timestamp pair (`yyyyMMdd'T'HHmmss'Z'`, `yyyyMMdd`).
    static func amzTimestamps(_ date: Date = Date()) -> (amz: String, stamp: String) {
        let c = utcComponents(for: date)
        let amz = String(unsafeUninitializedCapacity: 16) { buf in
            writeFourDigits(c.year, into: buf, at: 0)
            writeTwoDigits(c.month, into: buf, at: 4)
            writeTwoDigits(c.day, into: buf, at: 6)
            buf[8] = 0x54 /* 'T' */
            writeTwoDigits(c.hour, into: buf, at: 9)
            writeTwoDigits(c.minute, into: buf, at: 11)
            writeTwoDigits(c.second, into: buf, at: 13)
            buf[15] = 0x5A /* 'Z' */
            return 16
        }
        let stamp = String(unsafeUninitializedCapacity: 8) { buf in
            writeFourDigits(c.year, into: buf, at: 0)
            writeTwoDigits(c.month, into: buf, at: 4)
            writeTwoDigits(c.day, into: buf, at: 6)
            return 8
        }
        return (amz, stamp)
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
        // Object-store uploads/deletes do not use HTTP caches or cookies; disabling them
        // avoids disk URLCache & cookie-store overhead while keeping TLS/HTTP2 pooling.
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.httpMaximumConnectionsPerHost = 6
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
