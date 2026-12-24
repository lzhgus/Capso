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

    var keyEquivalent: String {
        switch self {
        case .copy: "c"
        case .save, .saveAs: "s"
        case .upload: "u"
        case .annotate: "e"
        case .ocr: "o"
        case .translate: "t"
        case .pin: "p"
        case .showInFinder, .close: ""
        }
    }

    var nsModifiers: NSEvent.ModifierFlags {
        switch self {
        case .copy, .save, .upload, .annotate, .pin:
            return [.command]
        case .saveAs, .ocr, .translate:
            return [.command, .shift]
        case .showInFinder, .close:
            return []
        }
    }

    var swiftUIShortcut: (key: KeyEquivalent, modifiers: EventModifiers)? {
        switch self {
        case .copy: ("c", [.command])
        case .save: ("s", [.command])
        case .saveAs: ("s", [.command, .shift])
        case .upload: ("u", [.command])
        case .annotate: ("e", [.command])
        case .ocr: ("o", [.command, .shift])
        case .translate: ("t", [.command, .shift])
        case .pin: ("p", [.command])
        case .showInFinder, .close: nil
        }
    }

    /// Toolbar actions exclude the redundant `.drag` icon button because the
    /// thumbnail itself is already directly draggable.
    static func visibleToolbarActions(sharingAvailable: Bool) -> [QuickAccessActionKind] {
        QuickAccessActionLayout
            .visibleActions(sharingAvailable: sharingAvailable)
            .filter { $0 != .drag }
    }

    /// Sections rendered by the SwiftUI `⋯` overflow menu.
    static func overflowMenuSections(
        sharingAvailable: Bool,
        canShowInFinder: Bool
    ) -> [[QuickAccessMenuAction]] {
        var delivery: [QuickAccessMenuAction] = [.saveAs]
        if sharingAvailable {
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
