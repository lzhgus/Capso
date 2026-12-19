public enum QuickAccessActionKind: String, CaseIterable, Sendable {
    case drag
    case copy
    case save
    case upload
    case annotate
    case ocr
    case translate
    case pin
}

public enum QuickAccessActionLayout {
    public static func visibleActions(sharingAvailable: Bool) -> [QuickAccessActionKind] {
        var actions: [QuickAccessActionKind] = [.annotate, .copy, .save, .drag, .pin]
        if sharingAvailable {
            actions.append(.upload)
        }
        return actions
    }

    public static let overflowActions: [QuickAccessActionKind] = [.ocr, .translate]
}
