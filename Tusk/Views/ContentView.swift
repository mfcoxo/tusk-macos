import SwiftUI

struct ContentView: View {
    @Environment(AppState.self) private var appState
    @AppStorage("tusk.content.fontSize")   private var contentFontSize   = 13.0
    @AppStorage("tusk.content.fontDesign") private var contentFontDesign: TuskFontDesign = .sansSerif

    @State private var columnVisibility = NavigationSplitViewVisibility.all

    var body: some View {
        @Bindable var appState = appState

        NavigationSplitView(columnVisibility: $columnVisibility) {
            SidebarView(appState: appState)
        } detail: {
            DetailView()
        }
        .navigationSplitViewStyle(.balanced)
        .task { await appState.restoreSession() }
        .sheet(isPresented: $appState.isAddingConnection) {
            AddConnectionSheet(connection: nil)
                .environment(\.font, .system(size: contentFontSize, design: contentFontDesign.design))
        }
        .sheet(item: $appState.editingConnection) { connection in
            AddConnectionSheet(connection: connection)
                .environment(\.font, .system(size: contentFontSize, design: contentFontDesign.design))
        }
        .sheet(isPresented: $appState.isShowingQuickOpen) {
            QuickOpenSheet()
                .environment(\.font, .system(size: contentFontSize, design: contentFontDesign.design))
        }
        .alert(
            "Can't Open Link",
            isPresented: Binding(
                get: { appState.deepLinkError != nil },
                set: { if !$0 { appState.deepLinkError = nil } }
            )
        ) {
            Button("OK", role: .cancel) { appState.deepLinkError = nil }
        } message: {
            Text(appState.deepLinkError ?? "")
        }
    }
}

// MARK: - Detail area

struct DetailView: View {
    @Environment(AppState.self) private var appState
    @AppStorage("tusk.content.fontSize")   private var contentFontSize   = 13.0
    @AppStorage("tusk.content.fontDesign") private var contentFontDesign: TuskFontDesign = .sansSerif
    @AppStorage("tusk.tabs.alwaysShow")    private var alwaysShowTabs    = true

    /// The detail area's size as of the last tab switch. Inactive tabs are held at
    /// this size so a divider drag re-lays-out only the visible tab. See `activeContent`.
    @State private var frozenTabSize: CGSize = .zero

    var body: some View {
        VStack(spacing: 0) {
            if alwaysShowTabs || appState.openTabs.count > 1 {
                DetailTabBar()
                Divider()
            }
            activeContent
        }
        .environment(\.font, .system(size: contentFontSize, design: contentFontDesign.design))
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onChange(of: appState.activeDetailTabID) {
            // Resign AppKit first responder (e.g. NSTextView in SQLTextEditor) when
            // switching tabs so hidden editors don't continue receiving keyboard input.
            NSApp.keyWindow?.makeFirstResponder(nil)
        }
    }

    @ViewBuilder
    private var activeContent: some View {
        if appState.openTabs.isEmpty {
            WelcomeView()
        } else {
            GeometryReader { geo in
                // Every tab stays mounted so its state and scroll position survive a
                // switch. But only the visible tab follows the live size — the rest are
                // held at the size from the last switch, so dragging the divider
                // re-lays-out one tab instead of every open tab at once. That per-tab
                // relayout is what made resizing sluggish with several tabs open.
                let inactiveSize = frozenTabSize == .zero ? geo.size : frozenTabSize
                ZStack {
                    ForEach(appState.openTabs) { tab in
                        let isActive = tab.id == appState.activeDetailTabID
                        tabContent(for: tab)
                            .frame(
                                width:  isActive ? geo.size.width  : inactiveSize.width,
                                height: isActive ? geo.size.height : inactiveSize.height
                            )
                            .opacity(isActive ? 1 : 0)
                            .allowsHitTesting(isActive)
                            .accessibilityHidden(!isActive)
                    }
                }
                .frame(width: geo.size.width, height: geo.size.height, alignment: .topLeading)
                // Refresh the held size only on a switch, never mid-drag — that is what
                // keeps the idle tabs still while the divider moves.
                .onChange(of: appState.activeDetailTabID) { frozenTabSize = geo.size }
                .onAppear { frozenTabSize = geo.size }
            }
        }
    }

    @ViewBuilder
    private func tabContent(for tab: DetailTab) -> some View {
        switch tab.kind {
        case .table(let connID, let schema, let tableName):
            tableDetail(connectionID: connID, schema: schema, tableName: tableName,
                        initialTab: .data,
                        lockedFilter: appState.tableTabFilters[tab.id],
                        onClearLockedFilter: { appState.clearTableTabFilter(tab.id) })
        case .activityMonitor(let connID):
            if let client = appState.clients[connID],
               let connection = appState.connections.first(where: { $0.id == connID }) {
                ActivityMonitorView(client: client, connection: connection)
            }
        case .role(let connID, let roleName):
            if let client = appState.clients[connID],
               let connection = appState.connections.first(where: { $0.id == connID }) {
                RoleDetailView(connectionID: connID, roleName: roleName, client: client, connection: connection)
            }
        case .queryEditor(let queryTabID):
            if let queryTab = appState.queryTabs.first(where: { $0.id == queryTabID }) {
                let client = queryTab.connectionID.flatMap { appState.clients[$0] }
                QueryEditorView(tab: queryTab, client: client)
            }
        case .enumType(let connID, let schema, let enumName):
            if let client = appState.clients[connID],
               let connection = appState.connections.first(where: { $0.id == connID }) {
                EnumDetailView(schema: schema, enumName: enumName, client: client, connection: connection)
            }
        case .sequence(let connID, let schema, let sequenceName):
            if let client = appState.clients[connID],
               let connection = appState.connections.first(where: { $0.id == connID }) {
                SequenceDetailView(schema: schema, sequenceName: sequenceName, client: client, connection: connection)
            }
        case .function(let connID, _, _, let oid):
            if let client = appState.clients[connID],
               let connection = appState.connections.first(where: { $0.id == connID }) {
                FunctionDetailView(oid: oid, client: client, connection: connection)
            }
        }
    }

    /// Shared by the plain and link-filtered table tabs — both resolve the same
    /// client, view-ness and read-only flags, and show the same placeholder while
    /// the connection is still coming up.
    @ViewBuilder
    private func tableDetail(
        connectionID: UUID,
        schema: String,
        tableName: String,
        initialTab: TableDetailView.Tab,
        lockedFilter: LockedFilter?,
        onClearLockedFilter: @escaping () -> Void
    ) -> some View {
        if let client = appState.clients[connectionID] {
            let isView = appState.schemaTables[connectionID]?
                .first(where: { $0.schema == schema && $0.name == tableName })?.type == .view
            let isReadOnly = appState.connections.first(where: { $0.id == connectionID })?.isReadOnly ?? false
            TableDetailView(
                client: client,
                connectionID: connectionID,
                schemaName: schema,
                tableName: tableName,
                isView: isView,
                isReadOnly: isReadOnly,
                initialTab: initialTab,
                lockedFilter: lockedFilter,
                onClearLockedFilter: onClearLockedFilter
            )
        } else {
            VStack(spacing: 12) {
                ProgressView()
                Text("Connecting…")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}

// MARK: - Tab bar

private struct DetailTabBar: View {
    @Environment(AppState.self) private var appState

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 0) {
                ForEach(appState.openTabs) { tab in
                    DetailTabItem(tab: tab)
                    Divider().frame(height: 34)
                }
            }
        }
        .frame(height: 34)
        .background(.bar)
    }
}

private struct DetailTabItem: View {
    @Environment(AppState.self) private var appState
    let tab: DetailTab

    var isActive: Bool { appState.activeDetailTabID == tab.id }

    /// Single scan of queryTabs — reused by resolvedTitle, tooltip, and connectionColor.
    private var queryTab: QueryTab? {
        guard case .queryEditor(let qid) = tab.kind else { return nil }
        return appState.queryTabs.first(where: { $0.id == qid })
    }

    /// Single scan of connections — reused by connectionColor for both tab kinds.
    private func connection(for connID: UUID) -> Connection? {
        appState.connections.first(where: { $0.id == connID })
    }

    var resolvedTitle: String { queryTab?.title ?? tab.title }

    var tooltip: String { queryTab?.sourceURL?.path ?? "" }

    var connectionColor: Color? {
        // Query editors carry their connection on the QueryTab; every other kind
        // knows its own.
        guard let connID = tab.kind.connectionID ?? queryTab?.connectionID else { return nil }
        return connection(for: connID)?.color.color
    }

    var body: some View {
        // Use a Button for tab activation so it doesn't compete with the
        // close button the way .onTapGesture does on macOS.
        Button {
            appState.activateDetailTab(tab)
        } label: {
            HStack(spacing: 5) {
                if let color = connectionColor {
                    Circle()
                        .fill(color)
                        .frame(width: 6, height: 6)
                }
                Image(systemName: tab.icon)
                    .font(.caption)
                    .foregroundStyle(isActive ? .primary : .secondary)
                Text(resolvedTitle)
                    .lineLimit(1)
                    .foregroundStyle(isActive ? .primary : .secondary)
                // Reserve space so the title doesn't shift when close button overlaps
                Color.clear.frame(width: 22)
            }
            .padding(.horizontal, 10)
            .frame(height: 34)
            .background(isActive ? Color(nsColor: .windowBackgroundColor) : .clear)
            .overlay(alignment: .bottom) {
                if isActive {
                    Rectangle()
                        .fill(Color.accentColor)
                        .frame(height: 2)
                }
            }
            // Without this a plain button only hit-tests its text, leaving the
            // padding above and below the label dead.
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(tooltip)
        // Close button overlaid at full tab height — always wins hit-testing
        .overlay(alignment: .trailing) {
            Button {
                appState.closeDetailTab(tab.id)
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 9, weight: .medium))
                    .foregroundStyle(.tertiary)
                    .frame(width: 28, height: 34)
            }
            .buttonStyle(.plain)
            .help("Close tab")
        }
        .overlay { MiddleClickCatcher { appState.closeDetailTab(tab.id) } }
    }
}

// MARK: - Middle click

/// SwiftUI has no middle-click gesture. This overlay claims auxiliary-button events
/// only — `hitTest` returns nil for everything else, so ordinary clicks fall straight
/// through to the tab button and its close button underneath.
private struct MiddleClickCatcher: NSViewRepresentable {
    let action: () -> Void

    func makeNSView(context: Context) -> NSView { CatcherView(action: action) }

    func updateNSView(_ nsView: NSView, context: Context) {
        (nsView as? CatcherView)?.action = action
    }

    private final class CatcherView: NSView {
        var action: () -> Void

        init(action: @escaping () -> Void) {
            self.action = action
            super.init(frame: .zero)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

        override func hitTest(_ point: NSPoint) -> NSView? {
            switch NSApp.currentEvent?.type {
            case .otherMouseDown, .otherMouseUp, .otherMouseDragged:
                return super.hitTest(point)
            default:
                return nil
            }
        }

        override func otherMouseUp(with event: NSEvent) {
            // Button 2 is the middle button; leave 3 and 4 (back/forward) alone.
            guard event.buttonNumber == 2 else {
                super.otherMouseUp(with: event)
                return
            }
            action()
        }
    }
}
