import CryptoKit
import Darwin
import Foundation
import os
import SharedKit

/// Configuration for S3 / R2 object uploads (single PUT vs parallel multipart upload).
public struct S3UploadOptions: Sendable, Equatable {
    /// Minimum file size in bytes to trigger multipart upload. Default: 16 MiB.
    public let multipartThresholdBytes: Int
    /// Size of each multipart upload part in bytes. Default: 8 MiB.
    /// (S3/R2 require >= 5 MiB per part in production; smaller sizes are permitted for testing.)
    public let multipartPartSizeBytes: Int
    /// Maximum number of `UploadPart` requests in flight concurrently. Default: 4.
    public let maxConcurrentPartUploads: Int
    /// When `true`, sends `x-amz-content-sha256: UNSIGNED-PAYLOAD` to skip pre-upload SHA-256
    /// hashing over TLS. Strictly rejected when the target endpoint scheme is not `https`.
    public let unsignedPayloadOverHTTPS: Bool

    public static let defaultMultipartThresholdBytes = 16 * 1024 * 1024
    public static let defaultMultipartPartSizeBytes = 8 * 1024 * 1024
    public static let defaultMaxConcurrentPartUploads = 4
    public static let `default` = S3UploadOptions()

    public init(
        multipartThresholdBytes: Int = defaultMultipartThresholdBytes,
        multipartPartSizeBytes: Int = defaultMultipartPartSizeBytes,
        maxConcurrentPartUploads: Int = defaultMaxConcurrentPartUploads,
        unsignedPayloadOverHTTPS: Bool = false
    ) {
        self.multipartThresholdBytes = max(1, multipartThresholdBytes)
        self.multipartPartSizeBytes = max(1, multipartPartSizeBytes)
        self.maxConcurrentPartUploads = max(1, maxConcurrentPartUploads)
        self.unsignedPayloadOverHTTPS = unsignedPayloadOverHTTPS
    }
}

/// Per-task delegate enforcing a 64 KiB response-body cap and rejecting HTTP redirects
/// on signed object-store requests (preventing credential/scheme/origin leakage).
private final class BoundedNoRedirectDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private struct State {
        var response: URLResponse?
        var body = Data()
        var continuation: CheckedContinuation<(Data, URLResponse), Error>?
        var finished = false
    }

    private let state: OSAllocatedUnfairLock<State>

    init(continuation: CheckedContinuation<(Data, URLResponse), Error>) {
        self.state = OSAllocatedUnfairLock(uncheckedState: State(continuation: continuation))
    }

    func cancel() {
        let cont = state.withLockUnchecked { s -> CheckedContinuation<(Data, URLResponse), Error>? in
            guard !s.finished else { return nil }
            s.finished = true
            let c = s.continuation
            s.continuation = nil
            return c
        }
        cont?.resume(throwing: CancellationError())
    }

    private func fail(with error: Error, task: URLSessionTask) {
        let cont = state.withLockUnchecked { s -> CheckedContinuation<(Data, URLResponse), Error>? in
            guard !s.finished else { return nil }
            s.finished = true
            let c = s.continuation
            s.continuation = nil
            return c
        }
        task.cancel()
        cont?.resume(throwing: error)
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        let location = response.value(forHTTPHeaderField: "Location") ?? request.url?.absoluteString ?? ""
        let detail = location.isEmpty
            ? "HTTP redirect (\(response.statusCode)) rejected for signed S3 request"
            : "HTTP redirect (\(response.statusCode) -> \(location)) rejected for signed S3 request"
        fail(with: ShareError.network(underlying: detail), task: task)
        completionHandler(nil)
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void
    ) {
        if response.expectedContentLength > Int64(S3CompatibleHTTP.maxResponseBodyBytes) {
            completionHandler(.cancel)
            fail(
                with: ShareError.network(
                    underlying: "Response body exceeded \(S3CompatibleHTTP.maxResponseBodyBytes) byte limit"
                ),
                task: dataTask
            )
            return
        }
        state.withLockUnchecked { $0.response = response }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        let exceeded = state.withLockUnchecked { s -> Bool in
            guard !s.finished else { return false }
            if s.body.count + data.count > S3CompatibleHTTP.maxResponseBodyBytes {
                return true
            }
            s.body.append(data)
            return false
        }
        if exceeded {
            fail(
                with: ShareError.network(
                    underlying: "Response body exceeded \(S3CompatibleHTTP.maxResponseBodyBytes) byte limit"
                ),
                task: dataTask
            )
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        let outcome = state.withLockUnchecked { s -> (CheckedContinuation<(Data, URLResponse), Error>, Result<(Data, URLResponse), Error>)? in
            guard !s.finished, let cont = s.continuation else { return nil }
            s.finished = true
            s.continuation = nil
            if let error { return (cont, .failure(error)) }
            guard let response = s.response else {
                return (cont, .failure(ShareError.network(underlying: "Missing HTTP response")))
            }
            return (cont, .success((s.body, response)))
        }
        if let (cont, result) = outcome {
            cont.resume(with: result)
        }
    }
}

extension S3CompatibleHTTP {
    static let maxMultipartParts = 10_000
    static let readChunkBytes = 256 * 1024
    static let maxInMemoryPartBytes = 16 * 1024 * 1024
    static let maxTotalInMemoryBytes = 32 * 1024 * 1024
    static let maxResponseBodyBytes = 64 * 1024

    struct CompletedPart: Sendable, Equatable {
        let partNumber: Int
        let etag: String
    }

    struct MultipartPlan: Equatable, Sendable {
        let partSize: Int
        let partCount: Int
        let concurrency: Int
    }

    struct MultipartContext: Sendable {
        let target: Target
        let uploadId: String
        let region: String
        let accessKeyId: String
        let secretAccessKey: String
        let unsignedPayload: Bool
        let session: URLSession
    }

    // MARK: - Overflow-Safe Partitioning & Budget

    static func ceilDiv(_ numerator: Int, _ denominator: Int) -> Int {
        precondition(numerator >= 0 && denominator > 0)
        let (q, r) = numerator.quotientAndRemainder(dividingBy: denominator)
        return r == 0 ? q : (q + 1)
    }

    static func multipartPlan(fileSize: Int, options: S3UploadOptions) -> MultipartPlan {
        let minPartSize = ceilDiv(fileSize, maxMultipartParts)
        let effectivePartSize = max(options.multipartPartSizeBytes, minPartSize)
        let partCount = ceilDiv(fileSize, effectivePartSize)
        let budgetConcurrency: Int
        if effectivePartSize <= maxInMemoryPartBytes {
            budgetConcurrency = max(1, maxTotalInMemoryBytes / max(1, effectivePartSize))
        } else {
            // Ranges above 16 MiB stream through an O(1) 256 KiB buffer into a temp slice.
            budgetConcurrency = S3UploadOptions.defaultMaxConcurrentPartUploads
        }
        let concurrency = min(max(1, options.maxConcurrentPartUploads), partCount, budgetConcurrency)
        return MultipartPlan(partSize: effectivePartSize, partCount: partCount, concurrency: concurrency)
    }

    // MARK: - Bounded & Redirect-Free URLSession Transport

    private static func executeTask(_ task: URLSessionTask) async throws -> (Data, URLResponse) {
        try Task.checkCancellation()
        struct CancelState {
            var cancelled = false
            var delegate: BoundedNoRedirectDelegate?
        }
        let cancelState = OSAllocatedUnfairLock(uncheckedState: CancelState())
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let delegate = BoundedNoRedirectDelegate(continuation: continuation)
                let shouldStart = cancelState.withLockUnchecked { s -> Bool in
                    if s.cancelled || Task.isCancelled {
                        s.cancelled = true
                        return false
                    }
                    s.delegate = delegate
                    return true
                }
                guard shouldStart else {
                    task.cancel()
                    delegate.cancel()
                    return
                }
                task.delegate = delegate
                task.resume()
            }
        } onCancel: {
            let delegate = cancelState.withLockUnchecked { s -> BoundedNoRedirectDelegate? in
                s.cancelled = true
                let d = s.delegate
                s.delegate = nil
                return d
            }
            task.cancel()
            delegate?.cancel()
        }
    }

    static func executeData(request: URLRequest, session: URLSession) async throws -> (Data, URLResponse) {
        try await executeTask(session.dataTask(with: request))
    }

    static func executeUpload(request: URLRequest, body: Data, session: URLSession) async throws -> (Data, URLResponse) {
        try await executeTask(session.uploadTask(with: request, from: body))
    }

    static func executeUpload(request: URLRequest, fileURL: URL, session: URLSession) async throws -> (Data, URLResponse) {
        try await executeTask(session.uploadTask(with: request, fromFile: fileURL))
    }

    // MARK: - Multipart SigV4 Request Builders

    static func signedCreateMultipartUploadRequest(
        target: Target, region: String, accessKeyId: String, secretAccessKey: String,
        contentType: String, now: Date = Date()
    ) throws -> URLRequest {
        try signedRequest(
            method: "POST", target: target, queryItems: [("uploads", "")],
            region: region, accessKeyId: accessKeyId, secretAccessKey: secretAccessKey,
            contentType: contentType, contentSHA256: emptyPayloadHash, contentLength: 0, now: now
        )
    }

    static func signedUploadPartRequest(
        target: Target, uploadId: String, partNumber: Int, region: String,
        accessKeyId: String, secretAccessKey: String, payloadHash: String,
        contentLength: Int, now: Date = Date()
    ) throws -> URLRequest {
        try signedRequest(
            method: "PUT", target: target,
            queryItems: [("partNumber", "\(partNumber)"), ("uploadId", uploadId)],
            region: region, accessKeyId: accessKeyId, secretAccessKey: secretAccessKey,
            contentType: nil, contentSHA256: payloadHash, contentLength: contentLength, now: now
        )
    }

    static func signedCompleteMultipartUploadRequest(
        target: Target, uploadId: String, region: String,
        accessKeyId: String, secretAccessKey: String, xmlBody: Data, now: Date = Date()
    ) throws -> URLRequest {
        try signedRequest(
            method: "POST", target: target, queryItems: [("uploadId", uploadId)],
            region: region, accessKeyId: accessKeyId, secretAccessKey: secretAccessKey,
            contentType: "application/xml", contentSHA256: sha256Hex(xmlBody), contentLength: xmlBody.count, now: now
        )
    }

    static func signedAbortMultipartUploadRequest(
        target: Target, uploadId: String, region: String,
        accessKeyId: String, secretAccessKey: String, now: Date = Date()
    ) throws -> URLRequest {
        try signedRequest(
            method: "DELETE", target: target, queryItems: [("uploadId", uploadId)],
            region: region, accessKeyId: accessKeyId, secretAccessKey: secretAccessKey,
            contentType: nil, contentSHA256: emptyPayloadHash, contentLength: nil, now: now
        )
    }

    // MARK: - File Inspection & Bounded Range Reading

    /// Opens `file` non-blockingly (`O_NONBLOCK | O_CLOEXEC`) so FIFOs never hang, verifies it
    /// is a regular file, and returns `(fd, size)`. Caller owns `fd` and must close it.
    static func openRegularFile(_ file: URL) throws -> (fd: Int32, size: Int) {
        let fd = file.withUnsafeFileSystemRepresentation { path -> Int32 in
            guard let path else { errno = ENOENT; return -1 }
            return Darwin.open(path, O_RDONLY | O_NONBLOCK | O_CLOEXEC)
        }
        guard fd >= 0 else {
            let code = POSIXErrorCode(rawValue: errno) ?? .ENOENT
            throw ShareError.unknown("Couldn't read file for upload: \(POSIXError(code).localizedDescription)")
        }
        var st = stat()
        guard Darwin.fstat(fd, &st) == 0 else {
            let code = POSIXErrorCode(rawValue: errno) ?? .EIO
            Darwin.close(fd)
            throw ShareError.unknown("Couldn't read file for upload: \(POSIXError(code).localizedDescription)")
        }
        guard (st.st_mode & S_IFMT) == S_IFREG else {
            Darwin.close(fd)
            throw ShareError.unknown("Upload target is not a regular file")
        }
        return (fd, Int(st.st_size))
    }

    static func regularFileSize(of file: URL) throws -> Int {
        let (fd, size) = try openRegularFile(file)
        Darwin.close(fd)
        return size
    }

    /// Reads exact byte range `[offset, offset + length)` via stateless POSIX `pread`,
    /// handling `EINTR`, short reads, cancellation, and premature EOF without mutating the fd offset.
    static func readFileRange(fd: Int32, offset: Int64, length: Int) throws -> Data {
        try Task.checkCancellation()
        guard length > 0 else { return Data() }

        var data = Data(count: length)
        try data.withUnsafeMutableBytes { raw in
            guard let base = raw.baseAddress else { return }
            var totalRead = 0
            while totalRead < length {
                try Task.checkCancellation()
                let toRead = min(readChunkBytes, length - totalRead)
                let bytesRead = Darwin.pread(fd, base.advanced(by: totalRead), toRead, off_t(offset + Int64(totalRead)))
                if bytesRead > 0 {
                    totalRead &+= bytesRead
                } else if bytesRead == 0 {
                    throw ShareError.unknown("Unexpected end of file while reading upload part")
                } else if errno == EINTR {
                    continue
                } else {
                    let code = POSIXErrorCode(rawValue: errno) ?? .EIO
                    throw ShareError.unknown("Failed to read upload part: \(POSIXError(code).localizedDescription)")
                }
            }
        }
        return data
    }

    /// Copies `[offset, offset + length)` from `fd` into a temporary file using a single
    /// 256 KiB buffer (O(1) RAM) while optionally hashing in the same pass.
    static func writeRangeToTempSlice(
        fd: Int32,
        offset: Int64,
        length: Int,
        computeSHA256: Bool
    ) throws -> (url: URL, payloadHash: String) {
        try Task.checkCancellation()
        let sliceURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("capso-s3-slice-\(UUID().uuidString).tmp")
        let outFD = sliceURL.withUnsafeFileSystemRepresentation { path -> Int32 in
            guard let path else { errno = EINVAL; return -1 }
            return Darwin.open(path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        }
        guard outFD >= 0 else {
            let code = POSIXErrorCode(rawValue: errno) ?? .EIO
            throw ShareError.unknown("Couldn't create temporary upload slice: \(POSIXError(code).localizedDescription)")
        }
        var succeeded = false
        defer {
            Darwin.close(outFD)
            if !succeeded { try? FileManager.default.removeItem(at: sliceURL) }
        }

        let bufSize = min(readChunkBytes, max(1, length))
        let buf = UnsafeMutableRawPointer.allocate(byteCount: bufSize, alignment: 64)
        defer { buf.deallocate() }

        var hasher = SHA256()
        var totalCopied = 0
        while totalCopied < length {
            try Task.checkCancellation()
            let toRead = min(bufSize, length - totalCopied)
            let n = Darwin.pread(fd, buf, toRead, off_t(offset + Int64(totalCopied)))
            if n > 0 {
                if computeSHA256 {
                    hasher.update(bufferPointer: UnsafeRawBufferPointer(start: buf, count: n))
                }
                var written = 0
                while written < n {
                    let w = Darwin.write(outFD, buf.advanced(by: written), n - written)
                    if w > 0 {
                        written &+= w
                    } else if w < 0 && errno == EINTR {
                        continue
                    } else {
                        let code = POSIXErrorCode(rawValue: errno) ?? .EIO
                        throw ShareError.unknown("Failed writing temporary upload slice: \(POSIXError(code).localizedDescription)")
                    }
                }
                totalCopied &+= n
            } else if n == 0 {
                throw ShareError.unknown("Unexpected end of file while reading upload part")
            } else if errno == EINTR {
                continue
            } else {
                let code = POSIXErrorCode(rawValue: errno) ?? .EIO
                throw ShareError.unknown("Failed to read upload part: \(POSIXError(code).localizedDescription)")
            }
        }

        succeeded = true
        let hash = computeSHA256
            ? (length == 0 ? emptyPayloadHash : ShareSigning.hex(hasher.finalize()))
            : unsignedPayloadHash
        return (sliceURL, hash)
    }

    /// Uploads `[offset, offset + length)` from `fd`, staying within the 16 MiB per-part in-memory
    /// budget and spilling larger ranges to an O(1)-RAM streamed temporary slice.
    static func uploadFileRange(
        fd: Int32,
        offset: Int64,
        length: Int,
        unsignedPayload: Bool,
        session: URLSession,
        buildRequest: (_ payloadHash: String, _ contentLength: Int) throws -> URLRequest
    ) async throws -> (Data, URLResponse) {
        try Task.checkCancellation()
        if length <= maxInMemoryPartBytes {
            let data = try readFileRange(fd: fd, offset: offset, length: length)
            let payloadHash = unsignedPayload ? unsignedPayloadHash : sha256Hex(data)
            try Task.checkCancellation()
            let request = try buildRequest(payloadHash, data.count)
            return try await executeUpload(request: request, body: data, session: session)
        }

        let (sliceURL, payloadHash) = try writeRangeToTempSlice(
            fd: fd, offset: offset, length: length, computeSHA256: !unsignedPayload
        )
        defer { try? FileManager.default.removeItem(at: sliceURL) }
        try Task.checkCancellation()
        let request = try buildRequest(payloadHash, length)
        return try await executeUpload(request: request, fileURL: sliceURL, session: session)
    }

    // MARK: - CompleteMultipartUpload XML Assembly & S3 XML Error Parsing

    static func buildCompleteMultipartUploadXML(parts: [CompletedPart]) -> Data {
        let sorted = parts.sorted { $0.partNumber < $1.partNumber }
        var xml = "<CompleteMultipartUpload>"
        xml.reserveCapacity(64 + sorted.count * 72)
        for part in sorted {
            xml += "<Part><PartNumber>\(part.partNumber)</PartNumber><ETag>\(xmlEscape(part.etag))</ETag></Part>"
        }
        xml += "</CompleteMultipartUpload>"
        return Data(xml.utf8)
    }

    private static func xmlEscape(_ text: String) -> String {
        var out = ""
        out.reserveCapacity(text.utf8.count)
        for ch in text {
            switch ch {
            case "&": out += "&amp;"
            case "<": out += "&lt;"
            case ">": out += "&gt;"
            default: out.append(ch)
            }
        }
        return out
    }

    final class S3XMLResponseParser: NSObject, XMLParserDelegate {
        var rootLocalName: String?
        var sawErrorElement = false
        var errorCode: String?
        /// Verbatim provider `<Message>` text (untrimmed to preserve whitespace/newlines/`%`/`%@`).
        var errorMessage: String?
        var hasExtraErrorElements = false
        var parseError: Error?

        private var depth = 0
        private var errorDepth: Int?
        private var currentText = ""

        var hasCompleteResultRoot: Bool { rootLocalName == "CompleteMultipartUploadResult" }

        private static func localName(_ elementName: String) -> String {
            elementName.lastIndex(of: ":").map { String(elementName[elementName.index(after: $0)...]) } ?? elementName
        }

        static func parse(_ data: Data) -> (ok: Bool, parser: S3XMLResponseParser) {
            let trimmed = Data(data.drop(while: { $0 == 0x20 || $0 == 0x09 || $0 == 0x0A || $0 == 0x0D }))
            let delegate = S3XMLResponseParser()
            guard !trimmed.isEmpty else { return (false, delegate) }
            let xmlParser = XMLParser(data: trimmed)
            xmlParser.shouldProcessNamespaces = true
            xmlParser.shouldReportNamespacePrefixes = false
            xmlParser.shouldResolveExternalEntities = false
            xmlParser.delegate = delegate
            return (xmlParser.parse(), delegate)
        }

        func parser(
            _ parser: XMLParser, didStartElement elementName: String,
            namespaceURI: String?, qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]
        ) {
            let local = Self.localName(elementName)
            if depth == 0 && rootLocalName == nil { rootLocalName = local }
            if local == "Error" && errorDepth == nil {
                sawErrorElement = true
                errorDepth = depth
            } else if let errDepth = errorDepth, depth >= errDepth + 2 {
                // Any nested child inside <Code>/<Message>/etc. requires verbatim raw XML reporting.
                hasExtraErrorElements = true
            }
            depth += 1
            currentText = ""
        }

        func parser(_ parser: XMLParser, foundCharacters string: String) { currentText += string }

        func parser(_ parser: XMLParser, foundCDATA CDATABlock: Data) {
            if let text = String(data: CDATABlock, encoding: .utf8) { currentText += text }
        }

        func parser(
            _ parser: XMLParser, didEndElement elementName: String,
            namespaceURI: String?, qualifiedName qName: String?
        ) {
            depth = max(0, depth - 1)
            let local = Self.localName(elementName)
            if let errDepth = errorDepth {
                if depth == errDepth + 1 {
                    if local == "Code" {
                        let code = currentText.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !code.isEmpty && errorCode == nil { errorCode = code }
                    } else if local == "Message" {
                        if !currentText.isEmpty && errorMessage == nil { errorMessage = currentText }
                    } else {
                        hasExtraErrorElements = true
                    }
                }
                if depth == errDepth && local == "Error" { errorDepth = nil }
            }
            currentText = ""
        }

        func parser(_ parser: XMLParser, parseErrorOccurred parseError: Error) { self.parseError = parseError }
    }

    static func validateCompleteMultipartUploadResponse(response: URLResponse, body: Data) throws {
        try validate(response: response, body: body)
        guard let http = response as? HTTPURLResponse else {
            throw ShareError.network(underlying: "Missing HTTP response")
        }
        let statusCode = http.statusCode

        // Trim leading ASCII whitespace heartbeats so <?xml ...?> starts at byte 0.
        let trimmedBody = Data(body.drop(while: { $0 == 0x20 || $0 == 0x09 || $0 == 0x0A || $0 == 0x0D }))
        guard !trimmedBody.isEmpty else {
            throw ShareError.network(underlying: "Empty CompleteMultipartUpload response (HTTP \(statusCode))")
        }

        let (parsedOK, validator) = S3XMLResponseParser.parse(trimmedBody)

        if validator.sawErrorElement {
            let rawText = String(data: body, encoding: .utf8) ?? ""
            if let code = validator.errorCode {
                throw mapS3ErrorCode(
                    code,
                    message: validator.errorMessage,
                    rawText: rawText,
                    hasExtraDetails: validator.hasExtraErrorElements
                )
            }
            throw mapResponseError(statusCode: statusCode, body: body)
        }
        guard parsedOK && validator.parseError == nil else {
            throw ShareError.network(underlying: "Invalid or truncated CompleteMultipartUpload XML response (HTTP \(statusCode))")
        }
        guard validator.hasCompleteResultRoot else {
            throw ShareError.network(underlying: "Unexpected CompleteMultipartUpload root element (HTTP \(statusCode))")
        }
    }

    // MARK: - Parallel Multipart Upload Orchestration

    static func putObjectMultipart(
        fd: Int32,
        fileSize: Int,
        target: Target,
        region: String,
        accessKeyId: String,
        secretAccessKey: String,
        contentType: String,
        session: URLSession,
        options: S3UploadOptions
    ) async throws {
        try Task.checkCancellation()
        guard fileSize > 0 else {
            throw ShareError.unknown("Cannot multipart-upload an empty file")
        }

        let plan = multipartPlan(fileSize: fileSize, options: options)

        // 1. CreateMultipartUpload
        let createRequest = try signedCreateMultipartUploadRequest(
            target: target, region: region, accessKeyId: accessKeyId,
            secretAccessKey: secretAccessKey, contentType: contentType
        )
        let uploadId: String = try await performTransport {
            let (body, response) = try await executeData(request: createRequest, session: session)
            try validate(response: response, body: body)
            let bodyText = String(data: body, encoding: .utf8) ?? ""
            guard let parsedUploadId = xmlTag(bodyText, "UploadId") else {
                throw ShareError.network(underlying: "Missing UploadId in CreateMultipartUpload response")
            }
            return parsedUploadId
        }

        let ctx = MultipartContext(
            target: target, uploadId: uploadId, region: region,
            accessKeyId: accessKeyId, secretAccessKey: secretAccessKey,
            unsignedPayload: options.unsignedPayloadOverHTTPS, session: session
        )

        // 2. Bounded concurrent UploadPart transfers + 3. CompleteMultipartUpload.
        // Any error or Task cancellation triggers guaranteed AbortMultipartUpload cleanup.
        do {
            let completedParts = try await uploadAllParts(
                fd: fd, fileSize: fileSize, plan: plan, context: ctx
            )
            try Task.checkCancellation()

            let xmlBody = buildCompleteMultipartUploadXML(parts: completedParts)
            let completeRequest = try signedCompleteMultipartUploadRequest(
                target: ctx.target, uploadId: ctx.uploadId, region: ctx.region,
                accessKeyId: ctx.accessKeyId, secretAccessKey: ctx.secretAccessKey, xmlBody: xmlBody
            )
            let (completeBody, completeResponse) = try await executeUpload(
                request: completeRequest, body: xmlBody, session: ctx.session
            )
            try validateCompleteMultipartUploadResponse(response: completeResponse, body: completeBody)
        } catch {
            await abortMultipartUploadGuaranteed(context: ctx)
            throw mapTransportError(error)
        }
    }

    private static func uploadAllParts(
        fd: Int32, fileSize: Int, plan: MultipartPlan, context: MultipartContext
    ) async throws -> [CompletedPart] {
        var results: [CompletedPart] = []
        results.reserveCapacity(plan.partCount)

        try await withThrowingTaskGroup(of: CompletedPart.self) { group in
            var nextPartIndex = 0
            let initialWindow = min(plan.concurrency, plan.partCount)

            func schedulePart(_ partIndex: Int) {
                let offset = Int64(partIndex) * Int64(plan.partSize)
                let length = min(plan.partSize, fileSize - Int(offset))
                group.addTask {
                    try await uploadSinglePart(fd: fd, offset: offset, length: length, partNumber: partIndex + 1, context: context)
                }
            }

            while nextPartIndex < initialWindow {
                schedulePart(nextPartIndex)
                nextPartIndex += 1
            }

            do {
                for try await completed in group {
                    results.append(completed)
                    if nextPartIndex < plan.partCount {
                        try Task.checkCancellation()
                        schedulePart(nextPartIndex)
                        nextPartIndex += 1
                    }
                }
            } catch {
                group.cancelAll()
                throw error
            }
        }
        return results
    }

    static func uploadSinglePart(
        fd: Int32, offset: Int64, length: Int, partNumber: Int, context: MultipartContext
    ) async throws -> CompletedPart {
        let (body, response) = try await uploadFileRange(
            fd: fd, offset: offset, length: length,
            unsignedPayload: context.unsignedPayload, session: context.session
        ) { payloadHash, contentLength in
            try signedUploadPartRequest(
                target: context.target, uploadId: context.uploadId, partNumber: partNumber,
                region: context.region, accessKeyId: context.accessKeyId,
                secretAccessKey: context.secretAccessKey,
                payloadHash: payloadHash, contentLength: contentLength
            )
        }
        try validate(response: response, body: body)

        guard let http = response as? HTTPURLResponse,
              let etag = http.value(forHTTPHeaderField: "ETag")?.trimmingCharacters(in: .whitespacesAndNewlines),
              !etag.isEmpty else {
            throw ShareError.network(underlying: "Missing ETag in UploadPart \(partNumber) response")
        }
        return CompletedPart(partNumber: partNumber, etag: etag)
    }

    /// Sends `AbortMultipartUpload` inside an unstructured task that does not inherit caller
    /// cancellation, ensuring orphan parts are cleaned up on the wire even when cancelled.
    private static func abortMultipartUploadGuaranteed(context: MultipartContext) async {
        await Task<Void, Never> {
            guard var abortRequest = try? signedAbortMultipartUploadRequest(
                target: context.target, uploadId: context.uploadId, region: context.region,
                accessKeyId: context.accessKeyId, secretAccessKey: context.secretAccessKey
            ) else {
                return
            }
            abortRequest.timeoutInterval = 15
            _ = try? await executeData(request: abortRequest, session: context.session)
        }.value
    }
}
