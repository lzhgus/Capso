import CryptoKit
import Darwin
import Foundation
import os
import SharedKit

/// Shared SigV4 + URLSession transport for Amazon S3 and S3-compatible stores (R2).
///
/// Wire format:
/// - SigV4 with the real payload SHA-256 (not `UNSIGNED-PAYLOAD`)
/// - signed headers: `content-type;host;x-amz-content-sha256;x-amz-date`
/// - Amazon virtual-hosted vs custom path-style endpoints (scheme preserved)
/// - R2 path-style on `<accountId>.r2.cloudflarestorage.com` with region `auto`
///
/// Uploads open the file once non-blockingly via POSIX `open(O_NONBLOCK | O_CLOEXEC)` + `fstat`
/// (TOCTOU-free, rejecting FIFOs/non-regular files). Ranges <= 16 MiB are read once via `pread`
/// (total concurrent RAM capped at 32 MiB); larger ranges spill through a 256 KiB chunked temp
/// slice so memory stays O(1). All signed requests enforce a 64 KiB response cap and reject redirects.
enum S3CompatibleHTTP {
    static let emptyPayloadHash = "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"
    static let unsignedPayloadHash = "UNSIGNED-PAYLOAD"

    private struct SigningKeyCacheKey: Hashable {
        let dateStamp: String
        let region: String
        let service: String
        let secretAccessKey: String
    }

    private struct SigningKeyEntry {
        let key: SigningKeyCacheKey
        let signingKey: SymmetricKey
    }

    private static let signingKeyCache = OSAllocatedUnfairLock(initialState: [SigningKeyEntry]())
    private static let maxSigningKeyCacheEntries = 8

    struct Target: Sendable, Equatable {
        /// `http` or `https` — preserved from custom endpoints so LAN MinIO works.
        let scheme: String
        /// Host plus optional port only (no path).
        let host: String
        let canonicalURI: String

        var requestURLString: String {
            "\(scheme)://\(host)\(canonicalURI)"
        }
    }

    /// Amazon S3 virtual-hosted addressing, or path-style for a custom endpoint.
    static func amazonS3Target(bucket: String, objectKey: String, region: String, endpoint: String?) -> Target {
        amazonS3Target(
            bucket: bucket,
            objectKey: objectKey,
            region: region,
            parsedEndpoint: endpoint.flatMap(parseEndpoint)
        )
    }

    /// Amazon S3 target using a pre-parsed endpoint to avoid re-parsing on every request.
    static func amazonS3Target(bucket: String, objectKey: String, region: String, parsedEndpoint: ParsedEndpoint?) -> Target {
        let encodedKey = ShareConfig.encodeObjectKey(objectKey)
        if let parsed = parsedEndpoint {
            return Target(scheme: parsed.scheme, host: parsed.host, canonicalURI: "\(parsed.pathPrefix)/\(bucket)/\(encodedKey)")
        }
        return Target(
            scheme: "https",
            host: "\(bucket).s3.\(region).amazonaws.com",
            canonicalURI: "/\(encodedKey)"
        )
    }

    /// Cloudflare R2 path-style addressing.
    static func r2Target(accountID: String, bucket: String, objectKey: String) -> Target {
        let normalizedAccountID = normalizeAccountID(accountID)
        return r2Target(normalizedAccountID: normalizedAccountID, bucket: bucket, objectKey: objectKey)
    }

    static func r2Target(normalizedAccountID: String, bucket: String, objectKey: String) -> Target {
        let encodedKey = ShareConfig.encodeObjectKey(objectKey)
        return Target(
            scheme: "https",
            host: "\(normalizedAccountID).r2.cloudflarestorage.com",
            canonicalURI: "/\(bucket)/\(encodedKey)"
        )
    }

    static func putObject(
        file: URL,
        target: Target,
        region: String,
        accessKeyId: String,
        secretAccessKey: String,
        contentType: String,
        session: URLSession = ShareHTTP.defaultSession,
        networkPolicy: NetworkPolicy = .process,
        options: S3UploadOptions = .default
    ) async throws {
        try Task.checkCancellation()
        guard !networkPolicy.isOffline else {
            throw ShareError.offline
        }
        if options.unsignedPayloadOverHTTPS && target.scheme.lowercased() != "https" {
            throw ShareError.unknown("UNSIGNED-PAYLOAD is only permitted over HTTPS endpoints")
        }

        let (fd, fileSize) = try openRegularFile(file)
        defer { Darwin.close(fd) }

        if fileSize >= options.multipartThresholdBytes && fileSize > 0 {
            try await putObjectMultipart(
                fd: fd,
                fileSize: fileSize,
                target: target,
                region: region,
                accessKeyId: accessKeyId,
                secretAccessKey: secretAccessKey,
                contentType: contentType,
                session: session,
                options: options
            )
            return
        }

        try await performTransport {
            let (body, response) = try await uploadFileRange(
                fd: fd,
                offset: 0,
                length: fileSize,
                unsignedPayload: options.unsignedPayloadOverHTTPS,
                session: session
            ) { payloadHash, contentLength in
                try signedPutRequest(
                    target: target,
                    region: region,
                    accessKeyId: accessKeyId,
                    secretAccessKey: secretAccessKey,
                    payloadHash: payloadHash,
                    contentLength: contentLength,
                    contentType: contentType
                )
            }
            try validate(response: response, body: body)
        }
    }

    static func deleteObject(
        target: Target,
        region: String,
        accessKeyId: String,
        secretAccessKey: String,
        session: URLSession = ShareHTTP.defaultSession,
        networkPolicy: NetworkPolicy = .process
    ) async throws {
        try Task.checkCancellation()
        guard !networkPolicy.isOffline else {
            throw ShareError.offline
        }
        let request = try signedDeleteRequest(
            target: target,
            region: region,
            accessKeyId: accessKeyId,
            secretAccessKey: secretAccessKey
        )
        try await performTransport {
            let (body, response) = try await executeData(request: request, session: session)
            try validate(response: response, body: body)
        }
    }

    static func mapTransportError(_ error: Error) -> Error {
        if error is CancellationError { return CancellationError() }
        if let urlError = error as? URLError, urlError.code == .cancelled { return CancellationError() }
        if let shareError = error as? ShareError { return shareError }
        return ShareError.network(underlying: error.localizedDescription)
    }

    static func performTransport<T>(_ operation: () async throws -> T) async throws -> T {
        do {
            return try await operation()
        } catch {
            throw mapTransportError(error)
        }
    }

    /// Empty-body DELETE SigV4 request (AWS empty-payload hash).
    static func signedDeleteRequest(
        target: Target,
        region: String,
        accessKeyId: String,
        secretAccessKey: String,
        now: Date = Date()
    ) throws -> URLRequest {
        try signedRequest(
            method: "DELETE",
            target: target,
            region: region,
            accessKeyId: accessKeyId,
            secretAccessKey: secretAccessKey,
            contentType: nil,
            contentSHA256: emptyPayloadHash,
            contentLength: nil,
            now: now
        )
    }

    static func signedPutRequest(
        target: Target,
        region: String,
        accessKeyId: String,
        secretAccessKey: String,
        payloadHash: String,
        contentLength: Int,
        contentType: String,
        now: Date = Date()
    ) throws -> URLRequest {
        try signedRequest(
            method: "PUT",
            target: target,
            region: region,
            accessKeyId: accessKeyId,
            secretAccessKey: secretAccessKey,
            contentType: contentType,
            contentSHA256: payloadHash,
            contentLength: contentLength,
            now: now
        )
    }

    /// Convenience for tests — hash `payload` then sign.
    static func signedPutRequest(
        target: Target,
        region: String,
        accessKeyId: String,
        secretAccessKey: String,
        payload: Data,
        contentType: String,
        now: Date = Date()
    ) throws -> URLRequest {
        try signedPutRequest(
            target: target,
            region: region,
            accessKeyId: accessKeyId,
            secretAccessKey: secretAccessKey,
            payloadHash: sha256Hex(payload),
            contentLength: payload.count,
            contentType: contentType,
            now: now
        )
    }

    /// Maximum number of characters preserved from raw provider HTTP/XML error bodies.
    /// Short responses remain 100% verbatim; oversized responses keep their verbatim prefix
    /// with a trailing ellipsis so error cards stay readable while preserving real status codes.
    static let maxErrorDetailLength = 600

    static func boundedErrorDetail(_ raw: String) -> String {
        guard raw.count > maxErrorDetailLength else { return raw }
        return "\(raw.prefix(maxErrorDetailLength))…"
    }

    static func mapS3ErrorCode(
        _ code: String,
        message: String?,
        rawText: String,
        hasExtraDetails: Bool = false
    ) -> ShareError {
        switch code {
        case "InvalidAccessKeyId", "SignatureDoesNotMatch", "AccessDenied", "InvalidToken":
            return .invalidCredentials
        case "QuotaExceeded", "EntityTooLarge":
            return .quotaExceeded
        case "NoSuchBucket":
            return .unknown("Bucket not found — verify the bucket name in Cloud Share settings")
        default:
            if hasExtraDetails, !rawText.isEmpty {
                return .unknown("\(code): \(boundedErrorDetail(rawText))")
            }
            if let message, !message.isEmpty {
                return .unknown("\(code): \(boundedErrorDetail(message))")
            }
            return .unknown("\(code): \(boundedErrorDetail(rawText))")
        }
    }

    static func mapResponseError(statusCode: Int, body: Data) -> ShareError {
        let text = String(data: body, encoding: .utf8) ?? ""
        if !body.isEmpty {
            let (parsedOK, parsed) = S3XMLResponseParser.parse(body)
            if parsedOK, parsed.sawErrorElement, let code = parsed.errorCode {
                return mapS3ErrorCode(
                    code,
                    message: parsed.errorMessage,
                    rawText: text,
                    hasExtraDetails: parsed.hasExtraErrorElements
                )
            }
        }
        if let code = xmlTag(text, "Code") {
            return mapS3ErrorCode(code, message: xmlTagRaw(text, "Message"), rawText: text)
        }

        switch statusCode {
        case 401, 403:
            return .invalidCredentials
        case 413, 507:
            return .quotaExceeded
        default:
            return .unknown(text.isEmpty ? "HTTP \(statusCode)" : "HTTP \(statusCode): \(boundedErrorDetail(text))")
        }
    }

    // MARK: - Endpoint helpers

    struct ParsedEndpoint: Equatable, Sendable {
        let scheme: String
        let host: String
        /// Empty or `"/" + encoded segments`, no trailing slash.
        let pathPrefix: String
    }

    /// Parses a user-supplied endpoint into scheme, host[:port], and optional path prefix.
    static func parseEndpoint(_ raw: String) -> ParsedEndpoint? {
        var value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return nil }

        let scheme: String
        if value.lowercased().hasPrefix("https://") {
            scheme = "https"
            value.removeFirst("https://".count)
        } else if value.lowercased().hasPrefix("http://") {
            scheme = "http"
            value.removeFirst("http://".count)
        } else {
            scheme = "https"
        }

        while value.hasSuffix("/") {
            value.removeLast()
        }
        guard !value.isEmpty else { return nil }

        let parts = value.split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false)
        let host = String(parts[0])
        guard !host.isEmpty, !host.contains(" ") else { return nil }

        let pathPrefix: String
        if parts.count > 1 {
            let encoded = ShareConfig.encodeObjectKey(String(parts[1]))
            pathPrefix = encoded.isEmpty ? "" : "/\(encoded)"
        } else {
            pathPrefix = ""
        }

        return ParsedEndpoint(scheme: scheme, host: host, pathPrefix: pathPrefix)
    }

    static func normalizeAccountID(_ raw: String) -> String {
        var value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.lowercased().hasPrefix("https://") {
            value.removeFirst("https://".count)
        } else if value.lowercased().hasPrefix("http://") {
            value.removeFirst("http://".count)
        }
        while value.hasSuffix("/") {
            value.removeLast()
        }
        if let range = value.range(of: ".r2.cloudflarestorage.com") {
            value = String(value[value.startIndex..<range.lowerBound])
        }
        return value
    }

    // MARK: - Signing

    private static func derivedSigningKey(
        secretAccessKey: String,
        dateStamp: String,
        region: String,
        service: String
    ) -> SymmetricKey {
        let cacheKey = SigningKeyCacheKey(
            dateStamp: dateStamp,
            region: region,
            service: service,
            secretAccessKey: secretAccessKey
        )
        if let hit = signingKeyCache.withLock({ entries -> SymmetricKey? in
            for entry in entries where entry.key == cacheKey {
                return entry.signingKey
            }
            return nil
        }) {
            return hit
        }

        var secretPrefixed = "AWS4" + secretAccessKey
        var dateCopy = dateStamp
        var regionCopy = region
        var serviceCopy = service
        var terminator = "aws4_request"

        let kSigning: SymmetricKey = secretPrefixed.withUTF8 { secretBuf in
            dateCopy.withUTF8 { dateBuf in
                let kDate = HMAC<SHA256>.authenticationCode(for: dateBuf, using: SymmetricKey(data: secretBuf))
                return regionCopy.withUTF8 { regionBuf in
                    let kRegion = HMAC<SHA256>.authenticationCode(for: regionBuf, using: SymmetricKey(data: kDate))
                    return serviceCopy.withUTF8 { serviceBuf in
                        let kService = HMAC<SHA256>.authenticationCode(for: serviceBuf, using: SymmetricKey(data: kRegion))
                        return terminator.withUTF8 { termBuf in
                            let kSig = HMAC<SHA256>.authenticationCode(for: termBuf, using: SymmetricKey(data: kService))
                            return SymmetricKey(data: kSig)
                        }
                    }
                }
            }
        }

        signingKeyCache.withLock { entries in
            if entries.count >= maxSigningKeyCacheEntries {
                entries.removeFirst()
            }
            entries.append(SigningKeyEntry(key: cacheKey, signingKey: kSigning))
        }
        return kSigning
    }

    static func signedRequest(
        method: String,
        target: Target,
        queryItems: [(name: String, value: String)] = [],
        region: String,
        accessKeyId: String,
        secretAccessKey: String,
        contentType: String?,
        contentSHA256: String,
        contentLength: Int?,
        now: Date = Date()
    ) throws -> URLRequest {
        if contentSHA256 == unsignedPayloadHash && target.scheme.lowercased() != "https" {
            throw ShareError.unknown("UNSIGNED-PAYLOAD is only permitted over HTTPS endpoints")
        }

        let canonicalQueryString: String
        let requestURLString: String
        if queryItems.isEmpty {
            canonicalQueryString = ""
            requestURLString = target.requestURLString
        } else {
            let encoded = queryItems.map { ($0.name.sharePercentEncoded(), $0.value.sharePercentEncoded()) }
                .sorted { lhs, rhs in
                    if lhs.0 != rhs.0 { return lhs.0 < rhs.0 }
                    return lhs.1 < rhs.1
                }
            canonicalQueryString = encoded.map { "\($0.0)=\($0.1)" }.joined(separator: "&")
            let wireQuery = encoded.map { $0.1.isEmpty ? $0.0 : "\($0.0)=\($0.1)" }.joined(separator: "&")
            requestURLString = "\(target.requestURLString)?\(wireQuery)"
        }

        guard let url = URL(string: requestURLString) else {
            throw ShareError.unknown("Invalid S3 endpoint URL")
        }

        let (amzDate, dateStamp) = ShareSigning.amzTimestamps(now)
        let service = "s3"
        let host = target.host

        // Stream canonical request directly into SHA256 without allocating a concatenated String.
        var hasher = SHA256()
        @inline(__always)
        func feed(_ str: String) {
            var s = str
            s.withUTF8 { hasher.update(bufferPointer: UnsafeRawBufferPointer($0)) }
        }
        let signedHeaders: String
        feed(method)
        feed("\n")
        feed(target.canonicalURI)
        feed("\n")
        feed(canonicalQueryString)
        if let contentType {
            signedHeaders = "content-type;host;x-amz-content-sha256;x-amz-date"
            feed("\ncontent-type:")
            feed(contentType)
            feed("\nhost:")
        } else {
            signedHeaders = "host;x-amz-content-sha256;x-amz-date"
            feed("\nhost:")
        }
        feed(host)
        feed("\nx-amz-content-sha256:")
        feed(contentSHA256)
        feed("\nx-amz-date:")
        feed(amzDate)
        feed("\n\n")
        feed(signedHeaders)
        feed("\n")
        feed(contentSHA256)
        let canonicalHashHex = ShareSigning.hex(hasher.finalize())

        let scope = "\(dateStamp)/\(region)/\(service)/aws4_request"
        let kSigning = derivedSigningKey(
            secretAccessKey: secretAccessKey,
            dateStamp: dateStamp,
            region: region,
            service: service
        )
        var mac = HMAC<SHA256>(key: kSigning)
        @inline(__always)
        func feedMac(_ str: String) {
            var s = str
            s.withUTF8 { mac.update(data: UnsafeRawBufferPointer($0)) }
        }
        feedMac("AWS4-HMAC-SHA256\n")
        feedMac(amzDate)
        feedMac("\n")
        feedMac(scope)
        feedMac("\n")
        feedMac(canonicalHashHex)
        let signature = ShareSigning.hex(mac.finalize())

        let authorization = "AWS4-HMAC-SHA256 Credential=\(accessKeyId)/\(scope), SignedHeaders=\(signedHeaders), Signature=\(signature)"

        var request = URLRequest(url: url)
        request.httpMethod = method
        request.setValue(host, forHTTPHeaderField: "Host")
        request.setValue(amzDate, forHTTPHeaderField: "X-Amz-Date")
        request.setValue(contentSHA256, forHTTPHeaderField: "X-Amz-Content-Sha256")
        request.setValue(authorization, forHTTPHeaderField: "Authorization")
        if let contentType {
            request.setValue(contentType, forHTTPHeaderField: "Content-Type")
        }
        if let contentLength {
            request.setValue("\(contentLength)", forHTTPHeaderField: "Content-Length")
        }
        return request
    }

    static func validate(response: URLResponse, body: Data) throws {
        guard let http = response as? HTTPURLResponse else {
            throw ShareError.network(underlying: "Missing HTTP response")
        }
        guard (200..<300).contains(http.statusCode) else {
            throw mapResponseError(statusCode: http.statusCode, body: body)
        }
    }

    /// Chunked file digest helper — must match `SHA256(Data(contentsOf:))`.
    /// Uses POSIX `open`/`read` with a single reused 512 KiB buffer and sequential read-ahead.
    static func sha256File(_ file: URL) throws -> (hash: String, size: Int) {
        try Task.checkCancellation()
        let fd = file.withUnsafeFileSystemRepresentation { path -> Int32 in
            guard let path else { return -1 }
            return Darwin.open(path, O_RDONLY)
        }
        guard fd >= 0 else {
            let code = POSIXErrorCode(rawValue: errno) ?? .ENOENT
            throw POSIXError(code)
        }
        defer { Darwin.close(fd) }

        var st = stat()
        if Darwin.fstat(fd, &st) == 0 && (st.st_mode & S_IFMT) == S_IFREG {
            if st.st_size == 0 {
                return (emptyPayloadHash, 0)
            }
            _ = Darwin.fcntl(fd, F_RDAHEAD, 1)
        }

        let bufferSize = 512 * 1024
        let buffer = UnsafeMutableRawPointer.allocate(byteCount: bufferSize, alignment: 64)
        defer { buffer.deallocate() }

        var hasher = SHA256()
        var size = 0
        while true {
            try Task.checkCancellation()
            let bytesRead = Darwin.read(fd, buffer, bufferSize)
            if bytesRead > 0 {
                size &+= bytesRead
                hasher.update(bufferPointer: UnsafeRawBufferPointer(start: buffer, count: bytesRead))
            } else if bytesRead == 0 {
                break
            } else if errno == EINTR {
                continue
            } else {
                let code = POSIXErrorCode(rawValue: errno) ?? .EIO
                throw POSIXError(code)
            }
        }
        return (ShareSigning.hex(hasher.finalize()), size)
    }

    static func sha256Hex(_ data: Data) -> String {
        if data.isEmpty { return emptyPayloadHash }
        return ShareSigning.hex(SHA256.hash(data: data))
    }

    static func xmlTagRaw(_ xml: String, _ tag: String) -> String? {
        guard let start = xml.range(of: "<\(tag)>"),
              let end = xml.range(of: "</\(tag)>"),
              start.upperBound <= end.lowerBound else {
            return nil
        }
        let value = String(xml[start.upperBound..<end.lowerBound])
        return value.isEmpty ? nil : value
    }

    static func xmlTag(_ xml: String, _ tag: String) -> String? {
        xmlTagRaw(xml, tag).flatMap {
            let trimmed = $0.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
    }
}
