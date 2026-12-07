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
    /// The capture's file, for the clipboard and for dragging the whole
    /// pile; nil while it is not ready yet.
    var captureFileURL: URL? { get }
    /// True when the capture went on the clipboard as it was taken, so it
    /// joins the other cards there.
    var joinsClipboard: Bool { get }
    /// Puts the capture alone on the clipboard, the way it copied itself
    /// when it was taken.
    func copyAlone() -> Bool
    /// Hides the card while the whole pile is dragged.
    func beginPileDrag()
    /// Brings the card back after a pile drag, or closes it when the pile
    /// was dropped somewhere.
    func endPileDrag(dropped: Bool)
    /// The pile was locked or unlocked: a locked card waits for no
    /// auto-close, and an unlocked one starts its full wait over.
    func lockChanged()
}

/// One pile for screenshot and recording cards alike: the newest sits on
/// top, and each new capture starts every card's wait over, so cards from a
/// burst of captures leave together.
@MainActor
final class CaptureCardStack {
    static let shared = CaptureCardStack()

    /// Oldest first; the oldest sits at the bottom of its screen's pile.
    private var cards: [any StackedCaptureCard] = []

    /// True while the pile is locked: no card closes by itself or after
    /// being dropped somewhere, though a deleted card still goes and a new
    /// capture still pushes the oldest out. It lets go once the last card
    /// has gone, so the next capture starts unlocked.
    private(set) var isLocked = false

    /// Locks the pile, or unlocks it. Nothing happens with no card showing.
    func toggleLock() {
        guard !cards.isEmpty else { return }
        isLocked.toggle()
        for tray in trays.values { tray.setLocked(isLocked) }
        for card in cards { card.lockChanged() }
    }

    /// Puts `card` on top of the pile. The card itself is placed without
    /// animation, ready for its own entrance.
    func add(_ card: any StackedCaptureCard) {
        cards.removeAll { $0 === card }
        cards.append(card)
        joinClipboard(card)
        restack(skipping: card)
        for other in cards where other !== card {
            other.restartAutoDismissIfRunning()
        }
    }

    /// Takes `card` out of the pile and closes the gap it leaves. The
    /// clipboard keeps what it holds: a card closing on its own must not
    /// change what is about to be pasted.
    func remove(_ card: any StackedCaptureCard) {
        clipboardPile.removeAll { $0 == ObjectIdentifier(card) }
        guard cards.contains(where: { $0 === card }) else { return }
        cards.removeAll { $0 === card }
        if cards.isEmpty {
            // A card can be closed to make way for the next one (a new
            // recording replaces the last): the lock holds unless the pile
            // is still empty a moment later.
            DispatchQueue.main.async { [weak self] in
                guard let self, self.cards.isEmpty else { return }
                self.isLocked = false
            }
        }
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

    // MARK: - Clipboard

    /// The cards whose captures are on the clipboard together, oldest
    /// first. Pasting gives all of them at once.
    private var clipboardPile: [ObjectIdentifier] = []
    /// Goes up each time the pile starts over, so a capture copied into an
    /// earlier pile can tell it is no longer on the clipboard.
    private(set) var clipboardPileGeneration = 0

    private func startClipboardPile(with card: (any StackedCaptureCard)?) {
        clipboardPile = card.map { [ObjectIdentifier($0)] } ?? []
        clipboardPileGeneration += 1
    }
    /// The clipboard's change count right after Capso last wrote it, and
    /// what it wrote.
    private var clipboardChangeCount: Int?
    private var clipboardContent: [String]?

    /// True while the clipboard still holds what Capso last put there.
    /// Clipboard tools may write the same content again marked transient
    /// (to keep it out of clipboard history); that still counts as Capso's,
    /// while anything else means something has been copied since.
    var ownsClipboard: Bool {
        let pasteboard = NSPasteboard.general
        guard let count = clipboardChangeCount else { return false }
        if count == pasteboard.changeCount { return true }
        guard pasteboard.types?.contains(Self.transientType) == true,
              Self.content(of: pasteboard) == clipboardContent else { return false }
        clipboardChangeCount = pasteboard.changeCount
        return true
    }

    private static let transientType = NSPasteboard.PasteboardType("org.nspasteboard.TransientType")

    /// The clipboard's items, each as its types and data, leaving out the
    /// markers clipboard tools add.
    private static func content(of pasteboard: NSPasteboard) -> [String] {
        (pasteboard.pasteboardItems ?? []).map { item in
            item.types
                .filter { !$0.rawValue.hasPrefix("org.nspasteboard.") }
                .map { type in
                    let data = item.data(forType: type)
                    var hasher = Hasher()
                    hasher.combine(data)
                    return "\(type.rawValue)=\(data?.count ?? -1):\(hasher.finalize())"
                }
                .sorted()
                .joined(separator: ",")
        }
    }

    private func noteClipboardWritten() {
        let pasteboard = NSPasteboard.general
        clipboardChangeCount = pasteboard.changeCount
        clipboardContent = Self.content(of: pasteboard)
    }

    /// Call right after a capture has put itself on the clipboard.
    /// `joiningPile` is `ownsClipboard` from just before it did: when
    /// something else had been copied in between, the pile on the
    /// clipboard starts over from this capture; otherwise the capture
    /// joins it. `card` is the capture's card when it is already showing.
    func captureDidCopy(joiningPile: Bool, card: (any StackedCaptureCard)? = nil) {
        if !joiningPile {
            startClipboardPile(with: card)
        }
        noteClipboardWritten()
        // A capture with no card yet joins the pile when its card lands.
        guard let card else { return }
        addToClipboardPile(card)
    }

    /// Writes the pile again once a capture's file has become ready, if the
    /// clipboard is still Capso's.
    func refreshClipboard() {
        guard ownsClipboard else { return }
        writeClipboardPile()
    }

    /// A card that has landed joins the captures on the clipboard, unless
    /// something else has been copied since Capso last wrote there.
    private func joinClipboard(_ card: any StackedCaptureCard) {
        guard card.joinsClipboard else { return }
        guard ownsClipboard else {
            startClipboardPile(with: card)
            return
        }
        addToClipboardPile(card)
    }

    /// Adds `card` to the pile on the clipboard. A recording whose file is
    /// still being saved is written with the others once it is ready (see
    /// `refreshClipboard`), so its own copy stays there meanwhile.
    private func addToClipboardPile(_ card: any StackedCaptureCard) {
        let id = ObjectIdentifier(card)
        if !clipboardPile.contains(id) { clipboardPile.append(id) }
        guard card.captureFileURL != nil else { return }
        writeClipboardPile()
    }

    /// A deleted capture leaves the clipboard too: what is left there is
    /// written again, or the clipboard is emptied when nothing is.
    func cardDeleted(_ card: any StackedCaptureCard) {
        let id = ObjectIdentifier(card)
        guard clipboardPile.contains(id) else { return }
        clipboardPile.removeAll { $0 == id }
        guard ownsClipboard else { return }
        let left = clipboardPile.compactMap { id in cards.first { ObjectIdentifier($0) == id } }
        if left.count == 1, let only = left.first, only.copyAlone() {
            // Back to one capture: it goes back on as it first copied itself.
            noteClipboardWritten()
            return
        }
        let urls = clipboardFileURLs()
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        if !urls.isEmpty { pasteboard.writeObjects(urls.map { $0 as NSURL }) }
        noteClipboardWritten()
    }

    /// With two or more captures in the pile, puts all their files on the
    /// clipboard, as Finder does when several files are copied. A single
    /// capture stays as it copied itself.
    private func writeClipboardPile() {
        let urls = clipboardFileURLs()
        guard urls.count >= 2 else { return }
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.writeObjects(urls.map { $0 as NSURL })
        noteClipboardWritten()
    }

    private func clipboardFileURLs() -> [URL] {
        clipboardPile.compactMap { id in
            cards.first { ObjectIdentifier($0) == id }?.captureFileURL
        }
    }

    // MARK: - Dragging the whole pile

    /// The column the cards stand in, top to bottom of their screen and one
    /// and a half cards wide, measured from the screen edge the cards sit
    /// at (or centred on them mid-screen). A drag let go here comes back.
    static func returnArea(around card: any StackedCaptureCard) -> CGRect {
        let place = card.stackFrame.isEmpty ? card.frame : card.stackFrame
        let screen = card.stackScreen.frame
        let width = place.width * 1.5
        let x: CGFloat
        if place.midX > screen.midX + 1 {
            x = screen.maxX - width
        } else if place.midX < screen.midX - 1 {
            x = screen.minX
        } else {
            x = place.midX - width / 2
        }
        return CGRect(x: x, y: screen.minY, width: width, height: screen.height)
    }

    private var pileDrag: (cards: [any StackedCaptureCard], trail: DragTrail, dropGuard: DropGuard?, image: PileDragImage)?
    /// True while the cards of a pile drag that came to nothing fly back;
    /// a new pile drag waits until they have landed.
    private var pileReturning = false

    /// Starts dragging every card on the screen `displayID` at once, from
    /// `view` (the frame's grip) with the mouse-down `event`. Each card
    /// lifts off from where it stands and they squeeze into one small pile
    /// under the pointer.
    func beginPileDrag(on displayID: CGDirectDisplayID, from view: PileGripView, event: NSEvent) {
        guard pileDrag == nil, !pileReturning, let window = view.window else { return }
        let pile = cards.filter { $0.stackScreen.displayID == displayID }
        // AppKit carries the files; the pile the pointer shows is drawn by
        // `PileDragImage`, so AppKit's own pictures stay blank.
        let pointerInView = view.convert(event.locationInWindow, from: nil)
        let blank = NSImage(size: NSSize(width: 1, height: 1))
        var items: [NSDraggingItem] = []
        var lifted: [any StackedCaptureCard] = []
        var pictures: [PileDragImage.Card] = []
        for card in pile {
            guard let url = card.captureFileURL else { continue }
            let item = NSDraggingItem(pasteboardWriter: url as NSURL)
            item.setDraggingFrame(NSRect(origin: pointerInView, size: blank.size), contents: blank)
            items.append(item)
            lifted.append(card)
            if let image = Self.snapshot(of: card) {
                pictures.append(PileDragImage.Card(image: image, frame: card.frame))
            }
        }
        guard !items.isEmpty, let first = lifted.first else { return }
        let session = view.beginDraggingSession(with: items, event: event, source: view)
        session.animatesToStartingPositionsOnCancelOrFail = false
        session.draggingFormation = .pile
        let pointer = CGPoint(
            x: event.locationInWindow.x + window.frame.minX,
            y: event.locationInWindow.y + window.frame.minY
        )
        let image = PileDragImage(cards: pictures, pointer: pointer)
        pileDrag = (lifted, DragTrail(), DropGuard(over: Self.returnArea(around: first)), image)
        for card in lifted { card.beginPileDrag() }
    }

    func pileDragMoved(to screenPoint: CGPoint) {
        pileDrag?.trail.move(to: screenPoint)
        pileDrag?.image.move(to: screenPoint)
    }

    /// Dropped somewhere, the pile pops into the pointer and the cards
    /// close (or come back, when locked). Otherwise the cards fly back to
    /// their places and show again as they land.
    func endPileDrag(dropped: Bool) {
        guard let drag = pileDrag else { return }
        pileDrag = nil
        drag.trail.finish()
        drag.dropGuard?.remove()
        let finish = { for card in drag.cards { card.endPileDrag(dropped: dropped) } }
        if dropped {
            drag.image.pop(then: finish)
        } else {
            pileReturning = true
            drag.image.returnHome { [weak self] in
                self?.pileReturning = false
                finish()
            }
        }
    }

    private static func snapshot(of card: any StackedCaptureCard) -> NSImage? {
        guard let view = card.contentView,
              let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return nil }
        view.cacheDisplay(in: view.bounds, to: bitmap)
        let image = NSImage(size: view.bounds.size)
        image.addRepresentation(bitmap)
        return image
    }

    /// Where the photo sits inside a card's window, and how round it is.
    /// Screenshot and recording cards share the layout.
    static let photoCornerRadius: CGFloat = 12
    static func photoRect(of cardFrame: CGRect) -> CGRect {
        cardFrame.insetBy(dx: 10, dy: 12)
    }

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
        tray.setLocked(isLocked)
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

/// An invisible grip over the frame round a pile: pressing on the frame
/// (anywhere the cards do not cover) and dragging takes every card in the
/// pile along at once.
@MainActor
final class PileGripView: NSView, NSDraggingSource {
    private static let dragStartThreshold: CGFloat = 4
    let displayID: CGDirectDisplayID
    private var mouseDownEvent: NSEvent?

    init(frame: NSRect, displayID: CGDirectDisplayID) {
        self.displayID = displayID
        super.init(frame: frame)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .openHand)
    }

    override func mouseDown(with event: NSEvent) {
        mouseDownEvent = event
    }

    override func mouseDragged(with event: NSEvent) {
        guard let start = mouseDownEvent else { return }
        let dx = event.locationInWindow.x - start.locationInWindow.x
        let dy = event.locationInWindow.y - start.locationInWindow.y
        guard hypot(dx, dy) >= Self.dragStartThreshold else { return }
        mouseDownEvent = nil
        CaptureCardStack.shared.beginPileDrag(on: displayID, from: self, event: start)
    }

    override func mouseUp(with event: NSEvent) {
        mouseDownEvent = nil
    }

    func draggingSession(
        _ session: NSDraggingSession,
        sourceOperationMaskFor context: NSDraggingContext
    ) -> NSDragOperation {
        .copy
    }

    func ignoreModifierKeys(for session: NSDraggingSession) -> Bool { true }

    func draggingSession(_ session: NSDraggingSession, movedTo screenPoint: NSPoint) {
        CaptureCardStack.shared.pileDragMoved(to: screenPoint)
    }

    func draggingSession(
        _ session: NSDraggingSession,
        endedAt screenPoint: NSPoint,
        operation: NSDragOperation
    ) {
        CaptureCardStack.shared.endPileDrag(dropped: !operation.isEmpty)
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
