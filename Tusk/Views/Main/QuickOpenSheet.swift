import SwiftUI

// MARK: - Quick open entry

/// One openable table, flattened across every connected connection.
private struct QuickOpenEntry: Identifiable, Hashable, Sendable {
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

// MARK: - Entry building

/// One connection's tables, snapshotted off `AppState` on the main actor so the flatten
/// and sort below can run on a background task. Every field is `Sendable`.
private struct ConnectionTables: Sendable {
    let connectionID: UUID
    let connectionName: String
    let hiddenSchemas: Set<String>
    let schemaColors: [String: SchemaColor]
    let tables: [TableInfo]
}

/// Flattens every connection's tables into the base entry list and sorts it once:
/// `public` first — in most databases that is where the tables actually live — then
/// alphabetical. Runs off the main actor, since building an entry per table (each with
/// three `searchForm` passes) and a locale-aware sort of them all is the work that made
/// the palette slow to open.
private func buildSortedEntries(_ snapshot: [ConnectionTables]) -> [QuickOpenEntry] {
    let entries = snapshot.flatMap { connection -> [QuickOpenEntry] in
        connection.tables
            .filter { !connection.hiddenSchemas.contains($0.schema) }
            .map {
                QuickOpenEntry(
                    connectionID: connection.connectionID,
                    connectionName: connection.connectionName,
                    schema: $0.schema,
                    name: $0.name,
                    type: $0.type,
                    schemaColor: connection.schemaColors[$0.schema]
                )
            }
    }
    return entries.sorted {
        if ($0.schema == "public") != ($1.schema == "public") {
            return $0.schema == "public"
        }
        if $0.name != $1.name {
            return $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
        return $0.schema.localizedStandardCompare($1.schema) == .orderedAscending
    }
}

/// Filters and ranks the base list against the query. The base list is already sorted,
/// so an empty query returns it as-is and only a real query pays for scoring and the
/// tie-break sort — over the matches, which are usually few.
private func matches(in entries: [QuickOpenEntry], query: String) -> [QuickOpenEntry] {
    let phrase = searchForm(query).trimmingCharacters(in: .whitespaces)
    guard !phrase.isEmpty else { return entries }
    let tokens = phrase.split(separator: " ").map(String.init)
    guard !tokens.isEmpty else { return entries }

    return entries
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

// MARK: - Quick open sheet

/// Palette for jumping straight to any table on any connected connection.
/// Opened with ⇧⌘O or Database ▸ Quick Open Table.
struct QuickOpenSheet: View {
    @Environment(AppState.self) private var appState
    @Environment(\.dismiss) private var dismiss

    @State private var query = ""
    @State private var selectedIndex = 0
    @FocusState private var isSearchFocused: Bool

    /// The base entry list, built once off the main actor and cached — not recomputed on
    /// every keystroke. Empty until the first build lands.
    @State private var allEntries: [QuickOpenEntry] = []
    /// The current query's ranked matches, recomputed only when the query or the base
    /// list changes — not when the selection moves or the view redraws for other reasons.
    @State private var visibleMatches: [QuickOpenEntry] = []
    /// False until the first build finishes, so the "no tables" and "no match" messages
    /// don't flash in the window between the sheet appearing and the entries landing.
    @State private var hasBuilt = false

    /// Changes when the set of connected connections or their table counts change, so a
    /// sheet opened before the schema finished loading rebuilds once it arrives.
    private var schemaStamp: Int {
        var hasher = Hasher()
        hasher.combine(appState.clients.count)
        for connection in appState.connections where appState.clients[connection.id] != nil {
            hasher.combine(connection.id)
            hasher.combine(appState.schemaTables[connection.id]?.count ?? 0)
        }
        return hasher.finalize()
    }

    /// Only worth showing which connection a table belongs to when more than one is live.
    private var showsConnectionName: Bool { appState.clients.count > 1 }

    /// Snapshots the connection/table data on the main actor, then builds and sorts the
    /// entry list on a background task so opening the palette never blocks on it.
    private func rebuildEntries() async {
        let snapshot = appState.connections.compactMap { connection -> ConnectionTables? in
            guard appState.clients[connection.id] != nil,
                  let tables = appState.schemaTables[connection.id]
            else { return nil }
            return ConnectionTables(
                connectionID: connection.id,
                connectionName: connection.name,
                hiddenSchemas: connection.hiddenSchemas,
                schemaColors: connection.schemaColors,
                tables: tables
            )
        }
        let built = await Task.detached(priority: .userInitiated) {
            buildSortedEntries(snapshot)
        }.value
        allEntries = built
        hasBuilt = true
        recomputeMatches()
    }

    private func recomputeMatches() {
        visibleMatches = matches(in: allEntries, query: query)
    }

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
        // Build off the main actor when the sheet appears, and again if the schema
        // finishes loading while it is open. The body never builds entries itself, so
        // the palette opens at once and fills a moment later.
        .task(id: schemaStamp) { await rebuildEntries() }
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
        .onChange(of: query) { _, _ in
            selectedIndex = 0
            recomputeMatches()
        }
    }

    // MARK: - Results

    @ViewBuilder
    private var results: some View {
        if visibleMatches.isEmpty {
            emptyState
                .frame(maxWidth: .infinity, alignment: .top)
                .padding(.vertical, 30)
        } else {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(Array(visibleMatches.enumerated()), id: \.element.id) { index, entry in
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
                    guard visibleMatches.indices.contains(selectedIndex) else { return }
                    proxy.scrollTo(visibleMatches[selectedIndex].id, anchor: .center)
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
        if !hasBuilt {
            // Between the sheet appearing and the first build landing there is nothing
            // to say yet — a message here would flash and vanish.
            Color.clear
        } else if appState.clients.isEmpty {
            Text("Connect to a database to browse tables.")
                .foregroundStyle(.secondary)
        } else if allEntries.isEmpty {
            Text("No tables loaded — try Refresh Schema (⌘R).")
                .foregroundStyle(.secondary)
        } else {
            Text("No tables matching “\(query.trimmingCharacters(in: .whitespaces))”.")
                .foregroundStyle(.secondary)
        }
    }

    // MARK: - Selection

    private func move(by offset: Int) {
        let count = visibleMatches.count
        guard count > 0 else { return }
        selectedIndex = ((selectedIndex + offset) % count + count) % count
    }

    private func openSelection() {
        guard visibleMatches.indices.contains(selectedIndex) else { return }
        open(visibleMatches[selectedIndex])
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
