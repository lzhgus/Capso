import AppKit
import SharedKit
import SwiftUI

/// Single source of truth for Quick Access toolbar, overflow `⋯` menu,
/// and right-click `NSMenu` actions so titles, icons, shortcuts, and visibility
/// stay identical across all entry points.
enum QuickAccessMenuAction: String, CaseIterable, Identifiable, Equatable {
    case copy
    case save
    case saveAs
    case upload
    case annotate
    case ocr
    case translate
    case pin
    case showInFinder
    case close

    var id: String { rawValue }

    var symbol: String {
        switch self {
        case .copy: "doc.on.doc"
        case .save: "square.and.arrow.down"
        case .saveAs: "square.and.arrow.down.on.square"
        case .upload: "icloud.and.arrow.up"
        case .annotate: "pencil.tip.crop.circle"
        case .ocr: "text.viewfinder"
        case .translate: "character.bubble"
        case .pin: "pin"
        case .showInFinder: "folder"
        case .close: "xmark"
        }
    }

    func title(targetLanguageDisplay: String? = nil, includeTargetLanguage: Bool = false) -> String {
        switch self {
        case .copy:
            return String(localized: "Copy")
        case .save:
            return String(localized: "Save")
        case .saveAs:
            return String(localized: "Save As…")
        case .upload:
            return String(localized: "Upload to Cloud")
        case .annotate:
            return String(localized: "Annotate")
        case .ocr:
            return String(localized: "Extract Text")
        case .translate:
            if includeTargetLanguage, let targetLanguageDisplay, !targetLanguageDisplay.isEmpty {
                return String(localized: "Translate to \(targetLanguageDisplay)")
            }
            return String(localized: "Translate")
        case .pin:
            return String(localized: "Pin to Screen")
        case .showInFinder:
            return String(localized: "Show in Finder")
        case .close:
            return String(localized: "Close")
        }
    }

    private var shortcutSpec: (key: Character, shift: Bool)? {
        switch self {
        case .copy: ("c", false)
        case .save: ("s", false)
        case .saveAs: ("s", true)
        case .upload: ("u", false)
        case .annotate: ("e", false)
        case .ocr: ("o", true)
        case .translate: ("t", true)
        case .pin: ("p", false)
        case .showInFinder, .close: nil
        }
    }

    var keyEquivalent: String {
        shortcutSpec.map { String($0.key) } ?? ""
    }

    var nsModifiers: NSEvent.ModifierFlags {
        guard let spec = shortcutSpec else { return [] }
        return spec.shift ? [.command, .shift] : [.command]
    }

    var swiftUIShortcut: (key: KeyEquivalent, modifiers: EventModifiers)? {
        guard let spec = shortcutSpec else { return nil }
        return (KeyEquivalent(spec.key), spec.shift ? [.command, .shift] : [.command])
    }

    /// Toolbar actions exclude the redundant `.drag` icon button because the
    /// thumbnail itself is already directly draggable.
    static func visibleToolbarActions(sharingAvailable: Bool) -> [QuickAccessActionKind] {
        QuickAccessActionLayout
            .visibleActions(sharingAvailable: sharingAvailable)
            .filter { $0 != .drag }
    }

    /// Sections rendered by the SwiftUI `⋯` overflow menu.
    /// `Upload to Cloud` is omitted when it is already shown in the main toolbar
    /// so the action is not duplicated and `⌘U` is not registered twice.
    static func overflowMenuSections(
        sharingAvailable: Bool,
        canShowInFinder: Bool,
        includeUpload: Bool = false
    ) -> [[QuickAccessMenuAction]] {
        var delivery: [QuickAccessMenuAction] = [.saveAs]
        if sharingAvailable && includeUpload {
            delivery.append(.upload)
        }
        var sections: [[QuickAccessMenuAction]] = [
            delivery,
            [.ocr, .translate],
        ]
        if canShowInFinder {
            sections.append([.showInFinder])
        }
        return sections
    }

    /// Sections rendered by the AppKit right-click `NSMenu`.
    static func contextMenuSections(
        sharingAvailable: Bool,
        canShowInFinder: Bool
    ) -> [[QuickAccessMenuAction]] {
        var delivery: [QuickAccessMenuAction] = [.copy, .save, .saveAs]
        if sharingAvailable {
            delivery.append(.upload)
        }
        var sections: [[QuickAccessMenuAction]] = [
            delivery,
            [.annotate, .ocr, .translate, .pin],
        ]
        if canShowInFinder {
            sections.append([.showInFinder])
        }
        sections.append([.close])
        return sections
    }
}
