import SwiftUI

// MARK: - Data browser state (survives sub-tab switches)

@MainActor
@Observable
final class DataBrowserState {
    var result: QueryResult? = nil
    var isLoading: Bool = false
    var error: String? = nil
    var offset: Int = 0
    var filterText: String = ""
    var filterColumn: String? = nil
    /// Derived columns reflected in the current `result`. Held here for the same
    /// reason, and compared against the config so that presentation-only changes —
    /// resizing, pinning, reordering — never trigger a re-query.
    var appliedDerived: [DerivedColumn] = []
    var loadTask: Task<Void, Never>? = nil
    var filterDebounceTask: Task<Void, Never>? = nil

    // Row count display (#200)
    var estimatedRowCount: Int64? = nil
    var filteredRowCount: Int64? = nil
    var isLoadingFilteredCount = false
    var countTask: Task<Void, Never>? = nil

    /// Exact unfiltered total, once something has asked for it — a jump to the last
    /// page, or the paging menu's Count Exact Rows. `reltuples` is an estimate and
    /// cannot say where the last page starts.
    var exactTotalRowCount: Int64? = nil
    var isResolvingTotal = false
    var totalCountTask: Task<Void, Never>? = nil
}

// MARK: - Data browser view

struct DataBrowserView: View {
    let client: DatabaseClient
    let connectionID: UUID
    let schemaName: String
    let tableName: String
    var isView: Bool = false
    var isReadOnly: Bool = false
    var columns: [ColumnInfo] = []
    /// Declared foreign keys on this table — each one turns its source column into a
    /// link, with no configuration needed.
    var foreignKeys: [ForeignKeyInfo] = []
    /// Foreign keys elsewhere pointing at this table, which give the reverse
    /// one-to-many links (`id` → `child.parent_id`).
    var incomingReferences: [IncomingReference] = []
    /// Set while a followed link is narrowing this tab: constrains every query to the
    /// matching rows, and shows as a removable chip in the toolbar.
    var lockedFilter: LockedFilter? = nil
    /// Drops that constraint, widening the view back out to the whole table. Owned by
    /// `AppState` so a later link can replace the filter in this same tab.
    var onClearLockedFilter: () -> Void = {}
    var onOpenLink: ((ColumnLink, FilterValue) -> Void)? = nil
    @Bindable var state: DataBrowserState

    private var configKey: String {
        TableConfigStore.key(connectionID: connectionID, schema: schemaName, table: tableName)
    }

    private var qualifiedName: String { "\(quoteIdentifier(schemaName)).\(quoteIdentifier(tableName))" }
    @AppStorage("tusk.dataBrowser.pageSize") private var pageSize = 1_000
    /// Shared with `TableDetailView`, which owns the strip this toggles.
    @AppStorage("tusk.tableDetail.showTabs") private var showTableTabs = false
    private static let allowedPageSizes = [50, 100, 500, 1_000, 5_000]
    private var effectivePageSize: Int { Self.allowedPageSizes.contains(pageSize) ? pageSize : 1_000 }
    @AppStorage("tusk.dataBrowser.filterAsYouType")      private var filterAsYouType      = true
    @AppStorage("tusk.dataBrowser.allowAllColumnsFilter") private var allowAllColumnsFilter = true

    @State private var sortColumn: String? = nil
    @State private var sortAscending = true
    @State private var showingInsertSheet = false
    /// Bumped to ask the grid to open its column config sheet.
    @State private var configRequestID: UUID? = nil

    var body: some View {
        VStack(spacing: 0) {
            toolbar
            Divider()

            // Loading is deliberately not a branch of its own. It used to be the first
            // one, which meant every page turn, sort and refresh replaced the grid and
            // the footer with a centred spinner and then put them back — a full blank
            // flash for the length of a query that usually takes a few milliseconds.
            // The previous page stays on screen instead, and the footer says it is
            // being replaced.
            if let error = state.error {
                // A derived column is the one config change that can break the query,
                // and the config sheet lives inside the grid below — which never
                // renders while the query is failing. Without a way out from here,
                // one bad expression makes the table permanently unopenable.
                ContentUnavailableView {
                    Label("Query failed", systemImage: "exclamationmark.triangle")
                } description: {
                    Text(error)
                } actions: {
                    if !state.appliedDerived.isEmpty {
                        VStack(spacing: 10) {
                            Text(state.appliedDerived.count == 1
                                 ? "This table has one derived column. Its expression is evaluated as SQL, so it is the likely cause."
                                 : "This table has \(state.appliedDerived.count) derived columns. Their expressions are evaluated as SQL, so one of them is the likely cause.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .multilineTextAlignment(.center)
                                .fixedSize(horizontal: false, vertical: true)

                            ForEach(state.appliedDerived) { derived in
                                HStack(spacing: 6) {
                                    Text(derived.label).font(.caption).fontWeight(.medium)
                                    Text(derived.expression)
                                        .font(.system(.caption, design: .monospaced))
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                    Button("Remove") { removeDerived(derived) }
                                        .font(.caption)
                                }
                            }

                            if state.appliedDerived.count > 1 {
                                Button("Remove All Derived Columns") { removeAllDerived() }
                            }
                        }
                        .frame(maxWidth: 460)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let result = state.result {
                VStack(spacing: 0) {
                    // Rendered even with no rows. The column config sheet lives inside
                    // the grid, so swapping the grid out for a placeholder leaves an
                    // empty table's columns permanently unconfigurable — the same trap
                    // a failed query used to set. With no rows the grid is just its
                    // header row, which is still worth having and still right-clickable.
                    ResultsGrid(
                            result: result,
                            configKey: configKey,
                            connectionID: connectionID,
                            foreignKeys: foreignKeys,
                            incomingReferences: incomingReferences,
                            onOpenLink: onOpenLink,
                            derivedLabels: Set(state.appliedDerived.map(\.label)),
                            configRequestID: configRequestID,
                            onConfigChanged: { newConfig in
                                // Only derived columns change the query; order, width
                                // and pinning are presentation-only.
                                guard newConfig.derived != state.appliedDerived else { return }
                                state.appliedDerived = newConfig.derived
                                state.offset = 0
                                triggerLoad()
                            },
                            copyAsInsert: (isView || isReadOnly) ? nil : { rows in
                                let (cols, insertable) = withoutDerived(columns: result.columns, rows: rows)
                                copyRowsAsInsert(schema: schemaName, table: tableName, columns: cols, rows: insertable)
                            },
                            tableColumns: (isView || isReadOnly) ? [] : columns,
                            schemaName: schemaName,
                            tableName: tableName,
                            onExecuteSQL: (isView || isReadOnly) ? nil : { sql in
                                try await executeAndRefresh(sql: sql)
                            },
                            sortColumn: sortColumn,
                            sortAscending: sortAscending,
                            onSortByColumn: isView ? nil : { colName in
                                if sortColumn == colName {
                                    if sortAscending {
                                        sortAscending = false
                                    } else {
                                        sortColumn = nil
                                        sortAscending = true
                                    }
                                } else {
                                    sortColumn = colName
                                    sortAscending = true
                                }
                                triggerLoad()
                            }
                        )
                        // Floated rather than swapped in, and hit-testing stays off, so
                        // the header row behind it keeps its context menu.
                        .overlay(alignment: .top) {
                            if result.rows.isEmpty { emptyTableHint }
                        }
                    Divider()
                    statusBar(result: result)
                }
            } else if state.isLoading {
                // Only reached before the first page has ever landed, where there is
                // genuinely nothing to keep on screen.
                ProgressView("Loading…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                Color(nsColor: .textBackgroundColor)
            }
        }
        // Keyed on the column count so this re-runs once schema metadata lands. With a
        // locked filter the first query needs the target column's type to cast its
        // bound parameter, so it must not fire before `columns` is populated.
        .task(id: columns.count) {
            guard lockedFilter == nil || !columns.isEmpty else { return }
            // Pick up derived columns added while this tab was in the background.
            let derived = TableConfigStore.shared.config(for: configKey).derived
            if state.result == nil || state.appliedDerived != derived {
                state.appliedDerived = derived
                triggerLoad()
            }
            if state.estimatedRowCount == nil { await loadEstimatedRowCount() }
            if state.filteredRowCount == nil && hasActiveConstraints { triggerFilteredCount() }
        }
        .onChange(of: schemaName + "." + tableName) { _, _ in
            // Keeping the outgoing page on screen is right for a new page of the same
            // table and wrong for a different table — those rows belong to something
            // the view is no longer pointed at.
            state.result = nil
            state.offset = 0
            state.filterColumn = nil
            // Two tables can carry the same column names, in which case the list never
            // changes and the fallback above never fires — so ask for it here too.
            requireFilterColumn()
            state.estimatedRowCount = nil
            state.filteredRowCount = nil
            state.exactTotalRowCount = nil
            sortColumn = nil
            sortAscending = true
            triggerLoad()
            Task { await loadEstimatedRowCount() }
        }
        // One tab per table means the filter now changes under a live view — a link
        // followed into an already-open table, or the chip being dismissed. Neither
        // replaces the view, so the reload has to be driven from here.
        .onChange(of: lockedFilter) { _, _ in
            state.offset = 0
            state.filteredRowCount = nil
            triggerLoad()
            if hasActiveConstraints { triggerFilteredCount() }
        }
        // Rows per page now lives in the paging control rather than the toolbar, and
        // `@AppStorage` is shared across every open table — so the reset belongs to the
        // view, not to whichever control happened to change the value.
        .onChange(of: pageSize) { _, _ in
            state.offset = 0
            triggerLoad()
        }
    }

    // MARK: - Toolbar

    private var toolbar: some View {
        HStack(spacing: 10) {
            // An INSERT names its own columns and needs no way back to the row it
            // wrote, so unlike an edit it asks nothing of the primary key.
            if !isView && !isReadOnly {
                Button {
                    showingInsertSheet = true
                } label: {
                    Image(systemName: "plus")
                }
                .help("Insert new row")
                .sheet(isPresented: $showingInsertSheet) {
                    InsertRowSheet(
                        schemaName: schemaName,
                        tableName: tableName,
                        columns: columns,
                        onInsert: { sql in
                            try await executeAndRefresh(sql: sql)
                        }
                    )
                }
            }

            Button {
                configRequestID = UUID()
            } label: {
                Image(systemName: "slider.horizontal.3")
            }
            .help("Configure columns and links — show, hide, reorder, and link columns to other tables")

            Button {
                showTableTabs.toggle()
            } label: {
                Image(systemName: "rectangle.topthird.inset.filled")
                    .foregroundStyle(showTableTabs ? AnyShapeStyle(.tint) : AnyShapeStyle(.primary))
            }
            .help(showTableTabs
                  ? "Hide the table tabs"
                  : "Show the table tabs — Columns, Foreign Keys, Relations, Indexes, Triggers, DDL")

            editingHint

            if let locked = lockedFilter {
                lockedFilterChip(locked)
            }

            rowCountView

            Spacer()

            FilterColumnPicker(
                columnNames: columns.map(\.name),
                derivedLabels: state.appliedDerived.map(\.label),
                allowAllColumnsFilter: allowAllColumnsFilter,
                filterColumn: $state.filterColumn)
            .help(allowAllColumnsFilter
                  ? "Filter on a specific column, or all columns"
                  : "Filter on a specific column. Turn on all-columns filtering in Settings to search the whole row.")
            .onChange(of: allowAllColumnsFilter, initial: true) { _, _ in requireFilterColumn() }
            // The column list arrives after the first layout, so the fallback has to
            // wait for it — until then there is no column to fall back to. Keyed on the
            // names rather than the count, which two different tables can share.
            .onChange(of: columns.map(\.name)) { _, _ in requireFilterColumn() }
            .onChange(of: state.filterColumn) { _, _ in
                guard !state.filterText.isEmpty else { return }
                state.offset = 0
                triggerLoad()
                triggerFilteredCount()
            }

            ZStack(alignment: .trailing) {
                TextField(
                    state.filterColumn == nil
                        ? "Filter rows (case-insensitive, all columns)…"
                        : "Filter \(state.filterColumn!) (case-insensitive)…",
                    text: $state.filterText)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 220)
                    .help(filterAsYouType
                          ? "Filters using PostgreSQL ILIKE. Use % as a wildcard (e.g. %smith%)."
                          : "Filters using PostgreSQL ILIKE. Use % as a wildcard (e.g. %smith%). Press Return to apply.")
                    .onSubmit { applyFilter(afterTypingPause: false) }
                if state.isLoading && !state.filterText.isEmpty {
                    ProgressView()
                        .controlSize(.mini)
                        .padding(.trailing, 6)
                } else if !state.filterText.isEmpty {
                    Button {
                        state.filterText = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.tertiary)
                    }
                    .buttonStyle(.plain)
                    .padding(.trailing, 6)
                }
            }
            .frame(width: 220)
            .onChange(of: state.filterText) { _, newValue in
                // Emptying the box always applies at once, however the setting stands:
                // dropping the filter only widens the result, and leaving the old rows
                // up against an empty box reads as a bug.
                guard filterAsYouType || newValue.isEmpty else { return }
                applyFilter(afterTypingPause: true)
            }

            Button {
                triggerLoad()
            } label: {
                Image(systemName: "arrow.clockwise")
            }
            .help("Refresh")
        }
        // 8pt, matching the grid cells' own horizontal padding, so the bar's contents
        // line up with the first column's text instead of landing 4pt to its right.
        .padding(.horizontal, 8)
        .padding(.vertical, 8)
        .background(.bar)
    }

    // MARK: - Status bar

    private func statusBar(result: QueryResult) -> some View {
        HStack(spacing: 8) {
            PaginationBar(
                offset: state.offset,
                pageSize: effectivePageSize,
                loadedCount: result.rows.count,
                exactTotal: knownExactTotal,
                // An estimate of the whole table says nothing about how many rows match
                // a filter, so it is withheld while anything narrows the result.
                estimatedTotal: hasActiveConstraints ? nil : state.estimatedRowCount,
                isResolvingTotal: state.isResolvingTotal || state.isLoadingFilteredCount,
                pageSizes: Self.allowedPageSizes,
                onFirst: { goToOffset(0) },
                onPrevious: { goToOffset(max(0, state.offset - effectivePageSize)) },
                onNext: { goToOffset(state.offset + effectivePageSize) },
                onLast: { goToLastPage() },
                onPageSizeChange: { pageSize = $0 }
            ) {
                Button("Refresh") { triggerLoad() }
                Divider()
                Button("Count Exact Rows") { resolveExactTotal(thenJumpToLast: false) }
                    .disabled(state.isResolvingTotal)
            }

            // The rows above are the outgoing page until this stops. It replaces the
            // blank screen that used to be the only sign a query was running.
            if state.isLoading {
                ProgressView()
                    .controlSize(.small)
                    .padding(.leading, 2)
            }

            // Outlasts the spinner above on purpose. The page lands well before the
            // COUNT(*) beside it does, and the count is the half that scans — leaving
            // with the page would take the button away mid-scan. The paging control
            // spins for that stretch, so this sits next to a spinner either way.
            if hasQueryInFlight {
                Button { cancelLoad() } label: {
                    Image(systemName: "stop.circle.fill")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help("Cancel query")
            }

            Spacer()

            ResultActionMenu(actions: resultActions(for: result))
        }
        // 8pt on the left, same as the toolbar and the grid's cells. The right sits
        // on the window's bottom corner, whose curve cuts through the last few points
        // of the bar — at 8pt the actions end up inside it.
        .padding(.leading, 8)
        .padding(.trailing, 16)
        .padding(.vertical, 6)
        .background(.bar)
    }

    private func resultActions(for result: QueryResult) -> [ResultAction] {
        var actions: [ResultAction] = []
        // A view has no table to insert back into, and read-only mode is a promise
        // not to hand out statements that would write.
        if !isView && !isReadOnly {
            actions.append(
                ResultAction(
                    id: "copy-insert",
                    title: "Copy INSERT",
                    systemImage: "doc.on.clipboard",
                    help: "Copy all rows as INSERT statements",
                    confirmation: "Copied!"
                ) { done in
                    let (cols, insertable) = withoutDerived(columns: result.columns, rows: result.rows)
                    copyRowsAsInsert(schema: schemaName, table: tableName, columns: cols, rows: insertable, completion: done)
                }
            )
        }
        actions.append(contentsOf: [
            ResultAction(
                id: "copy-csv",
                title: "Copy CSV",
                systemImage: "doc.on.clipboard",
                help: "Copy all rows as CSV",
                confirmation: "Copied!"
            ) { done in
                let (cols, rows) = withoutSystemColumns(columns: result.columns, rows: result.rows)
                copyRowsAsCSV(columns: cols, rows: rows, completion: done)
            },
            ResultAction(
                id: "copy-json",
                title: "Copy JSON",
                systemImage: "doc.on.clipboard",
                help: "Copy all rows as JSON",
                confirmation: "Copied!"
            ) { done in
                let (cols, rows) = withoutSystemColumns(columns: result.columns, rows: result.rows)
                copyRowsAsJSON(columns: cols, rows: rows, completion: done)
            },
            ResultAction(
                id: "export-csv",
                title: "Export CSV",
                systemImage: "square.and.arrow.up",
                help: "Save all rows to a CSV file"
            ) { _ in
                exportCSV(result)
            },
        ])
        return actions
    }

    // MARK: - Paging

    /// The total the paging control can trust to place the last page. Falls back
    /// through the three ways one can be known: counted under the current filter,
    /// visible in full on an unfiltered first page, or counted on demand.
    private var knownExactTotal: Int64? {
        if hasActiveConstraints { return state.filteredRowCount }
        if let exact = exactTotalIfKnown { return Int64(exact) }
        return state.exactTotalRowCount
    }

    /// Reloads at a new offset without discarding the counted total — paging does not
    /// change how many rows match, and re-counting on every page turn would undo the
    /// one count the user paid for.
    private func goToOffset(_ newOffset: Int) {
        state.offset = newOffset
        state.loadTask?.cancel()
        state.loadTask = Task { await load() }
    }

    /// Jumping to the end needs a real total, and `reltuples` is not one. When no exact
    /// count is on hand the count runs first and the jump follows it.
    private func goToLastPage() {
        if let total = knownExactTotal {
            jumpToLastPage(total: total)
        } else {
            resolveExactTotal(thenJumpToLast: true)
        }
    }

    private func jumpToLastPage(total: Int64) {
        guard total > 0 else { goToOffset(0); return }
        let lastPageStart = (total - 1) / Int64(effectivePageSize) * Int64(effectivePageSize)
        goToOffset(Int(lastPageStart))
    }

    private func resolveExactTotal(thenJumpToLast: Bool) {
        state.totalCountTask?.cancel()
        state.isResolvingTotal = true
        state.totalCountTask = Task {
            defer { if !Task.isCancelled { state.isResolvingTotal = false } }
            guard let total = await exactCount(), !Task.isCancelled else { return }
            // Which field holds it decides whether it survives the filter changing.
            if hasActiveConstraints {
                state.filteredRowCount = total
            } else {
                state.exactTotalRowCount = total
            }
            if thenJumpToLast { jumpToLastPage(total: total) }
        }
    }

    // MARK: - Row count view (#200)

    /// Shows which link opened this tab, and lets the constraint be dropped to widen
    /// out to the whole table without closing the tab.
    /// Says why this table does not edit the ordinary way. Editing was simply absent
    /// before, with nothing on screen to say which of the three reasons was in play.
    /// Nothing shows for a plain table with a key — there is nothing to explain.
    @ViewBuilder
    private var editingHint: some View {
        if isReadOnly {
            // The same lock the sidebar puts on the connection.
            editingHintIcon(
                "lock.fill",
                "This connection is read-only. Nothing on it can be edited."
            )
        } else if isView {
            editingHintIcon(
                "eye",
                "This is a view, not a table. Views can't be edited."
            )
        } else if !columns.contains(where: { $0.isPrimaryKey }) {
            editingHintIcon(
                "key.slash",
                """
                This table has no primary key. Rows are matched on where they sit \
                (ctid) and the transaction that wrote them (xmin), so an edit is \
                refused rather than applied if the row has changed since it loaded.
                """
            )
        }
    }

    private func editingHintIcon(_ systemImage: String, _ explanation: String) -> some View {
        Image(systemName: systemImage)
            .font(.system(size: 11))
            .foregroundStyle(.secondary)
            .help(explanation)
    }

    private func lockedFilterChip(_ locked: LockedFilter) -> some View {
        HStack(spacing: 4) {
            Image(systemName: "link")
                .font(.caption2)
                .foregroundStyle(.tint)
            Text("\(locked.column) = \(locked.value.display)")
                .font(.caption)
                .lineLimit(1)
                .truncationMode(.middle)
            Button {
                // The reload is driven by .onChange(of: lockedFilter) once AppState
                // drops it, so this only has to ask.
                onClearLockedFilter()
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .foregroundStyle(.tertiary)
            }
            .buttonStyle(.plain)
            .help("Show all rows")
        }
        .padding(.horizontal, 7)
        .padding(.vertical, 3)
        .background(Color.accentColor.opacity(0.15), in: Capsule())
        // No width cap: a flexible frame competes with the toolbar's Spacer for the
        // slack, so the capsule ends up centred in a box far wider than itself, with
        // dead space on both sides. The label truncates under pressure instead.
    }

    /// The real total, for the case where it is already on screen: an unfiltered first
    /// page that came back short holds the entire table, so there is nothing to
    /// estimate. `reltuples` is only as fresh as the last ANALYZE, and on a small or
    /// newly-written table it is routinely wrong by more than the table's own size.
    private var exactTotalIfKnown: Int? {
        guard !hasActiveConstraints,
              state.offset == 0,
              let result = state.result,
              result.rows.count < effectivePageSize
        else { return nil }
        return result.rows.count
    }

    @ViewBuilder
    private var rowCountView: some View {
        if let exact = exactTotalIfKnown {
            Text("\(exact.formatted()) rows")
                .font(.caption)
                .foregroundStyle(.secondary)
        } else if let total = state.estimatedRowCount {
            Group {
                if hasActiveConstraints {
                    if state.isLoadingFilteredCount {
                        HStack(spacing: 4) {
                            ProgressView().controlSize(.mini)
                            Text("of ~\(abbreviatedRowCount(total)) rows")
                        }
                    } else if let filtered = state.filteredRowCount {
                        Text("\(filtered.formatted()) of ~\(abbreviatedRowCount(total)) rows")
                    }
                } else {
                    Text("~\(abbreviatedRowCount(total)) rows")
                }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
        }
    }

    // MARK: - Load

    /// Cancels any in-flight load and starts a fresh one.
    /// Shown over an empty grid, clear of the header row it floats above.
    private var emptyTableHint: some View {
        let canInsert = !isView && !isReadOnly && columns.contains(where: { $0.isPrimaryKey })
        return VStack(spacing: 6) {
            Image(systemName: "tray")
                .font(.largeTitle)
                .foregroundStyle(.tertiary)
            Text("Empty Table")
                .font(.headline)
                .foregroundStyle(.secondary)
            Text(canInsert
                 ? "This table has no data. Use the + button in the toolbar to add the first row."
                 : "This table has no data.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: 320)
        }
        .padding(.top, 72)
        .frame(maxWidth: .infinity)
        .allowsHitTesting(false)
    }

    /// Drops one derived column from the stored config and reloads. The recovery path
    /// out of a query the column itself broke, so it has to write through to
    /// `TableConfigStore` rather than only to `appliedDerived` — otherwise reopening
    /// the table brings the bad expression straight back.
    private func removeDerived(_ derived: DerivedColumn) {
        var config = TableConfigStore.shared.config(for: configKey)
        config.derived.removeAll { $0.id == derived.id }
        // Settings keyed by the label would otherwise linger on a column that no
        // longer exists — same cleanup the config sheet does.
        config.hidden.remove(derived.label)
        config.pinned.remove(derived.label)
        config.widths.removeValue(forKey: derived.label)
        config.links.removeValue(forKey: derived.label)
        config.order.removeAll { $0 == derived.label }
        TableConfigStore.shared.save(config, for: configKey)

        state.appliedDerived = config.derived
        state.offset = 0
        triggerLoad()
    }

    private func removeAllDerived() {
        for derived in state.appliedDerived { removeDerived(derived) }
    }

    /// Reloads for a reason other than paging — a new filter, sort, page size, refresh
    /// or write — any of which can change how many rows match, so a total counted
    /// against the old query is dropped rather than left to mislead the paging control.
    private func triggerLoad() {
        state.totalCountTask?.cancel()
        state.isResolvingTotal = false
        state.exactTotalRowCount = nil
        state.loadTask?.cancel()
        state.loadTask = Task { await load() }
    }

    /// True when anything narrows the result — a link's locked filter, the search
    /// box, or both. Decides whether an exact count is worth running.
    private var hasActiveConstraints: Bool {
        lockedFilter != nil || !state.filterText.isEmpty
    }

    /// Re-runs the query for whatever is in the filter box. The typing pause is what
    /// keeps each keystroke from launching a scan of its own; Return has already said
    /// the text is finished, so it skips the wait.
    private func applyFilter(afterTypingPause: Bool) {
        // A count from the previous filter must not land on the new one.
        state.countTask?.cancel()
        state.filteredRowCount = nil
        state.isLoadingFilteredCount = false
        state.filterDebounceTask?.cancel()
        state.filterDebounceTask = Task {
            if afterTypingPause {
                try? await Task.sleep(for: .milliseconds(300))
                guard !Task.isCancelled else { return }
            }
            state.offset = 0
            triggerLoad()
            if !state.filterText.isEmpty { triggerFilteredCount() }
        }
    }

    /// With all-columns filtering turned off the filter has to name a column, so a
    /// browser that opened on "All columns" moves to the first one.
    private func requireFilterColumn() {
        guard !allowAllColumnsFilter, state.filterColumn == nil else { return }
        state.filterColumn = columns.first?.name
    }

    /// Anything of this browser's still running on the connection. The page, the count
    /// under the current filter, and the on-demand total are separate queries that
    /// finish at their own pace, and any one of them can be the one holding the line.
    private var hasQueryInFlight: Bool {
        state.isLoading || state.isLoadingFilteredCount || state.isResolvingTotal
    }

    /// Calls off everything this browser has in flight.
    ///
    /// Cancelling the tasks alone only throws the results away — the scan carries on
    /// server-side, and because the connection runs one query at a time every later
    /// query queues behind it. `pg_cancel_backend` over a second connection is what
    /// actually gives the connection back.
    private func cancelLoad() {
        state.filterDebounceTask?.cancel()
        state.loadTask?.cancel()
        state.countTask?.cancel()
        state.totalCountTask?.cancel()
        // `load()` clears these on its way out, but only when it was not cancelled.
        state.isLoading = false
        state.isLoadingFilteredCount = false
        state.isResolvingTotal = false
        Task { await client.cancelCurrentQuery() }
    }

    /// Drops the named columns from a result, keeping columns and cells aligned.
    private func dropping(_ names: Set<String>, columns: [QueryColumn], rows: [[QueryCell]]) -> ([QueryColumn], [[QueryCell]]) {
        guard !names.isEmpty else { return (columns, rows) }
        let keep = columns.indices.filter { !names.contains(columns[$0].name) }
        guard keep.count != columns.count else { return (columns, rows) }
        return (
            keep.map { columns[$0] },
            rows.map { row in keep.compactMap { row.indices.contains($0) ? row[$0] : nil } }
        )
    }

    /// Columns and row cells with the derived ones stripped. Derived columns are
    /// expressions, not real columns, so an INSERT naming them would not be valid SQL —
    /// CSV and JSON exports keep them, since there the user asked to see exactly what
    /// is on screen. The system columns go in every case; nobody asked to see ctid.
    private func withoutDerived(columns: [QueryColumn], rows: [[QueryCell]]) -> ([QueryColumn], [[QueryCell]]) {
        let (cols, rs) = withoutSystemColumns(columns: columns, rows: rows)
        return dropping(Set(state.appliedDerived.map(\.label)), columns: cols, rows: rs)
    }

    /// The result as the table itself has it — without the columns Tusk added to
    /// address rows it has no key for.
    private func withoutSystemColumns(columns: [QueryColumn], rows: [[QueryCell]]) -> ([QueryColumn], [[QueryCell]]) {
        dropping(postgresSystemColumns, columns: columns, rows: rows)
    }

    /// `*` plus one aliased expression per derived column. They come back as ordinary
    /// result columns, which is what lets the grid treat them like any other.
    ///
    /// A table with no primary key also gets `ctid, xmin`, which is the whole reason
    /// its rows can be edited at all — see `postgresSystemColumns`.
    private var selectList: String {
        let extras = state.appliedDerived.map { "\($0.expression) AS \(quoteIdentifier($0.label))" }
        // Cast server-side: results arrive in binary, and tid and xid are not among the
        // types decoded from it, so they would reach the WHERE clause as raw bytes read
        // as UTF-8. As text they round-trip, and the literal casts back on comparison.
        let identity = editsNeedSystemColumns ? ["ctid::text AS ctid", "xmin::text AS xmin"] : []
        let list = ["*"] + extras + identity
        return list.count == 1 ? "*" : list.joined(separator: ", ")
    }

    /// True when this table can be written to but has no primary key to write against.
    /// Views have no `ctid` to select, and a read-only connection has nothing to gain.
    private var editsNeedSystemColumns: Bool {
        !isView && !isReadOnly && !columns.contains { $0.isPrimaryKey }
    }

    /// WHERE clause shared by the row load and the exact count, together with the
    /// values it binds. Placeholders are numbered in the order the values come back.
    private func whereClause() -> (sql: String, values: [FilterValue]) {
        var conditions: [String] = []
        var values: [FilterValue] = []

        if let locked = lockedFilter {
            // Cast the parameter to the target column's type so the comparison
            // type-checks while the column itself stays bare and indexable.
            let dataType = columns.first(where: { $0.name == locked.column })?.dataType
            let comparison = linkComparisonSQL(targetColumn: locked.column, dataType: dataType)
            values.append(locked.value)
            conditions.append("\(comparison.lhs) = $\(values.count)\(comparison.parameterCast)")
        }

        if !state.filterText.isEmpty {
            let target: String
            if let column = state.filterColumn {
                // PostgreSQL cannot reference an output alias in WHERE, so a derived
                // column has to be filtered through its expression, not its name.
                if let derived = state.appliedDerived.first(where: { $0.label == column }) {
                    target = "(\(derived.expression))"
                } else {
                    target = quoteIdentifier(column)
                }
            } else {
                // No column selected means search the whole row, via the table's own
                // row-to-text cast — which already covers the underlying JSON.
                target = quoteIdentifier(tableName)
            }
            values.append(.text("%\(state.filterText)%"))
            conditions.append("\(target)::text ILIKE $\(values.count)")
        }

        guard !conditions.isEmpty else { return ("", []) }
        return (" WHERE " + conditions.joined(separator: " AND "), values)
    }

    private func load() async {
        guard !Task.isCancelled else { return }
        state.isLoading = true
        state.error = nil
        // Only clear isLoading when this task was not superseded by a newer one.
        defer { if !Task.isCancelled { state.isLoading = false } }

        let (whereSQL, values) = whereClause()
        var sql = "SELECT \(selectList) FROM \(qualifiedName)\(whereSQL)"
        if let col = sortColumn {
            sql += " ORDER BY \(quoteIdentifier(col)) \(sortAscending ? "ASC" : "DESC")"
        }
        sql += " LIMIT \(effectivePageSize) OFFSET \(state.offset)"

        do {
            // Always parameterized so PostgreSQL can cache the plan across values (#216)
            let queryResult = try await client.query(sql, binding: values)
            guard !Task.isCancelled else { return }
            state.result = queryResult
        } catch is CancellationError {
            // A newer load superseded this one — don't touch the visible state.
            return
        } catch {
            guard !Task.isCancelled else { return }
            state.error = error.localizedDescription
        }
    }

    // MARK: - Estimated row count (#200)

    private func loadEstimatedRowCount() async {
        let escapedSchema = schemaName.replacingOccurrences(of: "'", with: "''")
        let escapedTable  = tableName.replacingOccurrences(of: "'", with: "''")
        let sql = """
            SELECT reltuples::bigint
            FROM pg_class c
            JOIN pg_namespace n ON n.oid = c.relnamespace
            WHERE n.nspname = '\(escapedSchema)' AND c.relname = '\(escapedTable)'
            """
        guard let result = try? await client.query(sql),
              let row = result.rows.first,
              case .integer(let count) = row.first else { return }
        state.estimatedRowCount = count >= 0 ? count : nil
    }

    private func triggerFilteredCount() {
        state.countTask?.cancel()
        state.isLoadingFilteredCount = true
        state.countTask = Task { await loadFilteredCount() }
    }

    private func loadFilteredCount() async {
        guard !Task.isCancelled, hasActiveConstraints else {
            state.isLoadingFilteredCount = false
            return
        }
        defer { if !Task.isCancelled { state.isLoadingFilteredCount = false } }
        guard let count = await exactCount(), !Task.isCancelled else { return }
        state.filteredRowCount = count
    }

    /// `COUNT(*)` under whatever currently narrows the view. Shared by the filtered
    /// count and by the on-demand total the last-page jump needs.
    private func exactCount() async -> Int64? {
        let (whereSQL, values) = whereClause()
        let sql = "SELECT COUNT(*) FROM \(qualifiedName)\(whereSQL)"
        guard let result = try? await client.query(sql, binding: values),
              let row = result.rows.first,
              case .integer(let count) = row.first else { return nil }
        return count
    }

    // MARK: - Mutating SQL

    /// Executes a mutating SQL statement (UPDATE / DELETE / INSERT) then refreshes.
    func executeAndRefresh(sql: String) async throws {
        _ = try await client.query(sql)
        triggerLoad()
    }

    // MARK: - Export

    private func exportCSV(_ result: QueryResult) {
        let (cols, rows) = withoutSystemColumns(columns: result.columns, rows: result.rows)
        exportResultAsCSV(
            QueryResult(columns: cols, rows: rows, duration: result.duration),
            defaultName: tableName
        )
    }
}

// MARK: - Insert row sheet

private struct InsertRowSheet: View {
    let schemaName: String
    let tableName: String
    let columns: [ColumnInfo]
    let onInsert: (String) async throws -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var fieldValues: [String: String] = [:]
    @State private var nullFields: Set<String> = []
    @State private var isInserting = false
    @State private var insertError: String? = nil

    private var qualifiedName: String { "\(quoteIdentifier(schemaName)).\(quoteIdentifier(tableName))" }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Insert Row into \(tableName)")
                    .font(.headline)
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Insert") { Task { await commitInsert() } }
                    .keyboardShortcut(.defaultAction)
                    .disabled(isInserting)
            }
            .padding()

            Divider()

            Form {
                ForEach(columns) { col in
                    Section {
                        VStack(alignment: .leading, spacing: 4) {
                            HStack {
                                Text(col.name)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                Text(col.dataType)
                                    .font(.caption2)
                                    .foregroundStyle(.tertiary)
                                    .padding(.horizontal, 4)
                                    .padding(.vertical, 1)
                                    .background(.quinary, in: Capsule())
                                if col.isPrimaryKey {
                                    Image(systemName: "key.fill")
                                        .font(.caption2)
                                        .foregroundStyle(.orange)
                                }
                                Spacer()
                                if col.isNullable {
                                    Toggle("NULL", isOn: Binding(
                                        get: { nullFields.contains(col.name) },
                                        set: { if $0 { nullFields.insert(col.name) } else { nullFields.remove(col.name) } }
                                    ))
                                    .toggleStyle(.checkbox)
                                    .font(.caption)
                                }
                            }
                            if !nullFields.contains(col.name) {
                                TextField(col.defaultValue.map { "default: \($0)" } ?? "value",
                                          text: Binding(
                                            get: { fieldValues[col.name] ?? "" },
                                            set: { fieldValues[col.name] = $0 }
                                          ))
                                .font(.system(.body, design: .monospaced))
                            }
                        }
                    }
                }
            }
            .formStyle(.grouped)

            if let err = insertError {
                Divider()
                HStack {
                    Text(err).foregroundStyle(.red).font(.callout)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer()
                }
                .padding()
            }

            if isInserting {
                Divider()
                HStack {
                    ProgressView().controlSize(.small)
                    Text("Inserting…").font(.callout).foregroundStyle(.secondary)
                    Spacer()
                }
                .padding()
            }
        }
        .frame(width: 460)
        .frame(maxHeight: 600)
    }

    private func commitInsert() async {
        let colNames = columns.map { quoteIdentifier($0.name) }.joined(separator: ", ")
        let values: [String] = columns.map { col in
            if nullFields.contains(col.name) { return "NULL" }
            let raw = fieldValues[col.name] ?? ""
            if raw.isEmpty { return "DEFAULT" }
            return "'\(raw.replacingOccurrences(of: "'", with: "''"))'"
        }
        let sql = "INSERT INTO \(qualifiedName) (\(colNames)) VALUES (\(values.joined(separator: ", ")))"
        isInserting = true
        insertError = nil
        do {
            try await onInsert(sql)
            dismiss()
        } catch {
            isInserting = false
            insertError = error.localizedDescription
        }
    }
}

// MARK: - Filter column picker

/// The toolbar menu that chooses which column the filter runs against.
///
/// Split out from the browser so its menu is rebuilt only when the column list
/// actually changes. Filter-as-you-type re-evaluates the browser's whole body on
/// every keystroke; keeping this a separate view, fed only the column names and not
/// the filter text, lets SwiftUI reuse the built menu across those keystrokes.
private struct FilterColumnPicker: View {
    let columnNames: [String]
    let derivedLabels: [String]
    let allowAllColumnsFilter: Bool
    @Binding var filterColumn: String?

    var body: some View {
        Picker("Column", selection: $filterColumn) {
            if allowAllColumnsFilter {
                Text("All columns").tag(nil as String?)
            }
            ForEach(columnNames, id: \.self) { name in
                Text(name).tag(name as String?)
            }
            ForEach(derivedLabels, id: \.self) { label in
                Text(label).tag(label as String?)
            }
        }
        .pickerStyle(.menu)
        .labelsHidden()
        .frame(width: 110)
    }
}
