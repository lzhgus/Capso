import Foundation

/// What a click on the menu bar icon does. Left and right clicks are set
/// separately in Settings > General; both show the menu by default.
public enum MenuBarClickAction: String, CaseIterable, Sendable {
    case showMenu
    case allInOne
    case captureArea
    case captureFullscreen
    case captureWindow
    case scrollingCapture
    case selfTimer
    case captureText
    case captureAndTranslate
    case translateSelectedText
    case translateTypedText
    case pinFromClipboard
    case editClipboardImage
    case openImage
    case recordArea
    case recordFullscreen
    case screenshotHistory
    case toggleDesktopIcons
    case preferences

    /// The action stored under `raw`, or `.showMenu` for a missing or unknown
    /// value (for example, one written by a newer version).
    public init(storedValue raw: String?) {
        self = raw.flatMap(Self.init(rawValue:)) ?? .showMenu
    }
}
