import SwiftUI
import UserNotifications

struct QueryEditorView: View {
    @Environment(AppState.self) private var appState
    @AppStorage("tusk.content.fontSize")             private var contentFontSize      = 13.0
    @AppStorage("tusk.notifications.queryThreshold") private var queryNotifyThreshold = 5
    let tab: QueryTab
    let client: DatabaseClient?

    @State private var sql: String = ""
    @State private var selectedRange: NSRange = NSRange()
    @State private var executions: [ExecutionEntry] = []
    @State private var executionsTruncated = false
    @State private var selectedResultTab: Int = 0   // 0 = Log, 1+ = Result N
    @State private var isRunning = false
    @State private var executeTask: Task<Void, Never>? = nil
    @State private var autoSaveTask: Task<Void, Never>? = nil
    @State private var savedIndicatorTask: Task<Void, Never>? = nil
    @State private var savedIndicator = false

    var body: some View {
        VSplitView {
            // Editor pane
            editorPane
                .frame(minHeight: 120)
                .splitViewAutosaveName("tusk.queryeditor.split")

            // Results pane
            resultsPane
                .frame(minHeight: 100)
        }
        .onAppear {
            sql = tab.sql
            executions = tab.executions
        }
        .onDisappear {
            if isRunning { cancelExecution() }
        }
        .onChange(of: sql) { _, newValue in
            // Sync in-memory state
            if let index = appState.queryTabs.firstIndex(where: { $0.id == tab.id }) {
                appState.queryTabs[index].sql = newValue
            }
            // Debounced auto-save to disk (500 ms) — file write runs off @MainActor
            guard let saveURL = tab.sourceURL else { return }
            autoSaveTask?.cancel()
            autoSaveTask = Task.detached(priority: .utility) {
                try? await Task.sleep(for: .milliseconds(500))
                guard !Task.isCancelled else { return }
                do {
                    try newValue.write(to: saveURL, atomically: true, encoding: .utf8)
                } catch {
                    return
                }
                await MainActor.run {
                    savedIndicatorTask?.cancel()
                    savedIndicatorTask = Task {
                        savedIndicator = true
                        try? await Task.sleep(for: .seconds(2))
                        if !Task.isCancelled { savedIndicator = false }
                    }
                }
            }
        }
    }

    // MARK: - Editor pane

    private var editorPane: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                connectionPicker
                Spacer()
                if savedIndicator {
                    Label("Saved", systemImage: "checkmark.circle")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                if isRunning {
                    ProgressView().controlSize(.small)
                    Button {
                        cancelExecution()
                    } label: {
                        Label("Stop", systemImage: "stop.fill")
                            .font(.callout)
                    }
                    .keyboardShortcut(".", modifiers: .command)
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .help("Cancel running query (⌘.)")
                }
                Button {
                    executeTask?.cancel()
                    executeTask = Task { await runCurrentQuery() }
                } label: {
                    Label("Run Current", systemImage: "play")
                        .font(.callout)
                }
                .keyboardShortcut(.return, modifiers: [.command, .shift])
                .disabled(client == nil || sql.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || isRunning)
                .help(client == nil ? "Select a connection above to run queries" : "")
                .buttonStyle(.bordered)
                .controlSize(.small)
                Button {
                    executeTask?.cancel()
                    executeTask = Task { await runQuery() }
                } label: {
                    Label("Run", systemImage: "play.fill")
                        .font(.callout)
                }
                .keyboardShortcut(.return, modifiers: .command)
                .disabled(client == nil || sql.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || isRunning)
                .help(client == nil ? "Select a connection above to run queries" : "")
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                Button {
                    executeTask?.cancel()
                    executeTask = Task { await explainCurrentQuery() }
                } label: {
                    Label("Explain", systemImage: "chart.bar.doc.horizontal")
                        .font(.callout)
                }
                .keyboardShortcut(.return, modifiers: [.command, .option])
                .disabled(client == nil || sql.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || isRunning)
                .help(client == nil ? "Select a connection above to run queries" : "EXPLAIN ANALYZE the current query")
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(.bar)

            Divider()

            ZStack(alignment: .topLeading) {
                CodeTextEditor(
                    text: $sql,
                    selectedRange: $selectedRange,
                    fontSize: contentFontSize,
                    focusRequestID: tab.focusRequestID
                ) { requestID in
                    appState.clearQueryTabFocusRequest(tabID: tab.id, requestID: requestID)
                }
                if sql.isEmpty {
                    Text("-- Write SQL here · ⌘↵ to run · ⌘⇧↵ for current")
                        .font(.system(size: contentFontSize, design: .monospaced))
                        .foregroundStyle(.tertiary)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 9)
                        .allowsHitTesting(false)
                }
                // Hidden button for Cmd+/ toggle line comments
                Button(action: toggleLineComments) { EmptyView() }
                    .keyboardShortcut("/", modifiers: .command)
                    .frame(width: 0, height: 0)
                    .opacity(0)
                    .allowsHitTesting(false)
            }
        }
    }

    // MARK: - Connection picker

    private var connectionPicker: some View {
        let active = appState.connections.filter { appState.clients[$0.id] != nil }
        return Group {
            if active.isEmpty {
                Label("No connection", systemImage: "bolt.slash")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                Menu {
                    ForEach(active) { connection in
                        Button {
                            appState.setQueryTabConnection(
                                tabID: tab.id,
                                connectionID: connection.id,
                                name: connection.name
                            )
                            executions = []
                            selectedResultTab = 0
                            persistResultStateToTab()
                        } label: {
                            if tab.connectionID == connection.id {
                                Label(connection.name, systemImage: "checkmark")
                            } else {
                                Text(connection.name)
                            }
                        }
                    }
                } label: {
                    HStack(spacing: 3) {
                        Text(client != nil ? tab.connectionName : "No connection")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Image(systemName: "chevron.up.chevron.down")
                            .font(.system(size: 8))
                            .foregroundStyle(.tertiary)
                    }
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
            }
        }
    }

    // MARK: - Results pane

    private var resultsPane: some View {
        VStack(spacing: 0) {
            if !executions.isEmpty {
                resultTabBar
                Divider()
            }
            resultContent
        }
    }

    private var resultTabBar: some View {
        HStack(spacing: 2) {
            resultTabSegment("Log", index: 0)
            ForEach(Array(viewableTabs.enumerated()), id: \.element.entry.id) { n, tab in
                resultTabSegment(tab.label, index: n + 1)
            }
            Spacer()
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 5)
        .background(.bar)
    }

    private func resultTabSegment(_ title: String, index: Int) -> some View {
        Button { selectedResultTab = index } label: {
            Text(title)
                .font(.system(size: contentFontSize - 1))
                .padding(.horizontal, 10)
                .padding(.vertical, 3)
                .background(
                    selectedResultTab == index ? Color(nsColor: .selectedControlColor) : .clear,
                    in: RoundedRectangle(cornerRadius: 5)
                )
                .foregroundStyle(selectedResultTab == index ? .primary : .secondary)
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder
    private var resultContent: some View {
        if executions.isEmpty {
            Text("Results will appear here after you run a query (⌘↵).")
                .font(.callout)
                .foregroundStyle(.tertiary)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color(nsColor: .textBackgroundColor))
        } else if selectedResultTab == 0 {
            executionLog
        } else {
            let idx = selectedResultTab - 1
            if idx < viewableTabs.count {
                let entry = viewableTabs[idx].entry
                switch entry.outcome {
                case .rows(let r, let isCapped):
                    resultTabContent(result: r, isCapped: isCapped)
                case .explain(let er):
                    ExplainPlanView(result: er)
                default:
                    Color(nsColor: .textBackgroundColor)
                }
            } else {
                Color(nsColor: .textBackgroundColor)
            }
        }
    }

    /// Unified ordered list of tabs that have a dedicated view (rows or explain plan).
    private var viewableTabs: [(label: String, entry: ExecutionEntry)] {
        var resultCount = 0
        var explainCount = 0
        return executions.compactMap { entry in
            switch entry.outcome {
            case .rows:
                resultCount += 1
                return ("Result \(resultCount)", entry)
            case .explain:
                explainCount += 1
                return ("Plan \(explainCount)", entry)
            default:
                return nil
            }
        }
    }

    // MARK: - Execution log

    private var executionLog: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                if executionsTruncated {
                    Text("Showing the \(executionHistoryCap) most recent results.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                    Divider()
                }
                ForEach(executions) { entry in
                    executionLogRow(entry)
                    Divider()
                }
            }
        }
        .background(Color(nsColor: .textBackgroundColor))
    }

    private func executionLogRow(_ entry: ExecutionEntry) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Text("[\(entry.index)]")
                .foregroundStyle(.tertiary)
                .frame(width: 28, alignment: .trailing)
            Text(sqlPreview(entry.sql))
                .foregroundStyle(.secondary)
                .lineLimit(1)
            Spacer(minLength: 12)
            logOutcomeView(entry)
        }
        .font(.system(size: contentFontSize - 1, design: .monospaced))
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
    }

    @ViewBuilder
    private func logOutcomeView(_ entry: ExecutionEntry) -> some View {
        switch entry.outcome {
        case .running:
            ProgressView().controlSize(.mini)
        case .rows(let r, let isCapped):
            HStack(spacing: 6) {
                Text("\(r.rows.count) row\(r.rows.count == 1 ? "" : "s") · \(String(format: "%.3fs", r.duration))")
                    .foregroundStyle(.secondary)
                if isCapped {
                    Text("(capped)").foregroundStyle(.orange)
                }
                if let tabIdx = resultTabIndex(for: entry) {
                    Button("→ Result \(tabIdx)") { selectedResultTab = tabIdx }
                        .buttonStyle(.borderless)
                        .foregroundStyle(.tint)
                }
            }
        case .ok(let dur):
            Text("OK · \(String(format: "%.3fs", dur))")
                .foregroundStyle(.secondary)
        case .error(let msg):
            Text(msg)
                .foregroundStyle(.red)
                .lineLimit(3)
                .multilineTextAlignment(.trailing)
        case .explain(let er):
            HStack(spacing: 6) {
                if let exec = er.executionMs {
                    Text(String(format: "%.3f ms", exec)).foregroundStyle(.secondary)
                } else {
                    Text(String(format: "%.3fs", er.duration)).foregroundStyle(.secondary)
                }
                if let tabIdx = viewableTabIndex(for: entry) {
                    Button("→ Plan \(tabIdx)") { selectedResultTab = tabIdx }
                        .buttonStyle(.borderless)
                        .foregroundStyle(.tint)
                }
            }
        case .cancelled:
            Text("Cancelled")
                .foregroundStyle(.secondary)
        }
    }

    private func sqlPreview(_ sql: String) -> String {
        let first = sql.split(separator: "\n", maxSplits: 1).first.map(String.init) ?? sql
        let t = first.trimmingCharacters(in: .whitespaces)
        return t.count > 80 ? String(t.prefix(77)) + "…" : t
    }

    private func resultTabIndex(for entry: ExecutionEntry) -> Int? {
        viewableTabIndex(for: entry)
    }

    private func viewableTabIndex(for entry: ExecutionEntry) -> Int? {
        guard let idx = viewableTabs.firstIndex(where: { $0.entry.id == entry.id }) else { return nil }
        return idx + 1  // 1-based; 0 is the Log tab
    }

    // MARK: - Result tab content

    private func resultTabContent(result: QueryResult, isCapped: Bool) -> some View {
        VStack(spacing: 0) {
            HStack {
                Text("\(result.rows.count) row\(result.rows.count == 1 ? "" : "s")")
                    .font(.caption).foregroundStyle(.secondary)
                Text("·").foregroundStyle(.tertiary)
                Text(String(format: "%.3fs", result.duration))
                    .font(.caption).foregroundStyle(.secondary)
                if isCapped {
                    Text("·").foregroundStyle(.tertiary)
                    Text("Showing first \(tuskPageSize) rows")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                if !result.rows.isEmpty {
                    ResultActionMenu(actions: resultActions(for: result))
                }
            }
            // Same 8pt margin as the grid's cells below it.
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .background(.bar)
            Divider()
            ResultsGrid(result: result)
        }
    }

    private func resultActions(for result: QueryResult) -> [ResultAction] {
        [
            ResultAction(
                id: "copy-csv",
                title: "Copy CSV",
                systemImage: "doc.on.clipboard",
                help: "Copy all rows as CSV",
                confirmation: "Copied!"
            ) { done in
                copyRowsAsCSV(columns: result.columns, rows: result.rows, completion: done)
            },
            ResultAction(
                id: "copy-json",
                title: "Copy JSON",
                systemImage: "doc.on.clipboard",
                help: "Copy all rows as JSON",
                confirmation: "Copied!"
            ) { done in
                copyRowsAsJSON(columns: result.columns, rows: result.rows, completion: done)
            },
            ResultAction(
                id: "export-csv",
                title: "Export CSV",
                systemImage: "square.and.arrow.up",
                help: "Save all rows to a CSV file"
            ) { _ in
                exportCSV(result)
            },
        ]
    }

    // MARK: - Run query

    private func runQuery() async {
        await execute(sql: sql)
    }

    private func runCurrentQuery() async {
        let nsSQL = sql as NSString
        let candidate: String
        if selectedRange.length > 0 {
            let safeLocation = min(selectedRange.location, nsSQL.length)
            let safeLength   = min(selectedRange.length, nsSQL.length - safeLocation)
            candidate = nsSQL.substring(with: NSRange(location: safeLocation, length: safeLength))
        } else {
            guard let found = statementAtCursor(in: sql, cursorLocation: selectedRange.location) else { return }
            candidate = found
        }
        let trimmed = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        await execute(sql: trimmed)
    }

    private func persistResultStateToTab() {
        guard let index = appState.queryTabs.firstIndex(where: { $0.id == tab.id }) else { return }
        appState.queryTabs[index].executions = executions
    }

    /// Shared execution engine used by both Run All and Run Current.
    /// Splits `sql` into statements, runs them sequentially, stops on first error.
    private func execute(sql: String) async {
        let liveConnectionID = appState.queryTabs.first(where: { $0.id == tab.id })?.connectionID
        guard let client = liveConnectionID.flatMap({ appState.clients[$0] }) else { return }

        let statements = splitStatements(sql)
        guard !statements.isEmpty else { return }

        executions = []
        executionsTruncated = false
        selectedResultTab = 0
        isRunning = true
        persistResultStateToTab()

        for stmt in statements {
            guard !Task.isCancelled else {
                isRunning = false
                persistResultStateToTab()
                return
            }
            let idx = executions.count + 1
            executions.append(ExecutionEntry(index: idx, sql: stmt, outcome: .running))
            // Cap history — drop the oldest entry when limit is exceeded
            if executions.count > executionHistoryCap {
                executions.removeFirst()
                executionsTruncated = true
            }
            let entryIndex = executions.count - 1

            let (finalSQL, capped) = cappedSQL(stmt)
            do {
                let r = try await client.query(finalSQL, rowLimit: tuskPageSize)
                // If Stop was pressed while the query was running, discard the result.
                guard !Task.isCancelled else {
                    executions[entryIndex].outcome = .cancelled
                    isRunning = false
                    persistResultStateToTab()
                    return
                }
                if !capped && r.columns.isEmpty {
                    executions[entryIndex].outcome = .ok(duration: r.duration)
                } else {
                    executions[entryIndex].outcome = .rows(r, isCapped: capped && r.rows.count == tuskPageSize)
                }
            } catch is CancellationError {
                executions[entryIndex].outcome = .cancelled
                isRunning = false
                persistResultStateToTab()
                return
            } catch {
                // pg_cancel_backend delivers the cancel as a server error, not CancellationError.
                // Treat any error on a cancelled task as cancelled.
                if Task.isCancelled {
                    executions[entryIndex].outcome = .cancelled
                    isRunning = false
                    persistResultStateToTab()
                    return
                }
                executions[entryIndex].outcome = .error(error.localizedDescription)
                break
            }
        }

        isRunning = false

        // Auto-refresh schema if any DDL statement succeeded
        let ddlPrefixes = ["CREATE", "DROP", "ALTER"]
        let hasDDL = executions.contains { entry in
            guard case .ok = entry.outcome else { return false }
            let prefix = entry.sql.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
            return ddlPrefixes.contains { prefix.hasPrefix($0) }
        }
        if hasDDL,
           let connID = liveConnectionID,
           let connection = appState.connections.first(where: { $0.id == connID }) {
            Task { try? await appState.refreshSchema(for: connection) }
        }

        // Auto-switch to Result 1 for the common single-SELECT-no-error case
        let hasError = executions.contains { if case .error = $0.outcome { true } else { false } }
        let resultCount = executions.filter { if case .rows = $0.outcome { true } else { false } }.count
        if resultCount == 1 && !hasError { selectedResultTab = 1 }

        persistResultStateToTab()

        // Fire a macOS notification if the query took long enough and the app is in the background
        let totalDuration = executions.reduce(0.0) { sum, entry in
            switch entry.outcome {
            case .ok(let d):        return sum + d
            case .rows(let r, _):   return sum + r.duration
            default:                return sum
            }
        }
        let threshold = queryNotifyThreshold
        if threshold >= 0, totalDuration >= Double(threshold), !NSApp.isActive {
            let connectionName = appState.connections.first(where: { $0.id == liveConnectionID })?.name ?? "Tusk"
            sendQueryCompletionNotification(
                connectionName: connectionName,
                duration: totalDuration,
                succeeded: !hasError,
                tabID: tab.id
            )
        }
    }

    // MARK: - Notifications

    private func sendQueryCompletionNotification(connectionName: String, duration: TimeInterval, succeeded: Bool, tabID: UUID) {
        let center = UNUserNotificationCenter.current()
        center.requestAuthorization(options: [.alert, .sound]) { granted, _ in
            guard granted else { return }
            let content = UNMutableNotificationContent()
            content.title = succeeded ? "Query completed" : "Query failed"
            let durationStr = duration < 60
                ? String(format: "%.1f s", duration)
                : String(format: "%.0f m %.0f s", floor(duration / 60), duration.truncatingRemainder(dividingBy: 60))
            content.body = "\(connectionName) · \(durationStr)"
            content.sound = .default
            content.userInfo = ["tabID": tabID.uuidString]
            let request = UNNotificationRequest(identifier: tabID.uuidString + "-\(Date().timeIntervalSince1970)",
                                                content: content, trigger: nil)
            center.add(request, withCompletionHandler: nil)
        }
    }

    // MARK: - Explain

    private func explainCurrentQuery() async {
        let nsSQL = sql as NSString
        let candidate: String
        if selectedRange.length > 0 {
            let safeLocation = min(selectedRange.location, nsSQL.length)
            let safeLength   = min(selectedRange.length, nsSQL.length - safeLocation)
            candidate = nsSQL.substring(with: NSRange(location: safeLocation, length: safeLength))
        } else {
            guard let found = statementAtCursor(in: sql, cursorLocation: selectedRange.location) else { return }
            candidate = found
        }
        let stmts = splitStatements(candidate)
        guard stmts.count == 1 else {
            executions = [ExecutionEntry(index: 1, sql: candidate,
                                         outcome: .error(stmts.isEmpty
                                             ? "Nothing to explain"
                                             : "Explain requires exactly one statement — select a single statement"))]
            selectedResultTab = 0
            return
        }
        let (clean, _) = cappedSQL(stmts[0])
        await executeExplain(sql: clean)
    }

    private func executeExplain(sql: String) async {
        let liveConnectionID = appState.queryTabs.first(where: { $0.id == tab.id })?.connectionID
        guard let client = liveConnectionID.flatMap({ appState.clients[$0] }) else { return }

        executions = []
        selectedResultTab = 0
        isRunning = true
        persistResultStateToTab()

        let idx = 1
        executions.append(ExecutionEntry(index: idx, sql: sql, outcome: .running))

        let explainSQL = "EXPLAIN (FORMAT JSON, ANALYZE, BUFFERS) \(sql)"
        do {
            let r = try await client.query(explainSQL)
            guard !Task.isCancelled else {
                executions[0].outcome = .cancelled
                isRunning = false
                persistResultStateToTab()
                return
            }
            if let jsonText = r.rows.first?.first.flatMap({ if case .text(let s) = $0 { return s }; return nil }),
               let er = ExplainResult.parse(jsonText: jsonText, duration: r.duration) {
                executions[0].outcome = .explain(er)
            } else {
                executions[0].outcome = .error("Could not parse EXPLAIN output")
            }
        } catch is CancellationError {
            executions[0].outcome = .cancelled
            isRunning = false
            persistResultStateToTab()
            return
        } catch {
            if Task.isCancelled {
                executions[0].outcome = .cancelled
                isRunning = false
                persistResultStateToTab()
                return
            }
            executions[0].outcome = .error(error.localizedDescription)
        }

        isRunning = false
        // Auto-switch to the plan tab
        if case .explain = executions[0].outcome { selectedResultTab = 1 }
        persistResultStateToTab()
    }

    // MARK: - Cancel execution

    private func cancelExecution() {
        executeTask?.cancel()
        executeTask = nil
        // Mark any still-running entries as cancelled and clear the spinner immediately.
        for i in executions.indices {
            if case .running = executions[i].outcome {
                executions[i].outcome = .cancelled
            }
        }
        isRunning = false
        persistResultStateToTab()
        // Signal PostgreSQL to cancel the backend query so the actor connection is
        // unblocked — use the view's direct client reference rather than looking up
        // through appState.queryTabs (which may already be removed on tab close).
        if let client {
            Task { await client.cancelCurrentQuery() }
        }
    }

    // MARK: - Toggle line comments

    /// Toggles `-- ` prefix on all lines touched by the current selection (or the cursor line).
    /// If every affected line already begins with `-- `, removes the prefix; otherwise adds it.
    private func toggleLineComments() {
        let nsSQL = sql as NSString
        let len = nsSQL.length
        guard len > 0 else { return }

        // Determine the character range covering all selected (or cursor) lines.
        let selLoc    = min(selectedRange.location, len)
        let selEnd    = min(selLoc + selectedRange.length, len)
        let lineStart = nsSQL.lineRange(for: NSRange(location: selLoc, length: 0)).location
        let lineEnd   = nsSQL.lineRange(for: NSRange(location: max(selLoc, selEnd > 0 ? selEnd - 1 : selEnd), length: 0))
        let coverRange = NSRange(location: lineStart, length: NSMaxRange(lineEnd) - lineStart)

        // Collect the individual line ranges within that span.
        var lineRanges: [NSRange] = []
        var pos = coverRange.location
        while pos < NSMaxRange(coverRange) {
            let lr = nsSQL.lineRange(for: NSRange(location: pos, length: 0))
            lineRanges.append(lr)
            let next = NSMaxRange(lr)
            if next <= pos { break }
            pos = next
        }
        guard !lineRanges.isEmpty else { return }

        // Decide: uncomment if every non-empty line already starts with "--".
        let nonEmpty = lineRanges.filter { r in
            let line = nsSQL.substring(with: r)
            return !line.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        let allCommented = !nonEmpty.isEmpty && nonEmpty.allSatisfy { r in
            nsSQL.substring(with: r).hasPrefix("--")
        }

        // Compute per-line deltas to adjust the selection after mutation.
        // Each delta is +3 (add "-- "), -3 (remove "-- "), or -2 (remove "--").
        var lineDeltas: [Int] = lineRanges.map { lr in
            if allCommented {
                let line = nsSQL.substring(with: lr)
                return line.hasPrefix("-- ") ? -3 : (line.hasPrefix("--") ? -2 : 0)
            } else {
                return 3
            }
        }

        // Build the new string by mutating line by line (process in reverse to keep ranges valid).
        var mutSQL = sql
        for (i, lr) in lineRanges.enumerated().reversed() {
            let line = nsSQL.substring(with: lr)
            guard let swiftRange = Range(lr, in: mutSQL) else { lineDeltas[i] = 0; continue }
            if allCommented {
                if line.hasPrefix("-- ") {
                    mutSQL.replaceSubrange(swiftRange, with: line.replacingCharacters(in: line.startIndex..<line.index(line.startIndex, offsetBy: 3), with: ""))
                } else if line.hasPrefix("--") {
                    mutSQL.replaceSubrange(swiftRange, with: line.replacingCharacters(in: line.startIndex..<line.index(line.startIndex, offsetBy: 2), with: ""))
                }
            } else {
                mutSQL.replaceSubrange(swiftRange, with: "-- " + line)
            }
        }

        // Adjust selectedRange: sum deltas for lines whose start is at or before selLoc/selEnd.
        var locDelta = 0
        var endDelta = 0
        for (idx, lr) in lineRanges.enumerated() {
            if lr.location <= selLoc { locDelta += lineDeltas[idx] }
            if lr.location < selEnd  { endDelta += lineDeltas[idx] }
        }
        let newLen    = (mutSQL as NSString).length
        let newLoc    = max(0, min(selLoc + locDelta, newLen))
        let rawEnd    = selEnd + endDelta
        let newSelLen = max(0, min(rawEnd, newLen) - newLoc)
        sql = mutSQL
        selectedRange = NSRange(location: newLoc, length: newSelLen)
    }

    // MARK: - Statement splitting

    /// Splits `sql` into trimmed statements using the same quote-aware state
    /// machine as `statementAtCursor`. Empty segments are excluded.
    private func splitStatements(_ sql: String) -> [String] {
        let ns  = sql as NSString
        let len = ns.length
        guard len > 0 else { return [] }

        let apostrophe = unichar(UnicodeScalar("'").value)
        let dollar     = unichar(UnicodeScalar("$").value)
        let semicolon  = unichar(UnicodeScalar(";").value)
        let hyphen     = unichar(UnicodeScalar("-").value)
        let slash      = unichar(UnicodeScalar("/").value)
        let asterisk   = unichar(UnicodeScalar("*").value)
        let newline    = unichar(UnicodeScalar("\n").value)
        let cr         = unichar(UnicodeScalar("\r").value)
        let underscore = unichar(UnicodeScalar("_").value)

        enum State { case normal, singleQuote, dollarQuote([unichar]), lineComment, blockComment }

        var results: [String] = []
        var state: State = .normal
        var stmtStart = 0
        var i = 0

        func flush() {
            let s = ns.substring(with: NSRange(location: stmtStart, length: i - stmtStart))
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !s.isEmpty { results.append(s) }
        }

        while i < len {
            let ch   = ns.character(at: i)
            let next = i + 1 < len ? ns.character(at: i + 1) : 0

            switch state {
            case .normal:
                if ch == apostrophe {
                    state = .singleQuote; i += 1
                } else if ch == hyphen && next == hyphen {
                    state = .lineComment; i += 2
                } else if ch == slash && next == asterisk {
                    state = .blockComment; i += 2
                } else if ch == dollar {
                    var j = i + 1
                    while j < len {
                        let jc = ns.character(at: j)
                        let isIdent = (jc >= 65 && jc <= 90) || (jc >= 97 && jc <= 122) ||
                                      (jc >= 48 && jc <= 57) || jc == underscore
                        guard isIdent else { break }
                        j += 1
                    }
                    if j < len && ns.character(at: j) == dollar {
                        var tag: [unichar] = []
                        for k in i...j { tag.append(ns.character(at: k)) }
                        state = .dollarQuote(tag); i = j + 1
                    } else { i += 1 }
                } else if ch == semicolon {
                    flush(); stmtStart = i + 1; i += 1
                } else { i += 1 }

            case .singleQuote:
                if ch == apostrophe && next == apostrophe { i += 2 }
                else if ch == apostrophe { state = .normal; i += 1 }
                else { i += 1 }

            case .dollarQuote(let tag):
                let tl = tag.count
                if i + tl <= len && (0..<tl).allSatisfy({ ns.character(at: i + $0) == tag[$0] }) {
                    state = .normal; i += tl
                } else { i += 1 }

            case .lineComment:
                if ch == newline || ch == cr { state = .normal }
                i += 1

            case .blockComment:
                if ch == asterisk && next == slash { state = .normal; i += 2 }
                else { i += 1 }
            }
        }

        flush()
        return results
    }

    /// Wraps SELECT/WITH queries in a subquery capped at `tuskPageSize`.
    /// Non-SELECT statements are returned unchanged.
    /// Note: the subquery wrapping is a DB-side optimisation; the hard row cap
    /// is enforced independently by DatabaseClient.query(rowLimit:).
    private func cappedSQL(_ sql: String) -> (sql: String, capped: Bool) {
        // Strip trailing single-line comments before stripping semicolons —
        // otherwise "SELECT ... ; -- comment" leaves the semicolon in place
        // and the capped subquery becomes invalid SQL.
        let stripped = sql
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: #"\s*--[^\r\n]*$"#, with: "", options: .regularExpression)
            .trimmingCharacters(in: CharacterSet(charactersIn: ";").union(.whitespacesAndNewlines))
        let lower = stripped.lowercased()
        guard lower.hasPrefix("select") || lower.hasPrefix("with") else {
            return (sql, false)
        }
        return ("SELECT * FROM (\(stripped)) AS _tusk_result LIMIT \(tuskPageSize)", true)
    }

    // MARK: - Export

    private func exportCSV(_ result: QueryResult) {
        exportResultAsCSV(result, defaultName: "query_result")
    }

    // MARK: - Statement at cursor

    /// Returns the SQL statement that contains `cursorLocation` (UTF-16 offset),
    /// or nil if the position is empty. Handles single-quoted strings, dollar-quoted
    /// strings, line comments, and block comments; semicolons only terminate
    /// statements in the normal state.
    private func statementAtCursor(in sql: String, cursorLocation: Int) -> String? {
        let ns  = sql as NSString
        let len = ns.length
        guard len > 0, cursorLocation >= 0 else { return nil }
        let cursor = min(cursorLocation, len)

        let apostrophe = unichar(UnicodeScalar("'").value)
        let dollar     = unichar(UnicodeScalar("$").value)
        let semicolon  = unichar(UnicodeScalar(";").value)
        let hyphen     = unichar(UnicodeScalar("-").value)
        let slash      = unichar(UnicodeScalar("/").value)
        let asterisk   = unichar(UnicodeScalar("*").value)
        let newline    = unichar(UnicodeScalar("\n").value)
        let cr         = unichar(UnicodeScalar("\r").value)
        let underscore = unichar(UnicodeScalar("_").value)

        enum State { case normal, singleQuote, dollarQuote([unichar]), lineComment, blockComment }

        var state: State = .normal
        var stmtStart = 0
        var i = 0

        func stmtSubstring() -> String? {
            let s = ns.substring(with: NSRange(location: stmtStart, length: i - stmtStart))
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return s.isEmpty ? nil : s
        }

        while i < len {
            let ch   = ns.character(at: i)
            let next = i + 1 < len ? ns.character(at: i + 1) : 0

            switch state {
            case .normal:
                if ch == apostrophe {
                    state = .singleQuote; i += 1
                } else if ch == hyphen && next == hyphen {
                    state = .lineComment; i += 2
                } else if ch == slash && next == asterisk {
                    state = .blockComment; i += 2
                } else if ch == dollar {
                    // Try to match $tag$ or $$
                    var j = i + 1
                    while j < len {
                        let jc = ns.character(at: j)
                        let isIdent = (jc >= 65 && jc <= 90) || (jc >= 97 && jc <= 122) ||
                                      (jc >= 48 && jc <= 57) || jc == underscore
                        guard isIdent else { break }
                        j += 1
                    }
                    if j < len && ns.character(at: j) == dollar {
                        var tag: [unichar] = []
                        for k in i...j { tag.append(ns.character(at: k)) }
                        state = .dollarQuote(tag); i = j + 1
                    } else {
                        i += 1
                    }
                } else if ch == semicolon {
                    if cursor >= stmtStart && cursor <= i { return stmtSubstring() }
                    stmtStart = i + 1; i += 1
                } else {
                    i += 1
                }

            case .singleQuote:
                if ch == apostrophe && next == apostrophe { i += 2 }
                else if ch == apostrophe { state = .normal; i += 1 }
                else { i += 1 }

            case .dollarQuote(let tag):
                let tl = tag.count
                if i + tl <= len && (0..<tl).allSatisfy({ ns.character(at: i + $0) == tag[$0] }) {
                    state = .normal; i += tl
                } else { i += 1 }

            case .lineComment:
                if ch == newline || ch == cr { state = .normal }
                i += 1

            case .blockComment:
                if ch == asterisk && next == slash { state = .normal; i += 2 }
                else { i += 1 }
            }
        }

        // Cursor is in the final segment (no trailing semicolon).
        // Guard: cursor must be at or after the first actual content character —
        // not just in leading whitespace or comments before the next statement.
        guard cursor >= stmtStart else { return nil }
        var ci = stmtStart
        while ci < len {
            let c  = ns.character(at: ci)
            let n2 = ci + 1 < len ? ns.character(at: ci + 1) : 0
            if c == 32 || c == 9 || c == 10 || c == 13 {
                ci += 1
            } else if c == hyphen && n2 == hyphen {
                ci += 2
                while ci < len && ns.character(at: ci) != newline && ns.character(at: ci) != cr { ci += 1 }
            } else if c == slash && n2 == asterisk {
                ci += 2
                while ci + 1 < len && !(ns.character(at: ci) == asterisk && ns.character(at: ci + 1) == slash) { ci += 1 }
                ci += 2
            } else { break }
        }
        guard cursor >= ci else { return nil }
        return stmtSubstring()
    }
}

// MARK: - Results grid

/// A clicked cell whose column has more than one link target.
private struct LinkChoice: Identifiable {
    let id: String
    let links: [ColumnLink]
    let value: FilterValue
}

/// How much of a value a single-line cell can ever show. Anything past the first line
/// is off-screen, and anything past this many characters is wider than a cell at any
/// usable width — so building `Text` from the whole of a large JSON blob would cost
/// layout and diffing for pixels that never render. Shared by the grid's fit-to-contents
/// measurement so the two cannot drift apart.
let gridCellSampleLength = 200

/// Vertical padding inside a data cell. File-level so the grid's page-scroll maths and
/// the row/cell views measure a row the same way.
let gridCellVerticalPadding: CGFloat = 5

/// The part of a value a single-line cell actually shows: the first line, capped at
/// `gridCellSampleLength` characters, with an ellipsis when something was cut. Walks at
/// most that many characters, so it costs the same on a 20-byte value and a 20 KB one.
func visibleCellValue(_ value: String) -> String {
    var end = value.startIndex
    var count = 0
    while end < value.endIndex, count < gridCellSampleLength, !value[end].isNewline {
        end = value.index(after: end)
        count += 1
    }
    let head = String(value[..<end])
    return end < value.endIndex ? head + "…" : head
}

/// The `Text` for one cell. Pure over `(cell, isLink)`, so it lives at file scope and
/// both the plain and link cases feed through `visibleCellValue`.
func cellTextView(_ cell: QueryCell, isLink: Bool) -> Text {
    if cell.isNull {
        return Text("NULL").foregroundStyle(.tertiary).italic()
    }
    if case .text(let s) = cell, s.isEmpty {
        return Text("''").foregroundStyle(.tertiary).italic()
    }
    if isLink {
        return Text(visibleCellValue(cell.displayValue)).foregroundStyle(.tint).underline()
    }
    // A checkbox reads at a glance in a way "true" / "false" never does. Kept after the
    // link case so a linked column always still looks clickable.
    if case .bool(let flag) = cell {
        let box = Text(Image(systemName: flag ? "checkmark.square.fill" : "square"))
        return flag ? box.foregroundStyle(.tint) : box.foregroundStyle(.secondary)
    }
    return Text(visibleCellValue(cell.displayValue)).foregroundStyle(.primary)
}

struct ResultsGrid: View {
    let result: QueryResult
    /// Identifies the per-table config (order, visibility, pinning, widths, links)
    /// in `TableConfigStore`. Nil disables all column configuration — that is the
    /// case for ad-hoc result sets, which have no table to attach settings to.
    var configKey: String? = nil
    /// Owning connection, used by the config sheet to browse link targets.
    var connectionID: UUID? = nil
    /// Foreign keys declared on the source table — forward links to a parent row.
    var foreignKeys: [ForeignKeyInfo] = []
    /// Foreign keys elsewhere pointing at this table — reverse links to the rows that
    /// reference this one, e.g. `id` → `order_items.order_id`.
    var incomingReferences: [IncomingReference] = []
    /// Called when a link cell is clicked, with the link and the cell's value.
    var onOpenLink: ((ColumnLink, FilterValue) -> Void)? = nil
    /// Labels of expression-backed columns. They have no underlying column to
    /// UPDATE, so they are excluded from inline editing.
    var derivedLabels: Set<String> = []
    /// Set to a fresh UUID to open the column config sheet from outside the grid —
    /// the toolbar button, since a header right-click is not discoverable.
    var configRequestID: UUID? = nil
    /// Called after a config change is persisted, so the owner can re-query when the
    /// change affects the SELECT list.
    var onConfigChanged: ((TableViewConfig) -> Void)? = nil
    var copyAsInsert: (([[QueryCell]]) -> Void)? = nil
    /// Schema column metadata — when provided with `onExecuteSQL`, enables edit/delete.
    var tableColumns: [ColumnInfo] = []
    /// Source table, when the grid is showing one. Used for generated SQL and to
    /// sample JSON keys from the config sheet.
    var schemaName: String = ""
    var tableName: String = ""

    /// Qualified table name (e.g. `"public"."users"`) for generated SQL.
    private var qualifiedTableName: String {
        "\(quoteIdentifier(schemaName)).\(quoteIdentifier(tableName))"
    }
    /// Called with a SQL string (UPDATE or DELETE) to execute and refresh.
    var onExecuteSQL: ((String) async throws -> Void)? = nil
    /// Currently active sort column name — when provided, enables sort indicators.
    var sortColumn: String? = nil
    /// Current sort direction — true = ASC.
    var sortAscending: Bool = true
    /// Called when user taps a column header to sort. Nil disables sorting UI.
    var onSortByColumn: ((String) -> Void)? = nil

    @State private var expandedCell: CellDetailContent? = nil
    @State private var selectedRows: Set<Int> = []
    @State private var lastSelectedRow: Int? = nil
    @FocusState private var isFocused: Bool
    @AppStorage("tusk.content.fontSize")   private var contentFontSize   = 13.0
    /// Read only to measure with — the grid itself inherits the font from the
    /// detail area, but a fit has to know which family it is measuring in.
    @AppStorage("tusk.content.fontDesign") private var contentFontDesign: TuskFontDesign = .sansSerif
    @State private var scrollProxy: ScrollViewProxy? = nil
    @State private var keyboardCursor: Int? = nil
    /// The cell ⌘C copies — a single-cell cursor set by clicking a cell, kept apart
    /// from the row selection. It copies the whole value even when the column is too
    /// narrow to show it, so a copy is never just the truncated text.
    @State private var cellCursor: CellCursor? = nil

    // Column layout — order, visibility, pinning, widths and links all live in the
    // per-table config, read from and written back to TableConfigStore.
    private let defaultColumnWidth: CGFloat = 150
    /// Width of the resize strip at a column's right edge. Shared with the header's
    /// own cursor region, which is inset by exactly this much to stay clear of it.
    private let resizeHandleWidth: CGFloat = 6
    /// Narrowest a column can be made, by either the drag handle or a fit.
    private let minColumnWidth: CGFloat = 50
    /// Widest a fit will go. Without a ceiling, one JSON or description column takes
    /// the whole window and pushes every other column off the right edge.
    private let maxFittedWidth: CGFloat = 500
    /// Vertical padding inside a data cell — the breathing room above and below the
    /// text. Also what the page-scroll maths measures a row by, so the two cannot
    /// drift apart. The row and cell views measure the same padding.
    private let cellVerticalPadding = gridCellVerticalPadding
    @State private var config = TableViewConfig()
    /// The resize in progress. One at a time — there is only one pointer — so this is
    /// a single value rather than a table keyed by column, which is also what keeps a
    /// leftover entry from ever landing on the wrong column after a reorder.
    @State private var columnDrag: ColumnDrag? = nil

    private struct ColumnDrag {
        let column: String
        /// Fixed for the life of one gesture and different between two, which is what
        /// lets a new drag be told apart from a continuing one.
        let startLocation: CGPoint
        let startWidth: CGFloat
    }

    /// Points at one cell by row and column. Equatable so a cell can ask whether it is
    /// the one under the cursor.
    private struct CellCursor: Equatable {
        let rowIndex: Int
        let colIndex: Int
    }
    @State private var syncedRow: Int? = nil
    @State private var showingColumnConfig = false
    /// Set when a clicked cell has more than one link and the user must pick one.
    @State private var linkChoice: LinkChoice? = nil

    private func columnName(_ colIndex: Int) -> String {
        result.columns.indices.contains(colIndex) ? result.columns[colIndex].name : ""
    }

    private func columnWidth(_ colIndex: Int) -> CGFloat {
        config.widths[columnName(colIndex)].map { CGFloat($0) } ?? defaultColumnWidth
    }

    // MARK: - Fit column to contents

    /// Sizes a column to the widest thing in it, clamped at both ends. Only the rows
    /// in hand are measured — the rest of the table is a query away, and the user
    /// asked to fit what they are looking at.
    private func fitColumnToContents(_ colIndex: Int) {
        let name = columnName(colIndex)
        guard !name.isEmpty else { return }
        config.widths[name] = Double(fittedWidth(colIndex))
        persistConfig()
    }

    private func fittedWidth(_ colIndex: Int) -> CGFloat {
        // 8pt of padding either side of the text, plus 2pt of slack so the last
        // glyph never sits under the cell border, which is drawn inside the frame.
        let chrome: CGFloat = 18
        let cellFont = gridFont(weight: .regular)
        var widest = measuredWidth(columnName(colIndex), font: gridFont(weight: .semibold))
            + headerAccessoryWidth(colIndex)

        for row in result.rows where row.indices.contains(colIndex) {
            // Everything past the ceiling fits identically, so there is nothing left
            // to learn from the remaining rows.
            guard widest + chrome < maxFittedWidth else { break }
            widest = max(widest, renderedWidth(row[colIndex], font: cellFont))
        }
        return min(max(widest + chrome, minColumnWidth), maxFittedWidth)
    }

    /// The width of what a cell actually shows, which is not always `displayValue`:
    /// a boolean renders as a checkbox and an empty string as `''`. Fitting to
    /// `displayValue` would size a boolean column for the word "false".
    private func renderedWidth(_ cell: QueryCell, font: NSFont) -> CGFloat {
        switch cell {
        // A symbol rather than text. Square SF Symbols lay out at roughly 1.2× the
        // point size, which no string measures out to.
        case .bool:                        return CGFloat(contentFontSize) * 1.2
        case .null:                        return measuredWidth("NULL", font: font)
        case .text(let s) where s.isEmpty: return measuredWidth("''", font: font)
        default:
            // The same bounded prefix the cell renders — first line, capped — so what is
            // measured is what is shown. `visibleCellValue` caps first, so measuring a
            // 20 kB blob costs the same as a word.
            return measuredWidth(visibleCellValue(cell.displayValue), font: font)
        }
    }

    private func measuredWidth(_ text: String, font: NSFont) -> CGFloat {
        (text as NSString).size(withAttributes: [.font: font]).width.rounded(.up)
    }

    /// Room for the link glyph and the sort arrow, which sit beside the header label.
    private func headerAccessoryWidth(_ colIndex: Int) -> CGFloat {
        var extra: CGFloat = 0
        if !links(forColumn: columnName(colIndex)).isEmpty { extra += 16 }
        if sortColumn == columnName(colIndex) { extra += 14 }
        return extra
    }

    /// AppKit's match for the SwiftUI font the grid renders in, so what is measured
    /// here is the width the text will actually take up.
    private func gridFont(weight: NSFont.Weight) -> NSFont {
        let size = CGFloat(contentFontSize)
        let system = NSFont.systemFont(ofSize: size, weight: weight)
        switch contentFontDesign {
        case .sansSerif:  return system
        case .monospaced: return NSFont.monospacedSystemFont(ofSize: size, weight: weight)
        case .serif, .rounded:
            let design: NSFontDescriptor.SystemDesign = contentFontDesign == .serif ? .serif : .rounded
            guard let descriptor = system.fontDescriptor.withDesign(design) else { return system }
            return NSFont(descriptor: descriptor, size: size) ?? system
        }
    }

    private func loadConfig() {
        guard let configKey else {
            config = TableViewConfig()
            return
        }
        config = TableConfigStore.shared.config(for: configKey)
    }

    private func persistConfig() {
        guard let configKey else { return }
        TableConfigStore.shared.save(config, for: configKey)

        // Shared copies rewrite same-schema links to relative — see `sharedCopy`.
        if config.applyToAllSchemasWithSameName, let connectionID {
            TableConfigStore.shared.saveNameOnly(
                config.sharedCopy(sourceSchema: schemaName), connectionID: connectionID, table: tableName
            )
        }

        if config.applyToAllConnectionsWithSameName {
            TableConfigStore.shared.saveGlobalNameOnly(
                config.sharedCopy(sourceSchema: schemaName), table: tableName
            )
        }

        onConfigChanged?(config)
    }

    /// Expression-backed columns cannot be edited — there is no column behind the
    /// alias for an UPDATE to target.
    private func isDerived(_ colIndex: Int) -> Bool {
        derivedLabels.contains(columnName(colIndex))
    }

    /// Columns in display order with hidden ones dropped. Both layouts, the header
    /// and every row already render from an explicit index list, so ordering and
    /// hiding fall out of changing just this.
    private var orderedVisibleIndices: [Int] {
        let indices = configKey == nil
            ? Array(result.columns.indices)
            : config.visibleIndices(for: result.columns)
        // ctid and xmin are here so a keyless table can be edited, not to be read.
        return indices.filter { !postgresSystemColumns.contains(columnName($0)) }
    }

    private var pinnedColIndices: [Int] {
        orderedVisibleIndices.filter { config.pinned.contains(columnName($0)) }
    }

    private var nonPinnedColIndices: [Int] {
        orderedVisibleIndices.filter { !config.pinned.contains(columnName($0)) }
    }

    private var totalPinnedWidth: CGFloat {
        pinnedColIndices.reduce(0) { $0 + columnWidth($1) }
    }

    /// True when the pinned/scrollable split is showing. The two layouts scroll
    /// differently, so keyboard navigation has to drive whichever one is live.
    private var isTwoPaneLayout: Bool { !pinnedColIndices.isEmpty }

    /// Everywhere a column can open. A configured target replaces the inferred ones;
    /// otherwise the forward foreign key (the row this points at) comes first, then
    /// every reverse reference (the rows that point back at this one).
    private func links(forColumn name: String) -> [ColumnLink] {
        if let configured = config.links[name] { return [configured] }
        return foreignKeys.filter { $0.fromColumn == name }.map(ColumnLink.init)
            + incomingReferences.filter { $0.toColumn == name }.map(ColumnLink.init)
    }

    // Edit-cell sheet state
    @State private var editingRowIndex: Int? = nil
    @State private var editingColIndex: Int? = nil
    @State private var editingText: String = ""
    @State private var editingIsNull: Bool = false
    @State private var isSavingEdit = false
    @State private var editError: String? = nil
    /// True while the edit is happening in the cell itself rather than in the sheet.
    @State private var editingInline = false
    /// A failed inline save. Shown as an alert, with the cell left in edit mode so
    /// the typed value survives the failure.
    @State private var inlineSaveError: String? = nil
    @FocusState private var inlineEditFocused: Bool

    // Delete confirmation state. Holds the row indices awaiting a confirmed delete —
    // one for a plain "Delete Row…", or the whole selection for "Delete N Rows…".
    @State private var deletingRows: [Int]? = nil
    @State private var isDeletingRow = false
    @State private var deleteError: String? = nil

    /// True when we have an executor and some way to name a single row — a primary key,
    /// or failing that the system columns the data browser selects in its place.
    private var canEdit: Bool {
        onExecuteSQL != nil && (!primaryKeyColumns.isEmpty || hasSystemColumns)
    }

    /// How many rows the pending delete would remove — drives the singular/plural
    /// wording in the confirmation alert. Zero when nothing is pending.
    private var deletingRowsCount: Int {
        deletingRows?.count ?? 0
    }

    private var primaryKeyColumns: [ColumnInfo] {
        tableColumns.filter { $0.isPrimaryKey }
    }

    /// True when this result carries `ctid` and `xmin`, which the data browser adds
    /// only for a table it can write to but has no primary key for.
    private var hasSystemColumns: Bool {
        postgresSystemColumns.allSatisfy { name in
            result.columns.contains { $0.name == name }
        }
    }

    var body: some View {
        GeometryReader { geo in
            Group {
                if isTwoPaneLayout {
                    twoPaneLayout()
                } else {
                    singlePaneLayout()
                }
            }
            .focusable()
            .focused($isFocused)
            .focusEffectDisabled()
            // Both handlers stand down while a cell is being edited in place —
            // otherwise ↑/↓ would move the row cursor and ⌘A would select every row
            // instead of the text in the field.
            .onKeyPress(keys: [.upArrow, .downArrow, .pageUp, .pageDown]) { press in
                guard !editingInline else { return .ignored }
                handleKeyNavigation(press: press, viewHeight: geo.size.height)
                return .handled
            }
            .onKeyPress(keys: [.init("a")], phases: .down) { press in
                guard !editingInline, press.modifiers.contains(.command) else { return .ignored }
                handleSelectAll()
                return .handled
            }
            .onKeyPress(keys: [.init("c")], phases: .down) { press in
                guard !editingInline, press.modifiers.contains(.command) else { return .ignored }
                return copyCellCursor() ? .handled : .ignored
            }
        }
        .background(Color(nsColor: .textBackgroundColor))
        .sheet(item: $expandedCell) { content in
            CellDetailView(value: content.value, columnDataType: content.columnDataType)
        }
        .sheet(isPresented: Binding(get: { editingRowIndex != nil && !editingInline }, set: { if !$0 { clearEditing() } })) {
            EditCellSheet(
                columnName: editingColName,
                columnDataType: editingColDataType,
                text: $editingText,
                isNull: $editingIsNull,
                isSaving: isSavingEdit,
                error: editError,
                onSave: { await commitEdit() },
                onCancel: { clearEditing() }
            )
        }
        .alert("Couldn't Save Cell", isPresented: Binding(get: { inlineSaveError != nil }, set: { if !$0 { inlineSaveError = nil } })) {
            Button("OK", role: .cancel) { inlineSaveError = nil }
        } message: {
            Text(inlineSaveError ?? "")
        }
        .alert(deletingRowsCount == 1 ? "Delete Row?" : "Delete \(deletingRowsCount) Rows?", isPresented: Binding(get: { deletingRows != nil }, set: { if !$0 { deletingRows = nil } })) {
            Button("Delete", role: .destructive) {
                if let rowIndices = deletingRows {
                    Task { await commitDelete(rowIndices: rowIndices) }
                }
            }
            Button("Cancel", role: .cancel) { deletingRows = nil }
        } message: {
            Text(deletingRowsCount == 1
                ? "This will permanently delete the row from the database."
                : "This will permanently delete \(deletingRowsCount) rows from the database.")
        }
        .alert("Delete Failed", isPresented: Binding(get: { deleteError != nil }, set: { if !$0 { deleteError = nil } })) {
            Button("OK") { deleteError = nil }
        } message: {
            Text(deleteError ?? "")
        }
        .onChange(of: result.id) {
            selectedRows.removeAll()
            lastSelectedRow = nil
            keyboardCursor = nil
            cellCursor = nil
            // A new result is a new set of rows under the same scroll offset. The grid
            // is no longer torn down and rebuilt between loads — that teardown is what
            // used to put the view back at the top — so the next page has to be scrolled
            // there explicitly, or a page turn from halfway down lands halfway down.
            // Guarded like every other scroll here: row 0 does not exist in an empty
            // result, and `scrollTo` on a missing id is a runtime issue, not a no-op.
            guard !result.rows.isEmpty else { syncedRow = nil; return }
            if isTwoPaneLayout {
                syncedRow = 0
            } else {
                syncedRow = nil
                scrollProxy?.scrollTo(0, anchor: .top)
            }
        }
        // Loaded at the body level rather than inside a layout: which layout renders
        // depends on the pinned set, which is itself part of the config.
        .onAppear { loadConfig() }
        // Reload when the grid is repointed at a different table. Only the column
        // layout is touched — selection and scroll state belong to `result.id`.
        .onChange(of: configKey) { _, _ in
            loadConfig()
        }
        .onChange(of: configRequestID) { _, newValue in
            if newValue != nil { showingColumnConfig = true }
        }
        .sheet(isPresented: $showingColumnConfig) {
            ColumnConfigSheet(
                // Not the table's own columns, so there is nothing here to reorder,
                // pin or bring back into view.
                columns: result.columns.filter { !postgresSystemColumns.contains($0.name) },
                connectionID: connectionID,
                schemaName: schemaName,
                tableName: tableName,
                foreignKeys: foreignKeys,
                incomingReferences: incomingReferences,
                config: $config,
                onCommit: { persistConfig() }
            )
        }
        .confirmationDialog(
            "Open related rows",
            isPresented: Binding(get: { linkChoice != nil }, set: { if !$0 { linkChoice = nil } }),
            titleVisibility: .visible,
            presenting: linkChoice
        ) { choice in
            ForEach(choice.links, id: \.self) { link in
                Button("\(link.toTable) · \(link.toColumn)") {
                    onOpenLink?(link, choice.value)
                    linkChoice = nil
                }
            }
            Button("Cancel", role: .cancel) { linkChoice = nil }
        }
    }

    // MARK: - Layout helpers

    @ViewBuilder
    private func singlePaneLayout() -> some View {
        ScrollView([.horizontal, .vertical]) {
            ScrollViewReader { proxy in
                let allIndices = orderedVisibleIndices
                let ctx = columnContext(allIndices)
                LazyVStack(alignment: .leading, spacing: 0, pinnedViews: [.sectionHeaders]) {
                    Section {
                        ForEach(result.rows.indices, id: \.self) { rowIndex in
                            rowView(rowIndex: rowIndex, ctx)
                        }
                    } header: {
                        headerRow(colIndices: allIndices)
                    }
                }
                // The content is not pinned to the pane's size. The columns are
                // fixed-width, so the rows' size does not depend on how wide the pane is;
                // letting the scroll view resize on its own means a divider drag never
                // re-lays-out the rows. The grid's background fills whatever the content
                // does not cover.
                .onAppear { scrollProxy = proxy }
            }
        }
        // Sit content at the top-left instead of the scroll view's default centre, so a
        // grid smaller than the pane still reads as a table and the pinned header stays
        // put. This replaces the top-leading alignment the removed size frame carried.
        .defaultScrollAnchor(.topLeading)
    }

    @ViewBuilder
    private func twoPaneLayout() -> some View {
        let pinnedIndices = pinnedColIndices
        let nonPinnedIndices = nonPinnedColIndices
        let leftWidth = totalPinnedWidth

        let pinnedCtx = columnContext(pinnedIndices)
        let nonPinnedCtx = columnContext(nonPinnedIndices)

        HStack(spacing: 0) {
            // Left pane — pinned columns, vertical scroll only
            ScrollView(.vertical) {
                LazyVStack(alignment: .leading, spacing: 0, pinnedViews: [.sectionHeaders]) {
                    Section {
                        ForEach(result.rows.indices, id: \.self) { rowIndex in
                            rowView(rowIndex: rowIndex, pinnedCtx)
                        }
                    } header: {
                        headerRow(colIndices: pinnedIndices)
                    }
                }
            }
            .defaultScrollAnchor(.topLeading)
            .frame(width: leftWidth)
            .scrollPosition(id: $syncedRow)

            if !nonPinnedIndices.isEmpty {
                // Pinned / scrollable separator
                Rectangle()
                    .fill(Color.accentColor.opacity(0.35))
                    .frame(width: 2)

                // Right pane — non-pinned columns, scrolls both ways
                ScrollView([.horizontal, .vertical]) {
                    ScrollViewReader { proxy in
                        LazyVStack(alignment: .leading, spacing: 0, pinnedViews: [.sectionHeaders]) {
                            Section {
                                ForEach(result.rows.indices, id: \.self) { rowIndex in
                                    rowView(rowIndex: rowIndex, nonPinnedCtx)
                                }
                            } header: {
                                headerRow(colIndices: nonPinnedIndices)
                            }
                        }
                        .onAppear {
                            scrollProxy = proxy
                        }
                    }
                }
                .defaultScrollAnchor(.topLeading)
                .scrollPosition(id: $syncedRow)
            }
        }
    }

    // MARK: - Row assembly

    /// The per-column facts a row needs, computed once for a whole layout pass instead
    /// of once per cell: width, link targets, whether the column is a derived
    /// expression, and its data type. All rows in a pass share these, so an equatable
    /// row compares them by buffer identity in the common case.
    private struct ColumnContext: Equatable {
        let colIndices: [Int]
        let widths: [CGFloat]
        let links: [[ColumnLink]]
        let derived: [Bool]
        let dataTypes: [String]
    }

    private func columnContext(_ colIndices: [Int]) -> ColumnContext {
        ColumnContext(
            colIndices: colIndices,
            widths:    colIndices.map { columnWidth($0) },
            links:     colIndices.map { links(forColumn: columnName($0)) },
            derived:   colIndices.map { isDerived($0) },
            dataTypes: colIndices.map { $0 < result.columns.count ? result.columns[$0].dataType : "" }
        )
    }

    /// One equatable row. When `ResultsGrid.body` re-runs but nothing about this row
    /// changed — the common case for a parent redraw, a filter keystroke, or a cursor
    /// move in another row — `DataRow`'s `==` lets SwiftUI skip rebuilding it.
    private func rowView(rowIndex: Int, _ ctx: ColumnContext) -> some View {
        let cells = ctx.colIndices.map { result.rows[rowIndex][$0] }
        let cursorColumn: Int? = cellCursor?.rowIndex == rowIndex ? cellCursor?.colIndex : nil
        let editingColumn: Int? = (editingInline && editingRowIndex == rowIndex) ? editingColIndex : nil
        return DataRow(
            rowIndex: rowIndex,
            cells: cells,
            colIndices: ctx.colIndices,
            widths: ctx.widths,
            links: ctx.links,
            derived: ctx.derived,
            dataTypes: ctx.dataTypes,
            isSelected: selectedRows.contains(rowIndex),
            selectionCount: selectedRows.count,
            cursorColumn: cursorColumn,
            editingColumn: editingColumn,
            isSaving: editingColumn != nil ? isSavingEdit : false,
            canEdit: canEdit,
            canFollowLinks: onOpenLink != nil,
            editingText: $editingText,
            inlineFocus: $inlineEditFocused,
            onRowClick: { handleRowClick(rowIndex: $0, colIndex: $1) },
            onFollow: { handleFollow(rowIndex: $0, colIndex: $1) },
            onOpen: { handleOpen(rowIndex: $0, colIndex: $1) },
            onExpand: { expandCell(rowIndex: $0, colIndex: $1) },
            onEditSheet: { handleEditSheet(rowIndex: $0, colIndex: $1) },
            onOpenLink: { onOpenLink?($0, $1) },
            onInlineSubmit: { Task { await commitEdit() } },
            onInlineCancel: { clearEditing() },
            onInlineFocusChange: { handleInlineFocusChange($0) },
            copyCSV: { copyRowsAsCSV(columns: result.columns, rows: selectionRows(rowIndex: rowIndex)) },
            copyJSON: { copyRowsAsJSON(columns: result.columns, rows: selectionRows(rowIndex: rowIndex)) },
            copyInsert: copyAsInsert == nil ? nil : { copyAsInsert?(selectionRows(rowIndex: rowIndex)) },
            deleteRows: { deletingRows = selectedRows.isEmpty ? [rowIndex] : selectedRows.sorted() }
        )
        .equatable()
    }

    // MARK: - Row actions

    /// A single-click on a row: end an in-place edit elsewhere, take focus, update the
    /// selection, and put the copy cursor on the clicked column.
    private func handleRowClick(rowIndex: Int, colIndex: Int?) {
        // A click inside the row being edited belongs to the field — taking focus for
        // the grid would end the edit on every caret placement. Any other row ends it.
        if editingInline && editingRowIndex == rowIndex { return }
        if editingInline { clearEditing() }
        isFocused = true
        handleRowTap(rowIndex: rowIndex)
        if let colIndex { cellCursor = CellCursor(rowIndex: rowIndex, colIndex: colIndex) }
    }

    private func handleFollow(rowIndex: Int, colIndex: Int) {
        let cell = result.rows[rowIndex][colIndex]
        guard let (links, value) = followableLinks(cell: cell, colIndex: colIndex) else { return }
        follow(links, value: value, rowIndex: rowIndex, colIndex: colIndex)
    }

    /// Double-click: edit in place where the value fits a one-line field, otherwise open
    /// the value in the detail sheet.
    private func handleOpen(rowIndex: Int, colIndex: Int) {
        let cell = result.rows[rowIndex][colIndex]
        if canEdit && !isDerived(colIndex) {
            startEditing(rowIndex: rowIndex, colIndex: colIndex, cell: cell, preferInline: true)
        } else {
            expandCell(rowIndex: rowIndex, colIndex: colIndex)
        }
    }

    private func expandCell(rowIndex: Int, colIndex: Int) {
        let cell = result.rows[rowIndex][colIndex]
        let dtype = colIndex < result.columns.count ? result.columns[colIndex].dataType : ""
        expandedCell = CellDetailContent(id: "\(rowIndex):\(colIndex)", value: cell.displayValue, columnDataType: dtype)
    }

    private func handleEditSheet(rowIndex: Int, colIndex: Int) {
        let cell = result.rows[rowIndex][colIndex]
        startEditing(rowIndex: rowIndex, colIndex: colIndex, cell: cell, preferInline: false)
    }

    /// Clicking away abandons the edit rather than leaving an orphaned field behind. Not
    /// while saving — the field is disabled then, which drops focus by itself — and not
    /// behind a failure alert, which needs the typed value still there when dismissed.
    private func handleInlineFocusChange(_ focused: Bool) {
        guard !focused, !isSavingEdit, inlineSaveError == nil else { return }
        clearEditing()
    }

    /// The rows a row-level copy or delete acts on: the whole selection, or just this
    /// row when nothing is selected. Read live so a menu built earlier still acts on the
    /// current selection.
    private func selectionRows(rowIndex: Int) -> [[QueryCell]] {
        selectedRows.isEmpty
            ? [result.rows[rowIndex]]
            : selectedRows.sorted().compactMap { result.rows.indices.contains($0) ? result.rows[$0] : nil }
    }

    @ViewBuilder
    private func headerRow(colIndices: [Int]) -> some View {
        HStack(spacing: 0) {
            ForEach(colIndices, id: \.self) { colIndex in
                headerCell(colIndex: colIndex)
            }
        }
    }

    @ViewBuilder
    private func headerCell(colIndex: Int) -> some View {
        let col = result.columns[colIndex]
        let isActiveSort = sortColumn == col.name
        let isPinned = config.pinned.contains(col.name)
        let columnLinks = links(forColumn: col.name)
        ZStack(alignment: .trailing) {
            HStack(spacing: 4) {
                Text(col.name)
                    .fontWeight(.semibold)
                    .lineLimit(1)
                    .truncationMode(.tail)
                if !columnLinks.isEmpty {
                    Image(systemName: "link")
                        .font(.caption2)
                        .foregroundStyle(.tint)
                        .help(columnLinks.map(\.qualifiedTarget).joined(separator: "\n"))
                }
                if isActiveSort {
                    Text(sortAscending ? "↑" : "↓")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .frame(width: columnWidth(colIndex), alignment: .leading)
            .background {
                if isPinned {
                    Color(nsColor: .controlBackgroundColor).brightness(-0.04)
                } else {
                    Color(nsColor: .controlBackgroundColor)
                }
            }
            .border(Color(nsColor: .separatorColor), width: 0.5)
            .contentShape(Rectangle())
            .onTapGesture {
                onSortByColumn?(col.name)
            }
            // Inset by the handle's width so the sort cursor stops where the resize
            // cursor starts, rather than the two overlapping and racing for it.
            .cursor(.pointingHand, active: onSortByColumn != nil, trailingInset: resizeHandleWidth)

            // Drag handle on right edge
            Color.clear
                .frame(width: resizeHandleWidth)
                .contentShape(Rectangle())
                .help("Drag to resize · double-click to fit the column to its contents")
                .cursor(.resizeLeftRight)
                // Simultaneous rather than exclusive: the drag below needs a point of
                // movement before it starts, so a double-click that stays put is
                // never competing with one.
                .simultaneousGesture(
                    TapGesture(count: 2).onEnded { fitColumnToContents(colIndex) }
                )
                // Global, not the default local space. This handle is pinned to the
                // trailing edge of a frame whose width is what the drag writes, so it
                // moves as it is dragged — and a local translation, measured against
                // the handle's own moving frame, is reduced by exactly the amount just
                // applied. That feedback has slope -1: it does not converge, it flips
                // between the old width and the new one on every layout pass.
                .gesture(
                    DragGesture(minimumDistance: 1, coordinateSpace: .global)
                        .onChanged { value in
                            // `onEnded` does not fire when a gesture is cancelled, so
                            // a start width left behind would seed the next drag and
                            // snap the column back to where the last one began.
                            let startWidth: CGFloat
                            if let drag = columnDrag, drag.column == col.name,
                               drag.startLocation == value.startLocation {
                                startWidth = drag.startWidth
                            } else {
                                startWidth = columnWidth(colIndex)
                                columnDrag = ColumnDrag(column: col.name,
                                                        startLocation: value.startLocation,
                                                        startWidth: startWidth)
                            }
                            config.widths[col.name] = Double(max(minColumnWidth, startWidth + value.translation.width))
                        }
                        .onEnded { _ in
                            columnDrag = nil
                            persistConfig()
                        }
                )
        }
        .contextMenu {
            if configKey != nil {
                // The same action as double-clicking the divider, which is not a
                // thing anyone finds without being told.
                Button("Fit Column to Contents") { fitColumnToContents(colIndex) }

                Divider()

                if isPinned {
                    Button("Unpin Column") {
                        config.pinned.remove(col.name)
                        persistConfig()
                    }
                } else {
                    Button("Pin Column") {
                        config.pinned.insert(col.name)
                        persistConfig()
                    }
                }

                // Leave at least one column visible — an empty grid has no header to
                // right-click, so there would be no way back.
                Button("Hide Column") {
                    config.hidden.insert(col.name)
                    persistConfig()
                }
                .disabled(orderedVisibleIndices.count <= 1)

                Divider()

                if config.links[col.name] != nil {
                    Button("Remove Link") {
                        config.links.removeValue(forKey: col.name)
                        persistConfig()
                    }
                }
                Button("Configure Columns…") { showingColumnConfig = true }
            }
        }
    }

    // MARK: - Edit helpers

    private var editingColName: String {
        guard let c = editingColIndex, c < result.columns.count else { return "" }
        return result.columns[c].name
    }

    private var editingColDataType: String {
        guard let c = editingColIndex, c < result.columns.count else { return "" }
        return result.columns[c].dataType
    }

    /// Opens the editor for a cell. `preferInline` asks for editing in place, which
    /// only plain scalar values get — see `isInlineEditable`.
    private func startEditing(rowIndex: Int, colIndex: Int, cell: QueryCell, preferInline: Bool) {
        // Binary data cannot be round-tripped through a text field — skip silently.
        if case .bytes = cell { return }
        // Defensive: an expression column has no column behind it to UPDATE.
        if isDerived(colIndex) { return }
        editingRowIndex = rowIndex
        editingColIndex = colIndex
        editingIsNull = cell.isNull
        editingText = cell.isNull ? "" : cell.displayValue
        editError = nil
        editingInline = preferInline && isInlineEditable(colIndex: colIndex, cell: cell)
    }

    /// True for values a one-line field can hold honestly. JSON keeps the sheet for
    /// its formatting and validation, and a long or multi-line value keeps it because
    /// a 150pt cell would hide most of what is being edited.
    private func isInlineEditable(colIndex: Int, cell: QueryCell) -> Bool {
        let dataType = colIndex < result.columns.count ? result.columns[colIndex].dataType : ""
        guard !isJSONDataType(dataType) else { return false }
        let value = cell.displayValue
        return !value.contains("\n") && value.count <= 300
    }

    private func clearEditing() {
        editingRowIndex = nil
        editingColIndex = nil
        editingText = ""
        editingIsNull = false
        isSavingEdit = false
        editError = nil
        editingInline = false
    }

    private func commitEdit() async {
        guard let rowIndex = editingRowIndex,
              let colIndex = editingColIndex,
              rowIndex < result.rows.count,
              colIndex < result.columns.count,
              let execute = onExecuteSQL else { return }

        let colName = result.columns[colIndex].name
        let original = result.rows[rowIndex][colIndex]

        // ↵ on a field nobody touched shouldn't write. The sheet's Save is always an
        // explicit ask, so this only applies to editing in place.
        if editingInline {
            let unchanged = original.isNull ? editingText.isEmpty : original.displayValue == editingText
            if unchanged {
                clearEditing()
                return
            }
        }

        // The inline field has no NULL switch: emptying it means the empty string,
        // except on a cell that was already NULL, where it means "left alone".
        let isNull = editingInline ? (editingIsNull && editingText.isEmpty) : editingIsNull
        let newValueSQL = isNull ? "NULL" : "'\(editingText.replacingOccurrences(of: "'", with: "''"))'"
        guard let whereClause = buildWhereClause(row: result.rows[rowIndex]) else {
            editError = "Cannot update: one or more primary key columns are missing from the result."
            return
        }

        let sql = "UPDATE \(qualifiedTableName) SET \(quoteIdentifier(colName)) = \(newValueSQL) WHERE \(whereClause)"

        isSavingEdit = true
        editError = nil
        do {
            try await execute(sql)
            clearEditing()
        } catch {
            isSavingEdit = false
            // The sheet shows its own error inline; an in-cell edit has nowhere to
            // put one, so it goes to an alert and the field stays open behind it.
            if editingInline {
                inlineSaveError = error.localizedDescription
            } else {
                editError = error.localizedDescription
            }
        }
    }

    private func commitDelete(rowIndices: [Int]) async {
        guard let execute = onExecuteSQL else { return }
        let rows = rowIndices.filter { $0 < result.rows.count }
        guard !rows.isEmpty else { deletingRows = nil; return }
        // One WHERE clause per row, OR'd together into a single DELETE so the whole
        // selection goes in one atomic statement. If any row can't be addressed we
        // delete nothing rather than a partial, surprising subset.
        var clauses: [String] = []
        for rowIndex in rows {
            guard let whereClause = buildWhereClause(row: result.rows[rowIndex]) else {
                deleteError = "Cannot delete: one or more primary key columns are missing from the result."
                deletingRows = nil
                return
            }
            clauses.append("(\(whereClause))")
        }
        let sql = "DELETE FROM \(qualifiedTableName) WHERE \(clauses.joined(separator: " OR "))"
        isDeletingRow = true
        do {
            try await execute(sql)
        } catch {
            deleteError = error.localizedDescription
        }
        isDeletingRow = false
        deletingRows = nil
    }

    /// Builds `"pk1" = val1 AND "pk2" = val2` using the primary-key columns, or falls
    /// back to `ctid = … AND xmin = …` for a table that has no primary key.
    /// Returns `nil` if any column it needs is absent from the result — callers must treat
    /// this as an error rather than executing a potentially under-constrained WHERE clause.
    private func buildWhereClause(row: [QueryCell]) -> String? {
        let names = primaryKeyColumns.isEmpty
            ? postgresSystemColumns.sorted()          // ctid, xmin — both, never one
            : primaryKeyColumns.map(\.name)
        var parts: [String] = []
        for name in names {
            guard let resultColIndex = result.columns.firstIndex(where: { $0.name == name }),
                  resultColIndex < row.count else { return nil }
            let cell = row[resultColIndex]
            // A NULL here would mean the row cannot be addressed at all: `= NULL` never
            // matches, and a keyless row has no other handle to fall back on.
            guard !cell.isNull else { return nil }
            parts.append("\(quoteIdentifier(name)) = \(sqlLiteralForWhere(cell))")
        }
        return parts.isEmpty ? nil : parts.joined(separator: " AND ")
    }

    private func sqlLiteralForWhere(_ cell: QueryCell) -> String {
        switch cell {
        case .null:            return "NULL"
        case .text(let s):     return "'\(s.replacingOccurrences(of: "'", with: "''"))'"
        case .integer(let i):  return String(i)
        case .double(let d):   return String(d)
        case .bool(let b):     return b ? "TRUE" : "FALSE"
        case .bytes(let data): return "'\\x\(data.map { String(format: "%02x", $0) }.joined())'"
        }
    }
    // MARK: - Cell links

    /// The links this particular cell can follow. Nil when the column has none, the
    /// value is NULL or binary, or nothing is listening for link taps.
    private func followableLinks(cell: QueryCell, colIndex: Int) -> ([ColumnLink], FilterValue)? {
        guard onOpenLink != nil, let value = FilterValue(cell) else { return nil }
        let links = links(forColumn: columnName(colIndex))
        return links.isEmpty ? nil : (links, value)
    }

    /// One target opens directly; several — a primary key referenced by more than one
    /// table — ask which.
    private func follow(_ links: [ColumnLink], value: FilterValue, rowIndex: Int, colIndex: Int) {
        if links.count == 1 {
            onOpenLink?(links[0], value)
        } else if links.count > 1 {
            linkChoice = LinkChoice(id: "\(rowIndex):\(colIndex)", links: links, value: value)
        }
    }

    // MARK: - Mouse selection

    private func handleRowTap(rowIndex: Int) {
        keyboardCursor = rowIndex
        let flags = NSEvent.modifierFlags
        if flags.contains(.command) {
            if selectedRows.contains(rowIndex) {
                selectedRows.remove(rowIndex)
                if lastSelectedRow == rowIndex { lastSelectedRow = nil }
            } else {
                selectedRows.insert(rowIndex)
                lastSelectedRow = rowIndex
            }
        } else if flags.contains(.shift), let anchor = lastSelectedRow {
            let range = anchor <= rowIndex ? anchor...rowIndex : rowIndex...anchor
            selectedRows = Set(range)
        } else {
            selectedRows = [rowIndex]
            lastSelectedRow = rowIndex
        }
    }

    // MARK: - Keyboard navigation

    private func handleKeyNavigation(press: KeyPress, viewHeight: CGFloat) {
        guard !result.rows.isEmpty else { return }
        let lastRow = result.rows.count - 1
        let rowHeight = contentFontSize + cellVerticalPadding * 2
        let pageRows = max(1, Int(viewHeight / rowHeight))
        let currentCursor = keyboardCursor ?? lastSelectedRow ?? 0
        let shift = press.modifiers.contains(.shift)

        let delta: Int
        switch press.key {
        case .upArrow:   delta = -1
        case .downArrow: delta = 1
        case .pageUp:    delta = -pageRows
        case .pageDown:  delta = pageRows
        default: return
        }

        let newCursor = max(0, min(lastRow, currentCursor + delta))
        keyboardCursor = newCursor
        // Carry the copy cursor along, keeping its column, so ⌘C after arrow-navigating
        // copies the matching cell in the row now under the keyboard.
        if let cursor = cellCursor {
            cellCursor = CellCursor(rowIndex: newCursor, colIndex: cursor.colIndex)
        }

        if shift, let anchor = lastSelectedRow {
            selectedRows = Set(min(anchor, newCursor)...max(anchor, newCursor))
        } else {
            selectedRows = [newCursor]
            lastSelectedRow = newCursor
        }

        if isTwoPaneLayout {
            syncedRow = newCursor
        } else {
            scrollProxy?.scrollTo(newCursor, anchor: .center)
        }
    }

    private func handleSelectAll() {
        guard !result.rows.isEmpty else { return }
        selectedRows = Set(result.rows.indices)
        lastSelectedRow = 0
        keyboardCursor = 0
        if isTwoPaneLayout {
            syncedRow = 0
        } else {
            scrollProxy?.scrollTo(0, anchor: .top)
        }
    }

    /// Copies the value under the cell cursor. Returns false when nothing is under it —
    /// no cell has been clicked — so ⌘C can fall through instead of copying nothing.
    private func copyCellCursor() -> Bool {
        guard let cursor = cellCursor,
              result.rows.indices.contains(cursor.rowIndex),
              result.rows[cursor.rowIndex].indices.contains(cursor.colIndex)
        else { return false }
        let cell = result.rows[cursor.rowIndex][cursor.colIndex]
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(cell.displayValue, forType: .string)
        return true
    }
}

// MARK: - Data row

/// One row of the grid, and the equatable boundary that lets a re-run of
/// `ResultsGrid.body` skip a row whose data did not change. The `==` below compares only
/// the values that decide how the row looks; every closure and binding is excluded,
/// because those change identity on each parent render without changing what is drawn.
///
/// The closures capture the grid, whose `@State` is reference-backed, so a kept row
/// still acts on current state when one fires.
private struct DataRow: View, Equatable {
    let rowIndex: Int
    /// The row's cells in display order — aligned to `colIndices`, not the raw row.
    let cells: [QueryCell]
    let colIndices: [Int]
    let widths: [CGFloat]
    let links: [[ColumnLink]]
    let derived: [Bool]
    let dataTypes: [String]
    let isSelected: Bool
    /// Drives the row-menu label ("Copy 3 Rows"). In `==` so a selection change keeps
    /// the label honest, while leaving typing and scrolling — where it never changes —
    /// free to skip the row.
    let selectionCount: Int
    let cursorColumn: Int?
    let editingColumn: Int?
    let isSaving: Bool
    let canEdit: Bool
    let canFollowLinks: Bool

    // Interaction — excluded from `==`.
    let editingText: Binding<String>
    let inlineFocus: FocusState<Bool>.Binding
    let onRowClick: (Int, Int?) -> Void
    let onFollow: (Int, Int) -> Void
    let onOpen: (Int, Int) -> Void
    let onExpand: (Int, Int) -> Void
    let onEditSheet: (Int, Int) -> Void
    let onOpenLink: (ColumnLink, FilterValue) -> Void
    let onInlineSubmit: () -> Void
    let onInlineCancel: () -> Void
    let onInlineFocusChange: (Bool) -> Void
    let copyCSV: () -> Void
    let copyJSON: () -> Void
    let copyInsert: (() -> Void)?
    let deleteRows: () -> Void

    nonisolated static func == (lhs: DataRow, rhs: DataRow) -> Bool {
        lhs.rowIndex == rhs.rowIndex
            && lhs.isSelected == rhs.isSelected
            && lhs.selectionCount == rhs.selectionCount
            && lhs.cursorColumn == rhs.cursorColumn
            && lhs.editingColumn == rhs.editingColumn
            && lhs.isSaving == rhs.isSaving
            && lhs.canEdit == rhs.canEdit
            && lhs.canFollowLinks == rhs.canFollowLinks
            && lhs.colIndices == rhs.colIndices
            && lhs.widths == rhs.widths
            && lhs.derived == rhs.derived
            && lhs.dataTypes == rhs.dataTypes
            && lhs.links == rhs.links
            && lhs.cells == rhs.cells
    }

    private var rowMenuItems: RowMenuItems {
        let count = selectionCount == 0 ? 1 : selectionCount
        return RowMenuItems(
            label: count == 1 ? "Row" : "\(count) Rows",
            copyCSV: copyCSV,
            copyJSON: copyJSON,
            copyInsert: copyInsert,
            canDelete: canEdit,
            delete: deleteRows
        )
    }

    private var background: Color {
        if isSelected { return Color.accentColor.opacity(0.15) }
        // The tinted stripe leads. With the plain colour first, row 0 shares the
        // header's background and reads as part of it rather than as data.
        return rowIndex.isMultiple(of: 2)
            ? Color(nsColor: .controlAlternatingRowBackgroundColors[1])
            : Color(nsColor: .controlAlternatingRowBackgroundColors[0])
    }

    /// Which of the row's columns sits under this x, walking the configured widths in
    /// the row's own coordinate space so it reads the same in either pane.
    private func columnAt(x: CGFloat) -> Int? {
        var edge: CGFloat = 0
        for (pos, colIndex) in colIndices.enumerated() {
            edge += widths[pos]
            if x < edge { return colIndex }
        }
        return colIndices.last
    }

    var body: some View {
        HStack(spacing: 0) {
            ForEach(Array(colIndices.enumerated()), id: \.element) { item in
                cellOrEditor(pos: item.offset, colIndex: item.element)
            }
        }
        .id(rowIndex)
        .background(background)
        .contentShape(Rectangle())
        .simultaneousGesture(
            DragGesture(minimumDistance: 0)
                .onChanged { value in
                    guard value.translation == .zero else { return }
                    guard !NSEvent.modifierFlags.contains(.control) else { return }
                    onRowClick(rowIndex, columnAt(x: value.location.x))
                }
        )
        .contextMenu { rowMenuItems }
    }

    @ViewBuilder
    private func cellOrEditor(pos: Int, colIndex: Int) -> some View {
        if editingColumn == colIndex {
            InlineCellEditor(
                text: editingText,
                focus: inlineFocus,
                isSaving: isSaving,
                width: widths[pos],
                onSubmit: onInlineSubmit,
                onCancel: onInlineCancel,
                onFocusChange: onInlineFocusChange
            )
        } else {
            let cell = cells[pos]
            let value = FilterValue(cell)
            let canFollow = canFollowLinks && value != nil && !links[pos].isEmpty
            DataCell(
                cell: cell,
                width: widths[pos],
                links: links[pos],
                value: value,
                canFollow: canFollow,
                isCursor: cursorColumn == colIndex,
                canEditCell: canEdit && !derived[pos],
                rowMenu: rowMenuItems,
                onFollow: { onFollow(rowIndex, colIndex) },
                onOpen: { onOpen(rowIndex, colIndex) },
                onExpand: { onExpand(rowIndex, colIndex) },
                onEditSheet: { onEditSheet(rowIndex, colIndex) },
                onOpenLink: onOpenLink
            )
        }
    }
}

// MARK: - Data cell

/// One value in a row. Not itself equatable — its parent `DataRow` is the boundary, so
/// a cell is only rebuilt when its row is, which is already only when something changed.
private struct DataCell: View {
    let cell: QueryCell
    let width: CGFloat
    let links: [ColumnLink]
    let value: FilterValue?
    let canFollow: Bool
    let isCursor: Bool
    let canEditCell: Bool
    let rowMenu: RowMenuItems
    let onFollow: () -> Void
    let onOpen: () -> Void
    let onExpand: () -> Void
    let onEditSheet: () -> Void
    let onOpenLink: (ColumnLink, FilterValue) -> Void

    var body: some View {
        cellTextView(cell, isLink: canFollow)
            .lineLimit(1)
            .truncationMode(.tail)
            .padding(.horizontal, 8)
            .padding(.vertical, gridCellVerticalPadding)
            .frame(width: width, alignment: .leading)
            .border(Color(nsColor: .separatorColor), width: 0.5)
            // The cell under the copy cursor gets an accent outline, like the active
            // cell in a spreadsheet, so it is clear what ⌘C will copy.
            .overlay {
                if isCursor {
                    Rectangle().strokeBorder(Color.accentColor, lineWidth: 2)
                }
            }
            // Without this a cell only hit-tests its glyphs, so double-click, hover and
            // right-click all miss the padding and the empty space after a short value.
            .contentShape(Rectangle())
            .modifier(CellClickGesture(isLink: canFollow, onFollow: onFollow, onOpen: onOpen))
            .cursor(.pointingHand, active: canFollow)
            .contextMenu {
                if canFollow, let value {
                    ForEach(links, id: \.self) { link in
                        Button("Open \(link.toTable) (\(link.toColumn))…") {
                            onOpenLink(link, value)
                        }
                    }
                    Divider()
                }
                Button("Copy Cell") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(cell.displayValue, forType: .string)
                }
                Button("View Full Value", action: onExpand)
                if canEditCell {
                    Divider()
                    // The ellipsis is the promise of a dialog, and this one keeps what a
                    // one-line field cannot offer: the NULL switch, room for long values,
                    // and JSON formatting.
                    Button("Edit Cell…", action: onEditSheet)
                }
                // The cell menu shadows the row's, so the row actions live here too —
                // this is the menu a right-click on a value actually opens.
                Divider()
                rowMenu
            }
    }
}

// MARK: - Row menu items

/// The row-level actions — copy and delete, selection-aware. Shared by two menus on
/// purpose: the cell fills the whole row, so its own context menu shadows the row's.
/// Without these in the cell menu, a right-click on any value would never reach Copy
/// Rows or Delete. The bare row menu (the sliver past the last column) shows the same.
private struct RowMenuItems: View {
    let label: String
    let copyCSV: () -> Void
    let copyJSON: () -> Void
    let copyInsert: (() -> Void)?
    let canDelete: Bool
    let delete: () -> Void

    var body: some View {
        Button("Copy \(label) as CSV", action: copyCSV)
        Button("Copy \(label) as JSON", action: copyJSON)
        if let copyInsert {
            Button("Copy \(label) as INSERT", action: copyInsert)
        }
        if canDelete {
            Divider()
            Button("Delete \(label)…", role: .destructive, action: delete)
        }
    }
}

// MARK: - Inline cell editor

/// In-place editor for one cell. ↵ saves, ⎋ cancels, and clicking away leaves the value
/// untouched — an edit is only ever written by asking for it.
private struct InlineCellEditor: View {
    let text: Binding<String>
    let focus: FocusState<Bool>.Binding
    let isSaving: Bool
    let width: CGFloat
    let onSubmit: () -> Void
    let onCancel: () -> Void
    let onFocusChange: (Bool) -> Void

    var body: some View {
        TextField("", text: text)
            .textFieldStyle(.plain)
            .lineLimit(1)
            .focused(focus)
            .disabled(isSaving)
            .onSubmit(onSubmit)
            .onExitCommand(perform: onCancel)
            .onChange(of: focus.wrappedValue) { _, focused in onFocusChange(focused) }
            .padding(.horizontal, 8)
            .padding(.vertical, gridCellVerticalPadding)
            .frame(width: width, alignment: .leading)
            .background(Color(nsColor: .textBackgroundColor))
            .overlay { Rectangle().strokeBorder(Color.accentColor, lineWidth: 1.5) }
            .onAppear {
                // A hop after insertion: focus set in the same pass as the field's own
                // appearance doesn't stick.
                DispatchQueue.main.async { focus.wrappedValue = true }
            }
    }
}

// MARK: - Edit cell sheet

private struct EditCellSheet: View {
    let columnName: String
    let columnDataType: String
    @Binding var text: String
    @Binding var isNull: Bool
    let isSaving: Bool
    let error: String?
    let onSave: () async -> Void
    let onCancel: () -> Void

    @AppStorage("tusk.content.fontSize") private var contentFontSize = 13.0

    private var isJSON: Bool { isJSONDataType(columnDataType) }

    /// Only surfaced for JSON columns — everything else is free-form text.
    private var jsonError: String? {
        guard isJSON, !isNull else { return nil }
        return JSONFormatter.validationError(text)
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Edit \"\(columnName)\"")
                    .font(.headline)
                if isJSON {
                    Text(columnDataType)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(.quaternary, in: Capsule())
                }
                Spacer()
                if isJSON && !isNull {
                    Button("Format") {
                        if let pretty = JSONFormatter.pretty(text) { text = pretty }
                    }
                    .disabled(jsonError != nil)
                    .help("Re-indent the JSON")
                }
                Button("Cancel") { onCancel() }
                    .keyboardShortcut(.cancelAction)
                Button("Save") { Task { await onSave() } }
                    .keyboardShortcut(.defaultAction)
                    .disabled(isSaving || jsonError != nil)
            }
            .padding()

            Divider()

            if isJSON {
                Toggle("Set to NULL", isOn: $isNull)
                    .padding(.horizontal)
                    .padding(.vertical, 8)
                if !isNull {
                    Divider()
                    CodeTextEditor(text: $text, syntax: .json, fontSize: contentFontSize)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            } else {
                Form {
                    Section {
                        Toggle("Set to NULL", isOn: $isNull)
                        if !isNull {
                            TextField("Value", text: $text, axis: .vertical)
                                .lineLimit(5...10)
                                .font(.system(.body, design: .monospaced))
                        }
                    }
                }
                .formStyle(.grouped)
            }

            if let jsonError {
                Divider()
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                    Text(jsonError)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer()
                }
                .padding(.horizontal)
                .padding(.vertical, 8)
            }

            if let err = error {
                Divider()
                HStack {
                    Text(err)
                        .foregroundStyle(.red)
                        .font(.callout)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer()
                }
                .padding()
            }

            if isSaving {
                Divider()
                HStack {
                    ProgressView().controlSize(.small)
                    Text("Saving…").font(.callout).foregroundStyle(.secondary)
                    Spacer()
                }
                .padding()
            }
        }
        // A JSON document is the one value worth giving real room to, so the sheet
        // opens large and stays resizable rather than forcing every line to wrap at a
        // fixed 660pt. The plain-text form keeps its narrow fixed width — it has
        // nothing to fill the space with, and neither does a JSON cell set to NULL.
        .frame(
            minWidth:    isJSON ? 640 : 380,
            idealWidth:  isJSON ? 980 : 380,
            maxWidth:    isJSON ? .infinity : 380,
            minHeight:   isJSON && !isNull ? 480 : nil,
            idealHeight: isJSON && !isNull ? 760 : nil,
            maxHeight:   isJSON && !isNull ? .infinity : nil
        )
        // Postgres hands JSON back as one long line, which is the thing that makes it
        // painful to edit. Indent it on open; Cancel still discards everything.
        .task {
            guard isJSON, !isNull, let pretty = JSONFormatter.pretty(text) else { return }
            text = pretty
        }
    }
}

// MARK: - Cell click handling

/// Gives a cell *either* follow-on-single-click *or* open-on-double-click, never both.
///
/// With both attached, SwiftUI cannot resolve a single tap until the double-click
/// interval has elapsed and no second click has arrived — so every link took a visible
/// beat to open. Link cells therefore drop double-click; editing them is still on the
/// context menu, which is also the only route for the cells that aren't editable.
private struct CellClickGesture: ViewModifier {
    let isLink: Bool
    let onFollow: () -> Void
    let onOpen: () -> Void

    @ViewBuilder
    func body(content: Content) -> some View {
        if isLink {
            content.onTapGesture(count: 1, perform: onFollow)
        } else {
            content.onTapGesture(count: 2, perform: onOpen)
        }
    }
}

// MARK: - Cell detail sheet

private struct CellDetailContent: Identifiable {
    let id: String   // "\(rowIndex):\(colIndex)" — stable across re-renders
    let value: String
    let columnDataType: String
}

struct CellDetailView: View {
    let value: String
    let columnDataType: String
    @Environment(\.dismiss) private var dismiss
    @State private var showTree = true
    @State private var cachedPrettyJSON: String? = nil

    private var parsedJSON: JSONValue? {
        guard isJSONDataType(columnDataType) else { return nil }
        return parseJSONValue(value)
    }

    var body: some View {
        let json = parsedJSON   // parse exactly once per render
        VStack(spacing: 0) {
            HStack {
                Text("Cell Value")
                    .fontWeight(.semibold)
                Spacer()
                if json != nil {
                    Picker("", selection: $showTree) {
                        Text("Tree").tag(true)
                        Text("Raw").tag(false)
                    }
                    .pickerStyle(.segmented)
                    .fixedSize()
                }
                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(value, forType: .string)
                } label: {
                    Label("Copy", systemImage: "doc.on.doc")
                        .font(.caption)
                }
                .buttonStyle(.borderless)
                Button {
                    dismiss()
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.borderless)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)

            Divider()

            if let j = json, showTree {
                JSONTreeView(value: j)
            } else if json != nil {
                // Raw JSON gets the same highlighting as the editor — read-only.
                CodeTextEditor(
                    text: .constant(cachedPrettyJSON ?? value),
                    syntax: .json,
                    isEditable: false
                )
                .background(Color(nsColor: .textBackgroundColor))
            } else {
                // Same viewport pinning as the tree — see JSONTreeView.
                GeometryReader { geo in
                    ScrollView([.horizontal, .vertical]) {
                        Group {
                            if value.isEmpty {
                                Text("''")
                                    .font(.system(.body, design: .monospaced))
                                    .foregroundStyle(.tertiary)
                                    .italic()
                            } else {
                                Text(value)
                                    .font(.system(.body, design: .monospaced))
                                    .textSelection(.enabled)
                            }
                        }
                        .padding(16)
                        .frame(
                            minWidth: geo.size.width,
                            minHeight: geo.size.height,
                            alignment: .topLeading
                        )
                    }
                }
                .background(Color(nsColor: .textBackgroundColor))
            }
        }
        // Sized like the edit sheet: a cell worth opening in its own window is usually
        // a large document, and the tree needs width for deep nesting before it starts
        // scrolling horizontally.
        .frame(
            minWidth: 480, idealWidth: 900,  maxWidth: .infinity,
            minHeight: 320, idealHeight: 640, maxHeight: .infinity
        )
        .onAppear {
            guard isJSONDataType(columnDataType) else { return }
            guard let data = value.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data, options: .fragmentsAllowed),
                  let pretty = try? JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys]),
                  let str = String(data: pretty, encoding: .utf8)
            else { return }
            cachedPrettyJSON = str
        }
    }
}

// MARK: - JSON tree view

private indirect enum JSONValue: Sendable {
    case object([(String, JSONValue)])
    case array([JSONValue])
    case string(String)
    case number(String)
    case bool(Bool)
    case null
}

private func parseJSONValue(_ string: String) -> JSONValue? {
    guard let data = string.data(using: .utf8),
          let obj = try? JSONSerialization.jsonObject(with: data, options: .fragmentsAllowed)
    else { return nil }
    return convertAny(obj)
}

private func convertAny(_ any: Any) -> JSONValue {
    if any is NSNull { return .null }
    if let n = any as? NSNumber, CFGetTypeID(n) == CFBooleanGetTypeID() {
        return .bool(n.boolValue)
    }
    if let n = any as? NSNumber { return .number(n.stringValue) }
    if let s = any as? String { return .string(s) }
    if let obj = any as? [String: Any] {
        let pairs = obj.keys.sorted().map { k in (k, convertAny(obj[k]!)) }
        return .object(pairs)
    }
    if let arr = any as? [Any] {
        return .array(arr.map { convertAny($0) })
    }
    return .string(String(describing: any))
}

private struct JSONTreeView: View {
    let value: JSONValue

    var body: some View {
        // A ScrollView proposes an unspecified size along each axis it scrolls, so
        // `maxWidth: .infinity` collapses to the content's own width and the document
        // ends up floating in the middle of the pane. Pinning to the measured viewport
        // with a *min* keeps it top-left while still letting deep nesting scroll past
        // the right edge.
        GeometryReader { geo in
            ScrollView([.horizontal, .vertical]) {
                JSONNodeView(value: value, depth: 0)
                    .padding(16)
                    .frame(
                        minWidth: geo.size.width,
                        minHeight: geo.size.height,
                        alignment: .topLeading
                    )
            }
        }
        .background(Color(nsColor: .textBackgroundColor))
    }
}

private struct JSONNodeView: View {
    let value: JSONValue
    let depth: Int
    @State private var isExpanded: Bool

    init(value: JSONValue, depth: Int) {
        self.value = value
        self.depth = depth
        _isExpanded = State(initialValue: depth < 2)
    }

    var body: some View {
        Group {
            switch value {
            case .object(let pairs):
                DisclosureGroup(isExpanded: $isExpanded) {
                    // A DisclosureGroup stacks its content with centre alignment, which
                    // leaves every row floating mid-pane and the indentation meaningless.
                    // The VStack is what pins the block to the left.
                    VStack(alignment: .leading, spacing: 1) {
                        ForEach(Array(pairs.enumerated()), id: \.offset) { _, pair in
                            HStack(alignment: .top, spacing: 4) {
                                Text(pair.0 + ":")
                                    .font(.system(.body, design: .monospaced))
                                    .foregroundStyle(.primary)
                                JSONNodeView(value: pair.1, depth: depth + 1)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.leading, 16)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                } label: {
                    Text(isExpanded ? "{" : "{ \(pairs.count) }")
                        .font(.system(.body, design: .monospaced))
                        .foregroundStyle(.secondary)
                }

            case .array(let items):
                DisclosureGroup(isExpanded: $isExpanded) {
                    VStack(alignment: .leading, spacing: 1) {
                        ForEach(Array(items.enumerated()), id: \.offset) { idx, item in
                            HStack(alignment: .top, spacing: 4) {
                                Text("\(idx):")
                                    .font(.system(.body, design: .monospaced))
                                    .foregroundStyle(.secondary)
                                JSONNodeView(value: item, depth: depth + 1)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.leading, 16)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                } label: {
                    Text(isExpanded ? "[" : "[ \(items.count) ]")
                        .font(.system(.body, design: .monospaced))
                        .foregroundStyle(.secondary)
                }

            case .string(let s):
                Text("\"\(s)\"")
                    .font(.system(.body, design: .monospaced))
                    .foregroundStyle(.primary)
                    .textSelection(.enabled)

            case .number(let n):
                Text(n)
                    .font(.system(.body, design: .monospaced))
                    .foregroundStyle(Color.teal)

            case .bool(let b):
                Text(b ? "true" : "false")
                    .font(.system(.body, design: .monospaced))
                    .foregroundStyle(Color.blue)

            case .null:
                Text("null")
                    .font(.system(.body, design: .monospaced))
                    .foregroundStyle(.tertiary)
                    .italic()
            }
        }
    }
}
