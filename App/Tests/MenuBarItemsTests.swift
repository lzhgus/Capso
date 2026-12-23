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
            if item.title == MenuBarItem.moreCaptureTools.localizedTitle, item.submenu != nil {
                return "moreCaptureTools"
            }
            if item.title == MenuBarItem.cameraPiP.localizedTitle, item.submenu != nil {
                return "cameraPiP"
            }
            return item.action.map(NSStringFromSelector) ?? ""
        }
    }

    private let footer = ["openPreferences", "openAbout", "|", "quitApp"]

    func testGroupKeysAreUniqueAndContainNoDots() {
        let keys = MenuBarGroup.allCases.flatMap { [$0.orderKey, $0.hiddenKey] }
        XCTAssertTrue(keys.allSatisfy { !$0.contains(".") })
        XCTAssertEqual(Set(keys).count, keys.count)
    }

    func testDefaultGroupsAndOrder() {
        content.hasPins = true
        content.hasQuickAccess = true
        content.canReopen = true
        XCTAssertEqual(rows, [
            "captureAllInOne", "recordArea", "moreCaptureTools", "|",
            "pinFromClipboard", "togglePins",
            "saveAllQuickAccess", "closeAllQuickAccess", "reopenQuickAccess",
            "editClipboardImage", "openImageFile", "openProject", "openVideoFile", "|",
            "cameraPiP", "|",
            "toggleDesktopIcons", "|",
        ] + footer)
    }

    func testChangesApplyOnNextUpdateAndStayInsideGroup() {
        let original = rows
        defaults.set("openProject", forKey: MenuBarGroup.screenshots.hiddenKey)
        XCTAssertEqual(rows, original.filter { $0 != "openProject" })

        // Items from other groups in an order key must be ignored.
        defaults.set("pinFromClipboard,moreCaptureTools,recordArea,allInOne", forKey: MenuBarGroup.allInOne.orderKey)
        var expected = original.filter { $0 != "openProject" }
        expected[0] = "moreCaptureTools"
        expected[1] = "recordArea"
        expected[2] = "captureAllInOne"
        XCTAssertEqual(rows, expected)

        MenuBarGroup.resetAll(in: defaults)
        XCTAssertEqual(rows, original)
    }

    func testHiddenGroupsLeaveOnlySeparatorsBetweenVisibleGroups() {
        for group in [MenuBarGroup.allInOne, .screenshots, .other] {
            hideGroup(group)
        }
        XCTAssertEqual(rows, ["cameraPiP", "|"] + footer)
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
        content.settings.selfTimerDurationSeconds = 5
        defaults.set(true, forKey: "cameraPiPClickThrough")
        let actions = rows
        func item(_ name: String) throws -> NSMenuItem {
            let index = try XCTUnwrap(actions.firstIndex(of: name))
            return menu.items[index]
        }
        XCTAssertEqual(try item("togglePins").title, String(localized: "Show All Pins"))
        XCTAssertEqual(try item("toggleDesktopIcons").state, .on)
        let moreSubmenu = try XCTUnwrap(try item("moreCaptureTools").submenu)
        let selfTimer = try XCTUnwrap(moreSubmenu.items.first { $0.action == NSSelectorFromString("captureSelfTimer") })
        XCTAssertEqual(selfTimer.attributedTitle?.string, String(localized: "Self-Timer") + "   5s")
        XCTAssertEqual(try item("cameraPiP").submenu?.items.map(\.state), [.off, .on])
        XCTAssertEqual(try item("openImageFile").keyEquivalent, "o")
        XCTAssertEqual(try item("openPreferences").keyEquivalent, ",")
        XCTAssertEqual(try item("quitApp").keyEquivalent, "q")
        XCTAssertNotNil(try item("pinFromClipboard").toolTip)
        XCTAssertNotNil(try item("editClipboardImage").toolTip)
        XCTAssertNotNil(try item("openImageFile").toolTip)
        XCTAssertNotNil(try item("openVideoFile").toolTip)
    }

    private func hideGroup(_ group: MenuBarGroup) {
        defaults.set(group.layout.rawHidden(Set(group.layout.defaultOrder)), forKey: group.hiddenKey)
    }
}
