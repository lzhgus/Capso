import Foundation
import SharedKit

// Item and group raw values are persisted independently of the localized titles.
enum MenuBarItem: String {
    case allInOne, translateText
    case recordArea, cameraPiP
    case togglePins
    case saveAllQuickAccess, closeAllQuickAccess, reopenQuickAccess
    case editClipboardImage, openImageFile, openVideoFile, stitchVideoSubtitles
    case hideDesktopIcons

    var localizedTitle: String {
        switch self {
        case .allInOne: String(localized: "Smart Screenshot")
        case .translateText: String(localized: "Translate Text…")
        case .recordArea: String(localized: "Smart Recording")
        case .cameraPiP: String(localized: "Toggle Camera Overlay")
        case .togglePins: String(localized: "Hide All Pins")
        case .saveAllQuickAccess: String(localized: "Save All Screenshots in Quick Access")
        case .closeAllQuickAccess: String(localized: "Close All Screenshot Previews")
        case .reopenQuickAccess: String(localized: "Reopen Last Closed Screenshot")
        case .editClipboardImage: String(localized: "Edit Clipboard Image")
        case .openImageFile: String(localized: "Open Image…")
        case .openVideoFile: String(localized: "Open Video / Project…")
        case .stitchVideoSubtitles: String(localized: "Stitch Video Subtitles…")
        case .hideDesktopIcons: String(localized: "Hide Desktop Icons")
        }
    }
}

enum MenuBarGroup: String, CaseIterable {
    case allInOne, recording, screenshots, other

    private var keyPrefix: String {
        "menuBar\(rawValue.prefix(1).uppercased())\(rawValue.dropFirst())"
    }

    var orderKey: String { "\(keyPrefix)Order" }
    var hiddenKey: String { "\(keyPrefix)Hidden" }

    var layout: ToolbarItemLayout<MenuBarItem> {
        let items: [MenuBarItem] = switch self {
        case .allInOne: [
            .allInOne, .translateText,
        ]
        case .recording: [
            .recordArea, .cameraPiP,
        ]
        case .screenshots: [
            .togglePins,
            .saveAllQuickAccess, .closeAllQuickAccess, .reopenQuickAccess,
            .editClipboardImage, .openImageFile, .openVideoFile, .stitchVideoSubtitles,
        ]
        case .other: [
            .hideDesktopIcons,
        ]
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
