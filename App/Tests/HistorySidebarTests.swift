import AppKit
import HistoryKit
import PDFKit
import SharedKit
import SwiftUI
import XCTest
@testable import Capso

@MainActor
final class HistorySidebarTests: XCTestCase {
    private final class Clock {
        var calendar: Calendar
        var now: Date

        init() {
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = TimeZone(identifier: "America/Los_Angeles")!
            self.calendar = calendar
            now = calendar.date(from: DateComponents(year: 2026, month: 3, day: 8, hour: 23, minute: 59))!
        }
    }

    private struct Fixture {
        let store: HistoryStore
        let history: HistoryCoordinator
        let defaults: UserDefaults
        let clock: Clock

        @discardableResult
        func add(
            _ minutesAgo: Int = 0, agent: String? = nil, linked: Bool = false,
            marked: Bool = false, mode: HistoryCaptureMode = .area, name: String = "Canvas"
        ) throws -> HistoryEntry {
            let date = clock.calendar.date(byAdding: .minute, value: -minutesAgo, to: clock.now)!
            let row = HistoryEntry(
                createdAt: date, captureMode: mode, imageWidth: 1440, imageHeight: 900,
                sourceAppName: name, thumbnailFileName: "thumbnail.png", fullImageFileName: "capture.png",
                fileSize: 125000, cloudURL: linked ? "https://example.invalid/capture" : nil,
                agentName: agent, agentHistoryStart: date
            )
            let folder = store.entriesDirectory.appendingPathComponent(row.id.uuidString)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let context = try XCTUnwrap(CGContext(
                data: nil, width: 64, height: 40, bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ))
            context.setFillColor(CGColor(red: 0.2, green: 0.5, blue: 0.9, alpha: 1))
            context.fill(CGRect(x: 0, y: 0, width: 64, height: 40))
            let image = try XCTUnwrap(context.makeImage())
            let data = try XCTUnwrap(ImageUtilities.pngData(from: image))
            try data.write(to: folder.appendingPathComponent(row.fullImageFileName))
            try data.write(to: folder.appendingPathComponent(row.thumbnailFileName))
            if marked {
                let rect = CGRect(x: 2, y: 3, width: 10, height: 8)
                try store.insert(row, exporting: AnnotationSnapshot(
                    annotatedImage: image, annotations: [.init(kind: .redaction, bounds: rect)],
                    crop: nil, canvasOffset: .zero, hiddenRegions: [rect], masks: [rect]
                ))
            } else {
                try store.insert(row)
            }
            return row
        }
    }

    private func fixture() throws -> Fixture {
        let suite = UUID().uuidString
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock {
            UserDefaults.standard.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
        let clock = Clock()
        let store = try HistoryStore(directory: directory)
        let history = HistoryCoordinator(
            settings: AppSettings(defaults: defaults), store: store, now: { clock.now },
            calendar: { clock.calendar }, sidebarDefaults: defaults
        )
        return Fixture(store: store, history: history, defaults: defaults, clock: clock)
    }

    func testClearHistoryDefaultsToCancelAndCountsTheEntireLibrary() throws {
        let f = try fixture()
        let h = f.history
        try f.add(agent: "Atlas")
        try f.add(1, mode: .window)
        try f.add(2, mode: .fullscreen)
        try f.add(3, mode: .recording)
        try f.add(4, mode: .gif)
        try f.add(5, mode: .pdfPage)
        try f.store.createCollection(HistoryCollection(title: "Review"))
        h.loadEntries()
        XCTAssertEqual(h.clearSummary, .init(screenshots: 3, recordings: 2, collections: 1, filtered: false))
        let unfiltered = HistoryView.clearHistoryAlert(h.clearSummary)
        let warning = String(localized: "This includes items not currently shown.")
        XCTAssertFalse(unfiltered.informativeText.contains(warning))
        h.filterState.source = .agent("Atlas")
        XCTAssertEqual(h.entries.count, 1)
        XCTAssertEqual(h.clearSummary, .init(screenshots: 3, recordings: 2, collections: 1, filtered: true))
        let alert = HistoryView.clearHistoryAlert(h.clearSummary)
        XCTAssertTrue(alert.informativeText.contains(warning))
        XCTAssertTrue(alert.informativeText.hasPrefix(unfiltered.informativeText))
        XCTAssertTrue(alert.window.defaultButtonCell === alert.buttons.first?.cell)
        XCTAssertEqual(alert.buttons.first?.title, String(localized: "Cancel"))
        XCTAssertEqual(alert.buttons.first?.keyEquivalent, "\r")
        XCTAssertEqual(alert.buttons.last?.keyEquivalent, "")
        XCTAssertEqual(alert.buttons.last?.hasDestructiveAction, true)
        XCTAssertFalse(alert.window.isVisible)
        h.filterState = HistoryFilterState()
        h.setFilter(.collections)
        XCTAssertTrue(h.clearSummary.filtered)
        XCTAssertEqual(try f.store.fetchAll().count, 5)
    }

    func testSelectedSourceRemainsVisibleWithZeroCaptures() throws {
        let f = try fixture()
        let agent = try f.add(agent: "Atlas")
        let h = f.history
        h.loadEntries()
        h.filterState.source = .agent("Atlas")
        h.deleteEntry(agent)
        let row = try XCTUnwrap(h.sidebarSources.last)
        XCTAssertEqual(row, .source(.agent("Atlas")))
        XCTAssertTrue(row.selected(in: h.filterState))
        XCTAssertEqual(row.count(in: h.filtered), 0)
        h.filterState.source = .me
        XCTAssertTrue(h.sidebarSources.contains(.source(.me)))
        h.filterState.source = .all
        XCTAssertTrue(h.sidebarSources.isEmpty)
    }

    func testSourceAndAnnotationVisibilityDependOnEntireTimeline() throws {
        let f = try fixture()
        let h = f.history
        try f.add()
        h.loadEntries()
        XCTAssertTrue(h.sidebarSources.isEmpty)
        XCTAssertEqual(h.sidebarStatuses, [.status(.linked)])
        h.settings.aiAgentsEnabled = true
        h.refreshAgentAccess()
        XCTAssertEqual(h.sidebarStatuses.count, 3)
        h.settings.aiAgentsEnabled = false
        h.refreshAgentAccess()
        try f.add(1, agent: "Atlas", marked: true)
        h.loadEntries()
        h.setFilter(.recordings)
        XCTAssertEqual(h.sidebarSources, [.source(.all), .source(.me), .source(.agent("Atlas"))])
        XCTAssertEqual(h.sidebarStatuses.count, 3)
        XCTAssertEqual(h.sidebarSources.last?.count(in: h.filtered), 0)
        h.filterState.status = .redacted
        XCTAssertTrue(h.showsAnnotationNote)
        XCTAssertTrue(h.showsNoMatches)
        h.setFilter(.screenshots)
        XCTAssertEqual(h.entries.count, 1)
        XCTAssertEqual(h.entryCount(for: .recordings), 0)
        XCTAssertEqual(h.entryCount(for: .all), 1)
        h.filterState.status = .annotated
        XCTAssertTrue(h.showsAnnotationNote)
        h.filterState.status = .linked
        XCTAssertFalse(h.showsAnnotationNote)
    }

    func testChipsRemoveOnlyTheirOwnConditionAndClearRestoresTimeline() throws {
        let f = try fixture()
        let h = f.history
        h.loadEntries()
        XCTAssertFalse(h.showsNoMatches)
        try f.add(1, agent: "Atlas", linked: true)
        try f.add(2, marked: true)
        h.loadEntries()
        let rows: [HistorySidebarFilter] = [.source(.agent("Atlas")), .time(.today), .status(.redacted), .status(.linked)]
        for row in rows { row.select(in: &h.filterState) }
        XCTAssertTrue(h.showsNoMatches)
        XCTAssertTrue(h.entries.isEmpty)
        XCTAssertFalse(h.showsFilterChips(at: 760))
        h.sidebar.toggle(at: 760)
        XCTAssertTrue(h.showsFilterChips(at: 760))
        XCTAssertEqual(HistorySidebarFilter.active(in: h.filterState), rows)
        for row in rows {
            var state = h.filterState
            row.remove(from: &state)
            XCTAssertEqual(HistorySidebarFilter.active(in: state), rows.filter { $0 != row })
        }
        HistorySidebarFilter.status(.redacted).remove(from: &h.filterState)
        XCTAssertEqual(h.entries.count, 1)
        h.filterState = HistoryFilterState()
        XCTAssertFalse(h.showsNoMatches)
        XCTAssertFalse(h.showsFilterChips(at: 760))
        XCTAssertEqual(h.entries, h.allEntries)
    }

    func testNarrowModeAndReopeningKeepOnlySidebarPreferenceAndCategory() throws {
        let f = try fixture()
        let h = f.history
        let sidebar = h.sidebar
        XCTAssertTrue(sidebar.inline(at: 640))
        XCTAssertFalse(sidebar.inline(at: 639))
        sidebar.toggle(at: 480)
        XCTAssertTrue(sidebar.overlay)
        XCTAssertFalse(sidebar.collapsed)
        XCTAssertTrue(HistorySidebarVisibility(defaults: f.defaults).inline(at: 760))
        sidebar.toggle(at: 480)
        XCTAssertFalse(sidebar.overlay)
        sidebar.toggle(at: 760)
        h.setFilter(.screenshots)
        h.filterState.time = .lastSevenDays
        XCTAssertTrue(h.showsFilterChips(at: 480))
        h.prepareToShowHistory()
        XCTAssertFalse(h.filterState.isActive)
        XCTAssertEqual(h.currentFilter, .screenshots)
        XCTAssertTrue(HistorySidebarVisibility(defaults: f.defaults).collapsed)
    }

    func testPDFCollectionsAreIndependentAndRestoreFilters() throws {
        let f = try fixture()
        let h = f.history
        let collection = HistoryCollection(title: "Review")
        try f.store.createCollection(collection)
        try f.add(1, agent: "Atlas")
        h.loadEntries()
        XCTAssertTrue(h.showsCollectionsSection)
        h.filterState.time = .yesterday
        XCTAssertFalse(h.showsCollectionsSection)
        XCTAssertTrue(h.showsNoMatches)
        h.setFilter(.collections)
        XCTAssertFalse(h.sidebarEnabled)
        XCTAssertEqual(h.entryCount(for: .collections), 1)
        XCTAssertFalse(h.showsFilterChips(at: 480))
        XCTAssertFalse(h.showsNoMatches)
        XCTAssertTrue(h.showsCollectionsSection)
        h.openCollection(collection.id)
        XCTAssertEqual(h.activeCollection?.id, collection.id)
        h.closeCollection()
        XCTAssertEqual(h.returnToCollectionID, collection.id)
        h.setFilter(.all)
        XCTAssertTrue(h.sidebarEnabled)
        XCTAssertEqual(h.filterState.time, .yesterday)
        XCTAssertTrue(h.entries.isEmpty)
    }

    func testDebouncedSearchEscapeAndReopening() async throws {
        let f = try fixture()
        let h = f.history
        try f.add(name: "Canvas")
        try f.add(name: "Atlas")
        h.loadEntries()
        h.updateSearch("Atlas")
        h.updateSearch("Can")
        XCTAssertEqual(h.entries.count, 2)
        try await Task.sleep(for: .milliseconds(250))
        XCTAssertEqual(h.entries.map(\.sourceAppName), ["Canvas"])
        XCTAssertFalse(h.escapeSearch())
        XCTAssertTrue(h.searchText.isEmpty)
        XCTAssertEqual(h.entries.count, 2)
        XCTAssertTrue(h.escapeSearch())
        h.updateSearch("Atlas")
        h.prepareToShowHistory()
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertTrue(h.searchText.isEmpty)
        XCTAssertFalse(h.filterState.isActive)
    }

    func testSearchAndAppChipsAndPDFIsolation() throws {
        let f = try fixture()
        let h = f.history
        try f.add(name: "Canvas")
        try f.add(10, mode: .recording, name: "Canvas")
        try f.store.createCollection(HistoryCollection(title: "Deck"))
        h.loadEntries()
        h.filterState.app = "Canvas"
        h.filterState.search = "can"
        XCTAssertEqual(h.entries.count, 1)
        XCTAssertEqual(h.entryCount(for: .recordings), 0)
        XCTAssertFalse(h.showsCollectionsSection)
        h.setFilter(.collections)
        XCTAssertFalse(h.sidebarEnabled)
        XCTAssertTrue(h.showsCollectionsSection)
        h.setFilter(.all)
        let chips = HistorySidebarFilter.active(in: h.filterState)
        XCTAssertEqual(chips, [.app("Canvas"), .search("can")])
        for chip in chips { chip.remove(from: &h.filterState) }
        XCTAssertTrue(h.searchText.isEmpty)
        XCTAssertTrue(h.showsCollectionsSection)
    }

    func testCustomDatesAndShortcutsShareOneSidebarRow() throws {
        let f = try fixture()
        let h = f.history
        try f.add()
        try f.add(14 * 24 * 60)
        h.loadEntries()
        let row = HistorySidebarFilter.dates
        XCTAssertFalse(row.selected(in: h.filterState))
        let today = HistoryFilterState.Day(f.clock.now, calendar: f.clock.calendar)
        for time in [HistoryFilterState.Time.custom(today, today), .lastWeek, .thisMonth, .lastMonth] {
            h.filterState.time = time
            XCTAssertTrue(row.selected(in: h.filterState))
            XCTAssertEqual(row.count(in: h.filtered), h.entries.count)
            let chip = try XCTUnwrap(HistorySidebarFilter.active(in: h.filterState).first)
            XCTAssertEqual(chip.title(in: h), row.title(in: h))
            chip.remove(from: &h.filterState)
            XCTAssertFalse(h.filterState.isActive)
        }
    }

    func testDayTimezoneAndLocaleNotificationsRefreshResultsAndHeadings() throws {
        let f = try fixture()
        let h = f.history
        try f.add(1)
        h.loadEntries()
        let view = HistoryView(coordinator: h)
        h.filterState.time = .today
        XCTAssertEqual(view.groupedEntries.first?.0, String(localized: "Today"))
        f.clock.now = f.clock.calendar.date(byAdding: .minute, value: 2, to: f.clock.now)!
        NotificationCenter.default.post(name: .NSCalendarDayChanged, object: nil)
        XCTAssertTrue(h.entries.isEmpty)
        XCTAssertEqual(h.filtered.times[.yesterday], 1)
        h.filterState.time = .yesterday
        XCTAssertEqual(view.groupedEntries.first?.0, String(localized: "Yesterday"))
        f.clock.calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "Asia/Tokyo"))
        NotificationCenter.default.post(name: .NSSystemTimeZoneDidChange, object: nil)
        XCTAssertTrue(h.entries.isEmpty)
        XCTAssertEqual(h.filtered.times[.today], 1)
        f.clock.calendar.locale = Locale(identifier: "fr_FR")
        NotificationCenter.default.post(name: NSLocale.currentLocaleDidChangeNotification, object: nil)
        XCTAssertEqual(h.calendar.locale?.identifier, "fr_FR")
    }

    func testOnlyVisibleSelectionFeedsGridActions() throws {
        let f = try fixture()
        let h = f.history
        let first = try f.add(1, linked: true)
        let hidden = try f.add(2)
        let last = try f.add(3, linked: true)
        h.loadEntries()
        h.filterState.status = .linked
        let selected = h.visibleSelection([first.id, hidden.id, last.id])
        XCTAssertEqual(selected.map(\.id), [first.id, last.id])
        let previews = selected.compactMap { h.fullImageURL(for: $0) }
        XCTAssertEqual(previews, [h.fullImageURL(for: first), h.fullImageURL(for: last)].compactMap { $0 })
        let pdf = f.store.storageDirectory.appendingPathComponent("review.pdf")
        XCTAssertTrue(HistoryCoordinator.writePDF(pages: previews, to: pdf))
        XCTAssertEqual(PDFDocument(url: pdf)?.pageCount, 2)
        let deck = HistoryCollection(title: "Selected")
        try f.store.createCollection(deck)
        h.addEntries(selected, toCollection: deck.id)
        XCTAssertEqual(try f.store.fetchCollectionEntries(collectionID: deck.id).map(\.id), [first.id, last.id])
        let dragURL = try XCTUnwrap(h.dragFileURL(for: first))
        XCTAssertTrue(FileManager.default.isReadableFile(atPath: dragURL.path))
        for entry in selected { h.deleteEntry(entry) }
        XCTAssertEqual(try f.store.fetchAll().map(\.id), [hidden.id])
        XCTAssertTrue(h.entries.isEmpty)
        XCTAssertTrue(h.showsNoMatches)
    }

    func testCalendarReturnSelectsTheFocusedDayInPopover() async throws {
        let f = try fixture()
        let h = f.history
        h.loadEntries()
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 400),
                              styleMask: .titled, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let policy = NSApp.activationPolicy()
        defer {
            window.close()
            NSApp.setActivationPolicy(policy)
        }
        NSApp.setActivationPolicy(.accessory)
        let host = NSHostingView(rootView: HistorySidebarView(coordinator: h)
            .frame(height: 400).environment(\.layoutDirection, .leftToRight))
        window.contentView = host
        window.center()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        try await Task.sleep(for: .milliseconds(250))

        // With no sources the dates row is the fifth time option, spaced 28 pt apart.
        let point = NSPoint(x: host.bounds.midX, y: host.bounds.height - (44 + 4 * 28))
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            NSApp.sendEvent(try XCTUnwrap(NSEvent.mouseEvent(
                with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1
            )))
        }
        try await Task.sleep(for: .milliseconds(400))
        let popover = try XCTUnwrap(window.childWindows?.first(where: \.isVisible))

        // Send through the parent key window so the sidebar participates in key routing.
        func press(_ text: String, _ code: UInt16) async throws {
            for type in [NSEvent.EventType.keyDown, .keyUp] {
                NSApp.sendEvent(try XCTUnwrap(NSEvent.keyEvent(
                    with: type, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                    windowNumber: window.windowNumber, context: nil, characters: text,
                    charactersIgnoringModifiers: text, isARepeat: false, keyCode: code
                )))
            }
            try await Task.sleep(for: .milliseconds(100))
        }

        let calendar = h.calendar
        let yesterday = try XCTUnwrap(calendar.date(byAdding: .day, value: -1, to: h.referenceDate))
        let day = calendar.startOfDay(for: yesterday)
        try await press("\u{f702}", 123)
        try await press("\r", 36)
        XCTAssertEqual(h.filterState.time, .custom(.init(day, calendar: calendar), .init(day, calendar: calendar)))
        XCTAssertTrue(popover.isVisible)
        try await press("\u{f702}", 123)
        try await press("\r", 36)
        let start = try XCTUnwrap(calendar.date(byAdding: .day, value: -1, to: day))
        XCTAssertEqual(h.filterState.time, .custom(.init(start, calendar: calendar), .init(day, calendar: calendar)))
    }

    private func withGridWindow(
        keyboardOnly: Bool = false,
        _ body: (HistoryCoordinator, NSWindow) async throws -> Void
    ) async throws {
        let f = try fixture()
        try f.add()
        try f.add(1, linked: true, mode: .recording)
        let h = f.history
        let policy = NSApp.activationPolicy()
        NSApp.setActivationPolicy(.accessory)
        defer { NSApp.setActivationPolicy(policy) }
        let history = HistoryWindow(coordinator: h)
        history.show()
        defer { h.browserWindow?.close() }
        // Hovering a screenshot adds its drag handle to the Tab loop.
        if keyboardOnly {
            let window = try XCTUnwrap(h.browserWindow)
            let frame = window.frame
            let pointer = NSEvent.mouseLocation
            if frame.contains(pointer) {
                let x = pointer.x < frame.midX ? pointer.x + 8 : pointer.x - frame.width - 8
                window.setFrameOrigin(NSPoint(x: x, y: frame.minY))
            }
        }
        try await Task.sleep(for: .milliseconds(250))
        let window = try XCTUnwrap(h.browserWindow)
        XCTAssertFalse(h.showsGridFocusRing)
        try await body(h, window)
    }

    private func gridKey(_ window: NSWindow, _ text: String, _ code: UInt16,
                         _ flags: NSEvent.ModifierFlags = []) async throws {
        // Queue both events before yielding, as with a very short key press.
        for type in [NSEvent.EventType.keyDown, .keyUp] {
            NSApp.postEvent(try XCTUnwrap(NSEvent.keyEvent(
                with: type, location: .zero, modifierFlags: flags, timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber, context: nil, characters: text, charactersIgnoringModifiers: text,
                isARepeat: false, keyCode: code
            )), atStart: false)
        }
        try await Task.sleep(for: .milliseconds(80))
    }

    private func tabIntoGrid(_ h: HistoryCoordinator, _ window: NSWindow) async throws {
        // The number of toolbar stops depends on the user's keyboard navigation setting.
        for _ in 0..<24 {
            try await gridKey(window, "\t", 48)
            if h.showsGridFocusRing { return }
        }
        XCTFail("Tab did not reveal the grid focus ring")
    }

    private func click(_ window: NSWindow, at point: NSPoint) async throws {
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            NSApp.postEvent(try XCTUnwrap(NSEvent.mouseEvent(
                with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1
            )), atStart: false)
        }
        try await Task.sleep(for: .milliseconds(120))
    }

    func testDelayedGridFocusLossPreservesTheNextTab() throws {
        let h = try fixture().history
        h.pendingGridTab = true
        h.gridFocusChanged(isFocused: true, hasSelection: false)
        XCTAssertTrue(h.showsGridFocusRing)
        XCTAssertFalse(h.pendingGridTab)

        // The return Tab has already arrived when SwiftUI reports the previous departure.
        h.pendingGridTab = true
        h.gridFocusChanged(isFocused: false, hasSelection: false)
        XCTAssertFalse(h.showsGridFocusRing)
        XCTAssertTrue(h.pendingGridTab)
        h.gridFocusChanged(isFocused: true, hasSelection: false)
        XCTAssertTrue(h.showsGridFocusRing)
        XCTAssertFalse(h.pendingGridTab)
    }

    func testGridRingSurvivesImmediateTabReleaseInBothDirections() async throws {
        try await withGridWindow(keyboardOnly: true) { h, window in
            try await tabIntoGrid(h, window)
            for reverse in [true, false] {
                try await gridKey(window, reverse ? "\u{19}" : "\t", 48, reverse ? .shift : [])
                XCTAssertFalse(h.showsGridFocusRing, "Leaving grid, reverse = \(reverse)")
                try await gridKey(window, reverse ? "\t" : "\u{19}", 48, reverse ? [] : .shift)
                XCTAssertTrue(h.showsGridFocusRing)
            }
        }
    }

    func testTabReturnsToGridThroughBothSearchLayouts() async throws {
        try await withGridWindow { h, window in
            XCTAssertTrue(window.autorecalculatesKeyViewLoop)
            for width in [730, 940] {
                window.setContentSize(NSSize(width: width, height: 710))
                try await Task.sleep(for: .milliseconds(150))
                let blank = NSPoint(x: 500, y: 80)
                try await click(window, at: blank)
                XCTAssertFalse(h.showsGridFocusRing)
                // Follow actual Tab traversal. The raw nextKeyView chain can close while Tab still loops.
                let grid = try XCTUnwrap(window.firstResponder as? NSView)
                XCTAssertFalse(grid is NSHostingView<HistoryView>)
                try await tabIntoGrid(h, window)
                XCTAssertIdentical(window.firstResponder, grid, "Tab should return to the grid at width \(width)")
            }
        }
    }

    func testGridRingStaysHiddenAfterReactivationAndDeletion() async throws {
        try await withGridWindow { h, window in
            try await tabIntoGrid(h, window)
            window.orderOut(nil)
            try await Task.sleep(for: .milliseconds(100))
            window.makeKeyAndOrderFront(nil)
            try await Task.sleep(for: .milliseconds(100))
            XCTAssertFalse(h.showsGridFocusRing)
            try await tabIntoGrid(h, window)
            try await gridKey(window, "\u{f701}", 125)
            h.deleteEntry(try XCTUnwrap(h.entries.first))
            try await Task.sleep(for: .milliseconds(100))
            XCTAssertEqual(h.entries.count, 1)
            XCTAssertFalse(h.showsGridFocusRing)
            h.filterState.status = .linked
            try await Task.sleep(for: .milliseconds(100))
            h.clearFilters()
            try await Task.sleep(for: .milliseconds(100))
            XCTAssertFalse(h.showsGridFocusRing)
        }
    }

    func testGridRingRequiresTabEntry() async throws {
        try await withGridWindow(keyboardOnly: true) { h, window in
            try await tabIntoGrid(h, window)
            try await gridKey(window, "\t", 48)
            XCTAssertFalse(h.showsGridFocusRing)
            try await gridKey(window, "\u{19}", 48, .shift)
            XCTAssertTrue(h.showsGridFocusRing)
            try await gridKey(window, "\u{19}", 48, .shift)
            XCTAssertFalse(h.showsGridFocusRing)
        }
    }

    func testBlankGridClickNeverStartsOrKeepsRing() async throws {
        try await withGridWindow { h, window in
            let blank = NSPoint(x: 500, y: 80)
            try await click(window, at: blank)
            XCTAssertFalse(h.showsGridFocusRing)
            try await tabIntoGrid(h, window)
            try await click(window, at: blank)
            XCTAssertFalse(h.showsGridFocusRing)
        }
    }

    func testSelectionAndFilteringCannotRestoreGridRing() async throws {
        try await withGridWindow { h, window in
            try await tabIntoGrid(h, window)
            try await gridKey(window, "\u{f701}", 125)
            XCTAssertFalse(h.showsGridFocusRing)
            h.setFilter(.recordings)
            try await Task.sleep(for: .milliseconds(100))
            XCTAssertEqual(h.entries.map(\.captureMode), [.recording])
            XCTAssertFalse(h.showsGridFocusRing)
            h.setFilter(.all)
            try await Task.sleep(for: .milliseconds(100))
            try await tabIntoGrid(h, window)
            h.filterState.status = .linked
            try await Task.sleep(for: .milliseconds(100))
            XCTAssertEqual(h.entries.count, 1)
            XCTAssertFalse(h.showsGridFocusRing)
        }
    }

    func testSwitchingToRecordingsAfterMouseSelectionLeavesGridRingHidden() async throws {
        try await withGridWindow { h, window in
            // Select the first screenshot, then exclude it from the grid.
            try await click(window, at: NSPoint(x: 320, y: 440))
            XCTAssertFalse(h.showsGridFocusRing)
            h.setFilter(.recordings)
            try await Task.sleep(for: .milliseconds(100))
            XCTAssertEqual(h.entries.map(\.captureMode), [.recording])
            XCTAssertFalse(h.showsGridFocusRing)
        }
    }

    private func checkSearchInput(width: CGFloat, clickIcon: Bool = false, tabFromWidth: CGFloat? = nil) async throws {
        try await withGridWindow { h, window in
            window.setContentSize(NSSize(width: tabFromWidth ?? width, height: 710))
            try await Task.sleep(for: .milliseconds(150))
            try await click(window, at: NSPoint(x: 500, y: 80))
            if tabFromWidth != nil {
                try await tabIntoGrid(h, window)
                window.setContentSize(NSSize(width: width, height: 710))
                try await Task.sleep(for: .milliseconds(150))
                XCTAssertTrue(h.showsGridFocusRing)
            }
            let grid = try XCTUnwrap(window.firstResponder)
            if clickIcon {
                @MainActor func findButton(_ view: NSView) -> NSButton? {
                    if let button = view as? NSButton, button.keyEquivalent == "f",
                       button.keyEquivalentModifierMask.contains(.command) { return button }
                    for child in view.subviews {
                        if let result = findButton(child) { return result }
                    }
                    return nil
                }
                let button = try XCTUnwrap(findButton(try XCTUnwrap(window.contentView)))
                let frame = button.convert(button.bounds, to: nil)
                try await click(window, at: NSPoint(x: frame.midX, y: frame.midY))
            } else {
                try await gridKey(window, "f", 3, .command)
            }
            try await Task.sleep(for: .milliseconds(350))
            let popup = window.childWindows?.first(where: \.isVisible)
            XCTAssertEqual(popup != nil, width == 730)
            XCTAssertTrue(window.firstResponder is NSTextView)
            try await gridKey(window, "c", 8)
            XCTAssertEqual(h.searchText, "c")
            try await gridKey(window, "\u{1b}", 53)
            XCTAssertTrue(h.searchText.isEmpty)
            if let popup { XCTAssertTrue(popup.isVisible) }
            try await gridKey(window, "\u{1b}", 53)
            try await Task.sleep(for: .milliseconds(250))
            XCTAssertFalse(popup?.isVisible == true)
            XCTAssertIdentical(window.firstResponder, grid)
            XCTAssertFalse(h.showsGridFocusRing)
        }
    }

    func testFindAfterResizingWithTabFocusedGrid() async throws {
        // With Keyboard Navigation enabled, the grid can keep focus across a toolbar layout change.
        try await checkSearchInput(width: 940, tabFromWidth: 730)
        try await checkSearchInput(width: 730, tabFromWidth: 940)
    }

    func testNarrowFindAcceptsTypingImmediately() async throws {
        try await checkSearchInput(width: 730)
    }

    func testNarrowSearchButtonAcceptsTypingImmediately() async throws {
        try await checkSearchInput(width: 730, clickIcon: true)
    }

    func testWideFindAcceptsTypingImmediately() async throws {
        try await checkSearchInput(width: 940)
    }

    private func checkClearHistoryCancellation(_ key: String, code: UInt16) async throws {
        try await withGridWindow { h, window in
            let alert = HistoryView.clearHistoryAlert(h.clearSummary)
            var response: NSApplication.ModalResponse?
            alert.beginSheetModal(for: window) { response = $0 }
            defer {
                if window.attachedSheet === alert.window { window.endSheet(alert.window) }
            }
            try await Task.sleep(for: .milliseconds(350))
            XCTAssertIdentical(window.attachedSheet, alert.window)
            try await gridKey(alert.window, key, code)
            for _ in 0..<30 where response == nil {
                try await Task.sleep(for: .milliseconds(25))
            }
            XCTAssertEqual(response, .alertFirstButtonReturn)
            XCTAssertNil(window.attachedSheet)
        }
    }

    func testClearHistoryEscapeCancels() async throws {
        try await checkClearHistoryCancellation("\u{1b}", code: 53)
    }

    func testClearHistoryReturnCancels() async throws {
        try await checkClearHistoryCancellation("\r", code: 36)
    }

    func testDismissingNarrowSearchDoesNotShowGridRing() async throws {
        try await withGridWindow { h, window in
            window.setContentSize(NSSize(width: 490, height: 610))
            try await Task.sleep(for: .milliseconds(150))
            try await gridKey(window, "f", 3, .command)
            try await Task.sleep(for: .milliseconds(300))
            let popover = try XCTUnwrap(window.childWindows?.first(where: \.isVisible))
            try await click(window, at: NSPoint(x: 65, y: 590))
            try await Task.sleep(for: .milliseconds(300))
            XCTAssertFalse(popover.isVisible)
            XCTAssertFalse(h.showsGridFocusRing)
        }
    }

    func testFocusedCancelUploadHandlesSpaceAndReturnBeforeQuickLook() async throws {
        final class TestWindow: NSWindow {
            override var isKeyWindow: Bool { true }
        }
        struct Card: View {
            let activity: UploadActivity
            let preview: () -> Void
            let focusButton: Bool
            let focusChanged: (Bool, Bool) -> Void
            @FocusState private var grid: Bool
            @FocusState private var focused: Bool

            var body: some View {
                VStack {
                    UploadProgressButton(activity: activity, size: CGSize(width: 30, height: 30))
                        // The host must accept focus even with keyboard navigation turned off.
                        .focusable(focusButton)
                        .cardActionKeys(activity.cancel)
                        .focused($focused)
                }
                .focusable()
                .focused($grid)
                .historyQuickLook(preview)
                .onChange(of: [grid, focused]) { focusChanged(grid, focused) }
                .onAppear {
                    if focusButton { focused = true } else { grid = true }
                }
            }
        }
        _ = NSApplication.shared
        for (text, code, button) in [(" ", UInt16(49), true), ("\r", UInt16(36), true), (" ", UInt16(49), false)] {
            let activity = UploadRegistry.Handle().start { _ in
                try await Task.sleep(for: .seconds(10))
                throw CancellationError()
            }
            defer { activity.cancel() }
            let window = TestWindow(contentRect: NSRect(x: 0, y: 0, width: 160, height: 100),
                                    styleMask: .titled, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            defer { window.close() }
            var previews = 0
            var focus = (grid: false, button: false)
            let host = NSHostingView(rootView: Card(
                activity: activity, preview: { previews += 1 }, focusButton: button,
                focusChanged: { focus = ($0, $1) }
            ))
            window.contentView = host
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(100))
            // The grid can also report focus when its descendant has it.
            XCTAssertEqual(focus.button, button)
            if !button { XCTAssertTrue(focus.grid) }
            for type in [NSEvent.EventType.keyDown, .keyUp] {
                window.sendEvent(try XCTUnwrap(NSEvent.keyEvent(
                    with: type, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                    windowNumber: window.windowNumber, context: nil, characters: text, charactersIgnoringModifiers: text,
                    isARepeat: false, keyCode: code
                )))
            }
            if button {
                XCTAssertTrue(try XCTUnwrap(activity.task).isCancelled, "key \(code)")
                XCTAssertEqual(previews, 0)
            } else {
                XCTAssertFalse(try XCTUnwrap(activity.task).isCancelled)
                XCTAssertEqual(previews, 1)
            }
        }
    }

    func testFindThenEscapeTwiceReturnsKeyboardControlToGrid() async throws {
        final class TestWindow: NSWindow {
            override var isKeyWindow: Bool { true }
        }
        _ = NSApplication.shared
        let f = try fixture()
        let h = f.history
        try f.add(1)
        try f.add(2)
        let target = try f.add(1441)
        try f.add(1442)
        h.loadEntries()
        h.filterState.search = "canvas"
        let window = TestWindow(contentRect: NSRect(x: 0, y: 0, width: 940, height: 600),
                                styleMask: .titled, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        var preview: [URL] = []
        let host = NSHostingView(rootView: HistoryView(coordinator: h) { preview = $0 })
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(100))
        func key(_ text: String, _ code: UInt16, _ flags: NSEvent.ModifierFlags = []) throws -> NSEvent {
            try XCTUnwrap(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: window.windowNumber,
                context: nil, characters: text, charactersIgnoringModifiers: text, isARepeat: false, keyCode: code
            ))
        }
        XCTAssertTrue(window.performKeyEquivalent(with: try key("f", 3, .command)))
        try await Task.sleep(for: .milliseconds(100))
        let editor = try XCTUnwrap(window.firstResponder as? NSTextView)
        XCTAssertEqual(editor.string, "canvas")
        editor.doCommand(by: #selector(NSResponder.cancelOperation(_:)))
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertTrue(h.searchText.isEmpty)
        XCTAssertTrue(window.firstResponder is NSTextView)
        editor.doCommand(by: #selector(NSResponder.cancelOperation(_:)))
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertFalse(window.firstResponder is NSTextView)
        XCTAssertFalse(h.showsGridFocusRing)
        // Focusing the grid alone must not select or preview the first capture.
        window.sendEvent(try key(" ", 49))
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertTrue(preview.isEmpty)
        // The first Down selects item one. The next moves one enlarged row to item three.
        for event in try [key("\u{f701}", 125), key("\u{f701}", 125), key(" ", 49)] {
            window.sendEvent(event)
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertEqual(preview, [try XCTUnwrap(h.fullImageURL(for: target))])
    }
}
