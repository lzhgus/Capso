import Foundation
import Testing
@testable import SharedKit

@Suite("MenuBarClickAction")
struct MenuBarClickActionTests {
    @Test("Both clicks show the menu by default")
    func defaultsShowMenu() {
        let suite = "test.menuBarClickAction.defaults"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)

        let settings = AppSettings(defaults: defaults)
        #expect(settings.menuBarLeftClickAction == .showMenu)
        #expect(settings.menuBarRightClickAction == .showMenu)
    }

    @Test("Left and right click actions persist independently")
    func actionsPersist() {
        let suite = "test.menuBarClickAction.persist"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)

        let first = AppSettings(defaults: defaults)
        first.menuBarLeftClickAction = .allInOne
        first.menuBarRightClickAction = .screenshotHistory

        let second = AppSettings(defaults: defaults)
        #expect(second.menuBarLeftClickAction == .allInOne)
        #expect(second.menuBarRightClickAction == .screenshotHistory)
    }

    @Test("Unknown stored values fall back to showing the menu")
    func unknownValueShowsMenu() {
        #expect(MenuBarClickAction(storedValue: "somethingNew") == .showMenu)
        #expect(MenuBarClickAction(storedValue: nil) == .showMenu)
        #expect(MenuBarClickAction(storedValue: "captureWindow") == .captureWindow)
    }
}
