import Foundation

/// What a click on the menu bar icon does. Left and right clicks are set
/// separately in Settings > General; both show the menu by default.
///
/// Raw values are stored in UserDefaults, so keep existing cases stable.
public enum MenuBarClickAction: String, CaseIterable, Sendable {
    case showMenu
    case allInOne
    case captureArea
    case captureFullscreen
    case captureWindow
    case scrollingCapture
    case selfTimer
    case screenshotHistory
    case preferences

    /// The action stored under `raw`, or `.showMenu` for a missing or unknown
    /// value (for example, one written by a newer version).
    public init(storedValue raw: String?) {
        self = raw.flatMap(Self.init(rawValue:)) ?? .showMenu
    }

    /// Whether the status item has to handle clicks itself. While both clicks
    /// show the menu, the menu stays attached to the status item as usual.
    public static func needsCustomClickHandling(left: MenuBarClickAction, right: MenuBarClickAction) -> Bool {
        left != .showMenu || right != .showMenu
    }

    /// The action for a click on the status item, or `nil` when the click
    /// should do nothing.
    ///
    /// Option-click always shows the menu, so it stays reachable when both
    /// clicks run other actions. Command-click is left to the system, which
    /// uses Command-drag to rearrange menu bar items. Any activation that is
    /// not a mouse click, such as VoiceOver pressing the button, shows the
    /// menu, which keeps every item reachable from the keyboard.
    public static func resolve(
        click: MenuBarClick,
        left: MenuBarClickAction,
        right: MenuBarClickAction
    ) -> MenuBarClickAction? {
        switch click {
        case .left: return left
        case .right: return right
        case .optionClick, .other: return .showMenu
        case .commandClick: return nil
        }
    }
}

/// How the menu bar icon was activated.
public enum MenuBarClick: Sendable, Equatable {
    case left
    /// A right click or a Control-click.
    case right
    case optionClick
    case commandClick
    /// Anything that is not a left or right mouse-down on the icon itself.
    case other
}
