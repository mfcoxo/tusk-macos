import SwiftUI
import UserNotifications

@main
struct TuskApp: App {
    @State private var appState = AppState()
    private let notificationDelegate = QueryNotificationDelegate()

    var body: some Scene {
        // A single Window, not a WindowGroup. There is exactly one AppState — created
        // once here and shared by every window the group would open — so extra
        // windows were mirrors of the same tabs and selection rather than separate
        // workspaces. A group also opens a fresh window per incoming URL, which is
        // what made every tusk:// link spawn one. Tabs inside the window are the
        // app's way of holding several things open.
        Window("Tusk", id: "main") {
            ContentView()
                .environment(appState)
                .frame(minWidth: 900, minHeight: 600)
                .onAppear {
                    UNUserNotificationCenter.current().delegate = notificationDelegate
                }
                .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) { _ in
                    appState.persistSelectedConnection()
                    appState.persistOpenTabs()
                }
                // tusk://open/schema.table?column=value — see AppState+DeepLink.swift
                .onOpenURL { url in
                    NSApp.activate(ignoringOtherApps: true)
                    Task { await appState.openDeepLink(url) }
                }
                .onReceive(NotificationCenter.default.publisher(for: .tuskActivateQueryTab).receive(on: RunLoop.main)) { note in
                    guard let tabID = note.userInfo?["tabID"] as? UUID,
                          let detailTab = appState.openTabs.first(where: {
                              guard case .queryEditor(let qid) = $0.kind else { return false }
                              return appState.queryTabs.first(where: { $0.id == qid })?.id == tabID
                          }) else { return }
                    NSApp.activate(ignoringOtherApps: true)
                    appState.activeDetailTabID = detailTab.id
                }
        }
        // Keep the real title bar: .hiddenTitleBar makes NavigationSplitView render
        // its sidebar as a floating panel over the detail pane. The static "Tusk"
        // title is instead blanked with .navigationTitle("") in SidebarView.
        .windowStyle(.titleBar)
        .windowToolbarStyle(.unified)
        .commands {
            TuskCommands(appState: appState)
        }

        // Standard macOS settings window. Declaring this scene is what puts
        // "Settings…" (⌘,) in the app menu, so TuskCommands no longer supplies one.
        Settings {
            SettingsView()
                .environment(appState)
        }
        // The view sizes itself to the tab that is showing; the window follows it.
        .windowResizability(.contentSize)

        Window("About Tusk", id: "about") {
            AboutView()
        }
        .windowResizability(.contentSize)

        Window("Sponsor Tusk", id: "sponsor") {
            SponsorView()
        }
        .windowResizability(.contentSize)

        Window("Help", id: "help") {
            HelpView()
        }
        .windowResizability(.contentSize)
    }
}

// MARK: - Notification delegate

extension Notification.Name {
    static let tuskActivateQueryTab = Notification.Name("tusk.activateQueryTab")
}

/// Handles taps on query-completion notifications — posts a notification to activate the tab.
final class QueryNotificationDelegate: NSObject, UNUserNotificationCenterDelegate, Sendable {
    func userNotificationCenter(_ center: UNUserNotificationCenter,
                                didReceive response: UNNotificationResponse,
                                withCompletionHandler completionHandler: @escaping () -> Void) {
        defer { completionHandler() }
        guard let tabIDString = response.notification.request.content.userInfo["tabID"] as? String,
              let tabID = UUID(uuidString: tabIDString) else { return }
        NotificationCenter.default.post(name: .tuskActivateQueryTab, object: nil, userInfo: ["tabID": tabID])
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter,
                                willPresent notification: UNNotification,
                                withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        // Don't show banner when app is frontmost — the user can see the result directly
        completionHandler([])
    }
}
