import Foundation
import Observation
import SharedKit

/// One card owns the draft and completed translation. Apple sessions are hosted
/// by SwiftUI and must report back with the request they were created for.
@MainActor
@Observable
public final class TranslationCard {
    public struct Request: Identifiable, Sendable {
        public let id = UUID()
        public let text: String
        public let direction: TranslationDirection
        public let provider: TranslationProviderKind
    }

    public typealias Updates = (Request) -> AsyncThrowingStream<ProviderTranslationResult, Error>

    public private(set) var text: String
    public private(set) var direction: TranslationDirection
    public private(set) var provider: TranslationProviderKind
    public private(set) var request: Request?
    public var translation: String? { completed?.result ?? preview }
    public let image: ImageTranslation?
    private let initialText: String
    public var canShowOnImage: Bool {
        guard image?.original != nil, text == initialText, !marked, !isBusy, failure == nil,
              let previous = completed?.request else { return false }
        return previous.text == text && previous.provider == provider && previous.direction == direction
    }

    public func showOnImage() {
        guard canShowOnImage else { return }
        image?.start(provider: provider, direction: direction)
    }

    private var preview: String?
    public private(set) var failure: String?
    public private(set) var isWaiting = false
    private var completed: (request: Request, result: String)?
    private var marked = false
    private let target: String
    private let second: String?
    private var manualTarget: String?
    private let updates: Updates
    private let onCompletion: (String) -> Void
    @ObservationIgnored private(set) var task: Task<Void, Never>?

    var delay: Duration { provider == .apple ? .milliseconds(600) : .milliseconds(1200) }
    public var isBusy: Bool { isWaiting || request != nil }

    public init(
        text: String, target: String, second: String?, provider: TranslationProviderKind,
        image: ImageTranslation? = nil,
        updates: @escaping Updates, onCompletion: @escaping (String) -> Void
    ) {
        self.image = image
        self.initialText = text
        self.text = text
        self.target = target
        self.second = second
        self.provider = provider
        self.updates = updates
        self.onCompletion = onCompletion
        direction = TranslationDirection(text: text, target: target, second: second)
    }

    public func edit(_ value: String, marked: Bool) {
        guard value != text || self.marked != marked else { return }
        text = value
        self.marked = marked
        cancel()
        failure = nil
        guard canTranslate else { return }
        if let previous = completed?.request, previous.text == text, previous.provider == provider,
           manualTarget == nil || previous.direction.target == manualTarget {
            direction = previous.direction
            return
        }
        isWaiting = true
        task = Task { [weak self, delay] in
            do { try await Task.sleep(for: delay) } catch { return }
            self?.submit()
        }
    }

    private var canTranslate: Bool {
        !marked && !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    public func pickProvider(_ provider: TranslationProviderKind) {
        guard provider != self.provider else { return }
        self.provider = provider
        start()
    }

    public func pickTarget(_ code: String) {
        manualTarget = code
        if code != direction.target || isWaiting { start() }
    }

    public func submit() {
        guard isWaiting else { return }
        start()
    }

    public func cancel() {
        image?.cancel()
        task?.cancel()
        task = nil
        request = nil
        isWaiting = false
        preview = nil
    }

    public func start() {
        cancel()
        guard canTranslate else {
            if !marked && completed == nil { failure = String(localized: "No text to translate") }
            return
        }
        failure = nil
        direction = TranslationDirection(
            text: text, target: manualTarget ?? target, second: manualTarget == nil ? second : nil
        )
        if direction.isSameLanguage {
            let name = LanguagePreference.localizedName(for: direction.target)
            failure = String(localized: "Source is already \(name). Change target via the language pill above.")
            return
        }
        let current = Request(text: text, direction: direction, provider: provider)
        request = current
        guard provider != .apple else { return }
        task = Task { [weak self, updates] in
            guard !Task.isCancelled else { return }
            do {
                var latest = ""
                for try await update in updates(current) {
                    guard let self, request?.id == current.id, !Task.isCancelled else { return }
                    latest = update.text
                    if completed == nil { preview = latest }
                }
                guard !Task.isCancelled else { return }
                self?.finish(latest, for: current)
            } catch {
                guard !Task.isCancelled else { return }
                self?.fail(Self.visibleFailureMessage(for: error), for: current)
            }
        }
    }

    public func finish(_ result: String, for current: Request) {
        guard request?.id == current.id else { return }
        guard !result.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            fail(String(localized: "Translation returned no results. Try changing the target language."), for: current)
            return
        }
        request = nil
        task = nil
        completed = (current, result)
        preview = nil
        onCompletion(result)
    }

    public func fail(_ message: String?, for current: Request) {
        guard request?.id == current.id else { return }
        cancel()
        failure = message
    }

    public static func visibleFailureMessage(for error: Error) -> String? {
        if error is CancellationError || (error as? URLError)?.code == .cancelled { return nil }
        return error.localizedDescription
    }
}
