import CoreGraphics
import Foundation
import SharedKit
import Testing
import Translation
@testable import TranslationKit

@MainActor
struct ImageTranslationTests {
    private final class Reference {
        weak var image: CGImage?
        init(_ image: CGImage?) { self.image = image }
    }

    private struct Row: Decodable {
        let text: String
        let rect: CGRect
    }

    private func selection(visibleRows: Int = 2) throws -> ImageTranslation {
        let url = try #require(Bundle.module.url(forResource: "InPlaceOCR", withExtension: "json"))
        let fixtures = try JSONDecoder().decode([String: [Row]].self, from: Data(contentsOf: url))
        let rows = try #require(fixtures["banner"])
        let height = visibleRows == rows.count ? 230 : Int(rows[visibleRows].rect.minY.rounded(.down))
        let context = try #require(CGContext(
            data: nil, width: 520, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.setFillColor(.white)
        context.fill(CGRect(x: 0, y: 0, width: 520, height: 230))
        return try ImageTranslation(original: #require(context.makeImage()), scale: 1, lines: rows.map {
            TranslationTextLine(text: $0.text, frame: $0.rect)
        })
    }

    private func card(_ image: ImageTranslation?) throws -> TranslationCard {
        let card = TranslationCard(
            text: "New season\nTake a walk in the woods", target: "zh-Hans", second: nil,
            provider: .apple, image: image, updates: { _ in
                .init { stream in
                    stream.yield(.init(text: "新一季", detectedSource: nil))
                    stream.finish()
                }
            }, onCompletion: { _ in }
        )
        card.start()
        #expect(!card.canShowOnImage)
        card.showOnImage()
        #expect(image?.request == nil)
        card.finish("新一季", for: try #require(card.request))
        return card
    }

    private struct Fake: TranslationBatchSession {
        func translate(_ items: [TranslationItem], target: String) async throws -> [TranslationItem] {
            items.reversed().map { .init(id: $0.id, text: $0.text == "New season" ? "新一季" : "林间漫步") }
        }
    }

    @Test func availableOnlyForUneditedSelectionAfterCompletion() throws {
        let ordinary = try card(nil)
        #expect(!ordinary.canShowOnImage)
        let image = try selection()
        let selected = try card(image)
        #expect(selected.canShowOnImage)
        #expect(image.request == nil && image.result == nil)
        let original = selected.text
        selected.edit("Edited", marked: false)
        #expect(!selected.canShowOnImage)
        selected.edit(original, marked: true)
        #expect(!selected.canShowOnImage)
        selected.edit(original, marked: false)
        #expect(selected.canShowOnImage)
    }

    @Test func returnAndReuseOnlySameDirectionAndProvider() async throws {
        let image = try selection()
        let selected = try card(image)
        selected.showOnImage()
        let request = try #require(image.request)
        selected.showOnImage()
        #expect(image.request?.id == request.id)
        await image.run(request) { Fake() }
        #expect(image.result?.text == "新一季\n林间漫步")
        #expect(image.isPresented)
        image.returnToCard()
        #expect(!image.isPresented)
        #expect(selected.translation == "新一季")
        selected.showOnImage()
        #expect(image.isPresented && image.request == nil)
        image.returnToCard()
        selected.pickTarget("ja")
        selected.finish("新しい季節", for: try #require(selected.request))
        selected.showOnImage()
        let japanese = try #require(image.request)
        #expect(japanese.direction.target == "ja")
        #expect(image.result == nil)
        await image.run(japanese) { Fake() }
        image.returnToCard()
        selected.pickProvider(.deepSeek)
        await selected.task?.value
        selected.showOnImage()
        #expect(image.request?.provider == .deepSeek)
        #expect(image.request?.direction.target == "ja")
        #expect(image.result == nil)
    }

    @Test(arguments: [false, true])
    func changingDirectionOrProviderCancelsPendingPresentation(changeProvider: Bool) async throws {
        let image = try selection()
        let selected = try card(image)
        selected.showOnImage()
        let request = try #require(image.request)
        await image.run(request) { Fake() }
        try #require(image.isPresented)
        // The model finished, but the window has not consumed the presentation yet.
        if changeProvider {
            selected.pickProvider(.deepSeek)
        } else {
            selected.pickTarget("ja")
        }
        #expect(!image.isPresented)
        selected.cancel()
    }

    @Test func failureAndNoPlacementsPreserveCard() async throws {
        let image = try selection()
        let selected = try card(image)
        selected.showOnImage()
        let request = try #require(image.request)
        await image.run(request) { throw ProviderTranslationError.offline }
        #expect(image.failure == ProviderTranslationError.offline.localizedDescription)
        #expect(!image.isPresented && selected.failure == nil)
        #expect(selected.translation == "新一季")
        let empty = try ImageTranslation(original: #require(image.original), scale: 1, lines: [])
        let emptyCard = try card(empty)
        emptyCard.showOnImage()
        let next = try #require(empty.request)
        await empty.run(next) { Fake() }
        #expect(empty.failure != nil)
        #expect(!empty.isPresented && empty.result == nil)
        #expect(emptyCard.translation == "新一季")
    }

    @Test func translatedButUnplaceableKeepsCompletedCard() async throws {
        let image = try selection(visibleRows: 0)
        let selected = try card(image)
        selected.showOnImage()
        let request = try #require(image.request)
        await image.run(request) { Fake() }
        #expect(!image.isPresented && image.result == nil)
        #expect(image.failure == String(localized: "No text could be placed on this image."))
        #expect(selected.translation == "新一季")
    }

    @Test func copyIncludesTruncatedAndUnplacedTranslationsInSourceOrder() async throws {
        struct LongText: TranslationBatchSession {
            func translate(_ items: [TranslationItem], target: String) async throws -> [TranslationItem] {
                items.reversed().map { .init(id: $0.id, text: String(repeating: $0.text + "!", count: 40)) }
            }
        }
        let image = try selection(visibleRows: 1)
        let selected = try card(image)
        selected.showOnImage()
        let request = try #require(image.request)
        await image.run(request) { LongText() }
        let result = try #require(image.result)
        #expect(image.isPresented && image.failure == nil)
        #expect(result.layout.placements.first?.isTruncated == true)
        #expect(result.layout.unplaced.count == 1)
        #expect(result.text == String(repeating: "New season!", count: 40)
            + "\n" + String(repeating: "Take a walk in the woods!", count: 40))
    }

    private actor Delayed: TranslationBatchSession {
        let started = AsyncStream.makeStream(of: Void.self)
        let resume = AsyncStream.makeStream(of: Void.self)
        private(set) var cancelled = false

        func translate(_ items: [TranslationItem], target: String) async throws -> [TranslationItem] {
            started.continuation.finish()
            for await _ in resume.stream {}
            cancelled = Task.isCancelled
            return items
        }
    }

    @Test(arguments: ["edit", "language", "engine", "new", "close"])
    func cancellationRejectsLateResponse(_ action: String) async throws {
        let image = try selection()
        let bitmap = Reference(image.original)
        let selected = try card(image)
        selected.showOnImage()
        let request = try #require(image.request)
        let slow = Delayed()
        let work = Task { await image.run(request) { slow } }
        for await _ in slow.started.stream {}
        switch action {
        case "edit": selected.edit("Edited", marked: false)
        case "language": selected.pickTarget("ja")
        case "engine": selected.pickProvider(.deepSeek)
        case "new":
            image.cancel()
            selected.showOnImage()
        default:
            image.close()
            #expect(bitmap.image == nil)
        }
        await work.value
        #expect(await slow.cancelled)
        #expect(image.request?.id != request.id)
        #expect((image.request != nil) == (action == "new"))
        #expect(image.result == nil && image.failure == nil && !image.isPresented)
        selected.cancel()
    }

    @Test func closeReleasesOriginalAndRenderedEvenIfCardRetained() async throws {
        let image = try selection()
        let selected = try card(image)
        let original = Reference(image.original)
        selected.showOnImage()
        let request = try #require(image.request)
        await image.run(request) { Fake() }
        let rendered = Reference(image.result?.image)
        image.returnToCard()
        #expect(original.image != nil && rendered.image != nil)
        image.close()
        #expect(original.image == nil && rendered.image == nil)
        #expect(!selected.canShowOnImage)
    }

    @Test func appleUsesClientIdentifiersAndChecksSource() throws {
        let items = [TranslationItem(id: 8, text: "Spring"), TranslationItem(id: 3, text: "Winter")]
        let requests = AppleTranslationBatchSession.requests(items)
        #expect(requests.map(\.clientIdentifier) == ["8", "3"])
        func response(_ id: String?, _ source: String) -> TranslationSession.Response {
            .init(sourceLanguage: .init(identifier: "en"), targetLanguage: .init(identifier: "zh-Hans"),
                  sourceText: source, targetText: source == "Spring" ? "春" : "冬", clientIdentifier: id)
        }
        let matched = try AppleTranslationBatchSession.match(
            [response("3", "Winter"), response(nil, "Spring"), response("8", "Spring")], to: items
        )
        #expect(matched == [.init(id: 3, text: "冬"), .init(id: 8, text: "春")])
        #expect(throws: ProviderTranslationError.badResponse) {
            try AppleTranslationBatchSession.match([response("3", "Spring")], to: items)
        }
    }
}
