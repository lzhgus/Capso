// Packages/OCRKit/Sources/OCRKit/VisionImageAnalyzer.swift

import CoreGraphics
import Foundation
import os
import Vision

private let logger = Logger(subsystem: "com.awesomemacapps.capso", category: "OCRKit")

/// Configuration for `VisionImageAnalyzer`, controlling which analyses execute within
/// a single `VNImageRequestHandler` image decode/upload pass.
public struct VisionImageAnalysisOptions: Sendable, Equatable {
    /// Extract sorted OCR text regions (`[TextRegion]`).
    public var includeText: Bool
    /// Detect QR barcodes (`[TextRegion]` with `isQRCode == true`) in the same `VNImageRequestHandler` pass.
    public var includeBarcodes: Bool
    /// Extract exact-box sensitive data regions (`[SensitiveRegion]`) reusing the same `VNRecognizedTextObservation`s.
    public var includeSensitiveData: Bool
    /// Mark HTTP/HTTPS URLs on recognized `TextRegion`s.
    public var detectURLs: Bool
    /// Optional explicit BCP-47 languages for text recognition (`nil` enables automatic detection).
    public var languages: [String]?
    /// Text recognition accuracy level (`.accurate` automatically falls back to `.fast` on degraded ANE when supported).
    public var level: RecognitionLevel
    /// Enables Vision language correction for OCR text. Set `false` for sensitive-data-only scans so keys/tokens stay verbatim.
    public var usesLanguageCorrection: Bool
    /// Dispatch queue QoS used for the blocking `VNImageRequestHandler.perform(_:)` call.
    public var qos: DispatchQoS.QoSClass

    public init(
        includeText: Bool = true,
        includeBarcodes: Bool = true,
        includeSensitiveData: Bool = false,
        detectURLs: Bool = true,
        languages: [String]? = nil,
        level: RecognitionLevel = .accurate,
        usesLanguageCorrection: Bool = true,
        qos: DispatchQoS.QoSClass = .userInitiated
    ) {
        self.includeText = includeText
        self.includeBarcodes = includeBarcodes
        self.includeSensitiveData = includeSensitiveData
        self.detectURLs = detectURLs
        self.languages = languages
        self.level = level
        self.usesLanguageCorrection = usesLanguageCorrection
        self.qos = qos
    }

    public static let `default` = VisionImageAnalysisOptions()
}

/// Combined result produced by a single-pass `VisionImageAnalyzer` run.
public struct VisionImageAnalysisResult: Sendable {
    public let textRegions: [TextRegion]
    public let barcodeRegions: [TextRegion]
    public let sensitiveRegions: [SensitiveRegion]

    public static let empty = VisionImageAnalysisResult(
        textRegions: [],
        barcodeRegions: [],
        sensitiveRegions: []
    )

    public init(
        textRegions: [TextRegion],
        barcodeRegions: [TextRegion],
        sensitiveRegions: [SensitiveRegion]
    ) {
        self.textRegions = textRegions
        self.barcodeRegions = barcodeRegions
        self.sensitiveRegions = sensitiveRegions
    }
}

/// Outcome of `VisionImageAnalyzer.analyzeBestEffort(image:options:)`, preserving barcode
/// results even when text recognition fails (e.g. degraded ANE `CRImageReaderError`) so
/// callers can invoke process-fallback recovery for text without re-scanning barcodes.
public struct VisionImagePartialAnalysisResult: Sendable {
    public let result: VisionImageAnalysisResult
    public let textError: (any Error)?
    public let barcodeError: (any Error)?

    public init(
        result: VisionImageAnalysisResult,
        textError: (any Error)? = nil,
        barcodeError: (any Error)? = nil
    ) {
        self.result = result
        self.textError = textError
        self.barcodeError = barcodeError
    }
}

/// Unified single-pass Vision analyzer that uploads a `CGImage` into ONE `VNImageRequestHandler`
/// and runs `[VNDetectBarcodesRequest, VNRecognizeTextRequest]` together, reusing the resulting
/// `VNRecognizedTextObservation`s across OCR text extraction and exact-box `SensitiveDataDetector`
/// redaction — eliminating duplicate 5K image uploads and redundant text recognition passes.
public enum VisionImageAnalyzer {
    /// Runs all requested analyses in ONE `VNImageRequestHandler` pass.
    /// Throws if text recognition fails (after optional `.fast` fallback), or if barcode detection
    /// was the only requested analysis and failed.
    public static func analyze(
        image: CGImage,
        options: VisionImageAnalysisOptions = .default
    ) async throws -> VisionImageAnalysisResult {
        let partial = try await analyzeBestEffort(image: image, options: options)
        if let textError = partial.textError {
            throw textError
        }
        if !options.includeText && !options.includeSensitiveData, let barcodeError = partial.barcodeError {
            throw barcodeError
        }
        return partial.result
    }

    /// Runs all requested analyses in ONE `VNImageRequestHandler` pass and returns any partial
    /// results alongside per-branch errors instead of discarding barcodes when text fails.
    public static func analyzeBestEffort(
        image: CGImage,
        options: VisionImageAnalysisOptions = .default
    ) async throws -> VisionImagePartialAnalysisResult {
        try await analyzeBestEffort(
            image: image,
            options: options,
            limiter: TextRecognizer.visionConcurrencyLimiter,
            allowsFastFallback: TextRecognizer.fastReadsPreferredLanguages,
            onRequestsCreated: nil,
            performRequests: nil
        )
    }

    static func analyzeBestEffort(
        image: CGImage,
        options: VisionImageAnalysisOptions,
        limiter: VisionConcurrencyLimiter = TextRecognizer.visionConcurrencyLimiter,
        allowsFastFallback: @escaping @Sendable () -> Bool = TextRecognizer.fastReadsPreferredLanguages,
        onRequestsCreated: (@Sendable ([VNRequest], VisionRequestCancellationState) -> Void)? = nil,
        performRequests: (@Sendable (CGImage, [VNRequest]) throws -> Void)? = nil
    ) async throws -> VisionImagePartialAnalysisResult {
        try Task.checkCancellation()

        let needsTextPass = options.includeText || options.includeSensitiveData
        let needsBarcodePass = options.includeBarcodes
        guard needsTextPass || needsBarcodePass else {
            return VisionImagePartialAnalysisResult(result: .empty)
        }

        let permit = try await limiter.acquire()
        let cancellationState = VisionRequestCancellationState()
        defer { cancellationState.detach() }

        let imageSize = CGSize(width: image.width, height: image.height)

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let oneShot = OneShotContinuation(continuation)
                if cancellationState.isCancelled {
                    permit.release()
                    oneShot.resume(throwing: CancellationError())
                    return
                }

                // Prepare requests: barcode before text so if text hits a degraded ANE
                // `CRImageReaderError`, barcode results from the same handler are already ready.
                nonisolated(unsafe) var requests: [VNRequest] = []
                requests.reserveCapacity(2)

                let barcodeCompletionError = OSAllocatedUnfairLock<(any Error)?>(initialState: nil)
                let textCompletionError = OSAllocatedUnfairLock<(any Error)?>(initialState: nil)

                nonisolated(unsafe) let barcodeRequest: VNDetectBarcodesRequest?
                if needsBarcodePass {
                    let req = VNDetectBarcodesRequest { _, error in
                        if let error {
                            barcodeCompletionError.withLock { $0 = error }
                        }
                    }
                    req.symbologies = [.qr]
                    barcodeRequest = req
                    requests.append(req)
                } else {
                    barcodeRequest = nil
                }

                nonisolated(unsafe) let textRequest: VNRecognizeTextRequest?
                if needsTextPass {
                    let req = makeTextRequest(options: options, level: options.level) { _, error in
                        if let error {
                            textCompletionError.withLock { $0 = error }
                        }
                    }
                    textRequest = req
                    requests.append(req)
                } else {
                    textRequest = nil
                }

                onRequestsCreated?(requests, cancellationState)

                guard cancellationState.attach(requests: requests, cancelContinuation: {
                    oneShot.resume(throwing: CancellationError())
                }) else {
                    for req in requests { req.cancel() }
                    cancellationState.detach()
                    permit.release()
                    oneShot.resume(throwing: CancellationError())
                    return
                }

                DispatchQueue.global(qos: options.qos).async {
                    defer {
                        permit.release()
                        cancellationState.detach()
                    }
                    if cancellationState.isCancelled {
                        for req in requests { req.cancel() }
                        oneShot.resume(throwing: CancellationError())
                        return
                    }

                    // Construct ONE VNImageRequestHandler so the 5K CGImage is decoded/uploaded ONCE
                    // across barcode detection, accurate OCR, and any `.fast` fallback retry.
                    let sharedHandler: VNImageRequestHandler? = performRequests == nil
                        ? VNImageRequestHandler(cgImage: image, options: [:])
                        : nil

                    func runBatch(_ batch: [VNRequest]) throws {
                        if let performRequests {
                            try performRequests(image, batch)
                        } else if let sharedHandler {
                            try sharedHandler.perform(batch)
                        }
                    }

                    var barcodeObservations: [VNBarcodeObservation] = []
                    var textObservations: [VNRecognizedTextObservation] = []
                    var barcodeError: (any Error)?
                    var textError: (any Error)?

                    do {
                        // Single combined Vision perform([barcodeRequest, textRequest]) call!
                        try runBatch(requests)
                        if let barcodeRequest {
                            barcodeObservations = barcodeRequest.results ?? []
                        }
                        if let textRequest {
                            textObservations = textRequest.results ?? []
                        }
                        barcodeError = barcodeCompletionError.withLock { $0 }
                        textError = textCompletionError.withLock { $0 }
                    } catch {
                        if cancellationState.isCancelled {
                            oneShot.resume(throwing: CancellationError())
                            return
                        }

                        if let barcodeRequest, let results = barcodeRequest.results {
                            barcodeObservations = results
                        }

                        let cbBarcodeErr = barcodeCompletionError.withLock { $0 }
                        let cbTextErr = textCompletionError.withLock { $0 }

                        if needsBarcodePass && needsTextPass {
                            if let cbBarcodeErr {
                                barcodeError = cbBarcodeErr
                            }
                            if cbBarcodeErr != nil, cbTextErr == nil {
                                // Barcode failed; reuse text results if Vision already populated them,
                                // otherwise run text alone on the same handler.
                                if let textRequest {
                                    if let existingResults = textRequest.results {
                                        textObservations = existingResults
                                    } else {
                                        do {
                                            try runBatch([textRequest])
                                            textObservations = textRequest.results ?? []
                                            textError = textCompletionError.withLock { $0 }
                                        } catch let secondError {
                                            textError = secondError
                                        }
                                    }
                                }
                            } else {
                                textError = cbTextErr ?? error
                            }
                        } else if needsTextPass {
                            textError = cbTextErr ?? error
                        } else {
                            barcodeError = cbBarcodeErr ?? error
                        }
                    }

                    // Fast fallback on degraded ANE, reusing the SAME VNImageRequestHandler (zero re-upload!).
                    if let accurateError = textError,
                       needsTextPass,
                       !cancellationState.isCancelled,
                       options.level == .accurate,
                       allowsFastFallback() {
                        logger.warning("""
                            Unified accurate OCR failed, retrying with the fast level: \
                            \(accurateError.localizedDescription, privacy: .public)
                            """)
                        let fastRequest = makeTextRequest(options: options, level: .fast, completionHandler: nil)
                        if cancellationState.updateRequests([fastRequest]) {
                            do {
                                try runBatch([fastRequest])
                                textObservations = fastRequest.results ?? []
                                textError = nil
                            } catch {
                                if cancellationState.isCancelled {
                                    oneShot.resume(throwing: CancellationError())
                                    return
                                }
                                // Keep original accurateError just like TextRecognizer.withFastFallback.
                                textError = accurateError
                            }
                        } else {
                            fastRequest.cancel()
                            oneShot.resume(throwing: CancellationError())
                            return
                        }
                    }

                    if cancellationState.isCancelled {
                        oneShot.resume(throwing: CancellationError())
                        return
                    }

                    let textRegions: [TextRegion] = (options.includeText && textError == nil)
                        ? TextRecognizer.regions(from: textObservations, imageSize: imageSize, detectURLs: options.detectURLs)
                        : []
                    let sensitiveRegions: [SensitiveRegion] = (options.includeSensitiveData && textError == nil)
                        ? SensitiveDataDetector.detectRegions(from: textObservations, imageSize: imageSize)
                        : []
                    let barcodeRegions: [TextRegion] = (options.includeBarcodes && barcodeError == nil)
                        ? BarcodeRecognizer.regions(from: barcodeObservations, imageSize: imageSize)
                        : []

                    let result = VisionImageAnalysisResult(
                        textRegions: textRegions,
                        barcodeRegions: barcodeRegions,
                        sensitiveRegions: sensitiveRegions
                    )
                    oneShot.resume(
                        returning: VisionImagePartialAnalysisResult(
                            result: result,
                            textError: textError,
                            barcodeError: barcodeError
                        )
                    )
                }
            }
        } onCancel: {
            cancellationState.cancel()
        }
    }

    private static func makeTextRequest(
        options: VisionImageAnalysisOptions,
        level: RecognitionLevel,
        completionHandler: VNRequestCompletionHandler? = nil
    ) -> VNRecognizeTextRequest {
        let request = VNRecognizeTextRequest(completionHandler: completionHandler)
        request.recognitionLevel = level == .fast ? .fast : .accurate
        if let languages = options.languages {
            request.recognitionLanguages = languages
        }
        request.automaticallyDetectsLanguage = options.languages == nil
        request.usesLanguageCorrection = options.usesLanguageCorrection
        return request
    }
}
