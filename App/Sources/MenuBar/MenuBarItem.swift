import Foundation
import SharedKit

// Item and group raw values are persisted independently of the localized titles.
enum MenuBarItem: String {
    case allInOne
    case captureArea, captureFullscreen, captureWindow, pinFromClipboard, togglePins
    case saveAllQuickAccess, closeAllQuickAccess, reopenQuickAccess
    case editClipboardImage, openImageFile, openProject
    case captureText, captureAndTranslate, translateSelectedText, translateTypedText
    case scrollingCapture, selfTimer
    case recordArea, recordFullscreen, cameraPiP
    case screenshotHistory, hideDesktopIcons

    var localizedTitle: String {
        switch self {
        case .allInOne: String(localized: "All-in-One")
        case .captureArea: String(localized: "Capture Area")
        case .captureFullscreen: String(localized: "Capture Fullscreen")
        case .captureWindow: String(localized: "Capture Window")
        case .pinFromClipboard: String(localized: "Pin from Clipboard")
        case .togglePins: String(localized: "Hide All Pins")
        case .saveAllQuickAccess: String(localized: "Save All in Quick Access")
        case .closeAllQuickAccess: String(localized: "Close Quick Access")
        case .reopenQuickAccess: String(localized: "Reopen Last Closed Screenshot")
        case .editClipboardImage: String(localized: "Edit Clipboard Image")
        case .openImageFile: String(localized: "Open Image...")
        case .openProject: String(localized: "Open Project...")
        case .captureText: String(localized: "Capture Text (OCR)")
        case .captureAndTranslate: String(localized: "Capture & Translate")
        case .translateSelectedText: String(localized: "Translate Selected Text")
        case .translateTypedText: String(localized: "Translate Typed Text")
        case .scrollingCapture: String(localized: "Scrolling Capture")
        case .selfTimer: String(localized: "Self-Timer")
        case .recordArea: String(localized: "Record Area")
        case .recordFullscreen: String(localized: "Record Full Screen")
        case .cameraPiP: String(localized: "Camera PiP")
        case .screenshotHistory: String(localized: "Screenshot History...")
        case .hideDesktopIcons: String(localized: "Hide Desktop Icons")
        }
    }
}

enum MenuBarGroup: String, CaseIterable {
    case allInOne, screenshots, tools, recording, other

    private var keyPrefix: String {
        "menuBar\(rawValue.prefix(1).uppercased())\(rawValue.dropFirst())"
    }

    var orderKey: String { "\(keyPrefix)Order" }
    var hiddenKey: String { "\(keyPrefix)Hidden" }

    var layout: ToolbarItemLayout<MenuBarItem> {
        let items: [MenuBarItem] = switch self {
        case .allInOne: [.allInOne]
        case .screenshots: [
            .captureArea, .captureFullscreen, .captureWindow, .pinFromClipboard, .togglePins,
            .saveAllQuickAccess, .closeAllQuickAccess, .reopenQuickAccess,
            .editClipboardImage, .openImageFile, .openProject,
        ]
        case .tools: [
            .captureText, .captureAndTranslate, .translateSelectedText, .translateTypedText,
            .scrollingCapture, .selfTimer,
        ]
        case .recording: [.recordArea, .recordFullscreen, .cameraPiP]
        case .other: [.screenshotHistory, .hideDesktopIcons]
        }
        return ToolbarItemLayout(defaultOrder: items)
    }

    func order(from raw: String) -> [MenuBarItem] {
        // ToolbarItemLayout accepts any valid raw value, including items from other groups.
        let layout = layout
        return layout.order(from: raw).filter { layout.defaultOrder.contains($0) }
    }

    static func resetAll(in defaults: UserDefaults) {
        for group in allCases {
            defaults.removeObject(forKey: group.orderKey)
            defaults.removeObject(forKey: group.hiddenKey)
        }
    }
}
