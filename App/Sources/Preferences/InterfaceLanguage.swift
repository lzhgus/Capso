import Foundation
import Observation

@MainActor
@Observable
final class InterfaceLanguage {
    static let options: [(code: String, name: String)] = [
        ("en", "English"), ("de", "Deutsch"), ("es", "Español"),
        ("fr", "Français"), ("it", "Italiano"), ("ja", "日本語"),
        ("ko", "한국어"), ("pt-BR", "Português (Brasil)"), ("ru", "Русский"),
        ("tr", "Türkçe"), ("zh-Hans", "简体中文"), ("zh-Hant", "繁體中文"),
    ]

    private let defaults: UserDefaults
    private let domain: String
    private let globalLanguages: () -> [String]
    private let launchLanguage: String
    private(set) var selection: String?
    private(set) var requiresRelaunch = false

    init(
        defaults: UserDefaults = .standard,
        domain: String = Bundle.main.bundleIdentifier!,
        globalLanguages: @escaping () -> [String] = {
            UserDefaults.standard.persistentDomain(forName: UserDefaults.globalDomain)?["AppleLanguages"] as? [String] ?? []
        },
        launchLanguage: String = Bundle.main.preferredLocalizations.first ?? "en"
    ) {
        self.defaults = defaults
        self.domain = domain
        self.globalLanguages = globalLanguages
        self.launchLanguage = launchLanguage
    }

    func refresh() {
        let override = defaults.persistentDomain(forName: domain)?["AppleLanguages"] as? [String]
        let hasOverride = override?.isEmpty == false
        let resolved = Bundle.preferredLocalizations(
            from: Self.options.map(\.code),
            forPreferences: hasOverride ? override : globalLanguages()
        ).first ?? "en"
        selection = hasOverride ? resolved : nil
        requiresRelaunch = resolved != launchLanguage
    }

    func select(_ code: String?) {
        if let code {
            let languages = globalLanguages()
            let selected = Locale.Language(identifier: code)
            // Bundle fallback is too broad for reordering (e.g. pt-PT can resolve to pt-BR).
            let first = languages.first { identifier in
                let language = Locale.Language(identifier: identifier)
                return language.languageCode == selected.languageCode && language.script == selected.script
                    && (selected.region == nil || language.region == selected.region)
            } ?? code
            var seen: Set<String> = [first, code]
            defaults.set([first] + languages.filter { seen.insert($0).inserted }, forKey: "AppleLanguages")
        } else {
            defaults.removeObject(forKey: "AppleLanguages")
        }
        refresh()
    }
}
