// App/Sources/QuickAccess/CaptureCardStack.swift
import AppKit

/// A capture card in the corner of the screen: a screenshot or a recording.
@MainActor
protocol StackedCaptureCard: NSWindow {
    /// The screen whose corner the card sits in.
    var stackScreen: NSScreen { get }
    func repositionForStack(index: Int, count: Int, animated: Bool)
    /// Starts the card's auto-close wait over, unless it is paused because
    /// the pointer is on the card or it is being dragged.
    func restartAutoDismissIfRunning()
}

/// One pile for screenshot and recording cards alike: the newest sits on
/// top, and each new capture starts every card's wait over, so cards from a
/// burst of captures leave together.
@MainActor
final class CaptureCardStack {
    static let shared = CaptureCardStack()

    /// Oldest first; the oldest sits at the bottom of its screen's pile.
    private var cards: [any StackedCaptureCard] = []

    /// Puts `card` on top of the pile. The card itself is placed without
    /// animation, ready for its own entrance.
    func add(_ card: any StackedCaptureCard) {
        cards.removeAll { $0 === card }
        cards.append(card)
        restack(skipping: card)
        for other in cards where other !== card {
            other.restartAutoDismissIfRunning()
        }
    }

    /// Takes `card` out of the pile and closes the gap it leaves.
    func remove(_ card: any StackedCaptureCard) {
        guard cards.contains(where: { $0 === card }) else { return }
        cards.removeAll { $0 === card }
        restack()
    }

    func restack(skipping skipAnimation: (any StackedCaptureCard)? = nil) {
        var perScreen: [CGDirectDisplayID: [any StackedCaptureCard]] = [:]
        for card in cards {
            perScreen[card.stackScreen.displayID, default: []].append(card)
        }
        for (_, pile) in perScreen {
            for (index, card) in pile.enumerated() {
                card.repositionForStack(index: index, count: pile.count, animated: card !== skipAnimation)
            }
        }
    }
}
