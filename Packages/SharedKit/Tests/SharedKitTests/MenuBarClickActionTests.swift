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

    @Test("Stored values of the offered actions stay stable")
    func storedValuesAreStable() {
        #expect(MenuBarClickAction.allCases.map(\.rawValue) == [
            "showMenu", "allInOne", "captureArea", "captureFullscreen", "captureWindow",
            "scrollingCapture", "selfTimer", "screenshotHistory", "preferences",
        ])
    }

    @Test("Removed actions fall back to showing the menu")
    func removedActionsShowMenu() {
        #expect(MenuBarClickAction(storedValue: "translateTypedText") == .showMenu)
        #expect(MenuBarClickAction(storedValue: "toggleDesktopIcons") == .showMenu)
    }

    @Test("The menu stays attached while both clicks show it")
    func customHandlingOnlyWhenNeeded() {
        #expect(!MenuBarClickAction.needsCustomClickHandling(left: .showMenu, right: .showMenu))
        #expect(MenuBarClickAction.needsCustomClickHandling(left: .allInOne, right: .showMenu))
        #expect(MenuBarClickAction.needsCustomClickHandling(left: .showMenu, right: .screenshotHistory))
    }

    @Test("Clicks resolve to the configured actions")
    func clicksResolve() {
        #expect(MenuBarClickAction.resolve(click: .left, left: .captureArea, right: .preferences) == .captureArea)
        #expect(MenuBarClickAction.resolve(click: .right, left: .captureArea, right: .preferences) == .preferences)
    }

    @Test("Option-click and non-mouse activation show the menu; Command-click does nothing")
    func specialClicks() {
        #expect(MenuBarClickAction.resolve(click: .optionClick, left: .captureArea, right: .preferences) == .showMenu)
        #expect(MenuBarClickAction.resolve(click: .other, left: .captureArea, right: .preferences) == .showMenu)
        #expect(MenuBarClickAction.resolve(click: .commandClick, left: .captureArea, right: .preferences) == nil)
    }
}
