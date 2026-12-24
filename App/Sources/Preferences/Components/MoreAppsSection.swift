import AppKit
import SwiftUI

struct MoreAppItem: Identifiable, Sendable {
    let id: String
    let assetName: String
    let nameKey: String
    let taglineKey: String
    let url: URL
    var chineseURL: URL? = nil
    let buttonTitleKey: String
    let buttonIcon: String

    func resolvedURL(preferredLanguages: [String] = Locale.preferredLanguages) -> URL {
        guard let language = preferredLanguages.first,
              Locale.Language(identifier: language).languageCode == .chinese
        else { return url }
        return chineseURL ?? url
    }
}

/// To add an app, append an item here, add its imageset to Assets.xcassets,
/// and translate its name and tagline in Localizable.xcstrings.
enum MoreAppsCatalog {
    static let items: [MoreAppItem] = [
        MoreAppItem(
            id: "macquit",
            assetName: "MoreAppMacQuit",
            nameKey: "MacQuit",
            taglineKey: "Quit, force quit, and manage running Mac apps from the menu bar",
            url: URL(string: "https://lzhgus.com/app/macquit")!,
            buttonTitleKey: "Get",
            buttonIcon: "arrow.down.circle"
        ),
        MoreAppItem(
            id: "shiguang",
            assetName: "MoreAppShiguang",
            nameKey: "Shiguang 拾光",
            taglineKey: "Photo viewer that shrinks images with no visible difference",
            url: URL(string: "https://shiguang.lzhgus.com/")!,
            chineseURL: URL(string: "https://shiguang.lzhgus.com/zh/")!,
            buttonTitleKey: "Get",
            buttonIcon: "arrow.down.circle"
        ),
        MoreAppItem(
            id: "daydreamer",
            assetName: "MoreAppDaydreamer",
            nameKey: "Daydreamer",
            taglineKey: "Eye-care breaks and screen softening from the menu bar",
            url: URL(string: "https://lzhgus.com/app/daydreamer")!,
            buttonTitleKey: "Get",
            buttonIcon: "arrow.down.circle"
        ),
        MoreAppItem(
            id: "macward",
            assetName: "MoreAppMacWard",
            nameKey: "MacWard",
            taglineKey: "See what AI coding tools can do on your Mac",
            url: URL(string: "https://macward.lzhgus.com/")!,
            chineseURL: URL(string: "https://macward.lzhgus.com/zh/")!,
            buttonTitleKey: "Get",
            buttonIcon: "arrow.down.circle"
        ),
        MoreAppItem(
            id: "awesomemacapp",
            assetName: "MoreAppAwesomeMacApp",
            nameKey: "Awesome Mac App",
            taglineKey: "Explore all native macOS apps by the author",
            url: URL(string: "https://lzhgus.com/")!,
            buttonTitleKey: "Browse",
            buttonIcon: "square.grid.2x2"
        ),
    ]
}

struct MoreAppsSection: View {
    var body: some View {
        SettingGroup(title: "More Apps") {
            SettingCard {
                ForEach(MoreAppsCatalog.items) { item in
                    if item.id != MoreAppsCatalog.items.first?.id {
                        Divider()
                            .background(Color.white.opacity(0.06))
                    }
                    MoreAppRow(item: item)
                }
            }
        }
    }
}

private struct MoreAppRow: View {
    let item: MoreAppItem

    var body: some View {
        let iconShape = RoundedRectangle(cornerRadius: 7, style: .continuous)

        HStack(spacing: 10) {
            Image(decorative: item.assetName)
                .resizable()
                .interpolation(.high)
                .aspectRatio(contentMode: .fit)
                .frame(width: 28, height: 28)
                .clipShape(iconShape)
                .overlay(iconShape.strokeBorder(Color.primary.opacity(0.10), lineWidth: 0.5))
                .shadow(color: .black.opacity(0.15), radius: 1.5, y: 0.5)

            VStack(alignment: .leading, spacing: 2) {
                Text(LocalizedStringKey(item.nameKey))
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(.primary)
                Text(LocalizedStringKey(item.taglineKey))
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer(minLength: 8)

            ExternalLinkButton(title: LocalizedStringKey(item.buttonTitleKey), icon: item.buttonIcon) {
                NSWorkspace.shared.open(item.resolvedURL())
            }
            .fixedSize()
            .accessibilityHint(Text(LocalizedStringKey(item.nameKey)))
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .frame(minHeight: 40)
    }
}
