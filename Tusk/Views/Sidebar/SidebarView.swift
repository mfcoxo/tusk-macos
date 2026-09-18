import SwiftUI

struct SidebarView: View {
    @Bindable var appState: AppState
    @Environment(\.openSettings) private var openSettings
    @AppStorage("tusk.sidebar.fontSize")         private var sidebarFontSize    = 13.0
    @AppStorage("tusk.sidebar.fontDesign")       private var sidebarFontDesign: TuskFontDesign = .sansSerif
    @AppStorage("tusk.sidebar.showTableSizes")   private var showTableSizes     = false
    @AppStorage("tusk.sidebar.showFileExplorer") private var showFileExplorer   = true
    @State private var filterText: String = ""

    var body: some View {
        // The split view is kept in both states rather than collapsing to a bare
        // pane. NSSplitView contributes the sidebar's top inset, so dropping it
        // shifted the filter bar up against the title bar.
        VSplitView {
            // Top — connections + schema tree
            schemaPane

            // Bottom — file explorer
            if showFileExplorer {
                FileExplorerView()
                    .frame(minHeight: 120)
                    .splitViewAutosaveName("tusk.sidebar.split")
                    .environment(\.font, .system(size: sidebarFontSize, design: sidebarFontDesign.design))
            }
        }
        .onChange(of: showTableSizes) { _, enabled in
            guard enabled else { return }
            for connection in appState.connections where appState.isConnected(connection) {
                Task { await appState.loadTableSizes(for: connection) }
            }
        }
        .sheet(item: $appState.createTableTarget) { target in
            if let client = appState.clients[target.connectionID],
               let connection = appState.connections.first(where: { $0.id == target.connectionID }) {
                CreateTableSheet(schemaName: target.schema, client: client) {
                    try? await appState.refreshSchema(for: connection)
                }
            } else {
                VStack(spacing: 12) {
                    Text("Connection unavailable")
                        .font(.headline)
                    Button("Dismiss") { appState.createTableTarget = nil }
                }
                .frame(width: 280, height: 100)
            }
        }
        // Empty rather than absent: with no title at all macOS falls back to the app
        // name, which is the redundant "Tusk" we are trying to get rid of.
        .navigationTitle("")
        .toolbar {
            ToolbarItem(placement: .automatic) {
                Button {
                    openSettings()
                } label: {
                    Image(systemName: "gearshape")
                }
                .help("Settings")
            }
            ToolbarItem(placement: .primaryAction) {
                Menu {
                    Button("New Connection…") {
                        appState.isAddingConnection = true
                    }
                    Button("Import from .pgpass…") {
                        appState.isImportingPgpass = true
                    }
                } label: {
                    Image(systemName: "plus")
                }
                .menuIndicator(.hidden)
                .help("Add connection")
            }
        }
        .sheet(isPresented: $appState.isImportingPgpass) {
            ImportPgpassSheet()
        }
    }

    // MARK: - Schema pane

    /// Connection filter + schema tree. Extracted so it can render either as the
    /// top pane of the split view or, when the file explorer is hidden, on its own.
    private var schemaPane: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(.tertiary)
                    .font(.system(size: sidebarFontSize - 1))
                TextField("Filter…", text: $filterText)
                    .textFieldStyle(.plain)
                    .font(.system(size: sidebarFontSize, design: sidebarFontDesign.design))
                if !filterText.isEmpty {
                    Button {
                        filterText = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.tertiary)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(.bar)
            Divider()
            List(selection: Binding(
                get: { appState.selectedSidebarItem },
                set: { newItem in
                    appState.selectedSidebarItem = newItem
                    if let item = newItem,
                       case .table(let cid, let schema, let name) = item {
                        appState.openOrActivateTableTab(
                            connectionID: cid,
                            schema: schema,
                            tableName: name
                        )
                    }
                }
            )) {
                ForEach(appState.connections) { connection in
                    ConnectionSection(connection: connection, filterText: filterText)
                }
            }
            .listStyle(.sidebar)
            .environment(\.font, .system(size: sidebarFontSize, design: sidebarFontDesign.design))
            // Row height under `.sidebar` comes from NSTableView.rowSizeStyle, which
            // SwiftUI takes from this value — it defaults to the system-wide sidebar
            // icon size, so a machine set to Large gets 40pt rows. .small is 24pt.
            // This is the only lever that works: `defaultMinListRowHeight`, controlSize
            // and vertical listRowInsets are all no-ops under this list style, and
            // a .frame(height:) on the content can only ever make a row taller.
            .environment(\.sidebarRowSize, .small)
        }
        .frame(minHeight: 120)
        .onChange(of: appState.clients.count) { _, _ in
            filterText = ""
        }
        .onChange(of: appState.selectedConnectionID) { _, _ in
            filterText = ""
        }
    }
}

// MARK: - Per-connection section

private struct ConnectionSection: View {
    @Environment(AppState.self) private var appState
    @AppStorage("tusk.sidebar.showUsersAndRoles") private var showUsersAndRoles = true
    let connection: Connection
    var filterText: String = ""

    private typealias SchemaGroupEntry = (id: String, name: String, tables: [TableInfo], views: [TableInfo], enums: [EnumInfo], sequences: [SequenceInfo], functions: [FunctionInfo], onlyTables: Bool)

    /// Cached result of the expensive grouping+sorting step.
    /// Populated by .onChange(of: schemaStamp, initial: true) — empty until first appear.
    @State private var cachedGrouped: [SchemaGroupEntry] = []
    /// Debounced copy of filterText — updated 250 ms after the last keystroke (#211)
    @State private var debouncedFilter: String = ""
    @State private var filterDebounceTask: Task<Void, Never>? = nil

    var isConnected: Bool { appState.isConnected(connection) }

    /// A hash of the connection-specific schema data. Changing this value tells
    /// .task(id:) to recompute cachedGrouped without re-running on every AppState mutation.
    private var schemaStamp: Int {
        var hasher = Hasher()
        hasher.combine(appState.schemaTables[connection.id] ?? [])
        hasher.combine(appState.schemaEnums[connection.id] ?? [])
        hasher.combine(appState.schemaSequences[connection.id] ?? [])
        hasher.combine(appState.schemaFunctions[connection.id] ?? [])
        hasher.combine(Array(appState.schemaNamesCache[connection.id] ?? []).sorted())
        return hasher.finalize()
    }

    /// Builds the full grouped+sorted list without applying the filter.
    /// This is the expensive step; results are cached in cachedGrouped.
    private func computeGrouped() -> [SchemaGroupEntry] {
        let all      = appState.schemaTables[connection.id] ?? []
        let allEnums = appState.schemaEnums[connection.id] ?? []
        let allSeqs  = appState.schemaSequences[connection.id] ?? []
        let allFuncs = appState.schemaFunctions[connection.id] ?? []
        let allSchemas = Set(all.map { $0.schema })
            .union(allEnums.map { $0.schema })
            .union(allSeqs.map  { $0.schema })
            .union(allFuncs.map { $0.schema })
            .union(appState.schemaNamesCache[connection.id] ?? [])
        let uniqueSchemas = allSchemas.sorted {
            if $0 == "public" { return true }
            if $1 == "public" { return false }
            return $0 < $1
        }
        let tablesBySchema = Dictionary(grouping: all.filter { $0.type == .table }, by: { $0.schema })
        let viewsBySchema  = Dictionary(grouping: all.filter { $0.type == .view },  by: { $0.schema })
        let enumsBySchema  = Dictionary(grouping: allEnums, by: { $0.schema })
        let seqsBySchema   = Dictionary(grouping: allSeqs,  by: { $0.schema })
        let funcsBySchema  = Dictionary(grouping: allFuncs, by: { $0.schema })

        return uniqueSchemas.map { schema in
            let tables = tablesBySchema[schema] ?? []
            let views  = viewsBySchema[schema]  ?? []
            let enums  = enumsBySchema[schema]  ?? []
            let seqs   = seqsBySchema[schema]   ?? []
            let funcs  = funcsBySchema[schema]  ?? []
            // onlyTables computed from unfiltered data so it doesn't flip when
            // a search filter removes views/enums/etc. from the result set.
            let onlyTablesFlag = !tables.isEmpty && views.isEmpty && enums.isEmpty && seqs.isEmpty && funcs.isEmpty
            return (
                id: "\(connection.id)-\(schema)", name: schema,
                tables: tables, views: views, enums: enums, sequences: seqs, functions: funcs,
                onlyTables: onlyTablesFlag
            )
        }
    }

    /// All schemas, public first then alphabetical. When `debouncedFilter` is non-empty,
    /// each schema's object arrays are narrowed and empty schemas are omitted.
    /// Uses cachedGrouped for the expensive grouping step; filtering is a cheap second pass.
    private var schemas: [SchemaGroupEntry] {
        // Hidden schemas stay hidden even while filtering — the point is to get them
        // out of the way permanently.
        let grouped = cachedGrouped.filter { !connection.hiddenSchemas.contains($0.name) }
        let filter  = debouncedFilter.lowercased()

        func matches(_ name: String) -> Bool { filter.isEmpty || name.lowercased().contains(filter) }

        let rows: [SchemaGroupEntry] = grouped.map { e in
            (
                id: e.id, name: e.name,
                tables:    e.tables.filter    { matches($0.name) },
                views:     e.views.filter     { matches($0.name) },
                enums:     e.enums.filter     { matches($0.name) },
                sequences: e.sequences.filter { matches($0.name) },
                functions: e.functions.filter { matches($0.signature) },
                onlyTables: e.onlyTables
            )
        }

        if filter.isEmpty { return rows }
        return rows.filter {
            $0.name.lowercased().contains(filter) ||
            !$0.tables.isEmpty || !$0.views.isEmpty ||
            !$0.enums.isEmpty  || !$0.sequences.isEmpty || !$0.functions.isEmpty
        }
    }

    var body: some View {
        Section {
            if isConnected {
                if showUsersAndRoles {
                    UsersAndRolesSection(connection: connection)
                }
                ForEach(schemas, id: \.id) { schema in
                    SchemaRow(
                        schema: schema.name,
                        tables: schema.tables,
                        views: schema.views,
                        enums: schema.enums,
                        sequences: schema.sequences,
                        functions: schema.functions,
                        onlyTables: schema.onlyTables,
                        connection: connection,
                        tableSizes: appState.schemaTableSizes[connection.id] ?? [:]
                    )
                }
            }
        } header: {
            ConnectionHeader(connection: connection)
        }
        .onChange(of: schemaStamp, initial: true) { _, _ in
            cachedGrouped = computeGrouped()
        }
        .onAppear { debouncedFilter = filterText }
        .onChange(of: filterText) { _, newValue in
            // Debounce the filter to avoid re-filtering on every keystroke (#211)
            filterDebounceTask?.cancel()
            filterDebounceTask = Task {
                try? await Task.sleep(for: .milliseconds(250))
                guard !Task.isCancelled else { return }
                debouncedFilter = newValue
            }
        }
    }
}

// MARK: - Schema row (public auto-expanded)

private struct SchemaRow: View {
    let schema: String
    let tables: [TableInfo]
    let views: [TableInfo]
    let enums: [EnumInfo]
    let sequences: [SequenceInfo]
    let functions: [FunctionInfo]
    /// Pre-computed from unfiltered data so it doesn't flip during search.
    let onlyTables: Bool
    let connection: Connection
    var tableSizes: [String: TableSizeInfo] = [:]

    @Environment(AppState.self) private var appState
    @AppStorage("tusk.sidebar.fontSize")      private var sidebarFontSize    = 13.0
    @AppStorage("tusk.sidebar.fontDesign")    private var sidebarFontDesign: TuskFontDesign = .sansSerif
    @AppStorage("tusk.sidebar.showTableSizes") private var showTableSizes    = false
    @State private var isExpanded: Bool
    @State private var tablesExpanded: Bool = false
    @State private var viewsExpanded: Bool = false
    @State private var enumsExpanded: Bool = false
    @State private var sequencesExpanded: Bool = false
    @State private var functionsExpanded: Bool = false
    @State private var showingColorPopover: Bool = false

    init(schema: String, tables: [TableInfo], views: [TableInfo], enums: [EnumInfo], sequences: [SequenceInfo], functions: [FunctionInfo], onlyTables: Bool, connection: Connection, tableSizes: [String: TableSizeInfo] = [:]) {
        self.schema = schema
        self.tables = tables
        self.views = views
        self.enums = enums
        self.sequences = sequences
        self.functions = functions
        self.onlyTables = onlyTables
        self.connection = connection
        self.tableSizes = tableSizes
        _isExpanded = State(initialValue: false)
    }

    var isEmpty: Bool { tables.isEmpty && views.isEmpty && enums.isEmpty && sequences.isEmpty && functions.isEmpty }

    /// System schemas are visually de-emphasised.
    var isSystemSchema: Bool {
        let systemNames: Set<String> = ["pg_catalog", "information_schema", "pg_toast"]
        return systemNames.contains(schema) ||
               schema.hasPrefix("pg_toast_") ||
               schema.hasPrefix("pg_temp_")
    }

    var body: some View {
        DisclosureGroup(isExpanded: $isExpanded) {
            if onlyTables {
                // Flatten — no "Tables" wrapper when it's the only category
                tableRows
            } else {
                if !tables.isEmpty {
                    DisclosureGroup(isExpanded: $tablesExpanded) {
                        tableRows
                    } label: {
                        categoryLabel("Tables", icon: "tablecells", count: tables.count)
                            .onTapGesture { tablesExpanded.toggle() }
                            .contextMenu {
                                if appState.isConnected(connection) && !connection.isReadOnly {
                                    Button("New Table…") {
                                        appState.createTableTarget = CreateTableTarget(
                                            schema: schema,
                                            connectionID: connection.id
                                        )
                                    }
                                }
                            }
                    }
                    .animation(nil, value: tablesExpanded)
                }
                if !views.isEmpty {
                    DisclosureGroup(isExpanded: $viewsExpanded) {
                        ForEach(views) { view in
                            Label {
                                Text(view.name)
                                    .font(.system(size: sidebarFontSize, design: sidebarFontDesign.design))
                            } icon: {
                                Image(systemName: "eye")
                            }
                            .sidebarRow()
                            .tag(SidebarItem.table(
                                connectionID: connection.id,
                                schema: view.schema,
                                tableName: view.name
                            ))
                        }
                    } label: {
                        categoryLabel("Views", icon: "eye", count: views.count)
                            .onTapGesture { viewsExpanded.toggle() }
                    }
                    .animation(nil, value: viewsExpanded)
                }
                if !enums.isEmpty {
                    DisclosureGroup(isExpanded: $enumsExpanded) {
                        ForEach(enums) { enumInfo in
                            EnumValueRow(enumInfo: enumInfo, connection: connection)
                        }
                    } label: {
                        categoryLabel("Enums", icon: "list.bullet", count: enums.count)
                            .onTapGesture { enumsExpanded.toggle() }
                    }
                    .animation(nil, value: enumsExpanded)
                }
                if !sequences.isEmpty {
                    DisclosureGroup(isExpanded: $sequencesExpanded) {
                        ForEach(sequences) { seq in
                            Label {
                                Text(seq.name)
                                    .font(.system(size: sidebarFontSize, design: sidebarFontDesign.design))
                            } icon: {
                                Image(systemName: "arrow.clockwise")
                            }
                            .sidebarRow()
                            .onTapGesture { appState.openSequenceTab(for: connection, schema: seq.schema, sequenceName: seq.name) }
                            .contextMenu {
                                Button("Copy Name") { copyToPasteboard(seq.name) }
                                Button("Copy Qualified Name") { copyToPasteboard("\(quoteIdentifier(seq.schema)).\(quoteIdentifier(seq.name))") }
                                if appState.isConnected(connection) && !connection.isReadOnly {
                                    Divider()
                                    Button("Reset to 1…") { resetSequence(seq) }
                                    Button("Drop Sequence…") { dropSequence(seq) }
                                }
                            }
                        }
                    } label: {
                        categoryLabel("Sequences", icon: "arrow.clockwise", count: sequences.count)
                            .onTapGesture { sequencesExpanded.toggle() }
                    }
                    .animation(nil, value: sequencesExpanded)
                }
                if !functions.isEmpty {
                    DisclosureGroup(isExpanded: $functionsExpanded) {
                        ForEach(functions) { fn in
                            Label {
                                Text(fn.signature)
                                    .font(.system(size: sidebarFontSize, design: sidebarFontDesign.design))
                            } icon: {
                                Image(systemName: "function")
                            }
                            .sidebarRow()
                            .onTapGesture { appState.openFunctionTab(for: connection, fn: fn) }
                            .contextMenu {
                                Button("Copy Name") { copyToPasteboard(fn.name) }
                                Button("Copy Signature") { copyToPasteboard(fn.signature) }
                                Button("Copy CREATE OR REPLACE…") { copyFunctionDDL(fn) }
                                if appState.isConnected(connection) && !connection.isReadOnly {
                                    Divider()
                                    Button("Drop Function…") { dropFunction(fn) }
                                }
                            }
                        }
                    } label: {
                        categoryLabel("Functions", icon: "function", count: functions.count)
                            .onTapGesture { functionsExpanded.toggle() }
                    }
                    .animation(nil, value: functionsExpanded)
                }
            }
        } label: {
            HStack(spacing: 6) {
                Text(schema)
                    .font(isEmpty
                          ? .system(size: sidebarFontSize, design: sidebarFontDesign.design).italic()
                          : .system(size: sidebarFontSize, design: sidebarFontDesign.design))
                    .foregroundStyle(isEmpty || isSystemSchema ? AnyShapeStyle(.tertiary) : AnyShapeStyle(.primary))
                if let swatch = connection.color(forSchema: schema) {
                    Circle()
                        .fill(swatch)
                        .frame(width: 7, height: 7)
                }
                Spacer(minLength: 0)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .sidebarRow()
            .contentShape(Rectangle())
            .onTapGesture { isExpanded.toggle() }
            .contextMenu {
                Button("Hide Schema") {
                    var updated = connection
                    updated.hiddenSchemas.insert(schema)
                    appState.updateConnectionSettings(updated)
                }
                .help("Hide from the sidebar; restore from the connection's menu")

                Button("Set Color…") { showingColorPopover = true }
                    .help("Tint this schema's table icons in the tabs and quick-open list")
                if connection.schemaColors[schema] != nil {
                    Button("Clear Color") { clearSchemaColor() }
                }

                if appState.isConnected(connection) && !connection.isReadOnly {
                    Divider()
                    Button("New Table…") {
                        appState.createTableTarget = CreateTableTarget(
                            schema: schema,
                            connectionID: connection.id
                        )
                    }
                    Divider()
                    Button("Rename Schema…") { renameSchema() }
                    Button("Drop Schema…")   { dropSchema() }
                }
            }
            .popover(isPresented: $showingColorPopover, arrowEdge: .trailing) {
                schemaColorPopover
            }
        }
        .animation(nil, value: isExpanded)
    }

    /// Live binding to the schema's tint color. Reading falls back to the connection's
    /// own color so the picker opens on a sensible starting point; writing stores the
    /// pick and persists it, which retints the tabs and quick-open list at once.
    private var schemaColorBinding: Binding<Color> {
        Binding(
            get: { connection.color(forSchema: schema) ?? connection.color.color },
            set: { picked in
                var updated = connection
                updated.schemaColors[schema] = SchemaColor(picked)
                appState.updateConnectionSettings(updated)
            }
        )
    }

    /// The native color picker for a schema, plus a way to clear the tint. Lives in a
    /// popover because a `ColorPicker` control can't sit inside a context menu.
    private var schemaColorPopover: some View {
        VStack(alignment: .leading, spacing: 12) {
            ColorPicker("Schema color", selection: schemaColorBinding, supportsOpacity: false)
            if connection.schemaColors[schema] != nil {
                Button("Clear Color") {
                    clearSchemaColor()
                    showingColorPopover = false
                }
            }
        }
        .padding(14)
        .frame(width: 220)
    }

    private func clearSchemaColor() {
        var updated = connection
        updated.schemaColors.removeValue(forKey: schema)
        appState.updateConnectionSettings(updated)
    }

    // MARK: - Subviews

    @ViewBuilder
    private var tableRows: some View {
        ForEach(tables) { table in
            Label {
                HStack(spacing: 4) {
                    Text(table.name)
                        .font(.system(size: sidebarFontSize, design: sidebarFontDesign.design))
                    if showTableSizes, let info = tableSizes["\(table.schema).\(table.name)"] {
                        Text("\(info.totalSize) · \(info.rowEstimate.formatted()) rows · idx \(info.indexSize)")
                            .font(.system(size: sidebarFontSize - 2, design: sidebarFontDesign.design))
                            .foregroundStyle(.tertiary)
                    }
                }
            } icon: {
                Image(systemName: "tablecells")
            }
            .sidebarRow()
            .tag(SidebarItem.table(
                connectionID: connection.id,
                schema: table.schema,
                tableName: table.name
            ))
            .contextMenu {
                if appState.isConnected(connection) && !connection.isReadOnly {
                    Button("Rename…") { renameTable(table) }
                    Divider()
                    Button("Truncate Table…") { truncateTable(table) }
                    Button("Drop Table…")     { dropTable(table) }
                }
            }
        }
    }

    private func categoryLabel(_ title: String, icon: String, count: Int) -> some View {
        HStack(spacing: 5) {
            Image(systemName: icon)
                .foregroundStyle(.secondary)
                .font(.system(size: sidebarFontSize - 1))
                .frame(width: sidebarFontSize)
            Text(title)
                .font(.system(size: sidebarFontSize, design: sidebarFontDesign.design))
            Spacer()
            Text("\(count)")
                .font(.system(size: sidebarFontSize - 2, design: sidebarFontDesign.design))
                .foregroundStyle(.tertiary)
                .monospacedDigit()
        }
        .frame(maxWidth: .infinity)
        .sidebarRow()
        .contentShape(Rectangle())
    }

    // MARK: - Sequence context menu actions

    private func resetSequence(_ seq: SequenceInfo) {
        guard let client = appState.clients[connection.id] else { return }
        let alert = NSAlert()
        alert.messageText = "Reset \"\(seq.name)\" to 1?"
        alert.informativeText = "The next call to nextval() will return 1."
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Reset")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        Task {
            let regclass = "\(quoteIdentifier(seq.schema)).\(quoteIdentifier(seq.name))".replacingOccurrences(of: "'", with: "''")
            _ = try? await client.query("SELECT setval('\(regclass)', 1, false);")
        }
    }

    private func dropSequence(_ seq: SequenceInfo) {
        guard let client = appState.clients[connection.id] else { return }
        let alert = NSAlert()
        alert.messageText = "Drop Sequence \"\(seq.name)\"?"
        alert.informativeText = "This permanently removes the sequence."
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Drop Sequence")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        Task {
            do {
                _ = try await client.query("DROP SEQUENCE \(quoteIdentifier(seq.schema)).\(quoteIdentifier(seq.name));")
                try? await appState.refreshSchema(for: connection)
            } catch {
                let err = NSAlert()
                err.messageText = "Drop Sequence Failed"
                err.informativeText = error.localizedDescription
                err.alertStyle = .warning
                err.runModal()
            }
        }
    }

    // MARK: - Function context menu actions

    private func copyFunctionDDL(_ fn: FunctionInfo) {
        guard let client = appState.clients[connection.id] else {
            copyToPasteboard("-- client not connected")
            return
        }
        Task {
            let ddl = (try? await client.query("SELECT pg_get_functiondef(\(fn.oid));"))?.rows.first?.first?.displayValue ?? ""
            copyToPasteboard(ddl.isEmpty ? "-- could not fetch definition" : ddl)
        }
    }

    private func dropFunction(_ fn: FunctionInfo) {
        guard let client = appState.clients[connection.id] else { return }
        let kind = fn.isProcedure ? "Procedure" : "Function"
        let alert = NSAlert()
        alert.messageText = "Drop \(kind) \"\(fn.name)\"?"
        alert.informativeText = "This permanently removes the \(kind.lowercased()): \(fn.signature)"
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Drop \(kind)")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        Task {
            do {
                let dropSQL = fn.isProcedure
                    ? "DROP PROCEDURE \(quoteIdentifier(fn.schema)).\(quoteIdentifier(fn.name))(\(fn.identityArgs));"
                    : "DROP FUNCTION \(quoteIdentifier(fn.schema)).\(quoteIdentifier(fn.name))(\(fn.identityArgs));"
                _ = try await client.query(dropSQL)
                try? await appState.refreshSchema(for: connection)
            } catch {
                let err = NSAlert()
                err.messageText = "Drop \(kind) Failed"
                err.informativeText = error.localizedDescription
                err.alertStyle = .warning
                err.runModal()
            }
        }
    }

    // MARK: - Rename schema

    private func renameSchema() {
        guard let client = appState.clients[connection.id] else { return }

        let alert = NSAlert()
        alert.messageText = "Rename Schema \"\(schema)\""
        alert.addButton(withTitle: "Rename")
        alert.addButton(withTitle: "Cancel")

        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 22))
        field.stringValue = schema
        field.selectText(nil)
        alert.accessoryView = field
        alert.window.initialFirstResponder = field

        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let newName = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !newName.isEmpty, newName != schema else { return }

        Task {
            do {
                _ = try await client.query("ALTER SCHEMA \(quoteIdentifier(schema)) RENAME TO \(quoteIdentifier(newName));")
                // Close open tabs whose table was in the renamed schema — their schema name is now stale
                let tabsToClose = appState.openTabs.filter {
                    guard case .table(let cid, let s, _) = $0.kind else { return false }
                    return cid == connection.id && s == schema
                }
                for tab in tabsToClose { appState.closeDetailTab(tab.id) }
                try? await appState.refreshSchema(for: connection)
            } catch {
                let err = NSAlert()
                err.messageText = "Rename Schema Failed"
                err.informativeText = error.localizedDescription
                err.alertStyle = .warning
                err.runModal()
            }
        }
    }

    // MARK: - Drop schema

    private func dropSchema() {
        guard let client = appState.clients[connection.id] else { return }

        let alert = NSAlert()
        alert.messageText = "Drop Schema \"\(schema)\"?"
        alert.informativeText = "This permanently removes the schema. The schema must be empty — use \"Drop with CASCADE\" to also drop all objects inside it."
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Drop Schema")
        alert.addButton(withTitle: "Drop with CASCADE")
        alert.addButton(withTitle: "Cancel")

        let response = alert.runModal()
        guard response != .alertThirdButtonReturn else { return }
        let cascade = response == .alertSecondButtonReturn

        Task {
            do {
                let sql = "DROP SCHEMA \(quoteIdentifier(schema))\(cascade ? " CASCADE" : "");"
                _ = try await client.query(sql)
                // Close any open tabs whose table lives in the dropped schema
                let tabsToClose = appState.openTabs.filter {
                    guard case .table(let cid, let s, _) = $0.kind else { return false }
                    return cid == connection.id && s == schema
                }
                for tab in tabsToClose { appState.closeDetailTab(tab.id) }
                try? await appState.refreshSchema(for: connection)
            } catch {
                let err = NSAlert()
                err.messageText = "Drop Schema Failed"
                err.informativeText = error.localizedDescription
                err.alertStyle = .warning
                err.runModal()
            }
        }
    }

    // MARK: - Rename table

    private func renameTable(_ table: TableInfo) {
        guard let client = appState.clients[connection.id] else { return }

        let alert = NSAlert()
        alert.messageText = "Rename Table \"\(table.name)\""
        alert.addButton(withTitle: "Rename")
        alert.addButton(withTitle: "Cancel")

        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 22))
        field.stringValue = table.name
        field.selectText(nil)
        alert.accessoryView = field
        alert.window.initialFirstResponder = field

        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let newName = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !newName.isEmpty, newName != table.name else { return }

        Task {
            do {
                let sql = "ALTER TABLE \(quoteIdentifier(table.schema)).\(quoteIdentifier(table.name)) RENAME TO \(quoteIdentifier(newName));"
                _ = try await client.query(sql)
                if let old = appState.openTabs.first(where: {
                    guard case .table(let cid, let s, let n) = $0.kind else { return false }
                    return cid == connection.id && s == table.schema && n == table.name
                }) {
                    appState.closeDetailTab(old.id)
                    appState.openOrActivateTableTab(connectionID: connection.id, schema: table.schema, tableName: newName)
                }
                try? await appState.refreshSchema(for: connection)
                if appState.schemaTableSizes[connection.id] != nil {
                    await appState.loadTableSizes(for: connection)
                }
            } catch {
                let err = NSAlert()
                err.messageText = "Rename Failed"
                err.informativeText = error.localizedDescription
                err.alertStyle = .warning
                err.runModal()
            }
        }
    }
    // MARK: - Truncate table

    private func truncateTable(_ table: TableInfo) {
        guard let client = appState.clients[connection.id] else { return }

        let alert = NSAlert()
        alert.messageText = "Truncate Table \"\(table.name)\"?"
        alert.informativeText = "This removes all rows from the table. The table structure is kept. This action cannot be undone."
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Truncate")
        alert.addButton(withTitle: "Cancel")

        let restartCheck = NSButton(checkboxWithTitle: "Restart sequences (RESTART IDENTITY)", target: nil, action: nil)
        restartCheck.frame = NSRect(x: 0, y: 0, width: 300, height: 18)
        restartCheck.state = .off
        alert.accessoryView = restartCheck

        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let restartIdentity = restartCheck.state == .on
        let restartClause = restartIdentity ? " RESTART IDENTITY" : ""
        let sql = "TRUNCATE TABLE \(quoteIdentifier(table.schema)).\(quoteIdentifier(table.name))\(restartClause);"

        Task {
            do {
                _ = try await client.query(sql)
                try? await appState.refreshSchema(for: connection)
                if appState.schemaTableSizes[connection.id] != nil {
                    await appState.loadTableSizes(for: connection)
                }
            } catch {
                let err = NSAlert()
                err.messageText = "Truncate Failed"
                err.informativeText = error.localizedDescription
                err.alertStyle = .warning
                err.runModal()
            }
        }
    }

    // MARK: - Drop table

    private func dropTable(_ table: TableInfo) {
        guard let client = appState.clients[connection.id] else { return }

        Task {
            let refs: [IncomingReference]
            do {
                refs = try await client.incomingReferences(schema: table.schema, table: table.name)
            } catch {
                let err = NSAlert()
                err.messageText = "Could Not Check Dependencies"
                err.informativeText = error.localizedDescription
                err.alertStyle = .warning
                err.runModal()
                return
            }

            let alert = NSAlert()
            alert.messageText = "Drop Table \"\(table.name)\"?"
            alert.alertStyle = .warning

            var hasDependents = false
            if refs.isEmpty {
                alert.informativeText = "This permanently removes the table and all its data. This action cannot be undone."
                alert.addButton(withTitle: "Drop Table")
                alert.addButton(withTitle: "Cancel")
            } else {
                hasDependents = true
                let tableList = Array(Set(refs.map { "\($0.fromSchema).\($0.fromTable)" })).sorted().joined(separator: ", ")
                alert.informativeText = "Table \"\(table.name)\" is referenced by foreign keys in: \(tableList).\n\n\"Drop Table\" will fail unless those constraints are removed first. \"Drop with CASCADE\" also drops all dependent objects — use with care."
                alert.addButton(withTitle: "Drop Table")
                alert.addButton(withTitle: "Drop with CASCADE")
                alert.addButton(withTitle: "Cancel")
            }

            let response = alert.runModal()

            let isCancelled = hasDependents ? response == .alertThirdButtonReturn
                                            : response == .alertSecondButtonReturn
            guard !isCancelled else { return }

            let cascade = hasDependents && response == .alertSecondButtonReturn
            let sql = "DROP TABLE IF EXISTS \(quoteIdentifier(table.schema)).\(quoteIdentifier(table.name))\(cascade ? " CASCADE" : "");"

            do {
                _ = try await client.query(sql)
                if let tab = appState.openTabs.first(where: {
                    guard case .table(let cid, let s, let n) = $0.kind else { return false }
                    return cid == connection.id && s == table.schema && n == table.name
                }) {
                    appState.closeDetailTab(tab.id)
                }
                try? await appState.refreshSchema(for: connection)
                if appState.schemaTableSizes[connection.id] != nil {
                    await appState.loadTableSizes(for: connection)
                }
            } catch {
                let err = NSAlert()
                err.messageText = "Drop Failed"
                err.informativeText = error.localizedDescription
                err.alertStyle = .warning
                err.runModal()
            }
        }
    }
}

// MARK: - Users & Roles sidebar section

private struct UsersAndRolesSection: View {
    @Environment(AppState.self) private var appState
    let connection: Connection

    @AppStorage("tusk.sidebar.fontSize")   private var sidebarFontSize   = 13.0
    @AppStorage("tusk.sidebar.fontDesign") private var sidebarFontDesign: TuskFontDesign = .sansSerif

    @State private var isExpanded = false
    @State private var usersExpanded = false
    @State private var rolesExpanded = false
    @State private var showingCreateRole = false
    @State private var isHovered = false

    private var roles: [RoleInfo] { appState.connectionRoles[connection.id] ?? [] }
    private var users: [RoleInfo] { roles.filter { $0.canLogin } }
    private var roleOnly: [RoleInfo] { roles.filter { !$0.canLogin } }
    private var isLoaded: Bool { appState.connectionRoles[connection.id] != nil }
    private var isSuperuser: Bool { appState.superuserConnections.contains(connection.id) }

    var body: some View {
        DisclosureGroup(isExpanded: $isExpanded) {
            if !isLoaded {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Loading…")
                        .font(.system(size: sidebarFontSize - 1, design: sidebarFontDesign.design))
                        .foregroundStyle(.secondary)
                }
                .padding(.leading, 4)
            } else {
                if !users.isEmpty {
                    DisclosureGroup(isExpanded: $usersExpanded) {
                        ForEach(users) { user in
                            Label {
                                Text(user.name)
                                    .font(.system(size: sidebarFontSize, design: sidebarFontDesign.design))
                            } icon: {
                                Image(systemName: "person")
                            }
                            .sidebarRow()
                            .onTapGesture { appState.openRoleTab(for: connection, roleName: user.name) }
                        }
                    } label: {
                        Text("Users")
                            .font(.system(size: sidebarFontSize, design: sidebarFontDesign.design))
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .sidebarRow()
                            .contentShape(Rectangle())
                            .onTapGesture { usersExpanded.toggle() }
                    }
                    .animation(nil, value: usersExpanded)
                }

                if !roleOnly.isEmpty {
                    DisclosureGroup(isExpanded: $rolesExpanded) {
                        ForEach(roleOnly) { role in
                            Label {
                                Text(role.name)
                                    .font(.system(size: sidebarFontSize, design: sidebarFontDesign.design))
                            } icon: {
                                Image(systemName: "person.2")
                            }
                            .sidebarRow()
                            .onTapGesture { appState.openRoleTab(for: connection, roleName: role.name) }
                        }
                    } label: {
                        Text("Roles")
                            .font(.system(size: sidebarFontSize, design: sidebarFontDesign.design))
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .sidebarRow()
                            .contentShape(Rectangle())
                            .onTapGesture { rolesExpanded.toggle() }
                    }
                    .animation(nil, value: rolesExpanded)
                }

                if users.isEmpty && roleOnly.isEmpty {
                    Text("No roles found")
                        .font(.system(size: sidebarFontSize - 1, design: sidebarFontDesign.design))
                        .foregroundStyle(.tertiary)
                        .padding(.leading, 4)
                }
            }
        } label: {
            HStack(spacing: 0) {
                Label {
                    Text("Users & Roles")
                        .font(.system(size: sidebarFontSize, design: sidebarFontDesign.design))
                } icon: {
                    Image(systemName: "person.2")
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .sidebarRow()
                .contentShape(Rectangle())
                .onTapGesture {
                    isExpanded.toggle()
                    if isExpanded && !isLoaded {
                        Task { await appState.loadRoles(for: connection) }
                    }
                }

                let shouldShowCreate = isSuperuser && !connection.isReadOnly && appState.clients[connection.id] != nil && isHovered
                Button {
                    showingCreateRole = true
                } label: {
                    Image(systemName: "plus")
                        .font(.system(size: sidebarFontSize - 2))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help("Create new user or role")
                .opacity(shouldShowCreate ? 1 : 0)
                .allowsHitTesting(shouldShowCreate)
                .accessibilityHidden(!shouldShowCreate)
            }
            .onHover { isHovered = $0 }
        }
        .animation(nil, value: isExpanded)
        .sheet(isPresented: $showingCreateRole) {
            if let client = appState.clients[connection.id] {
                CreateRoleSheet(client: client, connection: connection) {
                    await appState.loadRoles(for: connection)
                }
            }
        }
    }
}

// MARK: - Per-enum value row (needs own @State to suppress animation)

private struct EnumValueRow: View {
    let enumInfo: EnumInfo
    let connection: Connection

    @Environment(AppState.self) private var appState
    @AppStorage("tusk.sidebar.fontSize")    private var sidebarFontSize   = 13.0
    @AppStorage("tusk.sidebar.fontDesign") private var sidebarFontDesign: TuskFontDesign = .sansSerif
    @State private var isExpanded = false
    @State private var actionError: String? = nil

    var body: some View {
        DisclosureGroup(isExpanded: $isExpanded) {
            ForEach(enumInfo.values, id: \.self) { value in
                Text(value)
                    .font(.system(size: sidebarFontSize - 1, design: sidebarFontDesign.design))
                    .foregroundStyle(.secondary)
                    .padding(.leading, 4)
                    .sidebarRow()
            }
        } label: {
            Label {
                Text(enumInfo.name)
                    .font(.system(size: sidebarFontSize, design: sidebarFontDesign.design))
            } icon: {
                Image(systemName: "list.bullet")
            }
            .sidebarRow()
            .onTapGesture {
                appState.openEnumTab(for: connection, schema: enumInfo.schema, enumName: enumInfo.name)
            }
        }
        .animation(nil, value: isExpanded)
        .contextMenu {
            Button("Copy Name") { copyToPasteboard(enumInfo.name) }
            Button("Copy CREATE TYPE…") { copyEnumDDL() }
            if appState.isConnected(connection) && !connection.isReadOnly {
                Divider()
                Button("Rename…") { renameEnum() }
                Button("Drop Enum…") { dropEnum() }
            }
        }
        .alert("Action Failed", isPresented: Binding(
            get: { actionError != nil },
            set: { if !$0 { actionError = nil } }
        )) {
            Button("OK") { actionError = nil }
        } message: {
            Text(actionError ?? "")
        }
    }

    private func copyEnumDDL() {
        let values = enumInfo.values.map { "    \(quoteIdentifier($0))" }.joined(separator: ",\n")
        let ddl = "CREATE TYPE \(quoteIdentifier(enumInfo.schema)).\(quoteIdentifier(enumInfo.name)) AS ENUM (\n\(values)\n);"
        copyToPasteboard(ddl)
    }

    private func renameEnum() {
        guard let client = appState.clients[connection.id] else { return }
        let alert = NSAlert()
        alert.messageText = "Rename Enum \"\(enumInfo.name)\""
        alert.addButton(withTitle: "Rename")
        alert.addButton(withTitle: "Cancel")
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 22))
        field.stringValue = enumInfo.name
        field.selectText(nil)
        alert.accessoryView = field
        alert.window.initialFirstResponder = field
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let newName = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !newName.isEmpty, newName != enumInfo.name else { return }
        Task {
            do {
                _ = try await client.query("ALTER TYPE \(quoteIdentifier(enumInfo.schema)).\(quoteIdentifier(enumInfo.name)) RENAME TO \(quoteIdentifier(newName));")
                try? await appState.refreshSchema(for: connection)
            } catch { actionError = error.localizedDescription }
        }
    }

    private func dropEnum() {
        guard let client = appState.clients[connection.id] else { return }
        let alert = NSAlert()
        alert.messageText = "Drop Enum \"\(enumInfo.name)\"?"
        alert.informativeText = "This permanently removes the enum type."
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Drop Enum")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        Task {
            do {
                _ = try await client.query("DROP TYPE \(quoteIdentifier(enumInfo.schema)).\(quoteIdentifier(enumInfo.name));")
                try? await appState.refreshSchema(for: connection)
            } catch { actionError = error.localizedDescription }
        }
    }
}

// MARK: - Connection header row

private struct ConnectionHeader: View {
    @Environment(AppState.self) private var appState
    @AppStorage("tusk.sidebar.fontSize")    private var sidebarFontSize   = 13.0
    @AppStorage("tusk.sidebar.fontDesign") private var sidebarFontDesign: TuskFontDesign = .sansSerif
    let connection: Connection

    @State private var connectionError: String? = nil

    var isConnected: Bool { appState.isConnected(connection) }
    var isConnecting: Bool { appState.connectingIDs.contains(connection.id) }
    var isSelected: Bool { appState.selectedConnectionID == connection.id }
    var databases: [String] { appState.schemaDatabases[connection.id] ?? [] }
    var currentDatabase: String { appState.activeDatabase[connection.id] ?? connection.database }

    var body: some View {
        HStack(spacing: 6) {
            if isConnecting {
                // scaleEffect doesn't shrink the layout bounds, so the spinner
                // overflows its frame and crowds the label without the padding.
                ProgressView()
                    .scaleEffect(0.5)
                    .frame(width: 8, height: 8)
                    .padding(.trailing, 3)
                    .tint(connection.color.color)
            } else if isConnected {
                Circle()
                    .fill(connection.color.color)
                    .frame(width: 8, height: 8)
            } else {
                Circle()
                    .strokeBorder(connection.color.color, lineWidth: 1.5)
                    .frame(width: 8, height: 8)
            }

            Text(connection.name)
                .font(.system(size: sidebarFontSize, weight: .semibold, design: sidebarFontDesign.design))
                .lineLimit(1)

            if appState.superuserConnections.contains(connection.id) {
                Image(systemName: "crown.fill")
                    .font(.system(size: sidebarFontSize - 3))
                    .foregroundStyle(.orange)
                    .help("Superuser")
            }

            if connection.isReadOnly {
                Image(systemName: "lock.fill")
                    .font(.system(size: sidebarFontSize - 3))
                    .foregroundStyle(.secondary)
                    .help("Read-only connection")
            }

            if connection.connectionType == .cloudSQL {
                CloudSQLProxyBadge(
                    status: appState.proxyStatuses[connection.id],
                    fontSize: sidebarFontSize
                )
            }

            if let errorMsg = appState.schemaRefreshErrors[connection.id] {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: sidebarFontSize - 3))
                    .foregroundStyle(.orange)
                    .help("Schema refresh failed: \(errorMsg)")
            } else if let errorMsg = appState.reconnectErrors[connection.id] {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: sidebarFontSize - 3))
                    .foregroundStyle(.orange)
                    .help("Couldn't reconnect on launch: \(errorMsg)\nClick to try again.")
            }

            Spacer()
        }
        .contentShape(Rectangle())
        .help({
            let status = isConnected ? "Click to select" : isConnecting ? "Connecting…" : "Click to connect"
            let notes = connection.notes.trimmingCharacters(in: .whitespacesAndNewlines)
            return notes.isEmpty ? status : "\(notes)\n\(status)"
        }())
        .onTapGesture {
            if isConnected {
                appState.selectedConnectionID = connection.id
            } else if !isConnecting {
                Task {
                    do { try await appState.connect(connection) }
                    catch { connectionError = error.localizedDescription }
                }
            }
        }
        .alert("Connection Failed", isPresented: Binding(
            get: { connectionError != nil },
            set: { if !$0 { connectionError = nil } }
        )) {
            Button("OK") { connectionError = nil }
        } message: {
            Text(connectionError ?? "")
        }
        .contextMenu {
            if isConnected {
                Button("New Query") { appState.openQueryTab(for: connection) }
                Button("Activity Monitor") { appState.openActivityMonitor(for: connection) }
                Divider()
                Button("Disconnect") { appState.disconnect(connection) }
                Divider()
                Button("Refresh Schema") {
                    Task { try? await appState.refreshSchema(for: connection) }
                }
                if !connection.isReadOnly {
                    Divider()
                    Button("New Schema…") { createSchema(for: connection) }
                }
                if !connection.hiddenSchemas.isEmpty {
                    Divider()
                    Menu("Hidden Schemas (\(connection.hiddenSchemas.count))") {
                        ForEach(connection.hiddenSchemas.sorted(), id: \.self) { schema in
                            Button("Show \(schema)") {
                                var updated = connection
                                updated.hiddenSchemas.remove(schema)
                                appState.updateConnectionSettings(updated)
                            }
                        }
                        Divider()
                        Button("Show All") {
                            var updated = connection
                            updated.hiddenSchemas = []
                            appState.updateConnectionSettings(updated)
                        }
                    }
                }
                if databases.count > 1 {
                    Divider()
                    Menu("Switch Database") {
                        ForEach(databases, id: \.self) { db in
                            Button {
                                Task {
                                    do {
                                        try await appState.switchDatabase(connectionID: connection.id, to: db)
                                    } catch {
                                        connectionError = error.localizedDescription
                                    }
                                }
                            } label: {
                                if db == currentDatabase {
                                    Label(db, systemImage: "checkmark")
                                } else {
                                    Text(db)
                                }
                            }
                            .disabled(db == currentDatabase)
                        }
                    }
                }
            } else if !isConnecting {
                Button("Connect") {
                    Task {
                        do { try await appState.connect(connection) }
                        catch { connectionError = error.localizedDescription }
                    }
                }
            }
            if connection.connectionType == .cloudSQL, isConnected {
                if case .crashed = appState.proxyStatuses[connection.id] {
                    Divider()
                    Button("Restart Proxy") {
                        Task { try? await appState.restartProxy(for: connection) }
                    }
                }
            }
            Divider()
            Button("Duplicate") { appState.duplicateConnection(connection) }
            Button("Edit…") { appState.editingConnection = connection }
            Button("Delete", role: .destructive) { confirmDeleteConnection(connection) }
        }
    }

    // MARK: - Delete connection

    private func confirmDeleteConnection(_ connection: Connection) {
        let alert = NSAlert()
        alert.messageText = "Delete \"\(connection.name)\"?"
        alert.informativeText = "This will also remove its stored password from the Keychain."
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Delete").hasDestructiveAction = true
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        appState.removeConnection(connection)
    }

    // MARK: - Create schema

    private func createSchema(for connection: Connection) {
        guard let client = appState.clients[connection.id] else { return }

        let alert = NSAlert()
        alert.messageText = "New Schema"
        alert.addButton(withTitle: "Create")
        alert.addButton(withTitle: "Cancel")

        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 22))
        field.placeholderString = "schema_name"
        alert.accessoryView = field
        alert.window.initialFirstResponder = field

        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let name = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }

        Task {
            do {
                _ = try await client.query("CREATE SCHEMA \(quoteIdentifier(name));")
                try? await appState.refreshSchema(for: connection)
            } catch {
                let err = NSAlert()
                err.messageText = "Create Schema Failed"
                err.informativeText = error.localizedDescription
                err.alertStyle = .warning
                err.runModal()
            }
        }
    }
}

// MARK: - Cloud SQL proxy status badge

private struct CloudSQLProxyBadge: View {
    let status: CloudSQLProxy.Status?
    let fontSize: Double

    var body: some View {
        let (icon, tint, label): (String, Color, String) = {
            switch status {
            case .running:
                return ("cloud.fill", .green, "cloud-sql-proxy running")
            case .crashed(let msg):
                return ("cloud.slash.fill", .red, "cloud-sql-proxy crashed: \(msg)")
            default:
                return ("cloud", .secondary, "cloud-sql-proxy starting…")
            }
        }()
        Image(systemName: icon)
            .font(.system(size: fontSize - 3))
            .foregroundStyle(tint)
            .help(label)
    }
}

// MARK: - Sidebar row density

private extension View {
    /// Sizes a sidebar row, a little above the 24pt floor `\.sidebarRowSize == .small`
    /// imposes on the List (see `schemaPane`).
    ///
    /// A row is `max(styleHeight, contentHeight)` tall, so growing the content is the
    /// only way to add breathing room back — a height *below* 24 is simply ignored.
    /// This is a `minHeight` rather than a fixed height so that raising the sidebar
    /// font size grows the row with it instead of clipping descenders.
    ///
    /// The leading padding is what separates a row from its disclosure chevron —
    /// without it the triangle sits flush against the row's icon.
    func sidebarRow() -> some View {
        frame(minHeight: 28, maxHeight: .infinity, alignment: .leading)
            .padding(.leading, 5)
            .listRowInsets(EdgeInsets(top: 0, leading: 0, bottom: 0, trailing: 0))
    }
}
