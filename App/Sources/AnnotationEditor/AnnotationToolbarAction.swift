// App/Sources/AnnotationEditor/AnnotationToolbarAction.swift
import Foundation

/// The action buttons at the trailing end of the Annotate window toolbar.
/// Users can reorder them and hide the ones they don't need in
/// Settings > Screenshots > Toolbar Actions. Keyboard shortcuts keep working
/// for hidden actions.
enum AnnotationToolbarAction: String, CaseIterable, Hashable {
    case close
    case drag
    case copy
    case pin
    case save

    var systemImageName: String {
        switch self {
        case .close: return "xmark"
        case .drag: return "hand.draw"
        case .copy: return "doc.on.doc"
        case .pin: return "pin"
        case .save: return "square.and.arrow.down"
        }
    }

    var localizedName: String {
        switch self {
        case .close: return String(localized: "Close")
        case .drag: return String(localized: "Drag Edited Image")
        case .copy: return String(localized: "Copy Image and Close")
        case .pin: return String(localized: "Pin")
        case .save: return String(localized: "Save")
        }
    }
}

/// Order and visibility of the toolbar actions, stored as comma-separated
/// `AnnotationToolbarAction` raw values.
enum AnnotationToolbarActionLayout {
    /// The user's action order. Unknown values are ignored and actions missing
    /// from the saved order (for example, actions added in a later version) are
    /// appended in their default order, so every action always appears once.
    static func orderedActions(from raw: String) -> [AnnotationToolbarAction] {
        var seen = Set<AnnotationToolbarAction>()
        var result: [AnnotationToolbarAction] = []
        for part in raw.split(separator: ",") {
            if let action = AnnotationToolbarAction(rawValue: String(part)), seen.insert(action).inserted {
                result.append(action)
            }
        }
        return result + AnnotationToolbarAction.allCases.filter { !seen.contains($0) }
    }

    static func hiddenActions(from raw: String) -> Set<AnnotationToolbarAction> {
        Set(raw.split(separator: ",").compactMap { AnnotationToolbarAction(rawValue: String($0)) })
    }

    static func visibleActions(orderRaw: String, hiddenRaw: String) -> [AnnotationToolbarAction] {
        let hidden = hiddenActions(from: hiddenRaw)
        return orderedActions(from: orderRaw).filter { !hidden.contains($0) }
    }

    /// Raw value for a list of actions, kept in their declaration order for a
    /// set so the stored string is stable.
    static func rawValue(for actions: Set<AnnotationToolbarAction>) -> String {
        rawValue(forOrder: AnnotationToolbarAction.allCases.filter { actions.contains($0) })
    }

    static func rawValue(forOrder actions: [AnnotationToolbarAction]) -> String {
        actions.map(\.rawValue).joined(separator: ",")
    }
}
