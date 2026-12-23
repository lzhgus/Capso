import CryptoKit
import Darwin
import Foundation
import os
import SharedKit

/// Configuration for S3 / R2 object uploads (single PUT vs streaming parallel multipart upload).
public struct S3UploadOptions: Sendable, Equatable {
    /// Minimum file size in bytes to trigger multipart upload. Default: 16 MiB.
    public let multipartThresholdBytes: Int
    /// Size of each multipart upload part in bytes. Default: 8 MiB.
    /// (S3/R2 require >= 5 MiB per part in production; smaller sizes are permitted for testing.)
    public let multipartPartSizeBytes: Int
    /// Maximum number of `UploadPart` streams in flight concurrently. Default: 4.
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

/// Reference-counted POSIX file descriptor closed automatically once all concurrent
/// `pread` callers, delegates, and stream producers have released their references.
/// POSIX `pread` is stateless with respect to the file offset, so sharing one fd across
/// concurrent readers is thread-safe and immune to cancellation use-after-close / fd-reuse races.
final class ManagedFileDescriptor: Sendable {
    let rawValue: Int32

    init(file: URL) throws {
        let fd = file.withUnsafeFileSystemRepresentation { path -> Int32 in
            guard let path else {
                errno = ENOENT
                return -1
            }
            return Darwin.open(path, O_RDONLY)
        }
        guard fd >= 0 else {
            let code = POSIXErrorCode(rawValue: errno) ?? .ENOENT
            throw ShareError.unknown("Couldn't read file for upload: \(POSIXError(code).localizedDescription)")
        }
        self.rawValue = fd
    }

    init(rawValue: Int32) {
        self.rawValue = rawValue
    }

    func regularFileSize() throws -> Int {
        var st = stat()
        guard Darwin.fstat(rawValue, &st) == 0 else {
            let code = POSIXErrorCode(rawValue: errno) ?? .EIO
            throw POSIXError(code)
        }
        guard (st.st_mode & S_IFMT) == S_IFREG else {
            throw ShareError.unknown("Upload target is not a regular file")
        }
        return Int(st.st_size)
    }

    deinit {
        Darwin.close(rawValue)
    }
}

/// Event-driven bound-stream producer that reads `[offset, offset + length)` directly from a
/// reference-counted POSIX file descriptor via `pread` in 256 KiB chunks, driven by `CFWriteStream`
/// backpressure on a GCD serial queue — never loading the whole file or whole part into RAM.
final class FileRangeStreamProducer: @unchecked Sendable {
    private static let chunkBytes = 256 * 1024

    let inputStream: InputStream
    private let outputStream: OutputStream
    private let queue: DispatchQueue
    private let managedFD: ManagedFileDescriptor
    private let onError: @Sendable (Error) -> Void

    // Mutated exclusively on `queue`.
    private var currentOffset: Int64
    private var remaining: Int
    private var buffer: UnsafeMutablePointer<UInt8>?
    private var pendingOffset: Int = 0
    private var pendingCount: Int = 0
    private var closed: Bool = false

    init(
        managedFD: ManagedFileDescriptor,
        offset: Int64,
        length: Int,
        onError: @escaping @Sendable (Error) -> Void = { _ in }
    ) throws {
        var inStream: InputStream?
        var outStream: OutputStream?
        Stream.getBoundStreams(
            withBufferSize: Self.chunkBytes,
            inputStream: &inStream,
            outputStream: &outStream
        )
        guard let inStream, let outStream else {
            throw ShareError.unknown("Failed to allocate bound upload stream")
        }

        self.inputStream = inStream
        self.outputStream = outStream
        self.queue = DispatchQueue(label: "capso.sharekit.partstream")
        self.managedFD = managedFD
        self.onError = onError
        self.currentOffset = offset
        self.remaining = length
        self.buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: Self.chunkBytes)
    }

    deinit {
        if let buffer {
            buffer.deallocate()
            self.buffer = nil
        }
    }

    func start() {
        queue.async { [self] in
            guard !self.closed else { return }
            let ws: CFWriteStream = self.outputStream
            var context = CFStreamClientContext(
                version: 0,
                info: Unmanaged.passUnretained(self).toOpaque(),
                retain: { info in
                    guard let info else { return nil }
                    _ = Unmanaged<FileRangeStreamProducer>.fromOpaque(info).retain()
                    return info
                },
                release: { info in
                    guard let info else { return }
                    Unmanaged<FileRangeStreamProducer>.fromOpaque(info).release()
                },
                copyDescription: nil
            )
            let events: CFOptionFlags =
                CFStreamEventType.canAcceptBytes.rawValue |
                CFStreamEventType.errorOccurred.rawValue |
                CFStreamEventType.endEncountered.rawValue

            CFWriteStreamSetClient(ws, events, { _, eventType, info in
                guard let info else { return }
                let producer = Unmanaged<FileRangeStreamProducer>.fromOpaque(info).takeUnretainedValue()
                producer.handleStreamEvent(eventType)
            }, &context)
            CFWriteStreamSetDispatchQueue(ws, self.queue)
            if !CFWriteStreamOpen(ws) {
                self.failOnQueue(ShareError.unknown("Failed to open upload part stream"))
            }
        }
    }

    func cancel() {
        queue.async { [self] in
            self.teardownOnQueue()
        }
    }

    private func handleStreamEvent(_ eventType: CFStreamEventType) {
        guard !closed else { return }
        if eventType.contains(.errorOccurred) {
            let streamErr = CFWriteStreamCopyError(outputStream) as Error?
            failOnQueue(streamErr ?? ShareError.unknown("Upload part stream error"))
            return
        }
        if eventType.contains(.endEncountered) {
            if remaining > 0 || pendingCount > 0 {
                failOnQueue(ShareError.unknown("Upload part stream closed prematurely"))
            } else {
                teardownOnQueue()
            }
            return
        }
        guard eventType.contains(.canAcceptBytes) else { return }

        let ws: CFWriteStream = outputStream
        guard let buf = buffer else {
            teardownOnQueue()
            return
        }

        while !closed && CFWriteStreamCanAcceptBytes(ws) {
            if pendingCount == 0 {
                if remaining <= 0 {
                    teardownOnQueue()
                    return
                }
                let toRead = min(Self.chunkBytes, remaining)
                var bytesRead: Int
                repeat {
                    bytesRead = Darwin.pread(managedFD.rawValue, buf, toRead, off_t(currentOffset))
                } while bytesRead < 0 && errno == EINTR

                if bytesRead < 0 {
                    let code = POSIXErrorCode(rawValue: errno) ?? .EIO
                    failOnQueue(ShareError.unknown("Failed to read upload part: \(POSIXError(code).localizedDescription)"))
                    return
                }
                if bytesRead == 0 {
                    failOnQueue(ShareError.unknown("Unexpected end of file while streaming upload part"))
                    return
                }
                currentOffset &+= Int64(bytesRead)
                remaining &-= bytesRead
                pendingOffset = 0
                pendingCount = bytesRead
            }

            let written = CFWriteStreamWrite(ws, buf.advanced(by: pendingOffset), pendingCount)
            if written > 0 {
                pendingOffset &+= written
                pendingCount &-= written
                if pendingCount == 0 && remaining <= 0 {
                    teardownOnQueue()
                    return
                }
            } else if written == 0 {
                return
            } else {
                let streamErr = CFWriteStreamCopyError(ws) as Error?
                failOnQueue(streamErr ?? ShareError.unknown("Failed writing upload part stream"))
                return
            }
        }
    }

    private func failOnQueue(_ error: Error) {
        guard !closed else { return }
        teardownOnQueue()
        onError(error)
    }

    private func teardownOnQueue() {
        guard !closed else { return }
        closed = true
        let ws: CFWriteStream = outputStream
        CFWriteStreamSetClient(ws, 0, nil, nil)
        CFWriteStreamSetDispatchQueue(ws, nil)
        CFWriteStreamClose(ws)
        if let buf = buffer {
            buf.deallocate()
            buffer = nil
        }
    }
}

/// Per-task `URLSessionDataDelegate` that streams a single file range via `FileRangeStreamProducer`
/// when `URLSession` requests a body stream, and collects the response headers + bounded body.
private final class StreamedPartUploadDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private static let maxResponseBodyBytes = 64 * 1024

    private struct State {
        var response: URLResponse?
        var body = Data()
        var producer: FileRangeStreamProducer?
        var continuation: CheckedContinuation<(Data, URLResponse), Error>?
        var finished = false
    }

    private let managedFD: ManagedFileDescriptor
    private let offset: Int64
    private let length: Int
    private let state: OSAllocatedUnfairLock<State>

    init(
        managedFD: ManagedFileDescriptor,
        offset: Int64,
        length: Int,
        continuation: CheckedContinuation<(Data, URLResponse), Error>
    ) {
        self.managedFD = managedFD
        self.offset = offset
        self.length = length
        self.state = OSAllocatedUnfairLock(uncheckedState: State(
            response: nil,
            body: Data(),
            producer: nil,
            continuation: continuation,
            finished: false
        ))
    }

    func cancel() {
        let (producer, cont) = state.withLockUnchecked { s -> (FileRangeStreamProducer?, CheckedContinuation<(Data, URLResponse), Error>?) in
            let p = s.producer
            s.producer = nil
            guard !s.finished else { return (p, nil) }
            s.finished = true
            let c = s.continuation
            s.continuation = nil
            return (p, c)
        }
        producer?.cancel()
        cont?.resume(throwing: CancellationError())
    }

    func fail(with error: Error, task: URLSessionTask) {
        let (producer, cont) = state.withLockUnchecked { s -> (FileRangeStreamProducer?, CheckedContinuation<(Data, URLResponse), Error>?) in
            let p = s.producer
            s.producer = nil
            guard !s.finished else { return (p, nil) }
            s.finished = true
            let c = s.continuation
            s.continuation = nil
            return (p, c)
        }
        producer?.cancel()
        task.cancel()
        cont?.resume(throwing: error)
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        needNewBodyStream completionHandler: @escaping @Sendable (InputStream?) -> Void
    ) {
        guard !state.withLockUnchecked({ $0.finished }) else {
            completionHandler(nil)
            return
        }
        if length == 0 {
            completionHandler(InputStream(data: Data()))
            return
        }
        do {
            let producer = try FileRangeStreamProducer(
                managedFD: managedFD,
                offset: offset,
                length: length,
                onError: { [weak self, weak task] error in
                    guard let self, let task else { return }
                    self.fail(with: error, task: task)
                }
            )
            let (previous, shouldStart) = state.withLockUnchecked { s -> (FileRangeStreamProducer?, Bool) in
                let prev = s.producer
                if s.finished {
                    s.producer = nil
                    return (prev, false)
                }
                s.producer = producer
                return (prev, true)
            }
            previous?.cancel()
            guard shouldStart else {
                producer.cancel()
                completionHandler(nil)
                return
            }
            producer.start()
            completionHandler(producer.inputStream)
        } catch {
            completionHandler(nil)
            fail(with: error, task: task)
        }
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void
    ) {
        state.withLockUnchecked { s in
            s.response = response
        }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        state.withLockUnchecked { s in
            guard !s.finished else { return }
            let room = Self.maxResponseBodyBytes - s.body.count
            if room > 0 {
                s.body.append(data.prefix(room))
            }
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        let (producer, outcome) = state.withLockUnchecked { s -> (FileRangeStreamProducer?, (CheckedContinuation<(Data, URLResponse), Error>, Result<(Data, URLResponse), Error>)?) in
            let p = s.producer
            s.producer = nil
            guard !s.finished, let cont = s.continuation else { return (p, nil) }
            s.finished = true
            s.continuation = nil
            if let error {
                return (p, .some((cont, .failure(error))))
            }
            guard let response = s.response else {
                return (p, .some((cont, .failure(ShareError.network(underlying: "Missing HTTP response")))))
            }
            return (p, .some((cont, .success((s.body, response)))))
        }
        producer?.cancel()
        if let (cont, result) = outcome {
            cont.resume(with: result)
        }
    }
}

extension S3CompatibleHTTP {
    private static let maxMultipartParts = 10_000

    struct CompletedPart: Sendable, Equatable {
        let partNumber: Int
        let etag: String
    }

    // MARK: - Multipart SigV4 Request Builders

    static func signedCreateMultipartUploadRequest(
        target: Target,
        region: String,
        accessKeyId: String,
        secretAccessKey: String,
        contentType: String,
        now: Date = Date()
    ) throws -> URLRequest {
        try signedRequest(
            method: "POST",
            target: target,
            queryItems: [(name: "uploads", value: "")],
            region: region,
            accessKeyId: accessKeyId,
            secretAccessKey: secretAccessKey,
            contentType: contentType,
            contentSHA256: emptyPayloadHash,
            contentLength: 0,
            now: now
        )
    }

    static func signedUploadPartRequest(
        target: Target,
        uploadId: String,
        partNumber: Int,
        region: String,
        accessKeyId: String,
        secretAccessKey: String,
        payloadHash: String,
        contentLength: Int,
        now: Date = Date()
    ) throws -> URLRequest {
        try signedRequest(
            method: "PUT",
            target: target,
            queryItems: [
                (name: "partNumber", value: "\(partNumber)"),
                (name: "uploadId", value: uploadId),
            ],
            region: region,
            accessKeyId: accessKeyId,
            secretAccessKey: secretAccessKey,
            contentType: nil,
            contentSHA256: payloadHash,
            contentLength: contentLength,
            now: now
        )
    }

    static func signedCompleteMultipartUploadRequest(
        target: Target,
        uploadId: String,
        region: String,
        accessKeyId: String,
        secretAccessKey: String,
        xmlBody: Data,
        now: Date = Date()
    ) throws -> URLRequest {
        try signedRequest(
            method: "POST",
            target: target,
            queryItems: [(name: "uploadId", value: uploadId)],
            region: region,
            accessKeyId: accessKeyId,
            secretAccessKey: secretAccessKey,
            contentType: "application/xml",
            contentSHA256: sha256Hex(xmlBody),
            contentLength: xmlBody.count,
            now: now
        )
    }

    static func signedAbortMultipartUploadRequest(
        target: Target,
        uploadId: String,
        region: String,
        accessKeyId: String,
        secretAccessKey: String,
        now: Date = Date()
    ) throws -> URLRequest {
        try signedRequest(
            method: "DELETE",
            target: target,
            queryItems: [(name: "uploadId", value: uploadId)],
            region: region,
            accessKeyId: accessKeyId,
            secretAccessKey: secretAccessKey,
            contentType: nil,
            contentSHA256: emptyPayloadHash,
            contentLength: nil,
            now: now
        )
    }

    // MARK: - File Inspection & Range Hashing

    static func regularFileSize(of file: URL) throws -> Int {
        let fd = file.withUnsafeFileSystemRepresentation { path -> Int32 in
            guard let path else {
                errno = ENOENT
                return -1
            }
            return Darwin.open(path, O_RDONLY)
        }
        guard fd >= 0 else {
            let code = POSIXErrorCode(rawValue: errno) ?? .ENOENT
            throw POSIXError(code)
        }
        defer { Darwin.close(fd) }

        var st = stat()
        guard Darwin.fstat(fd, &st) == 0 else {
            let code = POSIXErrorCode(rawValue: errno) ?? .EIO
            throw POSIXError(code)
        }
        guard (st.st_mode & S_IFMT) == S_IFREG else {
            throw ShareError.unknown("Upload target is not a regular file")
        }
        return Int(st.st_size)
    }

    /// Computes SHA-256 of `[offset, offset + length)` directly via POSIX `pread`
    /// using a single reused 256 KiB buffer without advancing the fd offset or loading the part in RAM.
    static func sha256FileRange(fd: Int32, offset: Int64, length: Int) throws -> String {
        if length == 0 { return emptyPayloadHash }
        let bufferSize = min(length, 256 * 1024)
        let buffer = UnsafeMutableRawPointer.allocate(byteCount: bufferSize, alignment: 64)
        defer { buffer.deallocate() }

        var hasher = SHA256()
        var currentOffset = offset
        var remaining = length
        while remaining > 0 {
            try Task.checkCancellation()
            let toRead = min(bufferSize, remaining)
            let bytesRead = Darwin.pread(fd, buffer, toRead, off_t(currentOffset))
            if bytesRead > 0 {
                hasher.update(bufferPointer: UnsafeRawBufferPointer(start: buffer, count: bytesRead))
                currentOffset &+= Int64(bytesRead)
                remaining &-= bytesRead
            } else if bytesRead == 0 {
                throw ShareError.unknown("Unexpected end of file while hashing upload part")
            } else if errno == EINTR {
                continue
            } else {
                let code = POSIXErrorCode(rawValue: errno) ?? .EIO
                throw POSIXError(code)
            }
        }
        return ShareSigning.hex(hasher.finalize())
    }

    // MARK: - CompleteMultipartUpload XML Assembly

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

    // MARK: - CompleteMultipartUpload XML Validation

    private final class CompleteMultipartXMLValidator: NSObject, XMLParserDelegate {
        var rootLocalName: String?
        var sawErrorElement = false
        var errorCode: String?
        var errorMessage: String?
        var parseError: Error?

        private var depth = 0
        private var errorDepth: Int?
        private var currentText = ""

        var hasCompleteResultRoot: Bool {
            rootLocalName == "CompleteMultipartUploadResult"
        }

        private static func localName(_ elementName: String) -> String {
            if let colon = elementName.lastIndex(of: ":") {
                return String(elementName[elementName.index(after: colon)...])
            }
            return elementName
        }

        func parser(
            _ parser: XMLParser,
            didStartElement elementName: String,
            namespaceURI: String?,
            qualifiedName qName: String?,
            attributes attributeDict: [String: String] = [:]
        ) {
            let local = Self.localName(elementName)
            if depth == 0 && rootLocalName == nil {
                rootLocalName = local
            }
            if local == "Error" && errorDepth == nil {
                sawErrorElement = true
                errorDepth = depth
            }
            depth += 1
            currentText = ""
        }

        func parser(_ parser: XMLParser, foundCharacters string: String) {
            currentText += string
        }

        func parser(_ parser: XMLParser, foundCDATA CDATABlock: Data) {
            if let text = String(data: CDATABlock, encoding: .utf8) {
                currentText += text
            }
        }

        func parser(
            _ parser: XMLParser,
            didEndElement elementName: String,
            namespaceURI: String?,
            qualifiedName qName: String?
        ) {
            depth = max(0, depth - 1)
            let local = Self.localName(elementName)
            let trimmed = currentText.trimmingCharacters(in: .whitespacesAndNewlines)
            if let errDepth = errorDepth {
                if depth == errDepth + 1 && !trimmed.isEmpty {
                    if local == "Code" && errorCode == nil {
                        errorCode = trimmed
                    } else if local == "Message" && errorMessage == nil {
                        errorMessage = trimmed
                    }
                }
                if depth == errDepth && local == "Error" {
                    errorDepth = nil
                }
            }
            currentText = ""
        }

        func parser(_ parser: XMLParser, parseErrorOccurred parseError: Error) {
            self.parseError = parseError
        }
    }

    static func validateCompleteMultipartUploadResponse(response: URLResponse, body: Data) throws {
        try validate(response: response, body: body)
        guard let http = response as? HTTPURLResponse else {
            throw ShareError.network(underlying: "Missing HTTP response")
        }
        let statusCode = http.statusCode

        // S3 sends leading ASCII whitespace heartbeats during CompleteMultipartUpload assembly;
        // trim leading/trailing ASCII whitespace so XML declarations (<?xml ...?>) start at byte 0.
        let trimmedBody = Data(body.drop(while: { $0 == 0x20 || $0 == 0x09 || $0 == 0x0A || $0 == 0x0D }))
        guard !trimmedBody.isEmpty else {
            throw ShareError.network(underlying: "Empty CompleteMultipartUpload response (HTTP \(statusCode))")
        }

        let validator = CompleteMultipartXMLValidator()
        let parser = XMLParser(data: trimmedBody)
        parser.shouldProcessNamespaces = true
        parser.shouldReportNamespacePrefixes = false
        parser.shouldResolveExternalEntities = false
        parser.delegate = validator
        let parsedOK = parser.parse()

        if validator.sawErrorElement {
            let rawText = String(data: body, encoding: .utf8) ?? ""
            if let code = validator.errorCode {
                throw mapS3ErrorCode(code, message: validator.errorMessage, rawText: rawText)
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

    // MARK: - Streaming Multipart Upload Orchestration

    static func putObjectMultipart(
        managedFD: ManagedFileDescriptor,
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

        // Ensure S3/R2 10,000-part maximum is never exceeded.
        let effectivePartSize = max(
            options.multipartPartSizeBytes,
            (fileSize + maxMultipartParts - 1) / maxMultipartParts
        )
        let partCount = (fileSize + effectivePartSize - 1) / effectivePartSize
        let concurrency = min(max(1, options.maxConcurrentPartUploads), partCount)

        // 1. CreateMultipartUpload
        let createRequest = try signedCreateMultipartUploadRequest(
            target: target,
            region: region,
            accessKeyId: accessKeyId,
            secretAccessKey: secretAccessKey,
            contentType: contentType
        )
        let uploadId: String
        do {
            let (body, response) = try await session.data(for: createRequest)
            try validate(response: response, body: body)
            let bodyText = String(data: body, encoding: .utf8) ?? ""
            guard let parsedUploadId = xmlTag(bodyText, "UploadId") else {
                throw ShareError.network(underlying: "Missing UploadId in CreateMultipartUpload response")
            }
            uploadId = parsedUploadId
        } catch is CancellationError {
            throw CancellationError()
        } catch let urlError as URLError where urlError.code == .cancelled {
            throw CancellationError()
        } catch let error as ShareError {
            throw error
        } catch {
            throw ShareError.network(underlying: error.localizedDescription)
        }

        // 2. Bounded concurrent UploadPart streams + 3. CompleteMultipartUpload.
        // Any error or Task cancellation triggers guaranteed AbortMultipartUpload cleanup.
        do {
            let completedParts = try await uploadAllParts(
                managedFD: managedFD,
                fileSize: fileSize,
                partSize: effectivePartSize,
                partCount: partCount,
                concurrency: concurrency,
                target: target,
                uploadId: uploadId,
                region: region,
                accessKeyId: accessKeyId,
                secretAccessKey: secretAccessKey,
                unsignedPayload: options.unsignedPayloadOverHTTPS,
                session: session
            )

            try Task.checkCancellation()

            let xmlBody = buildCompleteMultipartUploadXML(parts: completedParts)
            let completeRequest = try signedCompleteMultipartUploadRequest(
                target: target,
                uploadId: uploadId,
                region: region,
                accessKeyId: accessKeyId,
                secretAccessKey: secretAccessKey,
                xmlBody: xmlBody
            )
            let (completeBody, completeResponse) = try await session.upload(for: completeRequest, from: xmlBody)
            try validateCompleteMultipartUploadResponse(response: completeResponse, body: completeBody)
        } catch {
            await abortMultipartUploadGuaranteed(
                target: target,
                uploadId: uploadId,
                region: region,
                accessKeyId: accessKeyId,
                secretAccessKey: secretAccessKey,
                session: session
            )
            if error is CancellationError {
                throw CancellationError()
            }
            if let urlError = error as? URLError, urlError.code == .cancelled {
                throw CancellationError()
            }
            if let shareError = error as? ShareError {
                throw shareError
            }
            throw ShareError.network(underlying: error.localizedDescription)
        }
    }

    private static func uploadAllParts(
        managedFD: ManagedFileDescriptor,
        fileSize: Int,
        partSize: Int,
        partCount: Int,
        concurrency: Int,
        target: Target,
        uploadId: String,
        region: String,
        accessKeyId: String,
        secretAccessKey: String,
        unsignedPayload: Bool,
        session: URLSession
    ) async throws -> [CompletedPart] {
        var results: [CompletedPart] = []
        results.reserveCapacity(partCount)

        try await withThrowingTaskGroup(of: CompletedPart.self) { group in
            var nextPartIndex = 0
            let initialWindow = min(concurrency, partCount)

            func schedulePart(_ partIndex: Int) {
                let partNumber = partIndex + 1
                let offset = Int64(partIndex) * Int64(partSize)
                let length = min(partSize, fileSize - Int(offset))
                group.addTask {
                    try await uploadSinglePart(
                        managedFD: managedFD,
                        offset: offset,
                        length: length,
                        partNumber: partNumber,
                        target: target,
                        uploadId: uploadId,
                        region: region,
                        accessKeyId: accessKeyId,
                        secretAccessKey: secretAccessKey,
                        unsignedPayload: unsignedPayload,
                        session: session
                    )
                }
            }

            while nextPartIndex < initialWindow {
                schedulePart(nextPartIndex)
                nextPartIndex += 1
            }

            do {
                for try await completed in group {
                    results.append(completed)
                    if nextPartIndex < partCount {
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

    private static func uploadSinglePart(
        managedFD: ManagedFileDescriptor,
        offset: Int64,
        length: Int,
        partNumber: Int,
        target: Target,
        uploadId: String,
        region: String,
        accessKeyId: String,
        secretAccessKey: String,
        unsignedPayload: Bool,
        session: URLSession
    ) async throws -> CompletedPart {
        try Task.checkCancellation()

        let payloadHash: String
        if unsignedPayload {
            payloadHash = unsignedPayloadHash
        } else {
            payloadHash = try sha256FileRange(fd: managedFD.rawValue, offset: offset, length: length)
        }

        try Task.checkCancellation()

        let request = try signedUploadPartRequest(
            target: target,
            uploadId: uploadId,
            partNumber: partNumber,
            region: region,
            accessKeyId: accessKeyId,
            secretAccessKey: secretAccessKey,
            payloadHash: payloadHash,
            contentLength: length
        )

        let (body, response) = try await streamUploadPart(
            request: request,
            managedFD: managedFD,
            offset: offset,
            length: length,
            session: session
        )
        try validate(response: response, body: body)

        guard let http = response as? HTTPURLResponse,
              let etag = http.value(forHTTPHeaderField: "ETag")?.trimmingCharacters(in: .whitespacesAndNewlines),
              !etag.isEmpty else {
            throw ShareError.network(underlying: "Missing ETag in UploadPart \(partNumber) response")
        }
        return CompletedPart(partNumber: partNumber, etag: etag)
    }

    static func streamUploadPart(
        request: URLRequest,
        managedFD: ManagedFileDescriptor,
        offset: Int64,
        length: Int,
        session: URLSession
    ) async throws -> (Data, URLResponse) {
        try Task.checkCancellation()
        let task = session.uploadTask(withStreamedRequest: request)
        struct CancelState {
            var cancelled = false
            var delegate: StreamedPartUploadDelegate?
        }
        let cancelState = OSAllocatedUnfairLock(uncheckedState: CancelState())
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let delegate = StreamedPartUploadDelegate(
                    managedFD: managedFD,
                    offset: offset,
                    length: length,
                    continuation: continuation
                )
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
            let delegate = cancelState.withLockUnchecked { s -> StreamedPartUploadDelegate? in
                s.cancelled = true
                let d = s.delegate
                s.delegate = nil
                return d
            }
            task.cancel()
            delegate?.cancel()
        }
    }

    /// Sends `AbortMultipartUpload` inside an unstructured task that does not inherit caller
    /// cancellation, ensuring orphan parts are cleaned up on the wire even when cancelled.
    private static func abortMultipartUploadGuaranteed(
        target: Target,
        uploadId: String,
        region: String,
        accessKeyId: String,
        secretAccessKey: String,
        session: URLSession
    ) async {
        await Task<Void, Never> {
            guard var abortRequest = try? signedAbortMultipartUploadRequest(
                target: target,
                uploadId: uploadId,
                region: region,
                accessKeyId: accessKeyId,
                secretAccessKey: secretAccessKey
            ) else {
                return
            }
            abortRequest.timeoutInterval = 15
            _ = try? await session.data(for: abortRequest)
        }.value
    }
}
