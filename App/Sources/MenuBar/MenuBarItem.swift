import Foundation
import SharedKit

// Item and group raw values are persisted independently of the localized titles.
enum MenuBarItem: String {
    case allInOne, recordArea, moreCaptureTools
    case pinFromClipboard, togglePins
    case saveAllQuickAccess, closeAllQuickAccess, reopenQuickAccess
    case editClipboardImage, openImageFile, openProject, openVideoFile
    case cameraPiP
    case hideDesktopIcons

    var localizedTitle: String {
        switch self {
        case .allInOne: String(localized: "Smart Screenshot")
        case .recordArea: String(localized: "Smart Recording")
        case .moreCaptureTools: String(localized: "More Capture Tools")
        case .pinFromClipboard: String(localized: "Pin from Clipboard")
        case .togglePins: String(localized: "Hide All Pins")
        case .saveAllQuickAccess: String(localized: "Save All Screenshots in Quick Access")
        case .closeAllQuickAccess: String(localized: "Close All Screenshot Previews")
        case .reopenQuickAccess: String(localized: "Reopen Last Closed Screenshot")
        case .editClipboardImage: String(localized: "Edit Clipboard Image")
        case .openImageFile: String(localized: "Open Image...")
        case .openProject: String(localized: "Open Project...")
        case .openVideoFile: String(localized: "Open Video...")
        case .cameraPiP: String(localized: "Camera PiP")
        case .hideDesktopIcons: String(localized: "Hide Desktop Icons")
        }
    }
}

enum MenuBarGroup: String, CaseIterable {
    case allInOne, screenshots, recording, other

    private var keyPrefix: String {
        "menuBar\(rawValue.prefix(1).uppercased())\(rawValue.dropFirst())"
    }

    var orderKey: String { "\(keyPrefix)Order" }
    var hiddenKey: String { "\(keyPrefix)Hidden" }

    var layout: ToolbarItemLayout<MenuBarItem> {
        let items: [MenuBarItem] = switch self {
        case .allInOne: [
            .allInOne, .recordArea, .moreCaptureTools,
        ]
        case .screenshots: [
            .pinFromClipboard, .togglePins,
            .saveAllQuickAccess, .closeAllQuickAccess, .reopenQuickAccess,
            .editClipboardImage, .openImageFile, .openProject, .openVideoFile,
        ]
        case .recording: [.cameraPiP]
        case .other: [.hideDesktopIcons]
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
