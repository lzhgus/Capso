import CryptoKit
import Foundation
import Network
import os
import SharedKit
import Testing
@testable import ShareKit

/// Full loopback HTTP S3-compatible mock server supporting:
/// - Single PUT (`PUT /<bucket>/<key>`)
/// - CreateMultipartUpload (`POST /<bucket>/<key>?uploads`)
/// - UploadPart (`PUT /<bucket>/<key>?partNumber=N&uploadId=...`) with SHA-256 verification
/// - CompleteMultipartUpload (`POST /<bucket>/<key>?uploadId=...`) with XML assembly
/// - AbortMultipartUpload (`DELETE /<bucket>/<key>?uploadId=...`)
final class MockS3LoopbackServer: @unchecked Sendable {
    struct Behavior: Sendable {
        var uploadPartDelayMs: Int = 0
        var failPartNumber: Int?
        var failCompleteWithXMLErrorIn200: Bool = false
        var customComplete200Body: Data?
        var stallPartNumberMs: (partNumber: Int, delayMs: Int)?
        var uploadIdToIssue: String = "u1+abc/def=="
        var redirectSinglePutTo: String?
        var redirectUploadPartTo: String?
        var oversizedSinglePutBodyBytes: Int?
        var oversizedUploadPartBodyBytes: Int?
        var holdPartsUntilReleased: Bool = false
        var onCreateReceived: (@Sendable () -> Void)?
        var onUploadPartReceived: (@Sendable (Int) -> Void)?
    }

    struct Snapshot: Sendable {
        var singlePutCount: Int = 0
        var createCount: Int = 0
        var uploadPartCount: Int = 0
        var completeCount: Int = 0
        var abortCount: Int = 0
        var abortedUploadIDs: [String] = []
        var activePartUploads: Int = 0
        var peakConcurrentPartUploads: Int = 0
        var sha256Mismatches: Int = 0
        var completedObject: Data?
        var receivedCompletePartNumbers: [Int] = []
        var totalRequests: Int = 0
    }

    private struct InternalState {
        var behavior: Behavior
        var snapshot = Snapshot()
        var partsByUploadId: [String: [Int: (etag: String, data: Data)]] = [:]
        var heldPartResponses: [@Sendable () -> Void] = []
        var released = false
    }

    private let listener: NWListener
    private let queue = DispatchQueue(label: "test.sharekit.s3loopback", attributes: .concurrent)
    private let state: OSAllocatedUnfairLock<InternalState>
    let port: UInt16

    init(behavior: Behavior = Behavior()) async throws {
        let listener = try NWListener(using: .tcp, on: .any)
        self.listener = listener
        let state = OSAllocatedUnfairLock(initialState: InternalState(behavior: behavior))
        self.state = state
        let queue = self.queue

        self.port = try await withCheckedThrowingContinuation { (cont: CheckedContinuation<UInt16, Error>) in
            let resumed = OSAllocatedUnfairLock(initialState: false)
            listener.stateUpdateHandler = { listenerState in
                switch listenerState {
                case .ready:
                    if resumed.withLock({ let f = !$0; $0 = true; return f }) {
                        cont.resume(returning: listener.port?.rawValue ?? 0)
                    }
                case .failed(let err):
                    if resumed.withLock({ let f = !$0; $0 = true; return f }) {
                        cont.resume(throwing: err)
                    }
                default:
                    break
                }
            }
            listener.newConnectionHandler = { conn in
                conn.start(queue: queue)
                Self.readHTTPRequest(conn: conn, queue: queue, state: state, buffer: Data())
            }
            listener.start(queue: queue)
        }
    }

    var snapshot: Snapshot {
        state.withLock { $0.snapshot }
    }

    func releaseHeldParts() {
        let pending = state.withLock { s -> [@Sendable () -> Void] in
            s.released = true
            let items = s.heldPartResponses
            s.heldPartResponses.removeAll()
            return items
        }
        for fn in pending { fn() }
    }

    func stop() {
        releaseHeldParts()
        listener.cancel()
    }

    private static func readHTTPRequest(
        conn: NWConnection,
        queue: DispatchQueue,
        state: OSAllocatedUnfairLock<InternalState>,
        buffer: Data
    ) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 256 * 1024) { data, _, isComplete, error in
            if error != nil { return }
            var buf = buffer
            if let data { buf.append(data) }

            if let headerEnd = buf.range(of: Data("\r\n\r\n".utf8)) {
                let headerText = String(data: buf[..<headerEnd.lowerBound], encoding: .utf8) ?? ""
                let lines = headerText.components(separatedBy: "\r\n")
                let requestLineParts = (lines.first ?? "").split(separator: " ")
                let method = requestLineParts.count > 0 ? String(requestLineParts[0]) : "GET"
                let targetPath = requestLineParts.count > 1 ? String(requestLineParts[1]) : "/"

                var headers: [String: String] = [:]
                for line in lines.dropFirst() {
                    if let colon = line.firstIndex(of: ":") {
                        let k = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
                        let v = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                        headers[k] = v
                    }
                }

                let expectedLength = Int(headers["content-length"] ?? "0") ?? 0
                let bodyStart = headerEnd.upperBound
                let receivedBodyCount = buf.count - bodyStart

                if receivedBodyCount >= expectedLength {
                    let body = Data(buf[bodyStart..<(bodyStart + expectedLength)])
                    Self.dispatchRequest(
                        conn: conn,
                        queue: queue,
                        state: state,
                        method: method,
                        targetPath: targetPath,
                        headers: headers,
                        body: body
                    )
                    return
                }
            }

            if !isComplete {
                Self.readHTTPRequest(conn: conn, queue: queue, state: state, buffer: buf)
            }
        }
    }

    private static func parseQuery(_ targetPath: String) -> (path: String, query: [String: String]) {
        guard let qIdx = targetPath.firstIndex(of: "?") else {
            return (targetPath, [:])
        }
        let path = String(targetPath[..<qIdx])
        let queryStr = String(targetPath[targetPath.index(after: qIdx)...])
        var params: [String: String] = [:]
        for pair in queryStr.split(separator: "&") {
            if let eq = pair.firstIndex(of: "=") {
                let k = String(pair[..<eq]).removingPercentEncoding ?? String(pair[..<eq])
                let v = String(pair[pair.index(after: eq)...]).removingPercentEncoding ?? String(pair[pair.index(after: eq)...])
                params[k] = v
            } else {
                let k = String(pair).removingPercentEncoding ?? String(pair)
                params[k] = ""
            }
        }
        return (path, params)
    }

    private static func dispatchRequest(
        conn: NWConnection,
        queue: DispatchQueue,
        state: OSAllocatedUnfairLock<InternalState>,
        method: String,
        targetPath: String,
        headers: [String: String],
        body: Data
    ) {
        let (_, query) = parseQuery(targetPath)
        state.withLock { $0.snapshot.totalRequests += 1 }

        // 1. CreateMultipartUpload: POST ?uploads
        if method == "POST", query["uploads"] != nil {
            let (uploadId, onCreate) = state.withLock { s -> (String, (@Sendable () -> Void)?) in
                s.snapshot.createCount += 1
                let id = s.behavior.uploadIdToIssue
                s.partsByUploadId[id] = [:]
                return (id, s.behavior.onCreateReceived)
            }
            let xml = "<?xml version=\"1.0\" encoding=\"UTF-8\"?><InitiateMultipartUploadResult><UploadId>\(uploadId)</UploadId></InitiateMultipartUploadResult>"
            sendResponse(conn: conn, status: "200 OK", contentType: "application/xml", body: Data(xml.utf8))
            onCreate?()
            return
        }

        // 2. UploadPart: PUT ?partNumber=N&uploadId=...
        if method == "PUT", let partNumStr = query["partNumber"], let partNumber = Int(partNumStr), let uploadId = query["uploadId"] {
            let actualHash = ShareSigning.hex(SHA256.hash(data: body))
            let sentHash = headers["x-amz-content-sha256"] ?? ""

            let (delayMs, shouldFail, redirectTo, oversizedBytes, holdParts, onPart) = state.withLock { s -> (Int, Bool, String?, Int?, Bool, (@Sendable (Int) -> Void)?) in
                s.snapshot.uploadPartCount += 1
                s.snapshot.activePartUploads += 1
                if s.snapshot.activePartUploads > s.snapshot.peakConcurrentPartUploads {
                    s.snapshot.peakConcurrentPartUploads = s.snapshot.activePartUploads
                }
                if sentHash != "UNSIGNED-PAYLOAD" && sentHash != actualHash {
                    s.snapshot.sha256Mismatches += 1
                }
                var delay = s.behavior.uploadPartDelayMs
                if let stall = s.behavior.stallPartNumberMs, stall.partNumber == partNumber {
                    delay = stall.delayMs
                }
                return (
                    delay,
                    s.behavior.failPartNumber == partNumber,
                    s.behavior.redirectUploadPartTo,
                    s.behavior.oversizedUploadPartBodyBytes,
                    s.behavior.holdPartsUntilReleased && !s.released,
                    s.behavior.onUploadPartReceived
                )
            }

            let finishPart: @Sendable () -> Void = {
                state.withLock { s in
                    s.snapshot.activePartUploads -= 1
                    if !shouldFail && redirectTo == nil && oversizedBytes == nil {
                        let etag = "\"etag-part-\(partNumber)-\(actualHash.prefix(12))\""
                        s.partsByUploadId[uploadId, default: [:]][partNumber] = (etag: etag, data: body)
                    }
                }
                if let redirectTo {
                    sendResponse(conn: conn, status: "307 Temporary Redirect", extraHeaders: ["Location": redirectTo], body: Data())
                } else if let oversizedBytes {
                    let etag = "\"etag-part-\(partNumber)-\(actualHash.prefix(12))\""
                    sendResponse(conn: conn, status: "200 OK", extraHeaders: ["ETag": etag], body: Data(repeating: 0x41, count: oversizedBytes))
                } else if shouldFail {
                    let errXML = "<Error><Code>InternalError</Code><Message>Part \(partNumber) failed</Message></Error>"
                    sendResponse(conn: conn, status: "500 Internal Server Error", contentType: "application/xml", body: Data(errXML.utf8))
                } else {
                    let etag = "\"etag-part-\(partNumber)-\(actualHash.prefix(12))\""
                    sendResponse(conn: conn, status: "200 OK", extraHeaders: ["ETag": etag], body: Data())
                }
            }

            if holdParts {
                let held = state.withLock { s -> Bool in
                    guard !s.released else { return false }
                    s.heldPartResponses.append(finishPart)
                    return true
                }
                onPart?(partNumber)
                if !held { finishPart() }
            } else if delayMs > 0 {
                onPart?(partNumber)
                queue.asyncAfter(deadline: .now() + .milliseconds(delayMs), execute: finishPart)
            } else {
                onPart?(partNumber)
                finishPart()
            }
            return
        }

        // 3. CompleteMultipartUpload: POST ?uploadId=...
        if method == "POST", let uploadId = query["uploadId"] {
            let xmlStr = String(data: body, encoding: .utf8) ?? ""
            let (fail200, customBody) = state.withLock { s -> (Bool, Data?) in
                s.snapshot.completeCount += 1
                return (s.behavior.failCompleteWithXMLErrorIn200, s.behavior.customComplete200Body)
            }
            if let customBody {
                sendResponse(conn: conn, status: "200 OK", contentType: "application/xml", body: customBody)
                return
            }
            if fail200 {
                let errXML = "<Error><Code>InternalError</Code><Message>Assembly failed</Message></Error>"
                sendResponse(conn: conn, status: "200 OK", contentType: "application/xml", body: Data(errXML.utf8))
                return
            }

            // Parse <Part><PartNumber>N</PartNumber><ETag>E</ETag></Part> in order.
            var parsedParts: [(Int, String)] = []
            var scanIdx = xmlStr.startIndex
            while let partStart = xmlStr.range(of: "<Part>", range: scanIdx..<xmlStr.endIndex),
                  let partEnd = xmlStr.range(of: "</Part>", range: partStart.upperBound..<xmlStr.endIndex) {
                let fragment = String(xmlStr[partStart.upperBound..<partEnd.lowerBound])
                if let numStr = S3CompatibleHTTP.xmlTag(fragment, "PartNumber"),
                   let num = Int(numStr),
                   let etag = S3CompatibleHTTP.xmlTag(fragment, "ETag") {
                    parsedParts.append((num, etag))
                }
                scanIdx = partEnd.upperBound
            }

            let frozenParts = parsedParts
            let assemblyError: String? = state.withLock { s in
                s.snapshot.receivedCompletePartNumbers = frozenParts.map(\.0)
                guard let stored = s.partsByUploadId[uploadId] else {
                    return "NoSuchUpload"
                }
                var assembled = Data()
                for (num, etag) in frozenParts {
                    guard let part = stored[num], part.etag == etag else {
                        return "InvalidPart"
                    }
                    assembled.append(part.data)
                }
                s.snapshot.completedObject = assembled
                s.partsByUploadId.removeValue(forKey: uploadId)
                return nil
            }

            if let assemblyError {
                let errXML = "<Error><Code>\(assemblyError)</Code><Message>Complete failed</Message></Error>"
                sendResponse(conn: conn, status: "400 Bad Request", contentType: "application/xml", body: Data(errXML.utf8))
            } else {
                let okXML = "<CompleteMultipartUploadResult><ETag>\"assembled\"</ETag></CompleteMultipartUploadResult>"
                sendResponse(conn: conn, status: "200 OK", contentType: "application/xml", body: Data(okXML.utf8))
            }
            return
        }

        // 4. AbortMultipartUpload: DELETE ?uploadId=...
        if method == "DELETE", let uploadId = query["uploadId"] {
            state.withLock { s in
                s.snapshot.abortCount += 1
                s.snapshot.abortedUploadIDs.append(uploadId)
                s.partsByUploadId.removeValue(forKey: uploadId)
            }
            sendResponse(conn: conn, status: "204 No Content", body: Data())
            return
        }

        // 5. Single PUT
        if method == "PUT" {
            let actualHash = ShareSigning.hex(SHA256.hash(data: body))
            let sentHash = headers["x-amz-content-sha256"] ?? ""
            let (redirectTo, oversizedBytes) = state.withLock { s -> (String?, Int?) in
                s.snapshot.singlePutCount += 1
                if sentHash != "UNSIGNED-PAYLOAD" && sentHash != actualHash {
                    s.snapshot.sha256Mismatches += 1
                }
                s.snapshot.completedObject = body
                return (s.behavior.redirectSinglePutTo, s.behavior.oversizedSinglePutBodyBytes)
            }
            if let redirectTo {
                sendResponse(conn: conn, status: "307 Temporary Redirect", extraHeaders: ["Location": redirectTo], body: Data())
            } else if let oversizedBytes {
                sendResponse(conn: conn, status: "200 OK", extraHeaders: ["ETag": "\"single-put\""], body: Data(repeating: 0x41, count: oversizedBytes))
            } else {
                sendResponse(conn: conn, status: "200 OK", extraHeaders: ["ETag": "\"single-put\""], body: Data())
            }
            return
        }

        sendResponse(conn: conn, status: "404 Not Found", body: Data())
    }

    private static func sendResponse(
        conn: NWConnection,
        status: String,
        contentType: String? = nil,
        extraHeaders: [String: String] = [:],
        body: Data
    ) {
        var header = "HTTP/1.1 \(status)\r\nContent-Length: \(body.count)\r\nConnection: close\r\n"
        if let contentType {
            header += "Content-Type: \(contentType)\r\n"
        }
        for (k, v) in extraHeaders {
            header += "\(k): \(v)\r\n"
        }
        header += "\r\n"
        var payload = Data(header.utf8)
        payload.append(body)
        conn.send(content: payload, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in })
    }
}

@Suite("S3/R2 Multipart Parallel Upload & UNSIGNED-PAYLOAD")
struct S3MultipartUploadTests {
    private static let fixedDate = ISO8601DateFormatter().date(from: "2026-07-30T12:00:00Z")!

    private static func makeTempFile(size: Int, seed: UInt64 = 0xCAFE_BABE_0001) throws -> (url: URL, data: Data) {
        var data = Data(count: size)
        var s = seed
        data.withUnsafeMutableBytes { raw in
            guard let ptr = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
            var i = 0
            while i + 8 <= size {
                s = s &* 6364136223846793005 &+ 1442695040888963407
                withUnsafeBytes(of: s) { w in
                    for j in 0..<8 { ptr[i + j] = w[j] }
                }
                i += 8
            }
            while i < size {
                ptr[i] = UInt8(i & 0xFF)
                i += 1
            }
        }
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("capso-mp-\(UUID().uuidString).bin")
        try data.write(to: url)
        return (url, data)
    }

    // MARK: - SigV4 Multipart Signing & UNSIGNED-PAYLOAD Security

    @Test("UNSIGNED-PAYLOAD is allowed on HTTPS and strictly rejected on HTTP")
    func unsignedPayloadSchemeEnforcement() async throws {
        let httpsTarget = S3CompatibleHTTP.Target(
            scheme: "https",
            host: "bucket.s3.us-east-1.amazonaws.com",
            canonicalURI: "/video.mp4"
        )
        let httpTarget = S3CompatibleHTTP.Target(
            scheme: "http",
            host: "127.0.0.1:9000",
            canonicalURI: "/bucket/video.mp4"
        )

        // HTTPS single PUT with UNSIGNED-PAYLOAD succeeds
        let putReq = try S3CompatibleHTTP.signedPutRequest(
            target: httpsTarget,
            region: "us-east-1",
            accessKeyId: "AKID",
            secretAccessKey: "SECRET",
            payloadHash: S3CompatibleHTTP.unsignedPayloadHash,
            contentLength: 1024,
            contentType: "video/mp4",
            now: Self.fixedDate
        )
        #expect(putReq.value(forHTTPHeaderField: "X-Amz-Content-Sha256") == "UNSIGNED-PAYLOAD")

        // HTTPS UploadPart with UNSIGNED-PAYLOAD succeeds
        let partReq = try S3CompatibleHTTP.signedUploadPartRequest(
            target: httpsTarget,
            uploadId: "id+1/2==",
            partNumber: 2,
            region: "us-east-1",
            accessKeyId: "AKID",
            secretAccessKey: "SECRET",
            payloadHash: S3CompatibleHTTP.unsignedPayloadHash,
            contentLength: 1024,
            now: Self.fixedDate
        )
        #expect(partReq.value(forHTTPHeaderField: "X-Amz-Content-Sha256") == "UNSIGNED-PAYLOAD")
        #expect(partReq.url?.absoluteString == "https://bucket.s3.us-east-1.amazonaws.com/video.mp4?partNumber=2&uploadId=id%2B1%2F2%3D%3D")

        // HTTP signing rejects UNSIGNED-PAYLOAD
        #expect(throws: ShareError.self) {
            _ = try S3CompatibleHTTP.signedPutRequest(
                target: httpTarget,
                region: "us-east-1",
                accessKeyId: "AKID",
                secretAccessKey: "SECRET",
                payloadHash: S3CompatibleHTTP.unsignedPayloadHash,
                contentLength: 1024,
                contentType: "video/mp4",
                now: Self.fixedDate
            )
        }
        #expect(throws: ShareError.self) {
            _ = try S3CompatibleHTTP.signedUploadPartRequest(
                target: httpTarget,
                uploadId: "id1",
                partNumber: 1,
                region: "us-east-1",
                accessKeyId: "AKID",
                secretAccessKey: "SECRET",
                payloadHash: S3CompatibleHTTP.unsignedPayloadHash,
                contentLength: 1024,
                now: Self.fixedDate
            )
        }

        // High-level putObject rejects HTTP + unsignedPayloadOverHTTPS before touching network
        let server = try await MockS3LoopbackServer()
        defer { server.stop() }
        let (file, _) = try Self.makeTempFile(size: 16 * 1024)
        defer { try? FileManager.default.removeItem(at: file) }

        let target = S3CompatibleHTTP.amazonS3Target(
            bucket: "capso",
            objectKey: "clip.mp4",
            region: "us-east-1",
            endpoint: "http://127.0.0.1:\(server.port)"
        )
        do {
            try await S3CompatibleHTTP.putObject(
                file: file,
                target: target,
                region: "us-east-1",
                accessKeyId: "AKID",
                secretAccessKey: "SECRET",
                contentType: "video/mp4",
                options: S3UploadOptions(unsignedPayloadOverHTTPS: true)
            )
            Issue.record("Expected HTTP UNSIGNED-PAYLOAD rejection")
        } catch let error as ShareError {
            if case .unknown(let msg) = error {
                #expect(msg.contains("HTTPS"))
            } else {
                Issue.record("Unexpected ShareError: \(error)")
            }
        }
        #expect(server.snapshot.totalRequests == 0)
    }

    @Test("Multipart SigV4 requests match independent SigV4 canonical query signing")
    func multipartSigV4MatchesIndependentSigner() throws {
        let target = S3CompatibleHTTP.Target(
            scheme: "https",
            host: "abc123.r2.cloudflarestorage.com",
            canonicalURI: "/capso/clips/demo.mp4"
        )
        let createReq = try S3CompatibleHTTP.signedCreateMultipartUploadRequest(
            target: target,
            region: "auto",
            accessKeyId: "AKID",
            secretAccessKey: "SECRET",
            contentType: "video/mp4",
            now: Self.fixedDate
        )
        #expect(createReq.httpMethod == "POST")
        #expect(createReq.url?.absoluteString == "https://abc123.r2.cloudflarestorage.com/capso/clips/demo.mp4?uploads")
        #expect(createReq.value(forHTTPHeaderField: "Authorization") == Self.independentAuth(
            method: "POST",
            host: target.host,
            canonicalURI: target.canonicalURI,
            canonicalQuery: "uploads=",
            region: "auto",
            accessKeyId: "AKID",
            secretAccessKey: "SECRET",
            contentType: "video/mp4",
            payloadHash: S3CompatibleHTTP.emptyPayloadHash,
            now: Self.fixedDate
        ))

        let uploadPartReq = try S3CompatibleHTTP.signedUploadPartRequest(
            target: target,
            uploadId: "up+1/2==",
            partNumber: 3,
            region: "auto",
            accessKeyId: "AKID",
            secretAccessKey: "SECRET",
            payloadHash: S3CompatibleHTTP.unsignedPayloadHash,
            contentLength: 8_388_608,
            now: Self.fixedDate
        )
        #expect(uploadPartReq.value(forHTTPHeaderField: "Authorization") == Self.independentAuth(
            method: "PUT",
            host: target.host,
            canonicalURI: target.canonicalURI,
            canonicalQuery: "partNumber=3&uploadId=up%2B1%2F2%3D%3D",
            region: "auto",
            accessKeyId: "AKID",
            secretAccessKey: "SECRET",
            contentType: nil,
            payloadHash: "UNSIGNED-PAYLOAD",
            now: Self.fixedDate
        ))
    }

    // MARK: - Loopback End-to-End Multipart Tests

    @Test("streaming multipart upload runs parts in parallel and reconstructs exact file bytes")
    func multipartParallelExactByteReconstruction() async throws {
        // 2.5 MiB + 137 odd trailing bytes across 10 parts of 256 KiB + 1 remainder part = 11 parts.
        let fileSize = 2_621_440 + 137
        let (file, originalData) = try Self.makeTempFile(size: fileSize)
        defer { try? FileManager.default.removeItem(at: file) }

        let server = try await MockS3LoopbackServer(behavior: .init(uploadPartDelayMs: 30))
        defer { server.stop() }

        let session = ShareHTTP.makeSession()
        defer { session.invalidateAndCancel() }

        let target = S3CompatibleHTTP.amazonS3Target(
            bucket: "capso",
            objectKey: "recordings/demo.mp4",
            region: "us-east-1",
            endpoint: "http://127.0.0.1:\(server.port)"
        )
        let options = S3UploadOptions(
            multipartThresholdBytes: 512 * 1024,
            multipartPartSizeBytes: 256 * 1024,
            maxConcurrentPartUploads: 4,
            unsignedPayloadOverHTTPS: false
        )

        try await S3CompatibleHTTP.putObject(
            file: file,
            target: target,
            region: "us-east-1",
            accessKeyId: "AKID",
            secretAccessKey: "SECRET",
            contentType: "video/mp4",
            session: session,
            options: options
        )

        let snap = server.snapshot
        #expect(snap.singlePutCount == 0)
        #expect(snap.createCount == 1)
        #expect(snap.uploadPartCount == 11)
        #expect(snap.completeCount == 1)
        #expect(snap.abortCount == 0)
        #expect(snap.sha256Mismatches == 0)
        #expect(snap.receivedCompletePartNumbers == Array(1...11))
        #expect(snap.peakConcurrentPartUploads >= 2)
        #expect(snap.peakConcurrentPartUploads <= 4)

        let assembled = try #require(snap.completedObject)
        #expect(assembled.count == originalData.count)
        #expect(assembled == originalData)
    }

    @Test("multipart upload aborts cleanly when an UploadPart fails")
    func multipartAbortOnPartFailure() async throws {
        let (file, _) = try Self.makeTempFile(size: 1_024 * 1024)
        defer { try? FileManager.default.removeItem(at: file) }

        let server = try await MockS3LoopbackServer(behavior: .init(
            uploadPartDelayMs: 10,
            failPartNumber: 3,
            uploadIdToIssue: "fail-part-upload-id"
        ))
        defer { server.stop() }

        let session = ShareHTTP.makeSession()
        defer { session.invalidateAndCancel() }

        let target = S3CompatibleHTTP.amazonS3Target(
            bucket: "capso",
            objectKey: "recordings/fail.mp4",
            region: "us-east-1",
            endpoint: "http://127.0.0.1:\(server.port)"
        )
        let options = S3UploadOptions(
            multipartThresholdBytes: 256 * 1024,
            multipartPartSizeBytes: 128 * 1024,
            maxConcurrentPartUploads: 4
        )

        await #expect(throws: ShareError.self) {
            try await S3CompatibleHTTP.putObject(
                file: file,
                target: target,
                region: "us-east-1",
                accessKeyId: "AKID",
                secretAccessKey: "SECRET",
                contentType: "video/mp4",
                session: session,
                options: options
            )
        }

        let snap = server.snapshot
        #expect(snap.createCount == 1)
        #expect(snap.completeCount == 0)
        #expect(snap.abortCount == 1)
        #expect(snap.abortedUploadIDs == ["fail-part-upload-id"])
    }

    @Test("multipart upload aborts cleanly when CompleteMultipartUpload returns HTTP 200 XML Error")
    func multipartAbortOnComplete200XMLError() async throws {
        let (file, _) = try Self.makeTempFile(size: 512 * 1024)
        defer { try? FileManager.default.removeItem(at: file) }

        let server = try await MockS3LoopbackServer(behavior: .init(
            failCompleteWithXMLErrorIn200: true,
            uploadIdToIssue: "fail-complete-200"
        ))
        defer { server.stop() }

        let session = ShareHTTP.makeSession()
        defer { session.invalidateAndCancel() }

        let target = S3CompatibleHTTP.amazonS3Target(
            bucket: "capso",
            objectKey: "recordings/fail200.mp4",
            region: "us-east-1",
            endpoint: "http://127.0.0.1:\(server.port)"
        )
        let options = S3UploadOptions(
            multipartThresholdBytes: 256 * 1024,
            multipartPartSizeBytes: 256 * 1024,
            maxConcurrentPartUploads: 2
        )

        await #expect(throws: ShareError.self) {
            try await S3CompatibleHTTP.putObject(
                file: file,
                target: target,
                region: "us-east-1",
                accessKeyId: "AKID",
                secretAccessKey: "SECRET",
                contentType: "video/mp4",
                session: session,
                options: options
            )
        }

        let snap = server.snapshot
        #expect(snap.completeCount == 1)
        #expect(snap.abortCount == 1)
        #expect(snap.abortedUploadIDs == ["fail-complete-200"])
    }

    @Test("multipart upload guarantees AbortMultipartUpload on Task cancellation")
    func multipartAbortOnTaskCancellation() async throws {
        let (file, _) = try Self.makeTempFile(size: 1_024 * 1024)
        defer { try? FileManager.default.removeItem(at: file) }

        let partReceived = AsyncStream<Int>.makeStream()
        let server = try await MockS3LoopbackServer(behavior: .init(
            uploadIdToIssue: "cancelled-upload-id",
            holdPartsUntilReleased: true,
            onUploadPartReceived: { part in partReceived.continuation.yield(part) }
        ))
        defer { server.stop() }

        let session = ShareHTTP.makeSession()
        defer { session.invalidateAndCancel() }

        let target = S3CompatibleHTTP.amazonS3Target(
            bucket: "capso",
            objectKey: "recordings/cancel.mp4",
            region: "us-east-1",
            endpoint: "http://127.0.0.1:\(server.port)"
        )
        let options = S3UploadOptions(
            multipartThresholdBytes: 256 * 1024,
            multipartPartSizeBytes: 256 * 1024,
            maxConcurrentPartUploads: 2
        )

        let uploadTask = Task {
            defer { partReceived.continuation.finish() }
            try await S3CompatibleHTTP.putObject(
                file: file,
                target: target,
                region: "us-east-1",
                accessKeyId: "AKID",
                secretAccessKey: "SECRET",
                contentType: "video/mp4",
                session: session,
                options: options
            )
        }

        // Wait deterministically until the server receives the first UploadPart (or task fails early).
        var sawPart = false
        for await _ in partReceived.stream {
            sawPart = true
            break
        }
        #expect(sawPart)
        uploadTask.cancel()
        server.releaseHeldParts()

        do {
            try await uploadTask.value
            Issue.record("Expected CancellationError")
        } catch {
            #expect(error is CancellationError)
        }

        let snap = server.snapshot
        #expect(snap.createCount == 1)
        #expect(snap.completeCount == 0)
        #expect(snap.abortCount == 1)
        #expect(snap.abortedUploadIDs == ["cancelled-upload-id"])
    }

    @Test("files below multipartThresholdBytes use single PUT and S3Destination honors uploadOptions")
    func belowThresholdSinglePutAndS3DestinationIntegration() async throws {
        let server = try await MockS3LoopbackServer()
        defer { server.stop() }

        let session = ShareHTTP.makeSession()
        defer { session.invalidateAndCancel() }

        // 1. Below threshold -> single PUT
        let (smallFile, smallData) = try Self.makeTempFile(size: 64 * 1024)
        defer { try? FileManager.default.removeItem(at: smallFile) }

        let config = ShareConfig(
            provider: .s3,
            urlPrefix: "https://cdn.example.com",
            bucket: "capso",
            fields: ["region": "us-east-1", "endpoint": "http://127.0.0.1:\(server.port)"]
        )
        let dest = S3Destination(
            config: config,
            accessKey: "AKID",
            secretKey: "SECRET",
            session: session,
            uploadOptions: S3UploadOptions(
                multipartThresholdBytes: 256 * 1024,
                multipartPartSizeBytes: 128 * 1024,
                maxConcurrentPartUploads: 4
            )
        )

        let smallURL = try await dest.upload(file: smallFile, key: "small.bin", contentType: "application/octet-stream")
        #expect(smallURL.absoluteString == "https://cdn.example.com/small.bin")
        #expect(server.snapshot.singlePutCount == 1)
        #expect(server.snapshot.createCount == 0)
        #expect(server.snapshot.completedObject == smallData)

        // 2. Above threshold -> multipart through S3Destination
        let (largeFile, largeData) = try Self.makeTempFile(size: 600 * 1024)
        defer { try? FileManager.default.removeItem(at: largeFile) }

        let largeURL = try await dest.upload(file: largeFile, key: "large.bin", contentType: "application/octet-stream")
        #expect(largeURL.absoluteString == "https://cdn.example.com/large.bin")
        #expect(server.snapshot.createCount == 1)
        #expect(server.snapshot.uploadPartCount == 5)
        #expect(server.snapshot.completeCount == 1)
        #expect(server.snapshot.completedObject == largeData)
    }

    @Test("deterministic repeated multipart cancellations clean up every initiated upload without races")
    func rapidRepeatedMultipartCancellations() async throws {
        let (file, _) = try Self.makeTempFile(size: 1_024 * 1024)
        defer { try? FileManager.default.removeItem(at: file) }

        let options = S3UploadOptions(
            multipartThresholdBytes: 256 * 1024,
            multipartPartSizeBytes: 128 * 1024,
            maxConcurrentPartUploads: 4
        )

        enum CancelStage: CaseIterable {
            case beforeStart
            case afterCreate
            case afterFirstPart
            case afterSecondPart
        }

        for (cycle, stage) in (CancelStage.allCases + CancelStage.allCases).enumerated() {
            let startGate = AsyncStream<Void>.makeStream()
            let createGate = AsyncStream<Void>.makeStream()
            let partGate = AsyncStream<Int>.makeStream()
            let server = try await MockS3LoopbackServer(behavior: .init(
                uploadIdToIssue: "cancel-cycle-\(cycle)",
                holdPartsUntilReleased: true,
                onCreateReceived: { createGate.continuation.yield(()) },
                onUploadPartReceived: { part in partGate.continuation.yield(part) }
            ))
            defer { server.stop() }

            let session = ShareHTTP.makeSession()
            defer { session.invalidateAndCancel() }
            let target = S3CompatibleHTTP.amazonS3Target(
                bucket: "capso",
                objectKey: "recordings/cancel-\(cycle).mp4",
                region: "us-east-1",
                endpoint: "http://127.0.0.1:\(server.port)"
            )

            let waitForStartGate = (stage == .beforeStart)
            let task = Task {
                defer {
                    createGate.continuation.finish()
                    partGate.continuation.finish()
                }
                if waitForStartGate {
                    for await _ in startGate.stream {}
                }
                try await S3CompatibleHTTP.putObject(
                    file: file,
                    target: target,
                    region: "us-east-1",
                    accessKeyId: "AKID",
                    secretAccessKey: "SECRET",
                    contentType: "video/mp4",
                    session: session,
                    options: options
                )
            }

            switch stage {
            case .beforeStart:
                // Deterministically cancel before releasing the startup gate so putObject
                // always observes pre-start cancellation without racing task scheduling.
                task.cancel()
                startGate.continuation.finish()
            case .afterCreate:
                var sawCreate = false
                for await _ in createGate.stream { sawCreate = true; break }
                #expect(sawCreate)
                task.cancel()
            case .afterFirstPart:
                var sawPart = false
                for await _ in partGate.stream { sawPart = true; break }
                #expect(sawPart)
                task.cancel()
            case .afterSecondPart:
                var seen = 0
                for await _ in partGate.stream {
                    seen += 1
                    if seen >= 2 { break }
                }
                #expect(seen >= 2)
                task.cancel()
            }
            server.releaseHeldParts()

            do {
                try await task.value
                Issue.record("Expected CancellationError on cycle \(cycle) (\(stage))")
            } catch {
                #expect(error is CancellationError)
            }

            let snap = server.snapshot
            #expect(snap.completeCount == 0)
            switch stage {
            case .beforeStart:
                #expect(snap.createCount == 0)
                #expect(snap.abortCount == 0)
            case .afterCreate:
                // Cancellation fires as soon as the server receives CreateMultipartUpload,
                // which may race ahead of the client receiving the UploadId response.
                #expect(snap.createCount == 1)
                #expect(snap.abortCount == 0 || snap.abortCount == 1)
            case .afterFirstPart, .afterSecondPart:
                // Client definitely received UploadId and started uploading parts; abort is guaranteed.
                #expect(snap.createCount == 1)
                #expect(snap.abortCount == 1)
                #expect(snap.abortedUploadIDs == ["cancel-cycle-\(cycle)"])
            }
        }
    }

    @Test("overflow-safe multipartPlan handles 1 TiB sparse files, extreme Int options, and 32 MiB RAM budget")
    func multipartPlanOverflowSafetyAndSparseFile() throws {
        // 1. Real 1 TiB sparse file via ftruncate — openRegularFile + multipartPlan never overflows or allocates.
        let sparseURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("capso-sparse-1tb-\(UUID().uuidString).bin")
        let createFD = sparseURL.withUnsafeFileSystemRepresentation { path -> Int32 in
            guard let path else { return -1 }
            return Darwin.open(path, O_RDWR | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        }
        #expect(createFD >= 0)
        let oneTiB: Int64 = 1 << 40
        #expect(Darwin.ftruncate(createFD, off_t(oneTiB)) == 0)
        Darwin.close(createFD)
        defer { try? FileManager.default.removeItem(at: sparseURL) }

        let (fd, size) = try S3CompatibleHTTP.openRegularFile(sparseURL)
        Darwin.close(fd)
        #expect(size == Int(oneTiB))

        let sparsePlan = S3CompatibleHTTP.multipartPlan(fileSize: size, options: .default)
        #expect(sparsePlan.partCount == S3CompatibleHTTP.maxMultipartParts)
        #expect(sparsePlan.partSize == S3CompatibleHTTP.ceilDiv(Int(oneTiB), S3CompatibleHTTP.maxMultipartParts))
        #expect(sparsePlan.partSize > S3CompatibleHTTP.maxInMemoryPartBytes)
        #expect(sparsePlan.concurrency == S3UploadOptions.defaultMaxConcurrentPartUploads)

        // 2. Extreme Int.max options never overflow.
        let extremeOptions = S3UploadOptions(
            multipartThresholdBytes: Int.max,
            multipartPartSizeBytes: Int.max,
            maxConcurrentPartUploads: Int.max
        )
        let extremePlan = S3CompatibleHTTP.multipartPlan(fileSize: Int.max, options: extremeOptions)
        #expect(extremePlan.partSize == Int.max)
        #expect(extremePlan.partCount == 1)
        #expect(extremePlan.concurrency == 1)

        // 3. In-memory concurrency is capped so concurrency * partSize <= 32 MiB.
        let ramBudgetOptions = S3UploadOptions(
            multipartThresholdBytes: 16 * 1024 * 1024,
            multipartPartSizeBytes: 16 * 1024 * 1024,
            maxConcurrentPartUploads: 8
        )
        let ramPlan = S3CompatibleHTTP.multipartPlan(fileSize: 128 * 1024 * 1024, options: ramBudgetOptions)
        #expect(ramPlan.concurrency == 2)
        #expect(ramPlan.concurrency * ramPlan.partSize <= S3CompatibleHTTP.maxTotalInMemoryBytes)
    }

    @Test("ranges exceeding 16 MiB stream via O(1)-RAM temp slice for both single PUT and multipart")
    func oversizedRangeStreamedSliceUpload() async throws {
        // 17 MiB > 16 MiB maxInMemoryPartBytes exercises the streamed temp-slice path.
        let size = 17 * 1024 * 1024 + 37
        let (file, originalData) = try Self.makeTempFile(size: size, seed: 0xDEAD_BEEF)
        defer { try? FileManager.default.removeItem(at: file) }

        let server = try await MockS3LoopbackServer()
        defer { server.stop() }
        let session = ShareHTTP.makeSession()
        defer { session.invalidateAndCancel() }
        let target = S3CompatibleHTTP.amazonS3Target(
            bucket: "capso",
            objectKey: "recordings/large-slice.mp4",
            region: "us-east-1",
            endpoint: "http://127.0.0.1:\(server.port)"
        )

        // 1. Single PUT > 16 MiB
        try await S3CompatibleHTTP.putObject(
            file: file,
            target: target,
            region: "us-east-1",
            accessKeyId: "AKID",
            secretAccessKey: "SECRET",
            contentType: "video/mp4",
            session: session,
            options: S3UploadOptions(multipartThresholdBytes: 32 * 1024 * 1024)
        )
        #expect(server.snapshot.singlePutCount == 1)
        #expect(server.snapshot.sha256Mismatches == 0)
        #expect(server.snapshot.completedObject == originalData)

        // 2. Multipart part > 16 MiB
        try await S3CompatibleHTTP.putObject(
            file: file,
            target: target,
            region: "us-east-1",
            accessKeyId: "AKID",
            secretAccessKey: "SECRET",
            contentType: "video/mp4",
            session: session,
            options: S3UploadOptions(
                multipartThresholdBytes: 16 * 1024 * 1024,
                multipartPartSizeBytes: 17 * 1024 * 1024,
                maxConcurrentPartUploads: 2
            )
        )
        #expect(server.snapshot.createCount == 1)
        #expect(server.snapshot.uploadPartCount == 2)
        #expect(server.snapshot.completeCount == 1)
        #expect(server.snapshot.sha256Mismatches == 0)
        #expect(server.snapshot.completedObject == originalData)
    }

    @Test("rejects oversized (>64 KiB) responses and HTTP redirects for both single PUT and multipart")
    func rejectsOversizedResponsesAndRedirects() async throws {
        let (file, _) = try Self.makeTempFile(size: 512 * 1024)
        defer { try? FileManager.default.removeItem(at: file) }

        let singleOptions = S3UploadOptions(multipartThresholdBytes: 1024 * 1024)
        let multiOptions = S3UploadOptions(
            multipartThresholdBytes: 256 * 1024,
            multipartPartSizeBytes: 256 * 1024,
            maxConcurrentPartUploads: 2
        )

        // 1. Single PUT oversized response (>64 KiB)
        do {
            let server = try await MockS3LoopbackServer(behavior: .init(oversizedSinglePutBodyBytes: 96 * 1024))
            defer { server.stop() }
            let session = ShareHTTP.makeSession()
            defer { session.invalidateAndCancel() }
            let target = S3CompatibleHTTP.amazonS3Target(
                bucket: "capso", objectKey: "big-resp.bin", region: "us-east-1", endpoint: "http://127.0.0.1:\(server.port)"
            )
            await #expect(throws: ShareError.self) {
                try await S3CompatibleHTTP.putObject(
                    file: file, target: target, region: "us-east-1",
                    accessKeyId: "AKID", secretAccessKey: "SECRET",
                    contentType: "application/octet-stream", session: session, options: singleOptions
                )
            }
        }

        // 2. Multipart UploadPart oversized response (>64 KiB) triggers AbortMultipartUpload
        do {
            let server = try await MockS3LoopbackServer(behavior: .init(
                uploadIdToIssue: "oversized-part-resp",
                oversizedUploadPartBodyBytes: 96 * 1024
            ))
            defer { server.stop() }
            let session = ShareHTTP.makeSession()
            defer { session.invalidateAndCancel() }
            let target = S3CompatibleHTTP.amazonS3Target(
                bucket: "capso", objectKey: "big-part-resp.bin", region: "us-east-1", endpoint: "http://127.0.0.1:\(server.port)"
            )
            await #expect(throws: ShareError.self) {
                try await S3CompatibleHTTP.putObject(
                    file: file, target: target, region: "us-east-1",
                    accessKeyId: "AKID", secretAccessKey: "SECRET",
                    contentType: "application/octet-stream", session: session, options: multiOptions
                )
            }
            #expect(server.snapshot.abortCount == 1)
            #expect(server.snapshot.abortedUploadIDs == ["oversized-part-resp"])
        }

        // 3. Single PUT HTTP 307 redirect rejected without following
        do {
            let server = try await MockS3LoopbackServer(behavior: .init(redirectSinglePutTo: "http://127.0.0.1:1/evil"))
            defer { server.stop() }
            let session = ShareHTTP.makeSession()
            defer { session.invalidateAndCancel() }
            let target = S3CompatibleHTTP.amazonS3Target(
                bucket: "capso", objectKey: "redir-single.bin", region: "us-east-1", endpoint: "http://127.0.0.1:\(server.port)"
            )
            do {
                try await S3CompatibleHTTP.putObject(
                    file: file, target: target, region: "us-east-1",
                    accessKeyId: "AKID", secretAccessKey: "SECRET",
                    contentType: "application/octet-stream", session: session, options: singleOptions
                )
                Issue.record("Expected redirect rejection on single PUT")
            } catch let error as ShareError {
                if case .network(let detail) = error {
                    #expect(detail.contains("redirect"))
                } else {
                    Issue.record("Unexpected ShareError: \(error)")
                }
            }
        }

        // 4. Multipart UploadPart HTTP 307 redirect rejected and triggers AbortMultipartUpload
        do {
            let server = try await MockS3LoopbackServer(behavior: .init(
                uploadIdToIssue: "redirect-part-id",
                redirectUploadPartTo: "http://127.0.0.1:1/evil"
            ))
            defer { server.stop() }
            let session = ShareHTTP.makeSession()
            defer { session.invalidateAndCancel() }
            let target = S3CompatibleHTTP.amazonS3Target(
                bucket: "capso", objectKey: "redir-part.bin", region: "us-east-1", endpoint: "http://127.0.0.1:\(server.port)"
            )
            await #expect(throws: ShareError.self) {
                try await S3CompatibleHTTP.putObject(
                    file: file, target: target, region: "us-east-1",
                    accessKeyId: "AKID", secretAccessKey: "SECRET",
                    contentType: "application/octet-stream", session: session, options: multiOptions
                )
            }
            #expect(server.snapshot.abortCount == 1)
            #expect(server.snapshot.abortedUploadIDs == ["redirect-part-id"])
        }
    }

    @Test("openRegularFile and putObject reject named pipes (FIFO) immediately without blocking for a writer")
    func rejectsFIFONonBlocking() async throws {
        let fifoURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("capso-fifo-\(UUID().uuidString).pipe")
        let rc = fifoURL.withUnsafeFileSystemRepresentation { path -> Int32 in
            guard let path else { return -1 }
            return Darwin.mkfifo(path, 0o600)
        }
        #expect(rc == 0)
        defer { try? FileManager.default.removeItem(at: fifoURL) }

        #expect(throws: ShareError.unknown("Upload target is not a regular file")) {
            _ = try S3CompatibleHTTP.openRegularFile(fifoURL)
        }

        let target = S3CompatibleHTTP.Target(scheme: "http", host: "127.0.0.1:1", canonicalURI: "/b/k")
        await #expect(throws: ShareError.unknown("Upload target is not a regular file")) {
            try await S3CompatibleHTTP.putObject(
                file: fifoURL,
                target: target,
                region: "us-east-1",
                accessKeyId: "AKID",
                secretAccessKey: "SECRET",
                contentType: "application/octet-stream"
            )
        }
    }

    @Test("provider error diagnostics preserve verbatim whitespace, newlines, format tokens, and extra XML details")
    func verbatimProviderErrorDiagnostics() throws {
        // 1. Untrimmed multiline message with % and %@
        let rawMsg = "  Line 1: 100% failed for %@ \n  Line 2: retry later  "
        let msgXML = Data("<Error><Code>CustomFailure</Code><Message>\(rawMsg)</Message></Error>".utf8)
        let mappedMsg = S3CompatibleHTTP.mapResponseError(statusCode: 500, body: msgXML)
        #expect(mappedMsg == .unknown("CustomFailure: \(rawMsg)"))

        // 2. XML error with extra provider fields preserves entire raw body verbatim
        let extraXMLText = "<Error><Code>InvalidRequest</Code><Message>bad %@</Message><ArgumentName>x-amz-test</ArgumentName><RequestId>REQ-99%</RequestId></Error>"
        let mappedExtra = S3CompatibleHTTP.mapResponseError(statusCode: 400, body: Data(extraXMLText.utf8))
        #expect(mappedExtra == .unknown("InvalidRequest: \(extraXMLText)"))

        // 3. CompleteMultipartUpload HTTP 200 XML Error with extra fields & format tokens preserves verbatim body
        let ok200 = HTTPURLResponse(
            url: URL(string: "https://example.com/bucket/key?uploadId=1")!,
            statusCode: 200,
            httpVersion: "HTTP/1.1",
            headerFields: nil
        )!
        do {
            try S3CompatibleHTTP.validateCompleteMultipartUploadResponse(response: ok200, body: Data(extraXMLText.utf8))
            Issue.record("Expected verbatim XML error")
        } catch let error as ShareError {
            #expect(error == .unknown("InvalidRequest: \(extraXMLText)"))
        }

        // 4. Nested XML inside <Message> preserves full verbatim raw XML for both ordinary HTTP errors and HTTP 200 CompleteMultipartUpload
        let nestedMsgXML = "<Error><Code>CustomFailure</Code><Message>before %@<Detail>50%</Detail>after</Message></Error>"
        #expect(
            S3CompatibleHTTP.mapResponseError(statusCode: 500, body: Data(nestedMsgXML.utf8))
                == .unknown("CustomFailure: \(nestedMsgXML)")
        )
        do {
            try S3CompatibleHTTP.validateCompleteMultipartUploadResponse(response: ok200, body: Data(nestedMsgXML.utf8))
            Issue.record("Expected verbatim nested <Message> XML error")
        } catch let error as ShareError {
            #expect(error == .unknown("CustomFailure: \(nestedMsgXML)"))
        }

        // 5. Plain non-XML response keeps real status code and verbatim text
        let rawPlain = "  gateway error 50% %@\nsecond line  "
        #expect(
            S3CompatibleHTTP.mapResponseError(statusCode: 502, body: Data(rawPlain.utf8))
                == .unknown("HTTP 502: \(rawPlain)")
        )
    }

    @Test("validateConfig(networkPolicy:) dynamically dispatches through any ShareDestination using injected URLSession")
    func existentialValidateConfigUsesInjectedSession() async throws {
        final class RoundTripURLProtocol: URLProtocol, @unchecked Sendable {
            static let recordedMethods = OSAllocatedUnfairLock(initialState: [String]())

            override class func canInit(with request: URLRequest) -> Bool { true }
            override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

            override func startLoading() {
                let method = request.httpMethod ?? "GET"
                Self.recordedMethods.withLock { $0.append(method) }
                let url = request.url ?? URL(string: "https://example.com")!
                let body = method == "GET" ? Data("ok".utf8) : Data()
                let resp = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!
                client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
                if !body.isEmpty {
                    client?.urlProtocol(self, didLoad: body)
                }
                client?.urlProtocolDidFinishLoading(self)
            }

            override func stopLoading() {}
        }

        let sessionConfig = URLSessionConfiguration.ephemeral
        sessionConfig.protocolClasses = [RoundTripURLProtocol.self]
        let injectedSession = URLSession(configuration: sessionConfig)
        defer { injectedSession.invalidateAndCancel() }

        let s3Config = ShareConfig(
            provider: .s3,
            urlPrefix: "https://cdn.example.invalid",
            bucket: "capso",
            fields: ["region": "us-east-1"]
        )
        let r2Config = ShareConfig(
            provider: .r2,
            urlPrefix: "https://pub.example.invalid",
            bucket: "capso",
            fields: ["accountID": "abc123"]
        )

        let destinations: [any ShareDestination] = [
            S3Destination(config: s3Config, accessKey: "AKID", secretKey: "SECRET", session: injectedSession),
            R2Destination(config: r2Config, accessKey: "AKID", secretKey: "SECRET", session: injectedSession),
        ]

        for dest in destinations {
            await #expect(throws: ShareError.offline) {
                try await dest.validateConfig(networkPolicy: NetworkPolicy(isOffline: true))
            }

            RoundTripURLProtocol.recordedMethods.withLock { $0.removeAll() }
            try await dest.validateConfig(networkPolicy: NetworkPolicy(isOffline: false))
            let methods = RoundTripURLProtocol.recordedMethods.withLock { $0 }
            #expect(methods == ["PUT", "GET", "DELETE"])
        }
    }

    @Test("readFileRange and uploadSinglePart report errors on premature EOF and pread failures")
    func readFileRangeReportsPrematureEOFAndPreadErrors() async throws {
        // 1. Premature EOF: file is 1024 bytes, requested 4096 bytes.
        let (file, _) = try Self.makeTempFile(size: 1024)
        defer { try? FileManager.default.removeItem(at: file) }

        let (fd, _) = try S3CompatibleHTTP.openRegularFile(file)
        defer { Darwin.close(fd) }

        #expect(throws: ShareError.self) {
            _ = try S3CompatibleHTTP.readFileRange(fd: fd, offset: 0, length: 4096)
        }

        // 2. pread error (ESPIPE on a pipe fd): must throw ShareError.
        var pipeFDs: [Int32] = [0, 0]
        #expect(Darwin.pipe(&pipeFDs) == 0)
        Darwin.close(pipeFDs[1])
        defer { Darwin.close(pipeFDs[0]) }

        #expect(throws: ShareError.self) {
            _ = try S3CompatibleHTTP.readFileRange(fd: pipeFDs[0], offset: 0, length: 1024)
        }

        // 3. End-to-end uploadSinglePart fails cleanly when file range exceeds file size (truncated file).
        let server = try await MockS3LoopbackServer()
        defer { server.stop() }
        let session = ShareHTTP.makeSession()
        defer { session.invalidateAndCancel() }

        let target = S3CompatibleHTTP.amazonS3Target(
            bucket: "capso",
            objectKey: "recordings/truncated.mp4",
            region: "us-east-1",
            endpoint: "http://127.0.0.1:\(server.port)"
        )
        let context = S3CompatibleHTTP.MultipartContext(
            target: target,
            uploadId: "trunc-id",
            region: "us-east-1",
            accessKeyId: "AKID",
            secretAccessKey: "SECRET",
            unsignedPayload: false,
            session: session
        )
        await #expect(throws: ShareError.self) {
            _ = try await S3CompatibleHTTP.uploadSinglePart(
                fd: fd,
                offset: 0,
                length: 4096,
                partNumber: 1,
                context: context
            )
        }
    }

    @Test("CompleteMultipartUpload validation rejects namespaced <Error xmlns=...>, truncated XML, and empty 200 without synthesizing HTTP 500")
    func completeMultipartUploadXMLValidationEdgeCases() async throws {
        let ok200 = HTTPURLResponse(
            url: URL(string: "https://example.com/bucket/key?uploadId=1")!,
            statusCode: 200,
            httpVersion: "HTTP/1.1",
            headerFields: nil
        )!

        // Valid namespaced CompleteMultipartUploadResult with leading keep-alive spaces passes.
        let validNamespaced = Data("   <?xml version=\"1.0\" encoding=\"UTF-8\"?><CompleteMultipartUploadResult xmlns=\"http://s3.amazonaws.com/doc/2006-03-01/\"><ETag>\"ok\"</ETag></CompleteMultipartUploadResult>".utf8)
        try S3CompatibleHTTP.validateCompleteMultipartUploadResponse(response: ok200, body: validNamespaced)

        // 1. Namespaced <Error xmlns="..."> with <Code> must fail without synthesizing HTTP 500.
        let namespacedErrorWithCode = Data("<Error xmlns=\"http://s3.amazonaws.com/doc/2006-03-01/\"><Code>InternalError</Code><Message>Assembly stalled</Message></Error>".utf8)
        do {
            try S3CompatibleHTTP.validateCompleteMultipartUploadResponse(response: ok200, body: namespacedErrorWithCode)
            Issue.record("Expected namespaced <Error> rejection")
        } catch let error as ShareError {
            if case .unknown(let msg) = error {
                #expect(msg.contains("InternalError"))
                #expect(!msg.contains("500"))
            } else {
                Issue.record("Unexpected ShareError: \(error)")
            }
        }

        // 2. Namespaced <Error xmlns="..."> without <Code> must report REAL status code (200), never 500.
        let namespacedErrorNoCode = Data("<Error xmlns=\"http://s3.amazonaws.com/doc/2006-03-01/\"><Message>Transient failure</Message></Error>".utf8)
        do {
            try S3CompatibleHTTP.validateCompleteMultipartUploadResponse(response: ok200, body: namespacedErrorNoCode)
            Issue.record("Expected namespaced <Error> without Code rejection")
        } catch let error as ShareError {
            if case .unknown(let msg) = error {
                #expect(msg.contains("HTTP 200"))
                #expect(!msg.contains("HTTP 500"))
            } else {
                Issue.record("Unexpected ShareError: \(error)")
            }
        }

        // 3. Truncated XML body must be rejected.
        let truncatedXML = Data("<CompleteMultipartUploadResult><ETag>\"partial\"".utf8)
        #expect(throws: ShareError.self) {
            try S3CompatibleHTTP.validateCompleteMultipartUploadResponse(response: ok200, body: truncatedXML)
        }

        // 4. Empty HTTP 200 body must be rejected.
        #expect(throws: ShareError.self) {
            try S3CompatibleHTTP.validateCompleteMultipartUploadResponse(response: ok200, body: Data())
        }

        // 4b. Wrapped non-root <Other><CompleteMultipartUploadResult/></Other> must be rejected.
        let wrappedRoot = Data("<Other><CompleteMultipartUploadResult><ETag>\"spoof\"</ETag></CompleteMultipartUploadResult></Other>".utf8)
        #expect(throws: ShareError.self) {
            try S3CompatibleHTTP.validateCompleteMultipartUploadResponse(response: ok200, body: wrappedRoot)
        }

        // 4c. CDATA-wrapped <Error><Code> and nested <Detail><Code> respect exact <Error> depth.
        let cdataError = Data("<Error><Detail><Code>NestedIgnored</Code></Detail><Code><![CDATA[AccessDenied]]></Code><Message><![CDATA[Denied via CDATA]]></Message></Error>".utf8)
        do {
            try S3CompatibleHTTP.validateCompleteMultipartUploadResponse(response: ok200, body: cdataError)
            Issue.record("Expected CDATA <Error> rejection")
        } catch let error as ShareError {
            #expect(error == .invalidCredentials)
        }

        // 5. End-to-end loopback checks: namespaced <Error xmlns=...>, truncated XML, wrapped root, and empty 200 all trigger AbortMultipartUpload.
        let (file, _) = try Self.makeTempFile(size: 512 * 1024)
        defer { try? FileManager.default.removeItem(at: file) }
        let options = S3UploadOptions(
            multipartThresholdBytes: 256 * 1024,
            multipartPartSizeBytes: 256 * 1024,
            maxConcurrentPartUploads: 2
        )

        for (label, badBody) in [
            ("namespaced-error", namespacedErrorWithCode),
            ("wrapped-root", wrappedRoot),
            ("truncated-xml", truncatedXML),
            ("empty-200", Data()),
        ] {
            let server = try await MockS3LoopbackServer(behavior: .init(
                customComplete200Body: badBody,
                uploadIdToIssue: "abort-\(label)"
            ))
            defer { server.stop() }
            let session = ShareHTTP.makeSession()
            defer { session.invalidateAndCancel() }
            let target = S3CompatibleHTTP.amazonS3Target(
                bucket: "capso",
                objectKey: "recordings/\(label).mp4",
                region: "us-east-1",
                endpoint: "http://127.0.0.1:\(server.port)"
            )
            await #expect(throws: ShareError.self) {
                try await S3CompatibleHTTP.putObject(
                    file: file,
                    target: target,
                    region: "us-east-1",
                    accessKeyId: "AKID",
                    secretAccessKey: "SECRET",
                    contentType: "video/mp4",
                    session: session,
                    options: options
                )
            }
            #expect(server.snapshot.abortCount == 1)
            #expect(server.snapshot.abortedUploadIDs == ["abort-\(label)"])
        }

        // 6. putObjectMultipart guards against fileSize <= 0.
        let (fd, _) = try S3CompatibleHTTP.openRegularFile(file)
        defer { Darwin.close(fd) }
        let session = ShareHTTP.makeSession()
        defer { session.invalidateAndCancel() }
        let dummyTarget = S3CompatibleHTTP.Target(scheme: "http", host: "127.0.0.1:1", canonicalURI: "/b/k")
        await #expect(throws: ShareError.self) {
            try await S3CompatibleHTTP.putObjectMultipart(
                fd: fd,
                fileSize: 0,
                target: dummyTarget,
                region: "us-east-1",
                accessKeyId: "AKID",
                secretAccessKey: "SECRET",
                contentType: "video/mp4",
                session: session,
                options: options
            )
        }
    }

    // MARK: - Independent SigV4 Helper

    private static func independentAuth(
        method: String,
        host: String,
        canonicalURI: String,
        canonicalQuery: String,
        region: String,
        accessKeyId: String,
        secretAccessKey: String,
        contentType: String?,
        payloadHash: String,
        now: Date
    ) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "GMT")
        formatter.dateFormat = "yyyyMMdd'T'HHmmss'Z'"
        let amzDate = formatter.string(from: now)
        formatter.dateFormat = "yyyyMMdd"
        let dateStamp = formatter.string(from: now)

        let canonicalHeaders: String
        let signedHeaders: String
        if let contentType {
            canonicalHeaders =
                "content-type:\(contentType)\n" +
                "host:\(host)\n" +
                "x-amz-content-sha256:\(payloadHash)\n" +
                "x-amz-date:\(amzDate)\n"
            signedHeaders = "content-type;host;x-amz-content-sha256;x-amz-date"
        } else {
            canonicalHeaders =
                "host:\(host)\n" +
                "x-amz-content-sha256:\(payloadHash)\n" +
                "x-amz-date:\(amzDate)\n"
            signedHeaders = "host;x-amz-content-sha256;x-amz-date"
        }

        let canonicalRequest = [
            method,
            canonicalURI,
            canonicalQuery,
            canonicalHeaders,
            signedHeaders,
            payloadHash,
        ].joined(separator: "\n")

        let canonicalHash = SHA256.hash(data: Data(canonicalRequest.utf8))
            .map { String(format: "%02x", $0) }.joined()
        let scope = "\(dateStamp)/\(region)/s3/aws4_request"
        let stringToSign = ["AWS4-HMAC-SHA256", amzDate, scope, canonicalHash].joined(separator: "\n")

        func hmac(_ key: Data, _ msg: Data) -> Data {
            Data(HMAC<SHA256>.authenticationCode(for: msg, using: SymmetricKey(data: key)))
        }
        let kDate = hmac(Data("AWS4\(secretAccessKey)".utf8), Data(dateStamp.utf8))
        let kRegion = hmac(kDate, Data(region.utf8))
        let kService = hmac(kRegion, Data("s3".utf8))
        let kSigning = hmac(kService, Data("aws4_request".utf8))
        let sig = hmac(kSigning, Data(stringToSign.utf8)).map { String(format: "%02x", $0) }.joined()
        return "AWS4-HMAC-SHA256 Credential=\(accessKeyId)/\(scope), SignedHeaders=\(signedHeaders), Signature=\(sig)"
    }
}
