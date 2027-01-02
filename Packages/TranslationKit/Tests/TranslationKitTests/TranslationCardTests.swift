import Foundation
import Observation
import Testing
import SharedKit
@testable import TranslationKit

@MainActor
struct TranslationCardTests {
    @Test func switchingProviderKeepsManualTargetAndRejectsLateResults() async throws {
        var copied: [String] = []
        let card = TranslationCard(
            text: "Hello", target: "zh-Hans", second: "en", provider: .apple,
            updates: { request in
                #expect(request.provider == .deepSeek)
                #expect(request.direction.target == "ja")
                #expect(request.text == "Edited text")
                return .init { continuation in
                    continuation.yield(.init(text: "Part", detectedSource: nil))
                    continuation.yield(.init(text: "Complete", detectedSource: nil))
                    continuation.finish()
                }
            },
            onCompletion: { copied.append($0) }
        )
        card.pickTarget("ja")
        let old = try #require(card.request)
        card.edit("Edited text", marked: false)
        card.pickProvider(.deepSeek)
        await card.task?.value
        card.finish("Late", for: old)
        #expect(copied == ["Complete"])
        #expect(card.translation == "Complete")
        card.pickProvider(.apple)
        #expect(card.request?.direction.target == "ja")
        #expect(card.request?.text == "Edited text")
    }

    @Test func latestCompletionWinsEvenWhenCancelledServiceReturnsLate() throws {
        var copied: [String] = []
        let card = makeCard { copied.append($0) }
        card.start()
        let first = try #require(card.request)
        card.edit("Second sentence", marked: false)
        #expect(card.request == nil)
        card.submit()
        let second = try #require(card.request)
        card.finish("新译文", for: second)
        card.finish("旧译文", for: first)
        card.fail("Old failure", for: first)
        #expect(card.translation == "新译文")
        #expect(card.failure == nil)
        #expect(copied == ["新译文"])
    }

    @Test func failurePreservesDraftAndPreviousTranslation() throws {
        let card = makeCard()
        card.start()
        card.finish("你好", for: try #require(card.request))
        card.edit("New text", marked: false)
        card.submit()
        let request = try #require(card.request)
        #expect(card.translation == "你好")
        card.fail("Unavailable", for: request)
        #expect(card.text == "New text")
        #expect(card.failure == "Unavailable")
        #expect(card.translation == "你好")
        card.start()
        #expect(card.request?.text == "New text")
        card.cancel()
        card.finish("Late reply", for: request)
        #expect(card.translation == "你好")
    }

    @Test func markedTextUnchangedInputAndBlankNeverSubmit() throws {
        let card = makeCard()
        card.start()
        card.finish("你好", for: try #require(card.request))
        card.edit("Hello", marked: false)
        card.submit()
        #expect(card.request == nil)
        card.edit("ni", marked: false)
        let pending = try #require(card.task)
        card.edit("你", marked: true)
        #expect(pending.isCancelled)
        card.submit()
        #expect(card.request == nil)
        #expect(card.task == nil)
        card.edit("你", marked: false)
        #expect(card.task != nil)
        card.edit(" \n ", marked: false)
        card.submit()
        #expect(card.request == nil)
        #expect(card.task == nil)
    }

    @Test func revertingAnEditRestoresTheCompletedPairWithoutResubmitting() throws {
        let card = makeCard()
        card.start()
        card.finish("你好", for: try #require(card.request))
        card.edit("你的试用明天结束", marked: false)
        card.submit()
        let stale = try #require(card.request)
        #expect(stale.direction.target == "en")
        card.edit("Hello", marked: false)
        card.finish("Late", for: stale)
        #expect(card.direction.target == "zh-Hans")
        #expect(card.translation == "你好")
        #expect(!card.isBusy)
    }

    @Test func debounceAndManualOverride() async throws {
        let card = makeCard()
        #expect(card.delay == .milliseconds(600))
        card.edit("试用明天结束", marked: false)
        await card.task?.value
        #expect(card.request?.direction.target == "en")
        card.pickTarget("ja")
        card.edit("Hello again", marked: false)
        card.submit()
        #expect(card.request?.direction.target == "ja")
        #expect(makeCard().direction.target == "zh-Hans")
    }

    @Test(.timeLimit(.minutes(1))) func replacingAnOnlineRequestCancelsTheStream() async throws {
        let stream = AsyncThrowingStream<ProviderTranslationResult, Error>.makeStream()
        var copied: [String] = []
        let card = TranslationCard(
            text: "Hello", target: "zh-Hans", second: "en", provider: .deepSeek,
            updates: { _ in stream.stream }, onCompletion: { copied.append($0) }
        )
        #expect(card.delay == .milliseconds(1200))
        card.start()
        let task = try #require(card.task)
        let preview = AsyncStream<Void>.makeStream()
        withObservationTracking {
            _ = card.translation
        } onChange: {
            preview.continuation.finish()
        }
        stream.continuation.yield(.init(text: "Partial", detectedSource: nil))
        for await _ in preview.stream {}
        #expect(card.translation == "Partial")
        card.edit("Changed", marked: false)
        await task.value
        #expect(task.isCancelled)
        #expect(copied.isEmpty)
        #expect(card.translation == nil)
        card.cancel()
        #expect(card.task == nil)
    }

    private func makeCard(onCompletion: @escaping (String) -> Void = { _ in }) -> TranslationCard {
        TranslationCard(
            text: "Hello", target: "zh-Hans", second: "en", provider: .apple,
            updates: { _ in Issue.record("Unexpected online request"); return .init { $0.finish() } },
            onCompletion: onCompletion
        )
    }
}
