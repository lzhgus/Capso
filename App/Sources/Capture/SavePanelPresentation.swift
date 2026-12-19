import AppKit

/// Presents an `NSSavePanel` only after the current AppKit event has finished.
///
/// Quick Access Save As (Option-click and the card's menu item) and the other
/// SwiftUI save buttons all run on the main thread inside
/// `AppKitEventBindingBridge.flushActions` →
/// `UpdateGroup.dispatchActions`. AppKit calls that from a gesture recognizer
/// during `-[NSApplication sendEvent:]`. `-[NSSavePanel runModal]` nests
/// `-[NSApplication runModalForWindow:]` on the same stack, so the gesture
/// recognizer and the SwiftUI update group stay unfinished for the life of
/// the panel.
///
/// The panel's browser is an out-of-process view, so it can still scroll, but
/// choosing a folder never commits. Expanding or collapsing it then wedges the
/// process: the main thread blocks in `mach_msg` inside
/// `-[NSApplication _doModalLoop:]` and macOS writes no `.hang` or `.spin`
/// report, because the thread is waiting rather than spinning. That is the
/// stack in the Activity Monitor sample attached to discussion 247.
@MainActor
struct SavePanelPresentation {
    var schedule: (@escaping @MainActor () -> Void) -> Void
    var chooseURL: (NSSavePanel) -> URL?

    static let live = SavePanelPresentation(
        schedule: { scheduleAfterCurrentEvent($0) },
        chooseURL: { run($0) }
    )

    /// True from the moment a panel is requested until its completion runs.
    ///
    /// Presenting on a later run-loop turn leaves a gap in which a second
    /// request (a repeated ⇧⌘S, a second Option-click on the card) could queue
    /// another panel and save the same image twice. Requests made while one is
    /// pending are dropped without calling their completion.
    private(set) static var isPresenting = false

    func present(
        _ panel: NSSavePanel,
        retrying destination: URL? = nil,
        completion: @escaping @MainActor (URL?) -> Void
    ) {
        guard !Self.isPresenting else { return }
        Self.isPresenting = true
        if let destination {
            panel.directoryURL = destination.deletingLastPathComponent()
            panel.nameFieldStringValue = destination.lastPathComponent
        }
        let chooseURL = chooseURL
        schedule {
            let url = chooseURL(panel)
            Self.isPresenting = false
            completion(url)
        }
    }

    static func present(_ panel: NSSavePanel, completion: @escaping @MainActor (URL?) -> Void) {
        live.present(panel, completion: completion)
    }

    /// Open-panel counterpart of `present`, for pickers that return several URLs.
    /// `NSOpenPanel` is out-of-process too, so it must not run inside the
    /// button action that asked for it either. Completes with `[]` on Cancel.
    static func presentOpenPanel(_ panel: NSOpenPanel, completion: @escaping @MainActor ([URL]) -> Void) {
        guard !isPresenting else { return }
        isPresenting = true
        scheduleAfterCurrentEvent {
            prepareForModalSession()
            let urls = panel.runModal() == .OK ? panel.urls : []
            isPresenting = false
            completion(urls)
        }
    }

    /// Schedules `work` for the next turn of the default run-loop mode.
    ///
    /// The main queue also drains during menu tracking
    /// (`NSEventTrackingRunLoopMode` is a common mode), so
    /// `DispatchQueue.main.async` can still start `runModal` from inside the
    /// card's Save As menu. Default mode does not run until that tracking
    /// loop, and the button's `sendEvent:`, have both returned.
    static func scheduleAfterCurrentEvent(_ work: @escaping @MainActor () -> Void) {
        // The run loop invokes this on the main thread; assumeIsolated hops
        // back to the main actor. nonisolated(unsafe) only crosses that boundary.
        nonisolated(unsafe) let work = work
        RunLoop.main.perform(inModes: [.default]) {
            MainActor.assumeIsolated {
                work()
            }
        }
    }

    /// Gives the save panel a real key window.
    ///
    /// The Quick Access card is a non-activating floating panel, so it can be
    /// key while Capso itself is not the active app. The save panel's
    /// "Where:" popup only commits a folder once this process is active and
    /// that panel has resigned key.
    static func prepareForModalSession() {
        if let key = NSApp.keyWindow, key.styleMask.contains(.nonactivatingPanel) {
            key.resignKey()
        }
        NSApp.activate(ignoringOtherApps: true)
    }

    static func run(_ panel: NSSavePanel) -> URL? {
        prepareForModalSession()
        guard panel.runModal() == .OK else { return nil }
        return panel.url
    }
}
