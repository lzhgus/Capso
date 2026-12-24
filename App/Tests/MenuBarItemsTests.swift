import AppKit
import SharedKit
import XCTest
@testable import Capso

@MainActor
final class MenuBarItemsTests: XCTestCase {
    private let menu = NSMenu()
    private let suite = "MenuBarItemsTests.\(UUID().uuidString)"
    private lazy var defaults = UserDefaults(suiteName: suite)!
    private lazy var content = MenuBarController.MenuContent(
        target: nil,
        settings: AppSettings(defaults: defaults)
    )

    override func tearDown() {
        defaults.removePersistentDomain(forName: suite)
    }

    private var rows: [String] {
        content.update(menu, defaults: defaults)
        return menu.items.map { item in
            if item.isSeparatorItem { return "|" }
            return item.action.map(NSStringFromSelector) ?? ""
        }
    }

    private let footer = ["openPreferences", "quitApp"]

    func testGroupKeysAreUniqueAndContainNoDots() {
        let keys = MenuBarGroup.allCases.flatMap { [$0.orderKey, $0.hiddenKey] }
        XCTAssertTrue(keys.allSatisfy { !$0.contains(".") })
        XCTAssertEqual(Set(keys).count, keys.count)
    }

    func testMenuIsStrictlyOneLevelWithZeroSubmenus() {
        content.hasPins = true
        content.hasQuickAccess = true
        content.canReopen = true
        content.update(menu, defaults: defaults)

        XCTAssertTrue(menu.items.allSatisfy { $0.submenu == nil })
        let nonSeparatorTitles = menu.items.filter { !$0.isSeparatorItem }.map(\.title)
        XCTAssertEqual(Set(nonSeparatorTitles).count, nonSeparatorTitles.count, "No duplicate menu item titles")
    }

    func testIdleDefaultFlatGroupsAndOrder() {
        XCTAssertEqual(rows, [
            "captureAllInOne", "translateText", "|",
            "recordArea", "toggleCameraOverlay", "|",
            "editClipboardImage", "openImageFile", "openVideoOrProject", "openSubtitleVideo", "|",
            "toggleDesktopIcons",
        ] + footer)
    }

    func testDefaultGroupsAndOrderWithConditionalItemsActive() {
        content.hasPins = true
        content.hasQuickAccess = true
        content.canReopen = true
        XCTAssertEqual(rows, [
            "captureAllInOne", "translateText", "|",
            "recordArea", "toggleCameraOverlay", "|",
            "togglePins",
            "saveAllQuickAccess", "closeAllQuickAccess", "reopenQuickAccess",
            "editClipboardImage", "openImageFile", "openVideoOrProject", "openSubtitleVideo", "|",
            "toggleDesktopIcons",
        ] + footer)
    }

    func testChangesApplyOnNextUpdateAndStayInsideGroup() {
        let original = rows
        defaults.set("stitchVideoSubtitles", forKey: MenuBarGroup.screenshots.hiddenKey)
        XCTAssertEqual(rows, original.filter { $0 != "openSubtitleVideo" })

        // Items from other groups in an order key must be ignored.
        defaults.set("editClipboardImage,translateText,allInOne", forKey: MenuBarGroup.allInOne.orderKey)
        var expected = original.filter { $0 != "openSubtitleVideo" }
        expected[0] = "translateText"
        expected[1] = "captureAllInOne"
        XCTAssertEqual(rows, expected)

        MenuBarGroup.resetAll(in: defaults)
        XCTAssertEqual(rows, original)
    }

    func testHiddenGroupsLeaveOnlySeparatorsBetweenVisibleGroups() {
        for group in [MenuBarGroup.allInOne, .screenshots, .other] {
            hideGroup(group)
        }
        XCTAssertEqual(rows, ["recordArea", "toggleCameraOverlay", "|"] + footer)
        hideGroup(.recording)
        XCTAssertEqual(rows, footer)
    }

    func testConditionalItemsNeedBothVisibilityAndAvailability() {
        for group in MenuBarGroup.allCases where group != .screenshots {
            hideGroup(group)
        }
        let conditional: Set<MenuBarItem> = [.togglePins, .saveAllQuickAccess, .closeAllQuickAccess, .reopenQuickAccess]
        let group = MenuBarGroup.screenshots
        let hidden = Set(group.layout.defaultOrder).subtracting(conditional)
        defaults.set(group.layout.rawHidden(hidden), forKey: group.hiddenKey)
        XCTAssertEqual(rows, footer)

        content.hasPins = true
        XCTAssertEqual(rows, ["togglePins", "|"] + footer)
        content.hasQuickAccess = true
        content.canReopen = true
        defaults.set(group.layout.rawHidden(hidden.union([.togglePins, .saveAllQuickAccess])), forKey: group.hiddenKey)
        XCTAssertEqual(rows, ["closeAllQuickAccess", "reopenQuickAccess", "|"] + footer)
        hideGroup(group)
        XCTAssertEqual(rows, footer)
    }

    func testDynamicMenuDetails() throws {
        content.hasPins = true
        content.pinsHidden = true
        content.desktopIconsHidden = true
        // cameraPiPClickThrough must NOT drive the Toggle Camera Overlay menu item state.
        defaults.set(true, forKey: "cameraPiPClickThrough")
        content.cameraOverlayVisible = false
        let initialActions = rows
        func item(in actions: [String], _ name: String) throws -> NSMenuItem {
            let index = try XCTUnwrap(actions.firstIndex(of: name))
            return menu.items[index]
        }
        XCTAssertEqual(try item(in: initialActions, "toggleCameraOverlay").state, .off)
        XCTAssertEqual(
            try item(in: initialActions, "toggleCameraOverlay").toolTip,
            String(localized: "Show or hide the floating camera overlay")
        )

        content.cameraOverlayVisible = true
        let actions = rows
        XCTAssertEqual(try item(in: actions, "togglePins").title, String(localized: "Show All Pins"))
        XCTAssertEqual(try item(in: actions, "toggleDesktopIcons").state, .on)
        XCTAssertEqual(try item(in: actions, "toggleCameraOverlay").state, .on)
        XCTAssertNil(try item(in: actions, "toggleCameraOverlay").submenu)
        XCTAssertEqual(try item(in: actions, "openImageFile").keyEquivalent, "o")
        XCTAssertEqual(try item(in: actions, "openPreferences").keyEquivalent, ",")
        XCTAssertEqual(try item(in: actions, "openPreferences").title, String(localized: "Settings…"))
        XCTAssertEqual(try item(in: actions, "quitApp").keyEquivalent, "q")
        XCTAssertNotNil(try item(in: actions, "editClipboardImage").toolTip)
        XCTAssertNotNil(try item(in: actions, "openImageFile").toolTip)
        XCTAssertNotNil(try item(in: actions, "openVideoOrProject").toolTip)
    }

    func testLegacyScreenshotHistoryClickActionCoercesToShowMenu() {
        XCTAssertEqual(MenuBarController.normalizedClickAction(.screenshotHistory), .showMenu)
        XCTAssertEqual(MenuBarController.normalizedClickAction(.allInOne), .allInOne)
    }

    private func hideGroup(_ group: MenuBarGroup) {
        defaults.set(group.layout.rawHidden(Set(group.layout.defaultOrder)), forKey: group.hiddenKey)
    }
}
