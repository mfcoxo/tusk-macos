import SwiftUI

/// What a link's schema picker is set to. `sameAsSource` is the relative option —
/// selectable without waiting for the connection's table list, which is what lets a
/// link be configured the moment the sheet opens.
private enum LinkSchemaChoice: Hashable {
    case unset
    case sameAsSource
    case named(String)
}

/// Per-table column configuration: order, visibility, pinning, links, and derived
/// columns. Edits write straight through the binding and commit on change, so the
/// grid behind the sheet updates live.
struct ColumnConfigSheet: View {
    let columns: [QueryColumn]
    let connectionID: UUID?
    let schemaName: String
    let tableName: String
    /// Foreign keys declared *on* this table — forward links to a parent row.
    let foreignKeys: [ForeignKeyInfo]
    /// Foreign keys elsewhere pointing *at* this table — reverse links to the rows
    /// that reference this one.
    let incomingReferences: [IncomingReference]
    @Binding var config: TableViewConfig
    let onCommit: () -> Void

    @Environment(AppState.self) private var appState
    @Environment(\.dismiss) private var dismiss

    @State private var selectedColumn: String? = nil
    @State private var applyToAllSchemasWithSameName = false
    @State private var applyToAllConnectionsWithSameName = false

    // Link target, chosen schema → table → column. Split into three pickers because
    // one flat list of every table in the database is both unusable and slow to build.
    @State private var linkSchema: LinkSchemaChoice = .unset
    @State private var linkTable: String? = nil
    @State private var targetColumns: [ColumnInfo] = []
    @State private var isLoadingTargetColumns = false
    /// True while the connection's table list is being fetched. The schema and table
    /// pickers read from that list, and it is empty until some other part of the app
    /// happens to refresh the schema — so this sheet kicks it off itself.
    @State private var isLoadingSchemaTables = false

    /// Working copy of the selected derived column's expression, applied on ↵.
    @State private var editingExpression = ""

    // Derived-column composer
    @State private var isAddingDerived = false
    @State private var draftLabel = ""
    @State private var draftExpression = ""
    @State private var discoverSource: String? = nil
    @State private var discoveredKeys: [String] = []
    @State private var isDiscovering = false
    @State private var discoverError: String? = nil

    private var orderedNames: [String] { config.orderedNames(for: columns) }

    private var allTables: [TableInfo] {
        guard let connectionID else { return [] }
        return appState.schemaTables[connectionID] ?? []
    }

    private var availableSchemas: [String] {
        Array(Set(allTables.map(\.schema))).sorted {
            if $0 == "public" { return true }
            if $1 == "public" { return false }
            return $0 < $1
        }
    }

    /// The schema a link target is resolved against — the source table's own schema
    /// for a relative link, which is also the schema whose tables the picker lists.
    private var resolvedLinkSchema: String? {
        switch linkSchema {
        case .unset:        return nil
        case .sameAsSource: return schemaName
        case .named(let s): return s
        }
    }

    /// True when this config is shared, so any absolute schema written into a link
    /// travels to schemas and connections where it may mean nothing.
    private var isShared: Bool {
        applyToAllSchemasWithSameName || applyToAllConnectionsWithSameName
    }

    private var tablesInLinkSchema: [String] {
        guard let resolvedLinkSchema else { return [] }
        var names = allTables.filter { $0.schema == resolvedLinkSchema }.map(\.name)
        // Keep a stored target selectable before the table list arrives, so an
        // existing link renders as itself rather than as a blank picker.
        if let linkTable, !names.contains(linkTable) { names.append(linkTable) }
        return names.sorted()
    }

    /// Fetches the connection's tables if nothing else has yet. Without this the
    /// schema and table pickers sit empty with no indication anything is missing.
    private func ensureSchemaTablesLoaded() async {
        guard let connectionID, allTables.isEmpty, !isLoadingSchemaTables,
              let connection = appState.connections.first(where: { $0.id == connectionID })
        else { return }
        isLoadingSchemaTables = true
        defer { isLoadingSchemaTables = false }
        try? await appState.refreshSchema(for: connection)
    }

    /// Columns holding JSON, which are the ones worth sampling for keys.
    private var jsonColumns: [QueryColumn] {
        columns.filter { isJSONDataType($0.dataType) }
    }

    private var draftValidationError: String? {
        DerivedColumn.validationError(
            label: draftLabel,
            expression: draftExpression,
            realColumnNames: columns.map(\.name).filter { name in
                !config.derived.contains { $0.label == name }
            },
            otherDerivedLabels: config.derived.map(\.label)
        )
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            HStack(spacing: 0) {
                columnList
                    .frame(width: 250)
                Divider()
                detailPane
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            Divider()
            footer
        }
        .frame(width: 720, height: 500)
        .onAppear {
            selectedColumn = selectedColumn ?? orderedNames.first
            applyToAllSchemasWithSameName = config.applyToAllSchemasWithSameName
            applyToAllConnectionsWithSameName = config.applyToAllConnectionsWithSameName
        }
        .task { await ensureSchemaTablesLoaded() }
        .task(id: selectedColumn) { await seedLinkPickers() }
    }

    // MARK: - Header

    private var header: some View {
        HStack {
            Text("Configure Columns")
                .font(.headline)
            Spacer()
            Text("Drag to reorder")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }

    // MARK: - Column list

    private var columnList: some View {
        VStack(spacing: 0) {
            List(selection: $selectedColumn) {
                ForEach(orderedNames, id: \.self) { name in
                    columnRow(name)
                        .tag(name)
                }
                .onMove { source, destination in
                    var names = orderedNames
                    names.move(fromOffsets: source, toOffset: destination)
                    config.order = names
                    onCommit()
                }
            }
            .listStyle(.inset)

            Divider()

            Button {
                isAddingDerived = true
                selectedColumn = nil
                draftLabel = ""
                draftExpression = ""
                discoveredKeys = []
                discoverError = nil
                discoverSource = jsonColumns.first?.name
            } label: {
                Label("Derived Column", systemImage: "plus")
                    .font(.caption)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 7)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Add a column computed from a SQL expression, such as a JSON path")
        }
    }

    private func columnRow(_ name: String) -> some View {
        let isHidden = config.hidden.contains(name)
        return HStack(spacing: 6) {
            Toggle("", isOn: Binding(
                get: { !config.hidden.contains(name) },
                set: { setVisible($0, for: name) }
            ))
            .toggleStyle(.checkbox)
            .labelsHidden()

            Text(name)
                .lineLimit(1)
                .truncationMode(.middle)
                .foregroundStyle(isHidden ? .secondary : .primary)

            Spacer(minLength: 4)

            if linkCount(for: name) > 0 {
                Image(systemName: "link")
                    .font(.caption2)
                    .foregroundStyle(.tint)
            }
            if config.pinned.contains(name) {
                Image(systemName: "pin.fill")
                    .font(.caption2)
                    .foregroundStyle(.orange)
            }
        }
    }

    private var visibleCount: Int { columns.count - config.hidden.count }

    /// Never let the last visible column be hidden — the header is the only way back
    /// into this sheet from the grid.
    private func setVisible(_ visible: Bool, for name: String) {
        if visible {
            config.hidden.remove(name)
        } else if visibleCount > 1 {
            config.hidden.insert(name)
        }
        onCommit()
    }

    // MARK: - Detail pane

    @ViewBuilder
    private var detailPane: some View {
        if isAddingDerived {
            derivedComposer
        } else if let name = selectedColumn, columns.contains(where: { $0.name == name }) {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    Text(name)
                        .font(.title3)
                        .fontWeight(.semibold)

                    if let derived = config.derived.first(where: { $0.label == name }) {
                        derivedDetail(derived)
                        Divider()
                    }

                    HStack(spacing: 18) {
                        Toggle("Visible", isOn: Binding(
                            get: { !config.hidden.contains(name) },
                            set: { setVisible($0, for: name) }
                        ))
                        Toggle("Pinned", isOn: Binding(
                            get: { config.pinned.contains(name) },
                            set: { pinned in
                                if pinned { config.pinned.insert(name) } else { config.pinned.remove(name) }
                                onCommit()
                            }
                        ))
                    }
                    .toggleStyle(.checkbox)

                    Divider()
                    linkEditor(for: name)
                    Spacer(minLength: 0)
                }
                .padding(16)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        } else {
            Text("Select a column")
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    // MARK: - Links

    /// Links the schema already implies for a column, in both directions.
    private func inferredLinks(for name: String) -> [InferredLink] {
        foreignKeys.filter { $0.fromColumn == name }
            .map { InferredLink(link: ColumnLink($0), isReverse: false) }
        + incomingReferences.filter { $0.toColumn == name }
            .map { InferredLink(link: ColumnLink($0), isReverse: true) }
    }

    private func linkCount(for name: String) -> Int {
        config.links[name] != nil ? 1 : inferredLinks(for: name).count
    }

    @ViewBuilder
    private func linkEditor(for name: String) -> some View {
        let configured = config.links[name]
        let inferred = inferredLinks(for: name)

        VStack(alignment: .leading, spacing: 10) {
            Text("Links")
                .font(.caption)
                .foregroundStyle(.secondary)
                .textCase(.uppercase)

            if inferred.isEmpty && configured == nil {
                Text("No foreign key involves this column. Pick a target below to make it clickable.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            ForEach(inferred) { entry in
                HStack(spacing: 6) {
                    Image(systemName: entry.isReverse ? "arrow.turn.down.left" : "arrow.turn.up.right")
                        .font(.caption2)
                    Text(entry.link.qualifiedTarget)
                        .font(.system(.callout, design: .monospaced))
                    Text(entry.isReverse ? "rows referencing this" : "the row this points at")
                        .font(.caption)
                }
                .foregroundStyle(configured == nil ? AnyShapeStyle(.secondary) : AnyShapeStyle(.tertiary))
            }

            if configured != nil, !inferred.isEmpty {
                Text("Overridden by the target below.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Divider()

            Text(configured == nil ? "Add a link" : "Custom link")
                .font(.caption)
                .foregroundStyle(.secondary)
                .textCase(.uppercase)

            Grid(alignment: .leading, horizontalSpacing: 8, verticalSpacing: 6) {
                GridRow {
                    Text("Schema").font(.caption).foregroundStyle(.secondary)
                    HStack(spacing: 6) {
                        // "Same schema" needs no table list, so this picker is usable
                        // immediately even while the schema names are still loading.
                        Picker("", selection: $linkSchema) {
                            Text("—").tag(LinkSchemaChoice.unset)
                            Text("Same schema as this table").tag(LinkSchemaChoice.sameAsSource)
                            ForEach(availableSchemas, id: \.self) { schema in
                                Text(schema).tag(LinkSchemaChoice.named(schema))
                            }
                        }
                        .labelsHidden()
                        .frame(maxWidth: 240)
                        .onChange(of: linkSchema) { _, _ in
                            linkTable = nil
                            targetColumns = []
                        }
                        if isLoadingSchemaTables {
                            ProgressView()
                                .controlSize(.small)
                                .help("Loading the schema list for this connection…")
                        }
                    }
                }
                GridRow {
                    Text("Table").font(.caption).foregroundStyle(.secondary)
                    HStack(spacing: 6) {
                        Picker("", selection: $linkTable) {
                            Text("—").tag(nil as String?)
                            ForEach(tablesInLinkSchema, id: \.self) { table in
                                Text(table).tag(table as String?)
                            }
                        }
                        .labelsHidden()
                        .frame(maxWidth: 240)
                        .disabled(linkSchema == .unset || isLoadingSchemaTables)
                        .onChange(of: linkTable) { _, newValue in
                            guard let schema = resolvedLinkSchema, let table = newValue else {
                                targetColumns = []
                                return
                            }
                            Task { await loadTargetColumns(schema: schema, table: table) }
                        }
                        if isLoadingSchemaTables {
                            ProgressView()
                                .controlSize(.small)
                                .help("Loading the table list for this connection…")
                        }
                    }
                }
                GridRow {
                    Text("Column").font(.caption).foregroundStyle(.secondary)
                    HStack(spacing: 6) {
                        Picker("", selection: targetColumnBinding(for: name)) {
                            Text("—").tag(nil as String?)
                            ForEach(targetColumns, id: \.name) { column in
                                Text(column.name).tag(column.name as String?)
                            }
                        }
                        .labelsHidden()
                        .frame(maxWidth: 240)
                        .disabled(linkTable == nil || isLoadingTargetColumns)
                        if isLoadingTargetColumns {
                            ProgressView()
                                .controlSize(.small)
                                .help("Loading the columns of the target table…")
                        }
                    }
                }
            }

            if isShared, case .named(let chosen) = linkSchema, chosen != schemaName {
                Label(
                    "This config is shared, but the link points at “\(chosen)” specifically. It will still open “\(chosen)” from every other schema and connection.",
                    systemImage: "exclamationmark.triangle"
                )
                .font(.caption)
                .foregroundStyle(.orange)
                .fixedSize(horizontal: false, vertical: true)
            }

            Text("Match this column's value against the target column. For one-to-many, point at the *other* table's foreign key — e.g. from `id` to `order_items.order_id`.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            if configured != nil {
                Button("Clear Custom Link") {
                    config.links.removeValue(forKey: name)
                    linkSchema = isShared ? .sameAsSource : .unset
                    linkTable = nil
                    targetColumns = []
                    onCommit()
                }
                .font(.caption)
            }
        }
    }

    /// Writing a column is what actually creates the link — schema and table alone
    /// are an incomplete target.
    private func targetColumnBinding(for name: String) -> Binding<String?> {
        Binding(
            get: { config.links[name]?.toColumn },
            set: { column in
                guard linkSchema != .unset, let table = linkTable, let column else {
                    config.links.removeValue(forKey: name)
                    onCommit()
                    return
                }
                // nil schema is the relative link — see `ColumnLink.toSchema`.
                var target: String? = nil
                if case .named(let schema) = linkSchema { target = schema }
                config.links[name] = ColumnLink(toSchema: target, toTable: table, toColumn: column)
                onCommit()
            }
        )
    }

    /// Points the pickers at the selected column's existing custom link, if any.
    private func seedLinkPickers() async {
        guard let name = selectedColumn, let existing = config.links[name] else {
            // A shared config starts relative: an absolute schema chosen here would
            // follow the config into schemas where it means something else.
            linkSchema = isShared ? .sameAsSource : .unset
            linkTable = nil
            targetColumns = []
            return
        }
        linkSchema = existing.toSchema.map { LinkSchemaChoice.named($0) } ?? .sameAsSource
        linkTable = existing.toTable
        await loadTargetColumns(
            schema: existing.resolvedSchema(sourceSchema: schemaName), table: existing.toTable
        )
    }

    private func loadTargetColumns(schema: String, table: String) async {
        guard let connectionID, let client = appState.clients[connectionID] else { return }
        isLoadingTargetColumns = true
        defer { isLoadingTargetColumns = false }
        targetColumns = (try? await appState.cachedColumns(
            connectionID: connectionID, schema: schema, table: table, using: client
        )) ?? []
    }

    // MARK: - Derived columns

    /// Expression editor for a column that is already derived. Applied on ↵ rather
    /// than per keystroke — every commit re-runs the query, and a half-typed
    /// expression is a syntax error.
    private func derivedDetail(_ derived: DerivedColumn) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Expression")
                .font(.caption)
                .foregroundStyle(.secondary)
                .textCase(.uppercase)

            TextField("expression", text: $editingExpression)
                .textFieldStyle(.roundedBorder)
                .font(.system(.callout, design: .monospaced))
                .onSubmit {
                    let trimmed = editingExpression.trimmingCharacters(in: .whitespaces)
                    guard !trimmed.isEmpty, !trimmed.contains(";"),
                          let index = config.derived.firstIndex(where: { $0.id == derived.id })
                    else { return }
                    config.derived[index].expression = trimmed
                    onCommit()
                }
                .task(id: derived.id) { editingExpression = derived.expression }

            Text("Press ↵ to apply. This column is computed, so it cannot be edited in the grid or included in a copied INSERT.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            Button("Remove Derived Column", role: .destructive) {
                config.derived.removeAll { $0.id == derived.id }
                // Drop the settings keyed by its label so they don't linger.
                config.hidden.remove(derived.label)
                config.pinned.remove(derived.label)
                config.widths.removeValue(forKey: derived.label)
                config.links.removeValue(forKey: derived.label)
                config.order.removeAll { $0 == derived.label }
                selectedColumn = nil
                onCommit()
            }
            .font(.caption)
        }
    }

    private var derivedComposer: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                Text("New Derived Column")
                    .font(.title3)
                    .fontWeight(.semibold)
                Text("A SQL expression evaluated against this table and shown as an extra column. Once added it behaves like any other column — reorder, hide, pin, or link it.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                if !jsonColumns.isEmpty {
                    discoverSection
                    Divider()
                }

                VStack(alignment: .leading, spacing: 6) {
                    Text("Name")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .textCase(.uppercase)
                    TextField("vehicleId", text: $draftLabel)
                        .textFieldStyle(.roundedBorder)

                    Text("Expression")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .textCase(.uppercase)
                    TextField("\"data\"->>'vehicleId'", text: $draftExpression)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(.callout, design: .monospaced))
                }

                if let error = draftValidationError, !draftLabel.isEmpty || !draftExpression.isEmpty {
                    Label(error, systemImage: "exclamationmark.triangle")
                        .font(.caption)
                        .foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                }

                HStack {
                    Button("Cancel") { isAddingDerived = false }
                    Button("Add Column") { addDraft() }
                        .keyboardShortcut(.defaultAction)
                        .disabled(draftValidationError != nil)
                }

                Spacer(minLength: 0)
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var discoverSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Discover keys")
                .font(.caption)
                .foregroundStyle(.secondary)
                .textCase(.uppercase)

            HStack(spacing: 8) {
                Picker("", selection: $discoverSource) {
                    ForEach(jsonColumns) { column in
                        Text(column.name).tag(column.name as String?)
                    }
                }
                .labelsHidden()
                .frame(maxWidth: 180)

                Button("Sample") { Task { await discoverKeys() } }
                    .disabled(discoverSource == nil || isDiscovering)
                if isDiscovering { ProgressView().controlSize(.small) }
            }

            if let discoverError {
                Text(discoverError)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if !discoveredKeys.isEmpty {
                Text("Click a key to fill in the fields below.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 90), spacing: 6)], alignment: .leading, spacing: 6) {
                    ForEach(discoveredKeys, id: \.self) { key in
                        Button {
                            draftLabel = key
                            draftExpression = "\(quoteIdentifier(discoverSource ?? ""))->>\(quoteLiteral(key))"
                        } label: {
                            Text(key)
                                .font(.caption)
                                .lineLimit(1)
                                .truncationMode(.middle)
                                .padding(.horizontal, 7)
                                .padding(.vertical, 3)
                                .background(.quaternary, in: Capsule())
                                .contentShape(Capsule())
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
    }

    /// Samples the chosen JSON column for its top-level keys. Explicitly user-driven
    /// and bounded to 1 000 rows — see `DatabaseClient.jsonbKeys`.
    private func discoverKeys() async {
        guard let connectionID,
              let client = appState.clients[connectionID],
              let source = discoverSource
        else { return }

        isDiscovering = true
        discoverError = nil
        defer { isDiscovering = false }

        do {
            let keys = try await client.jsonbKeys(schema: schemaName, table: tableName, column: source)
            discoveredKeys = keys
            if keys.isEmpty {
                discoverError = "No object keys found in the first 1 000 rows of \(source)."
            }
        } catch {
            discoveredKeys = []
            discoverError = error.localizedDescription
        }
    }

    private func addDraft() {
        guard draftValidationError == nil else { return }
        let column = DerivedColumn(
            label: draftLabel.trimmingCharacters(in: .whitespaces),
            expression: draftExpression.trimmingCharacters(in: .whitespaces)
        )
        config.derived.append(column)
        onCommit()
        isAddingDerived = false
        selectedColumn = column.label
    }

    // MARK: - Footer

    private var footer: some View {
        VStack(spacing: 0) {
            Divider()
            VStack(spacing: 8) {
                HStack(spacing: 12) {
                    Toggle("Apply to all schemas with same name", isOn: $applyToAllSchemasWithSameName)
                        .toggleStyle(.checkbox)
                        .font(.caption)
                        .onChange(of: applyToAllSchemasWithSameName) { _, newValue in
                            config.applyToAllSchemasWithSameName = newValue
                            onCommit()
                        }
                    Text("Syncs across all schemas in this connection")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    Spacer()
                }
                HStack(spacing: 12) {
                    Toggle("Apply to all connections with same name", isOn: $applyToAllConnectionsWithSameName)
                        .toggleStyle(.checkbox)
                        .font(.caption)
                        .onChange(of: applyToAllConnectionsWithSameName) { _, newValue in
                            config.applyToAllConnectionsWithSameName = newValue
                            onCommit()
                        }
                    Text("Syncs across all connections (dev, prod, etc.)")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    Spacer()
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            Divider()
            HStack {
                Button("Reset to Defaults") {
                    config = TableViewConfig()
                    applyToAllSchemasWithSameName = false
                    applyToAllConnectionsWithSameName = false
                    onCommit()
                }
                .disabled(config.isEmpty)
                Spacer()
                Button("Done") { dismiss() }
                    .keyboardShortcut(.defaultAction)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
        }
    }
}
