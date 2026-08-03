import SwiftUI

/// Standard macOS settings window — one tab per group, opened with ⌘, from the app
/// menu or the sidebar's gear button.
///
/// The window takes the height of the tab that is showing rather than one height for
/// all of them, so a two-line tab isn't padded out to fit the longest one and the
/// longest one isn't cramped.
struct SettingsView: View {
    private enum Tab: Hashable { case general, appearance, sidebar, notifications }

    @State private var selection: Tab = .general
    /// The height each tab would like, filled in as that tab is first laid out.
    @State private var naturalHeights: [Tab: CGFloat] = [:]
    @State private var height: CGFloat = Self.defaultHeight

    /// Used until the first tab has measured itself.
    private static let defaultHeight: CGFloat = 300
    /// Floor keeps a short tab from looking like a mistake; ceiling keeps a long one
    /// on the screen — past it the tab scrolls.
    private static let minHeight: CGFloat = 120
    private static let maxHeight: CGFloat = 620
    /// A tab's natural height lands on a half point often enough (421.5pt for
    /// Appearance) that rounding it down would leave the form half a point short of
    /// its content and raise a scroll bar over an otherwise perfectly fitting tab.
    private static let heightTolerance: CGFloat = 1

    var body: some View {
        TabView(selection: $selection) {
            fitted(.general) { GeneralSettings() }
                .tabItem { Label("General", systemImage: "gearshape") }
                .tag(Tab.general)

            fitted(.appearance) { AppearanceSettings() }
                .tabItem { Label("Appearance", systemImage: "textformat") }
                .tag(Tab.appearance)

            fitted(.sidebar) { SidebarSettings() }
                .tabItem { Label("Sidebar", systemImage: "sidebar.left") }
                .tag(Tab.sidebar)

            fitted(.notifications) { NotificationSettings() }
                .tabItem { Label("Notifications", systemImage: "bell") }
                .tag(Tab.notifications)
        }
        .frame(width: 470)
        .onChange(of: naturalHeights) { _, _ in fitToSelectedTab() }
        .onChange(of: selection) { _, _ in fitToSelectedTab() }
    }

    /// Sizes a tab to `height` and reports back the height it would rather have.
    ///
    /// The height goes on the tab's content, not on the TabView, so the tab bar's own
    /// chrome is added on top of it instead of eaten out of it. `fixedSize` keeps the
    /// form at its natural height whatever the window offers, which is both what gets
    /// measured — the measurement can't chase the height it feeds — and what makes the
    /// scroll view earn its keep on the rare tab taller than `maxHeight`.
    private func fitted<Content: View>(_ tab: Tab, @ViewBuilder content: () -> Content) -> some View {
        ScrollView(.vertical) {
            content()
                .fixedSize(horizontal: false, vertical: true)
                .background {
                    GeometryReader { proxy in
                        Color.clear.onChange(of: proxy.size.height, initial: true) { _, natural in
                            naturalHeights[tab] = natural
                        }
                    }
                }
        }
        .scrollBounceBehavior(.basedOnSize)
        .frame(height: height)
    }

    /// Only follows a tab once it has reported a height, so opening a tab for the first
    /// time resizes straight to its size instead of by way of a placeholder one.
    private func fitToSelectedTab() {
        guard let natural = naturalHeights[selection] else { return }
        let wanted = (natural + Self.heightTolerance).rounded(.up)
        height = min(max(wanted, Self.minHeight), Self.maxHeight)
    }
}

// MARK: - General

private struct GeneralSettings: View {
    @Environment(\.openWindow) private var openWindow
    @AppStorage("tusk.session.restoreConnections") private var restoreConnections = true
    @AppStorage("tusk.session.restoreTabs")        private var restoreTabs        = true
    @AppStorage("tusk.dataBrowser.pageSize")       private var dataBrowserPageSize = 1_000
    @AppStorage("tusk.dataBrowser.filterAsYouType")       private var filterAsYouType       = true
    @AppStorage("tusk.dataBrowser.allowAllColumnsFilter") private var allowAllColumnsFilter = true

    var body: some View {
        Form {
            Section("Startup") {
                Toggle("Reconnect on launch", isOn: $restoreConnections)
                Text("Reopens the connections that were live when Tusk last closed, on the database each one was browsing. Connections you disconnected stay closed.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                Toggle("Reopen tabs on launch", isOn: $restoreTabs)
                Text("Restores the tabs that were open, including the text in each query editor. Tabs on a connection that doesn't come back are reopened if you connect to it later.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Section("Data Browser") {
                Picker("Rows per page", selection: $dataBrowserPageSize) {
                    Text("50").tag(50)
                    Text("100").tag(100)
                    Text("500").tag(500)
                    Text("1 000").tag(1_000)
                    Text("5 000").tag(5_000)
                }

                Toggle("Filter as you type", isOn: $filterAsYouType)
                Text("Runs the filter shortly after you stop typing. On a large table every pause starts another query, and the one already running keeps the connection to itself until it finishes. Turn this off to filter only when you press Return.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                Toggle("Offer “All columns” filtering", isOn: $allowAllColumnsFilter)
                Text("Filtering every column at once casts the whole row to text, which no index can answer — PostgreSQL reads the table end to end. Turn this off to always filter one named column.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Section {
                Button("Sponsor Tusk…") { openWindow(id: "sponsor") }
            }
        }
        .formStyle(.grouped)
    }
}

// MARK: - Appearance

private struct AppearanceSettings: View {
    @AppStorage("tusk.sidebar.fontSize")   private var sidebarFontSize   = 13.0
    @AppStorage("tusk.sidebar.fontDesign") private var sidebarFontDesign: TuskFontDesign = .sansSerif
    @AppStorage("tusk.content.fontSize")   private var contentFontSize   = 13.0
    @AppStorage("tusk.content.fontDesign") private var contentFontDesign: TuskFontDesign = .sansSerif
    @AppStorage("tusk.tabs.alwaysShow")    private var alwaysShowTabs    = true

    var body: some View {
        Form {
            Section("Sidebar") {
                fontControls(design: $sidebarFontDesign, size: $sidebarFontSize)
            }
            Section("Content") {
                fontControls(design: $contentFontDesign, size: $contentFontSize)
            }
            Section("Tabs") {
                Toggle("Always show the tab bar", isOn: $alwaysShowTabs)
                Text("When the tab bar is visible the table's own title row is hidden, since the tab already names it.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .formStyle(.grouped)
    }

    @ViewBuilder
    private func fontControls(design: Binding<TuskFontDesign>, size: Binding<Double>) -> some View {
        // Each option is rendered in its own typeface so the choice is visible.
        HStack(spacing: 4) {
            ForEach(TuskFontDesign.allCases, id: \.self) { option in
                let isSelected = design.wrappedValue == option
                Button { design.wrappedValue = option } label: {
                    Text(option.label)
                        .font(.system(size: 12, design: option.design))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 4)
                        .background(
                            isSelected ? Color(nsColor: .selectedControlColor) : Color(nsColor: .controlColor),
                            in: RoundedRectangle(cornerRadius: 5)
                        )
                        .foregroundStyle(isSelected ? .primary : .secondary)
                }
                .buttonStyle(.plain)
            }
        }

        LabeledContent("Size") {
            HStack(spacing: 8) {
                Slider(value: size, in: 11...17, step: 1)
                Text("\(Int(size.wrappedValue))pt")
                    .monospacedDigit()
                    .frame(width: 32, alignment: .trailing)
                    .foregroundStyle(.secondary)
            }
        }
    }
}

// MARK: - Sidebar

private struct SidebarSettings: View {
    @AppStorage("tusk.sidebar.showTableSizes")    private var showTableSizes    = false
    @AppStorage("tusk.sidebar.showFileExplorer")  private var showFileExplorer  = true
    @AppStorage("tusk.sidebar.showUsersAndRoles") private var showUsersAndRoles = true

    var body: some View {
        Form {
            Section("Show") {
                Toggle("Table sizes", isOn: $showTableSizes)
                Toggle("File explorer", isOn: $showFileExplorer)
                Toggle("Users & Roles", isOn: $showUsersAndRoles)
            }

            Section("Hidden schemas") {
                Text("Right-click a schema to hide it; restore from the connection's menu.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .formStyle(.grouped)
    }
}

// MARK: - Notifications

private struct NotificationSettings: View {
    @AppStorage("tusk.notifications.queryThreshold") private var queryNotifyThreshold = 5

    var body: some View {
        Form {
            Section {
                Picker("Notify after query", selection: $queryNotifyThreshold) {
                    Text("Never").tag(-1)
                    Text("2 s").tag(2)
                    Text("5 s").tag(5)
                    Text("10 s").tag(10)
                    Text("30 s").tag(30)
                }
            } footer: {
                Text("A notification is posted when a query finishes and Tusk is not frontmost.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }
}
