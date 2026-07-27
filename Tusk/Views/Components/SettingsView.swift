import SwiftUI

/// Standard macOS settings window — one tab per group, opened with ⌘, from the app
/// menu or the sidebar's gear button.
struct SettingsView: View {
    private enum Tab: Hashable { case general, appearance, notifications }

    @State private var selection: Tab = .general

    var body: some View {
        TabView(selection: $selection) {
            GeneralSettings()
                .tabItem { Label("General", systemImage: "gearshape") }
                .tag(Tab.general)

            AppearanceSettings()
                .tabItem { Label("Appearance", systemImage: "textformat") }
                .tag(Tab.appearance)

            NotificationSettings()
                .tabItem { Label("Notifications", systemImage: "bell") }
                .tag(Tab.notifications)
        }
        .frame(width: 470)
        .frame(minHeight: 300)
    }
}

// MARK: - General

private struct GeneralSettings: View {
    @Environment(\.openWindow) private var openWindow
    @AppStorage("tusk.sidebar.showTableSizes")     private var showTableSizes     = false
    @AppStorage("tusk.session.restoreConnections") private var restoreConnections = true
    @AppStorage("tusk.session.restoreTabs")        private var restoreTabs        = true
    @AppStorage("tusk.dataBrowser.pageSize")       private var dataBrowserPageSize = 1_000

    var body: some View {
        Form {
            Section("Sidebar") {
                Toggle("Show table sizes", isOn: $showTableSizes)
            }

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

    var body: some View {
        Form {
            Section("Sidebar") {
                fontControls(design: $sidebarFontDesign, size: $sidebarFontSize)
            }
            Section("Content") {
                fontControls(design: $contentFontDesign, size: $contentFontSize)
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
