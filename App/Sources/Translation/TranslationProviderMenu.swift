import AppKit
import SwiftUI
import SharedKit
import TranslationKit

struct TranslationProviderMenu: NSViewRepresentable {
    let providers: TranslationProviders
    let current: TranslationProviderKind
    let pick: (TranslationProviderKind) -> Void
    let openSettings: () -> Void
    let tracking: (Bool) -> Void

    func makeNSView(context: Context) -> TranslationProviderButton {
        TranslationProviderButton(providers: providers, pick: pick, openSettings: openSettings, tracking: tracking)
    }

    func updateNSView(_ button: TranslationProviderButton, context: Context) {
        button.current = current
    }
}

final class TranslationProviderButton: NSPopUpButton, NSMenuDelegate {
    private let providers: TranslationProviders
    private let pick: (TranslationProviderKind) -> Void
    private let openSettings: () -> Void
    private let tracking: (Bool) -> Void
    var current: TranslationProviderKind = .apple {
        didSet { title = NSLocalizedString(current.displayName, comment: "") }
    }

    init(
        providers: TranslationProviders, pick: @escaping (TranslationProviderKind) -> Void,
        openSettings: @escaping () -> Void, tracking: @escaping (Bool) -> Void
    ) {
        self.providers = providers
        self.pick = pick
        self.openSettings = openSettings
        self.tracking = tracking
        super.init(frame: .zero, pullsDown: true)
        controlSize = .small
        usesItemFromMenu = false
        menu = NSMenu()
        menu?.delegate = self
        addItem(withTitle: NSLocalizedString(current.displayName, comment: ""))
        // SwiftUI can validate menu contents during layout. Only the actual
        // pop-up notification should trigger enumeration of saved keys.
        NotificationCenter.default.addObserver(
            self, selector: #selector(populate), name: NSPopUpButton.willPopUpNotification, object: self
        )
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    @objc private func populate() {
        guard let menu else { return }
        tracking(true)
        menu.removeAllItems()
        for provider in providers.available() {
            let item = menu.addItem(
                withTitle: NSLocalizedString(provider.displayName, comment: ""),
                action: #selector(selectProvider(_:)), keyEquivalent: ""
            )
            item.target = self
            item.representedObject = provider.rawValue
            item.state = current == provider ? .on : .off
        }
        menu.addItem(.separator())
        menu.addItem(
            withTitle: String(localized: "Translation Settings…"),
            action: #selector(showSettings), keyEquivalent: ""
        ).target = self
    }

    func menuDidClose(_ menu: NSMenu) { tracking(false) }

    @objc private func selectProvider(_ item: NSMenuItem) {
        guard let raw = item.representedObject as? String,
              let provider = TranslationProviderKind(rawValue: raw) else { return }
        pick(provider)
    }

    @objc private func showSettings() { openSettings() }
}
