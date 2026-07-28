import SwiftUI

/// Per-table column configuration: order, visibility, pinning, and derived columns.
/// Edits write straight through the binding and commit on change, so the grid behind
/// the sheet updates live.
struct ColumnConfigSheet: View {
    let columns: [QueryColumn]
    let connectionID: UUID?
    let schemaName: String
    let tableName: String
    @Binding var config: TableViewConfig
    let onCommit: () -> Void

    @Environment(AppState.self) private var appState
    @Environment(\.dismiss) private var dismiss

    @State private var selectedColumn: String? = nil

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
        .onAppear { selectedColumn = selectedColumn ?? orderedNames.first }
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
                Text("A SQL expression evaluated against this table and shown as an extra column. Once added it behaves like any other column — reorder, hide, or pin it.")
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
        HStack {
            Button("Reset to Defaults") {
                config = TableViewConfig()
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
