import SwiftUI

// MARK: - Quick open entry

/// One openable table, flattened across every connected connection.
private struct QuickOpenEntry: Identifiable, Hashable {
    let connectionID: UUID
    let connectionName: String
    let schema: String
    let name: String
    let type: TableInfo.TableType
    /// The color assigned to this entry's schema, if any — tints the table icon.
    let schemaColor: SchemaColor?

    // Precomputed search forms — lowercased with `_` and `-` folded to spaces, so
    // typing "order items" finds `order_items` and vice versa.
    let searchName: String
    let searchSchema: String
    let searchConnection: String

    var id: String { "\(connectionID)\u{0}\(schema)\u{0}\(name)" }
    var icon: String { type == .view ? "eye" : "tablecells" }

    init(connectionID: UUID, connectionName: String, schema: String, name: String, type: TableInfo.TableType, schemaColor: SchemaColor?) {
        self.connectionID = connectionID
        self.connectionName = connectionName
        self.schema = schema
        self.name = name
        self.type = type
        self.schemaColor = schemaColor
        self.searchName = searchForm(name)
        self.searchSchema = searchForm(schema)
        self.searchConnection = searchForm(connectionName)
    }
}

/// Lowercased, with word separators folded to spaces so they match interchangeably.
private func searchForm(_ text: String) -> String {
    text.lowercased()
        .replacingOccurrences(of: "_", with: " ")
        .replacingOccurrences(of: "-", with: " ")
        .replacingOccurrences(of: ".", with: " ")
}

// MARK: - Match ranking

/// Whether `needle` occurs in `haystack` at a word start — index 0, or preceded by a
/// non-alphanumeric character — rather than mid-word.
private func isWordBoundaryMatch(_ haystack: String, _ needle: String) -> Bool {
    var searchStart = haystack.startIndex
    while let range = haystack.range(of: needle, range: searchStart..<haystack.endIndex) {
        if range.lowerBound == haystack.startIndex {
            return true
        }
        let previous = haystack[haystack.index(before: range.lowerBound)]
        if !previous.isLetter && !previous.isNumber {
            return true
        }
        searchStart = haystack.index(after: range.lowerBound)
    }
    return false
}

/// Where a single token landed. Lower is better; nil means it landed nowhere, which
/// disqualifies the entry — every token has to match something.
private func tokenRank(_ entry: QuickOpenEntry, _ token: String) -> Int? {
    let name = entry.searchName
    if name == token                    { return 0 }
    if name.hasPrefix(token)            { return 1 }
    if isWordBoundaryMatch(name, token) { return 2 }
    if name.contains(token)             { return 3 }

    let schema = entry.searchSchema
    if schema == token           { return 4 }
    if schema.hasPrefix(token)   { return 5 }
    if schema.contains(token)    { return 6 }

    if entry.searchConnection.contains(token) { return 7 }
    return nil
}

/// Overall score for an entry against the query. Lower is better; nil means no match.
///
/// A hit for the whole query against the table name always outranks a scattered
/// per-token match, so "order items" puts `order_items` first. Failing
/// that, every token must land somewhere — which is what lets "order staging" find
/// `order_items` in schema `staging`.
private func matchScore(_ entry: QuickOpenEntry, tokens: [String], phrase: String) -> Int? {
    if entry.searchName == phrase                    { return 0 }
    if entry.searchName.hasPrefix(phrase)            { return 1 }
    if isWordBoundaryMatch(entry.searchName, phrase) { return 2 }
    if entry.searchName.contains(phrase)             { return 3 }

    var total = 4
    for token in tokens {
        guard let rank = tokenRank(entry, token) else { return nil }
        total += rank
    }
    return total
}

// MARK: - Quick open sheet

/// Palette for jumping straight to any table on any connected connection.
/// Opened with ⇧⌘O or Database ▸ Quick Open Table.
struct QuickOpenSheet: View {
    @Environment(AppState.self) private var appState
    @Environment(\.dismiss) private var dismiss

    @State private var query = ""
    @State private var selectedIndex = 0
    @FocusState private var isSearchFocused: Bool

    /// Every table on every connected connection. Connections without a loaded
    /// schema simply contribute nothing.
    private var entries: [QuickOpenEntry] {
        appState.connections.compactMap { connection -> [QuickOpenEntry]? in
            guard appState.clients[connection.id] != nil,
                  let tables = appState.schemaTables[connection.id]
            else { return nil }
            return tables
                .filter { !connection.hiddenSchemas.contains($0.schema) }
                .map {
                    QuickOpenEntry(
                        connectionID: connection.id,
                        connectionName: connection.name,
                        schema: $0.schema,
                        name: $0.name,
                        type: $0.type,
                        schemaColor: connection.schemaColors[$0.schema]
                    )
                }
        }
        .flatMap { $0 }
    }

    private var matches: [QuickOpenEntry] {
        // Unfiltered: `public` first — in most databases that is where the tables
        // actually live — then alphabetical.
        let sorted = entries.sorted {
            if ($0.schema == "public") != ($1.schema == "public") {
                return $0.schema == "public"
            }
            if $0.name != $1.name {
                return $0.name.localizedStandardCompare($1.name) == .orderedAscending
            }
            return $0.schema.localizedStandardCompare($1.schema) == .orderedAscending
        }

        let phrase = searchForm(query).trimmingCharacters(in: .whitespaces)
        guard !phrase.isEmpty else { return sorted }
        let tokens = phrase.split(separator: " ").map(String.init)
        guard !tokens.isEmpty else { return sorted }

        return sorted
            .compactMap { entry in
                matchScore(entry, tokens: tokens, phrase: phrase).map { (entry: entry, score: $0) }
            }
            .sorted { lhs, rhs in
                if lhs.score != rhs.score { return lhs.score < rhs.score }
                // Same tier: less text beyond the query is the tighter match, so
                // "order_items" beats "order_item_history".
                if lhs.entry.name.count != rhs.entry.name.count {
                    return lhs.entry.name.count < rhs.entry.name.count
                }
                if lhs.entry.name != rhs.entry.name { return lhs.entry.name < rhs.entry.name }
                return lhs.entry.schema < rhs.entry.schema
            }
            .map(\.entry)
    }

    /// Only worth showing which connection a table belongs to when more than one is live.
    private var showsConnectionName: Bool { appState.clients.count > 1 }

    var body: some View {
        VStack(spacing: 0) {
            searchField
            Divider()
            results
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        }
        // Fixed height, not content-sized: the sheet is vertically centred, so a
        // height that tracked the result count would slide the search field up and
        // down under the cursor on every keystroke.
        .frame(width: 760, height: 520)
        .onExitCommand { dismiss() }
    }

    // MARK: - Search field

    private var searchField: some View {
        HStack(spacing: 10) {
            Image(systemName: "magnifyingglass")
                .font(.title3)
                .foregroundStyle(.tertiary)
            TextField("Jump to table…", text: $query)
                .textFieldStyle(.plain)
                .font(.title2)
                .focused($isSearchFocused)
                .onSubmit { openSelection() }
                .onKeyPress(.upArrow) { move(by: -1); return .handled }
                .onKeyPress(.downArrow) { move(by: 1); return .handled }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .onAppear { isSearchFocused = true }
        .onChange(of: query) { _, _ in selectedIndex = 0 }
    }

    // MARK: - Results

    @ViewBuilder
    private var results: some View {
        let matches = matches
        if matches.isEmpty {
            emptyState
                .frame(maxWidth: .infinity, alignment: .top)
                .padding(.vertical, 30)
        } else {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(Array(matches.enumerated()), id: \.element.id) { index, entry in
                            row(entry: entry, isSelected: index == selectedIndex)
                                .id(entry.id)
                                .contentShape(Rectangle())
                                .onTapGesture { open(entry) }
                        }
                    }
                    .padding(.vertical, 4)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .onChange(of: selectedIndex) { _, _ in
                    guard matches.indices.contains(selectedIndex) else { return }
                    proxy.scrollTo(matches[selectedIndex].id, anchor: .center)
                }
            }
        }
    }

    private func row(entry: QuickOpenEntry, isSelected: Bool) -> some View {
        // Schema color wins for the icon when set; otherwise the icon follows the
        // selection like the rest of the row.
        let iconStyle: AnyShapeStyle = entry.schemaColor.map { AnyShapeStyle($0.color) }
            ?? (isSelected ? AnyShapeStyle(.primary) : AnyShapeStyle(.tint))
        return HStack(spacing: 10) {
            Image(systemName: entry.icon)
                .foregroundStyle(iconStyle)
                .frame(width: 18)

            Text(entry.name)
                .font(.body)
                .fontWeight(.medium)
                .lineLimit(1)
                .truncationMode(.middle)

            Spacer(minLength: 12)

            if showsConnectionName {
                Text(entry.connectionName)
                    .font(.caption)
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
            }

            // Right-aligned badge: the schema is the thing you scan for when the same
            // table name exists in a dozen schemas.
            Text(entry.schema)
                .font(.callout)
                .foregroundStyle(isSelected ? AnyShapeStyle(.primary) : AnyShapeStyle(.secondary))
                .lineLimit(1)
                .padding(.horizontal, 8)
                .padding(.vertical, 2)
                .background(.quaternary, in: Capsule())
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 6)
        .background(isSelected ? Color.accentColor.opacity(0.25) : .clear)
    }

    @ViewBuilder
    private var emptyState: some View {
        if appState.clients.isEmpty {
            Text("Connect to a database to browse tables.")
                .foregroundStyle(.secondary)
        } else if entries.isEmpty {
            Text("No tables loaded — try Refresh Schema (⌘R).")
                .foregroundStyle(.secondary)
        } else {
            Text("No tables matching “\(query.trimmingCharacters(in: .whitespaces))”.")
                .foregroundStyle(.secondary)
        }
    }

    // MARK: - Selection

    private func move(by offset: Int) {
        let count = matches.count
        guard count > 0 else { return }
        selectedIndex = ((selectedIndex + offset) % count + count) % count
    }

    private func openSelection() {
        let matches = matches
        guard matches.indices.contains(selectedIndex) else { return }
        open(matches[selectedIndex])
    }

    private func open(_ entry: QuickOpenEntry) {
        appState.openOrActivateTableTab(
            connectionID: entry.connectionID,
            schema: entry.schema,
            tableName: entry.name
        )
        dismiss()
    }
}
