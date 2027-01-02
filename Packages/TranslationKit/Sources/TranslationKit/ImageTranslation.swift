import CoreGraphics
import Foundation
import Observation
import SharedKit

/// One screen selection, owned by the card even while the card is hidden.
@MainActor
@Observable
public final class ImageTranslation {
    public struct Request: Identifiable, Sendable {
        public let id = UUID()
        public let provider: TranslationProviderKind
        public let direction: TranslationDirection
    }

    public struct Result: Sendable {
        public let image: CGImage
        public let layout: InPlaceLayout
        public let text: String
        fileprivate let request: Request
    }

    public private(set) var original: CGImage?
    public let scale: CGFloat
    private let lines: [TranslationTextLine]
    public private(set) var request: Request?
    public private(set) var failure: String?
    public private(set) var isPresented = false
    public private(set) var result: Result?
    @ObservationIgnored private var task: Task<Void, Never>?

    public init(original: CGImage, scale: CGFloat, lines: [TranslationTextLine]) {
        self.original = original
        self.scale = scale
        self.lines = lines
    }

    func start(provider: TranslationProviderKind, direction: TranslationDirection) {
        guard original != nil, request == nil, !isPresented else { return }
        failure = nil
        if let previous = result?.request, previous.provider == provider, previous.direction == direction {
            isPresented = true
            return
        }
        result = nil
        request = Request(provider: provider, direction: direction)
    }

    /// Keep the SwiftUI session alive until the batch (including retries) ends.
    public func run(_ current: Request, session: () throws -> any TranslationBatchSession) async {
        guard current.id == request?.id, task == nil else { return }
        do {
            let translator = try session()
            let work = Task { [weak self, lines, scale] in
                do {
                    let blocks = try await Self.translate(lines, target: current.direction.target, using: translator)
                    try Task.checkCancellation()
                    guard let image = self?.original, self?.request?.id == current.id else { return }
                    let result = try await Self.render(image, blocks: blocks, scale: scale, request: current)
                    try Task.checkCancellation()
                    guard let self, request?.id == current.id else { return }
                    self.task = nil
                    request = nil
                    self.result = result
                    isPresented = true
                } catch {
                    self?.fail(error, for: current)
                }
            }
            task = work
            await withTaskCancellationHandler { await work.value } onCancel: { work.cancel() }
        } catch {
            fail(error, for: current)
        }
    }

    private nonisolated static func translate(
        _ lines: [TranslationTextLine], target: String, using session: any TranslationBatchSession
    ) async throws -> [TranslatedBlock] {
        try Task.checkCancellation()
        return try await TranslationBatch.translate(TranslationTextLayout.blocks(lines), target: target, using: session)
    }

    private nonisolated static func render(
        _ image: CGImage, blocks: [TranslatedBlock], scale: CGFloat, request: Request
    ) async throws -> Result {
        let layout = try InPlaceLayout.make(image: image, blocks: blocks, scale: scale)
        guard !layout.placements.isEmpty else { throw NoPlacement() }
        try Task.checkCancellation()
        return try Result(image: InPlaceRenderer.render(image, layout: layout), layout: layout,
                          text: blocks.map(\.text).joined(separator: "\n"), request: request)
    }

    private struct NoPlacement: LocalizedError {
        var errorDescription: String? { String(localized: "No text could be placed on this image.") }
    }

    private func fail(_ error: Error, for current: Request) {
        guard request?.id == current.id else { return }
        request = nil
        task = nil
        failure = TranslationCard.visibleFailureMessage(for: error)
    }

    public func returnToCard() {
        isPresented = false
    }

    public func cancel() {
        request = nil
        task?.cancel()
        task = nil
        failure = nil
    }

    public func close() {
        cancel()
        isPresented = false
        original = nil
        result = nil
    }
}
