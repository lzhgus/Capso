// Packages/EditorKit/Sources/EditorKit/Models/HTMLMotionTypes.swift

import CoreGraphics
import CoreImage
import Foundation

/// Supported editable parameter kinds declared in `<script id="capso-params">`.
public enum HTMLParamKind: String, Codable, Sendable, CaseIterable, Equatable, Hashable {
    case text
    case color
    case number
    case boolean
    case select
}

/// Typed value for an HTML motion template parameter.
/// Encodes and decodes directly as a JSON primitive (`String`, `Double`, or `Bool`).
public enum HTMLParamValue: Codable, Sendable, Equatable, Hashable {
    case string(String)
    case number(Double)
    case bool(Bool)

    public var stringValue: String? {
        if case .string(let value) = self { return value }
        return nil
    }

    public var numberValue: Double? {
        if case .number(let value) = self { return value }
        return nil
    }

    public var boolValue: Bool? {
        if case .bool(let value) = self { return value }
        return nil
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let boolVal = try? container.decode(Bool.self) {
            self = .bool(boolVal)
        } else if let doubleVal = try? container.decode(Double.self) {
            self = .number(doubleVal)
        } else if let stringVal = try? container.decode(String.self) {
            self = .string(stringVal)
        } else {
            throw DecodingError.typeMismatch(
                HTMLParamValue.self,
                DecodingError.Context(
                    codingPath: decoder.codingPath,
                    debugDescription: "Expected String, Double, or Bool for HTMLParamValue."
                )
            )
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .string(let value):
            try container.encode(value)
        case .number(let value):
            try container.encode(value)
        case .bool(let value):
            try container.encode(value)
        }
    }
}

/// Schema describing a single editable parameter exposed by an HTML motion template.
public struct HTMLParamSchema: Codable, Sendable, Identifiable, Equatable, Hashable {
    public var id: String { key }
    public var key: String
    public var label: String
    public var kind: HTMLParamKind
    public var defaultValue: HTMLParamValue
    public var minValue: Double?
    public var maxValue: Double?
    public var step: Double?
    public var options: [String]?

    public init(
        key: String,
        label: String,
        kind: HTMLParamKind,
        defaultValue: HTMLParamValue,
        minValue: Double? = nil,
        maxValue: Double? = nil,
        step: Double? = nil,
        options: [String]? = nil
    ) {
        self.key = key
        self.label = label
        self.kind = kind
        self.defaultValue = defaultValue
        self.minValue = minValue
        self.maxValue = maxValue
        self.step = step
        self.options = options
    }
}

/// Payload for a `.htmlOverlay` timeline effect segment.
public struct HTMLOverlayPayload: Codable, Sendable, Equatable {
    public var templateID: String
    public var customHTMLContent: String?
    public var parameters: [String: HTMLParamValue]
    public var rect: NormalizedRect

    /// Empty or whitespace-only content falls back to the built-in template.
    public var nonBlankCustomHTML: String? {
        guard let customHTMLContent,
              customHTMLContent.rangeOfCharacter(from: .whitespacesAndNewlines.inverted) != nil
        else { return nil }
        return customHTMLContent
    }

    public init(
        templateID: String,
        customHTMLContent: String? = nil,
        parameters: [String: HTMLParamValue] = [:],
        rect: NormalizedRect = .fullFrame
    ) {
        self.templateID = templateID
        self.customHTMLContent = customHTMLContent
        self.parameters = parameters
        self.rect = rect
    }
}

/// Rasterizes HTML motion overlays into transparent `CIImage` frames at deterministic local times.
/// Implemented by `MotionKit` and consumed by `ExportKit` and `App/Editor` without coupling `ExportKit` to `WebKit`.
public protocol HTMLFrameRasterizing: Sendable {
    func renderFrame(
        payload: HTMLOverlayPayload,
        localTime: TimeInterval,
        duration: TimeInterval,
        canvasSize: CGSize
    ) async throws -> CIImage

    /// Rasterizes an HTML overlay laid out at `canvasSize` into an output bitmap scaled
    /// by `outputScale` (in `(0, 1]`), avoiding full-4K snapshot allocations during
    /// downscaled live preview while keeping CSS layout identical to 1.0x export.
    func renderFrame(
        payload: HTMLOverlayPayload,
        localTime: TimeInterval,
        duration: TimeInterval,
        canvasSize: CGSize,
        outputScale: CGFloat
    ) async throws -> CIImage

    /// Synchronous, lock-guarded cache lookup returning an already-rasterized frame
    /// without crossing an `async` suspension or `@MainActor` hop.
    /// Returns `nil` on cache miss or when the implementation does not support synchronous lookup.
    func cachedFrame(
        payload: HTMLOverlayPayload,
        localTime: TimeInterval,
        duration: TimeInterval,
        canvasSize: CGSize,
        outputScale: CGFloat
    ) -> CIImage?

    /// Batch-rasterizes a strip of timestamps for the same payload, canvas size, and output scale,
    /// returning one `CIImage` per entry in `localTimes` in matching order.
    func renderFrames(
        payload: HTMLOverlayPayload,
        localTimes: [TimeInterval],
        duration: TimeInterval,
        canvasSize: CGSize,
        outputScale: CGFloat
    ) async throws -> [CIImage]

    /// Pre-renders and caches a strip of timestamps for the same payload, canvas size, and output scale.
    func prewarmFrames(
        payload: HTMLOverlayPayload,
        localTimes: [TimeInterval],
        duration: TimeInterval,
        canvasSize: CGSize,
        outputScale: CGFloat
    ) async throws
}

public extension HTMLFrameRasterizing {
    func renderFrame(
        payload: HTMLOverlayPayload,
        localTime: TimeInterval,
        duration: TimeInterval,
        canvasSize: CGSize,
        outputScale: CGFloat
    ) async throws -> CIImage {
        try await renderFrame(
            payload: payload,
            localTime: localTime,
            duration: duration,
            canvasSize: canvasSize
        )
    }

    func cachedFrame(
        payload: HTMLOverlayPayload,
        localTime: TimeInterval,
        duration: TimeInterval,
        canvasSize: CGSize,
        outputScale: CGFloat
    ) -> CIImage? {
        nil
    }

    func cachedFrame(
        payload: HTMLOverlayPayload,
        localTime: TimeInterval,
        duration: TimeInterval,
        canvasSize: CGSize
    ) -> CIImage? {
        cachedFrame(
            payload: payload,
            localTime: localTime,
            duration: duration,
            canvasSize: canvasSize,
            outputScale: 1.0
        )
    }

    func renderFrames(
        payload: HTMLOverlayPayload,
        localTimes: [TimeInterval],
        duration: TimeInterval,
        canvasSize: CGSize,
        outputScale: CGFloat
    ) async throws -> [CIImage] {
        var results: [CIImage] = []
        results.reserveCapacity(localTimes.count)
        for localTime in localTimes {
            try Task.checkCancellation()
            let frame = try await renderFrame(
                payload: payload,
                localTime: localTime,
                duration: duration,
                canvasSize: canvasSize,
                outputScale: outputScale
            )
            results.append(frame)
        }
        return results
    }

    func renderFrames(
        payload: HTMLOverlayPayload,
        localTimes: [TimeInterval],
        duration: TimeInterval,
        canvasSize: CGSize
    ) async throws -> [CIImage] {
        try await renderFrames(
            payload: payload,
            localTimes: localTimes,
            duration: duration,
            canvasSize: canvasSize,
            outputScale: 1.0
        )
    }

    func prewarmFrames(
        payload: HTMLOverlayPayload,
        localTimes: [TimeInterval],
        duration: TimeInterval,
        canvasSize: CGSize,
        outputScale: CGFloat
    ) async throws {
        _ = try await renderFrames(
            payload: payload,
            localTimes: localTimes,
            duration: duration,
            canvasSize: canvasSize,
            outputScale: outputScale
        )
    }

    func prewarmFrames(
        payload: HTMLOverlayPayload,
        localTimes: [TimeInterval],
        duration: TimeInterval,
        canvasSize: CGSize
    ) async throws {
        try await prewarmFrames(
            payload: payload,
            localTimes: localTimes,
            duration: duration,
            canvasSize: canvasSize,
            outputScale: 1.0
        )
    }
}
