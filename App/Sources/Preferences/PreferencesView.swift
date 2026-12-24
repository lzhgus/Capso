// App/Sources/Preferences/PreferencesView.swift
import AppKit
import Combine
import SwiftUI

enum PreferencesTab: String, CaseIterable, Sendable {
    case general
    case permissions
    case screenshots
    case recording
    case quickAccess
    case cloudShare
    case export
    case ocr
    case shortcuts

    var title: String {
        switch self {
        case .general: "General"
        case .permissions: "Permissions"
        case .screenshots: "Screenshots"
        case .recording: "Recording"
        case .quickAccess: "Quick Access"
        case .cloudShare: "Cloud Share"
        case .export: "Export"
        case .ocr: "Text & Translation"
        case .shortcuts: "Shortcuts"
        }
    }

    var icon: String {
        switch self {
        case .general: "gearshape"
        case .permissions: "lock.shield"
        case .screenshots: "camera"
        case .recording: "record.circle"
        case .quickAccess: "bolt"
        case .cloudShare: "icloud"
        case .export: "folder"
        case .ocr: "text.viewfinder"
        case .shortcuts: "keyboard"
        }
    }
}

struct PreferencesView: View {
    @State private var selectedTab: PreferencesTab
    @State private var query = ""
    @State private var searchFocused = false
    @State private var results: [SettingsSearch.Entry] = []
    @State private var selection = 0
    @State private var target: SettingsSearch.Entry?
    @State private var backHistory: [PreferencesTab] = []
    @State private var forwardHistory: [PreferencesTab] = []
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let viewModel: PreferencesViewModel
    let updateManager: UpdateManager?

    init(viewModel: PreferencesViewModel, updateManager: UpdateManager?, initialTab: PreferencesTab? = nil) {
        self.viewModel = viewModel
        self.updateManager = updateManager
        self._selectedTab = State(initialValue: initialTab ?? .general)
    }

    var body: some View {
        layout
            .frame(width: windowWidth, height: 480)
            .onReceive(NotificationCenter.default.publisher(for: .openScreenshotSettings)) { notification in
                show(notification.object as? PreferencesTab ?? .screenshots)
            }
            .onReceive(NotificationCenter.default.publisher(for: .preferencesSwitchTab)) { notification in
                if let tab = notification.object as? PreferencesTab {
                    show(tab)
                }
            }
    }

    private var windowWidth: CGFloat {
        if #available(macOS 26.0, *) {
            // Wider than the old 680pt window so the sidebar can fit
            // "Compartilhamento na Nuvem" without squeezing the detail pane.
            724
        } else {
            680
        }
    }

    @ViewBuilder
    private var layout: some View {
        if #available(macOS 26.0, *) {
            // A split view gets the system's own glass sidebar. On macOS 26 the
            // sidebar only runs up behind the traffic lights when the window has
            // a toolbar with at least one item, so Back and Forward live there.
            NavigationSplitView(columnVisibility: .constant(.all)) {
                sidebarList
                    .toolbar(removing: .sidebarToggle)
                    .navigationSplitViewColumnWidth(244)
            } detail: {
                detail
                    // Keeps scrolled rows from showing through the window title.
                    .clipped()
                    .toolbar {
                        ToolbarItemGroup(placement: .navigation) {
                            Button {
                                goBack()
                            } label: {
                                Label("Back", systemImage: "chevron.left")
                            }
                            .disabled(backHistory.isEmpty)
                            .help("Back")
                            Button {
                                goForward()
                            } label: {
                                Label("Forward", systemImage: "chevron.right")
                            }
                            .disabled(forwardHistory.isEmpty)
                            .help("Forward")
                        }
                    }
            }
            .navigationTitle(Text("Capso Settings"))
        } else {
            HStack(spacing: 0) {
                sidebarContent
                Divider()
                    .background(Color.white.opacity(0.06))
                detail
            }
        }
    }

    private var detail: some View {
        content
            .opacity(isSearching ? 0 : 1)
            .disabled(isSearching)
            .allowsHitTesting(!isSearching)
            .accessibilityHidden(isSearching)
            .overlay {
                if isSearching {
                    SettingsSearchResults(results: results, selection: selection, open: open)
                }
            }
    }

    private var isSearching: Bool {
        query.contains { !$0.isWhitespace }
    }

    private func search(_ text: String) {
        query = text
        selection = 0
        target = nil
        results = SettingsSearch.matches(text, includeUpdates: updateManager != nil)
    }

    private func show(_ tab: PreferencesTab) {
        search("")
        guard tab != selectedTab else { return }
        backHistory.append(selectedTab)
        forwardHistory.removeAll()
        selectedTab = tab
    }

    private func goBack() {
        guard let previous = backHistory.popLast() else { return }
        search("")
        forwardHistory.append(selectedTab)
        selectedTab = previous
    }

    private func goForward() {
        guard let next = forwardHistory.popLast() else { return }
        search("")
        backHistory.append(selectedTab)
        selectedTab = next
    }

    private func open(_ entry: SettingsSearch.Entry) {
        show(entry.tab)
        target = entry
    }

    private var searchBar: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(.secondary)
            SettingsSearchField(query: query, isFocused: $searchFocused, search: search) { offset in
                selection = max(0, min(selection + offset, results.count - 1))
            } submit: {
                if results.indices.contains(selection) { open(results[selection]) }
            }
            if !query.isEmpty {
                Button {
                    search("")
                } label: {
                    Image(systemName: "xmark.circle.fill")
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Clear")
            }
        }
        .padding(.horizontal, 8)
        .frame(height: 30)
        .preferencesGlassCard()
        .overlay {
            if searchFocused {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(Color.accentColor, lineWidth: 2)
                    .allowsHitTesting(false)
            }
        }
        .padding(.bottom, 6)
    }

    private var sidebarList: some View {
        // Keep the current tab selected while searching so the sidebar still
        // shows where you were. Clicking that same row leaves the search.
        List(selection: Binding(get: { selectedTab }, set: { tab in
            if let tab { show(tab) }
        })) {
            ForEach(PreferencesTab.allCases, id: \.self) { tab in
                Label(LocalizedStringKey(tab.title), systemImage: tab.icon)
                    .lineLimit(2)
                    .tag(tab)
                    .contentShape(Rectangle())
                    .onTapGesture {
                        show(tab)
                    }
            }
        }
        .background(SidebarTypeSelectDisabler())
        .safeAreaInset(edge: .top, spacing: 0) {
            searchBar
                .padding(.horizontal, 10)
        }
    }

    private var sidebarContent: some View {
        VStack(spacing: 2) {
            searchBar
            ForEach(PreferencesTab.allCases, id: \.self) { tab in
                SidebarButton(tab: tab, isSelected: selectedTab == tab) {
                    show(tab)
                }
            }
            Spacer()
        }
        .padding(.vertical, 12)
        .padding(.horizontal, 8)
        .frame(width: 180)
        .background(Color.white.opacity(0.04))
    }

    @ViewBuilder
    private var content: some View {
#if compiler(>=6.2)
        if #available(macOS 26.0, *) {
            GlassEffectContainer(spacing: 18) {
                scrollContent
            }
        } else {
            scrollContent
        }
#else
        scrollContent
#endif
    }

    private var scrollContent: some View {
        ScrollViewReader { proxy in
            tabContent
                .environment(\.settingsSearchTarget, target)
                .task(id: target) {
                    guard target != nil else { return }
                    await Task.yield()
                    guard !Task.isCancelled else { return }
                    proxy.scrollTo(SettingHighlight.scrollID, anchor: .center)
                    try? await Task.sleep(for: .milliseconds(1200))
                    guard !Task.isCancelled else { return }
                    withAnimation(reduceMotion ? nil : .easeOut(duration: 0.3)) {
                        target = nil
                    }
                }
        }
    }

    private var tabContent: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                switch selectedTab {
                case .general:
                    GeneralSettingsView(viewModel: viewModel, updateManager: updateManager)
                case .permissions:
                    PermissionSettingsView(viewModel: viewModel)
                case .screenshots:
                    ScreenshotSettingsView(viewModel: viewModel)
                case .recording:
                    RecordingSettingsView(viewModel: viewModel)
                case .quickAccess:
                    QuickAccessSettingsView(viewModel: viewModel)
                case .cloudShare:
                    CloudShareSettingsView(viewModel: viewModel)
                case .export:
                    ExportSettingsView(viewModel: viewModel)
                case .ocr:
                    TextAndTranslationSettingsView(viewModel: viewModel)
                case .shortcuts:
                    ShortcutSettingsView(viewModel: viewModel)
                }
            }
            .padding(.horizontal, 28)
            .padding(.vertical, 24)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

/// Turns off the sidebar list's letter type-ahead so a key like "s" does not
/// jump to Screenshots. Arrow keys still move the selection.
private struct SidebarTypeSelectDisabler: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        DispatchQueue.main.async { Self.disableTypeSelect(from: view) }
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        DispatchQueue.main.async { Self.disableTypeSelect(from: nsView) }
    }

    private static func disableTypeSelect(from view: NSView) {
        var current: NSView? = view
        while let node = current {
            if let outline = findOutline(in: node) {
                outline.allowsTypeSelect = false
                return
            }
            current = node.superview
        }
    }

    private static func findOutline(in view: NSView) -> NSOutlineView? {
        if let outline = view as? NSOutlineView { return outline }
        for child in view.subviews {
            if let outline = findOutline(in: child) { return outline }
        }
        return nil
    }
}

private struct SidebarButton: View {
    let tab: PreferencesTab
    let isSelected: Bool
    let action: () -> Void
    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Image(systemName: tab.icon)
                    .frame(width: 20)
                    .font(.system(size: 14))
                    .opacity(isSelected ? 1 : 0.7)
                Text(LocalizedStringKey(tab.title))
                    .font(.system(size: 13))
                Spacer()
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .preferencesSidebarSelectionBackground(isSelected: isSelected, isHovered: isHovered)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(isSelected ? .primary : .secondary)
        .onHover { isHovered = $0 }
    }
}
