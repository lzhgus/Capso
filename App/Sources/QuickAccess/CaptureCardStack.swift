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
    /// Throws the capture away: its saved file goes to the Trash, its
    /// history entry is removed and the card closes. If the file cannot be
    /// moved, the card and history stay. Nil when the card has nothing to
    /// delete.
    var onDeleteCapture: (() -> Void)? { get }
    /// True while a deletion waits on something (a recording's auto-save),
    /// so the next press goes to the card below.
    var isDeletingCapture: Bool { get }
    /// Where the pile last placed the card; `frame` may still be moving
    /// toward it.
    var stackFrame: CGRect { get }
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
        // The frame lets go of the card's place as the pile closes up.
        updateTray(on: card.stackScreen, duration: 0.25, timing: CAMediaTimingFunction(name: .easeOut))
    }

    /// Deletes the capture on top of the pile: the newest card on any screen.
    /// Pressing again deletes the next newest. Returns false when no card
    /// is showing.
    @discardableResult
    func deleteNewest() -> Bool {
        guard let card = cards.last(where: { $0.onDeleteCapture != nil && !$0.isDeletingCapture }),
              let delete = card.onDeleteCapture else { return false }
        delete()
        return true
    }

    /// Where the photo sits inside a card's window, and how round it is.
    /// Screenshot and recording cards share the layout.
    static let photoCornerRadius: CGFloat = 12
    static func photoRect(of cardFrame: CGRect) -> CGRect {
        cardFrame.insetBy(dx: 10, dy: 12)
    }

    /// Posted whenever a frame round a pile is set to a new place or let go.
    static let trayDidChange = Notification.Name("CaptureCardStack.trayDidChange")

    /// The light frames around each screen's pile.
    private var trays: [CGDirectDisplayID: CardTray] = [:]

    /// As `card` flies in to land at `frame` in `delay` seconds, the frame
    /// around the pile stretches to take it, arriving with the card, and
    /// brightens for a moment. When the card flies from `start` (its frame
    /// at take-off, screen coordinates), its photo's edge chases it in.
    func lightUp(
        landing card: any StackedCaptureCard,
        at frame: CGRect,
        from start: CGRect? = nil,
        after delay: CFTimeInterval,
        timing: CAMediaTimingFunction = CAMediaTimingFunction(name: .easeOut)
    ) {
        var origins: [ObjectIdentifier: CGRect] = [:]
        if let start, !start.isEmpty, frame.width > 0 {
            origins[ObjectIdentifier(card)] = Self.photoRect(of: start, scaledFrom: frame)
        }
        updateTray(on: card.stackScreen, origins: origins, duration: delay, timing: timing)
        trays[card.stackScreen.displayID]?.flash(after: delay)
    }

    /// The photo in a card drawn at `cardFrame`, a scaled copy of a card
    /// whose full size is `fullFrame`.
    private static func photoRect(of cardFrame: CGRect, scaledFrom fullFrame: CGRect) -> CGRect {
        let scale = cardFrame.width / fullFrame.width
        let full = photoRect(of: fullFrame)
        return cardFrame.insetBy(
            dx: (full.minX - fullFrame.minX) * scale,
            dy: (full.minY - fullFrame.minY) * scale
        )
    }

    /// The light frame round the pile `card` is in, in screen coordinates,
    /// or nil while there is none.
    func trayRect(around card: any StackedCaptureCard) -> CGRect? {
        guard let rect = trays[card.stackScreen.displayID]?.rect, !rect.isEmpty else { return nil }
        return rect
    }

    /// How many captures are under way; the frames stay off the screen
    /// until the last one is done, even if a card lands meanwhile.
    private var trayHideCount = 0

    /// Takes the frames off the screen while a capture is taken. Pair each
    /// call with `unhideTrays()`.
    func hideTrays() {
        trayHideCount += 1
        for tray in trays.values { tray.hide() }
    }

    func unhideTrays() {
        trayHideCount = max(0, trayHideCount - 1)
        guard trayHideCount == 0 else { return }
        for tray in trays.values { tray.unhide() }
    }

    /// Fits the frame on `screen` to the cards in its pile, including one
    /// still flying in: each card's place is set as soon as it joins.
    private func updateTray(
        on screen: NSScreen,
        origins: [ObjectIdentifier: CGRect] = [:],
        duration: CFTimeInterval,
        timing: CAMediaTimingFunction
    ) {
        defer { NotificationCenter.default.post(name: Self.trayDidChange, object: self) }
        let id = screen.displayID
        let photos = cards
            .filter { $0.stackScreen.displayID == id }
            .map { (id: ObjectIdentifier($0), rect: Self.photoRect(of: $0.stackFrame.isEmpty ? $0.frame : $0.stackFrame)) }
        guard let first = photos.first?.rect else {
            trays[id]?.close { [weak self] in self?.trays[id] = nil }
            return
        }
        let union = photos.dropFirst().reduce(first) { $0.union($1.rect) }
        // After a resolution or display change the old tray's window and
        // coordinates no longer fit the screen: start a new one.
        if let old = trays[id], old.screenFrame != screen.frame {
            old.discard()
            trays[id] = nil
        }
        let tray = trays[id] ?? CardTray(screen: screen)
        if trays[id] == nil, trayHideCount > 0 { tray.hide() }
        trays[id] = tray
        tray.set(union, photos: photos, origins: origins, duration: duration, timing: timing)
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
            // The frame follows the cards. A card that has just joined is
            // still on its way, so its arrival stretches the frame instead,
            // in time with its flight.
            guard skipAnimation == nil, let screen = pile.first?.stackScreen else { continue }
            updateTray(on: screen, duration: 0.25, timing: CAMediaTimingFunction(name: .easeOut))
        }
    }
}

/// Moves thrown-away captures to the Trash, so a capture deleted by mistake
/// can still be put back from Finder. A deletion makes no sound; only a
/// failed one beeps.
enum CaptureTrash {

    /// Returns false when the file is still where it was. A file that is
    /// already gone counts as moved.
    static func moveToTrash(_ url: URL) -> Bool {
        guard FileManager.default.fileExists(atPath: url.path) else { return true }
        do {
            try FileManager.default.trashItem(at: url, resultingItemURL: nil)
            return true
        } catch {
            print("Failed to move capture to Trash: \(error)")
            return false
        }
    }

    /// The capture was kept because its file could not be moved.
    static func signalFailure() {
        NSSound.beep()
    }
}
