import SwiftUI

struct WelcomeView: View {
    @Environment(AppState.self) private var appState
    @Environment(\.openWindow) private var openWindow
    @AppStorage("tusk.content.fontSize")   private var contentFontSize   = 13.0
    @AppStorage("tusk.content.fontDesign") private var contentFontDesign: TuskFontDesign = .sansSerif

    var body: some View {
        VStack(spacing: 24) {
            Image(nsImage: NSImage(named: "AppIcon") ?? NSImage())
                .resizable()
                .scaledToFit()
                .frame(width: 120, height: 120)

            VStack(spacing: 8) {
                Text("Welcome to Tusk")
                    .font(.system(size: contentFontSize + 14, weight: .semibold, design: contentFontDesign.design))

                VStack(spacing: 4) {
                    Text("Native macOS client for PostgreSQL.")
                        .foregroundStyle(.secondary)

                    Text("Zero-telemetry. Privacy-focused.")
                        .foregroundStyle(.tertiary)

                    Text("Minimal. Powerful.")
                        .foregroundStyle(.tertiary)
                }
            }

            if appState.connections.isEmpty {
                Button("Add your first connection") {
                    appState.isAddingConnection = true
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
            } else if !appState.clients.isEmpty {
                Text("Click any table in the sidebar to browse its data and schema.")
                    .foregroundStyle(.secondary)
                    .font(.system(size: contentFontSize, design: contentFontDesign.design))

                VStack(spacing: 8) {
                    shortcutRow("⌘T", "New query tab")
                    shortcutRow("⌘↵", "Run query")
                    shortcutRow("⇧⌘↵", "Run current query")
                    shortcutRow("⌘W", "Close tab")
                    shortcutRow("⌘[ / ⌘]", "Previous / next tab")
                }
                .padding(.top, 8)
            } else {
                Text("Select a connection in the sidebar to get started.")
                    .foregroundStyle(.secondary)
                    .font(.system(size: contentFontSize, design: contentFontDesign.design))

                VStack(spacing: 8) {
                    shortcutRow("⇧⌘N", "New connection")
                    shortcutRow("⌘T", "New query tab")
                    shortcutRow("⌘↵", "Run query")
                    shortcutRow("⇧⌘↵", "Run current query")
                    shortcutRow("⌘W", "Close tab")
                    shortcutRow("⌘[ / ⌘]", "Previous / next tab")
                }
                .padding(.top, 8)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(.background)
        .overlay(alignment: .bottom) {
            HStack(spacing: 16) {
                Button("Help…") { openWindow(id: "help") }
                Button("Sponsor Tusk") { openWindow(id: "sponsor") }
            }
            .buttonStyle(.plain)
            .font(.caption)
            .foregroundStyle(.tertiary)
            .padding(.bottom, 16)
        }
    }

    private func shortcutRow(_ key: String, _ label: String) -> some View {
        HStack(spacing: 12) {
            Text(key)
                .font(.system(size: contentFontSize - 1, weight: .medium, design: .monospaced))
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(.quaternary, in: RoundedRectangle(cornerRadius: 5))
                .frame(width: contentFontSize * 7, alignment: .center)
            Text(label)
                .font(.system(size: contentFontSize, design: contentFontDesign.design))
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(width: contentFontSize * 21)
    }
}
