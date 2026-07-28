# Tusk — Features
_Generated from source: v2026.04.07-00_

## Connections

- Named connection profiles with optional color tag (blue, green, orange, red, purple, gray) and notes field
- Passwords and SSH passphrases stored in macOS Keychain (never in config files)
- SSL/TLS toggle per connection
- Read-only mode — prevents any write queries from executing for that connection
- SSH tunnel: host, port, user, private key file (file picker), optional passphrase stored in Keychain
- Import a connection from a PostgreSQL URI (`postgres://` scheme) to auto-fill all fields
- Test connection before saving (validates SSL and SSH tunnel end-to-end)
- Multiple connections open simultaneously; one active database client per connection
- Reconnects on launch to whatever was live when Tusk last closed, each on the database it was browsing rather than its configured default. Connections are restored in parallel, so one unreachable host doesn't hold up the rest; a failure leaves the row disconnected with the reason on its warning badge. Anything you disconnected by hand stays closed. Toggle in Settings ▸ General ▸ Startup
- Duplicate connection (copies Keychain credentials)
- Right-click a connection: connect, disconnect, refresh schema, edit, duplicate, or delete
- Database switcher per connection
- Superuser role badge shown on the connection row

## Schema Browser

- Schemas → tables tree in the sidebar with connection color indicator
- Tables, Views, Enums, Sequences, and Functions listed per schema
- Database switcher per connection
- Optional table size overlay: total size, row estimate, and index size per table (toggle in Settings)
- Click a table or view to open it in a detail tab
- Right-click a table: Rename, Truncate, or Drop (with CASCADE option)
- Right-click a schema: New Table wizard with column builder, type picker, nullable/default/PK fields, and live DDL preview
- Live filter bar for schema items
- Quick Open palette (⇧⌘O) — jump to any table across every connected connection. Multi-token search matches across name, schema, and connection, so `order staging` finds `order_items` in schema `staging`; underscores and spaces are interchangeable, so `order items` finds `order_items`. Arrow keys to navigate, ↵ to open
- Right-click a schema to hide it from the sidebar; restore from the connection's Hidden Schemas menu (stored per connection)
- ⌘R or right-click to refresh schema; auto-refreshes on connect
- Role browser: view and open role detail tabs

## Table Inspector

- Seven tabs per table: Columns, Keys, Relations, Indexes, Triggers, DDL, Data
- **Columns** — name, type, nullability, default value, primary key indicator; add column toolbar button; right-click to Rename, Edit (type/default/nullability), or Drop with confirmation
- **Keys** — foreign key constraints with column, referenced table and column; add constraint button
- **Relations** — radial graph of outgoing and incoming FK relationships with column-level labels; pinch-to-zoom (0.3×–3.0×), drag-to-pan, double-click to reset
- **Indexes** — index definitions with uniqueness and primary key indicators; create index button
- **Triggers** — trigger names, timing (BEFORE/AFTER/INSTEAD OF), event types (INSERT/UPDATE/DELETE), and statement text
- **DDL** — generated `CREATE TABLE` statement in a read-only syntax-highlighted editor with one-click copy
- **Data** — full paginated data browser (see Data Browser section)

## Data Browser

- Paginated data grid with configurable page size (50 / 100 / 500 / 1 000 / 5 000 rows); Previous / Next navigation
- Real-time text filter (`ILIKE` across all columns, 300 ms debounce)
- Sortable columns — click header for ascending; click again for descending; third click clears sort
- Resizable columns with widths persisted per connection, schema, and table
- Pinned/frozen columns persisted per connection and table
- Show, hide, and reorder columns — right-click a header for Hide Column or Configure Columns; order and visibility persist per table
- Column links: foreign key values render as clickable links; clicking one opens the referenced table in a new tab, filtered to the matching rows
- Links can also be configured by hand for columns without a declared foreign key; a configured link overrides the foreign key
- Link-opened tabs show a removable chip for the constraint, and an exact row count alongside the table estimate
- Derived columns — surface a SQL expression such as `data->>'vehicleId'` as a real grid column, so values inside a JSON blob can be sorted, filtered, and linked like any other
- Discover keys: sample a `json`/`jsonb` column's top-level keys (first 1 000 object rows) and add any of them as a derived column in one click
- Inline row editing via primary key (tables only); derived columns are read-only and excluded from copied INSERT statements
- `json` / `jsonb` cells open in a syntax-highlighted editor — indented automatically on open, with a Format button and live validation that blocks saving invalid JSON
- Insert new rows via modal form with per-column NULL toggles and type badges (tables with primary key only)
- Delete rows with confirmation (tables with primary key only)
- Copy selected rows or all visible rows as CSV, JSON, or INSERT SQL
- Export full table to CSV via system save panel

## SQL Editor

- Live SQL syntax highlighting
- ⌘↵ runs all statements; ⌘⇧↵ runs the selection or statement at cursor
- ⌘⌥↵ runs EXPLAIN ANALYZE on the current statement; result shown as an indented cost tree with slow nodes highlighted
- ⌘/ toggles line comments
- Multi-statement execution: statements run sequentially, stops on first error; one Result tab per SELECT
- Log tab shows per-statement outcome: row count, duration, OK, or error
- SELECT results capped at 1 000 rows; indicator shown when result is truncated
- Per-tab connection picker — switch connections without leaving the editor
- File-backed queries auto-save to disk every 500 ms with a brief "Saved" indicator
- Cancel running query
- Copy results as CSV or JSON

## File Explorer

- Sidebar browser for local `.sql` files and folders
- Remembers last visited directory across sessions; up button and home navigation
- Create `.sql` files and folders inline; rename inline; delete with confirmation (moved to Trash)
- Open `.sql` files into a new query editor tab; open files marked with an accent dot

## Deep Links

Tusk registers the `tusk://` URL scheme, so a link from a script, a terminal, a note, or another app can open a table — optionally filtered to one row.

```
tusk://open/<schema>.<table>?<column>=<value>&conn=<connection name>
```

- `tusk://open/public.orders` — open the table
- `tusk://open/public.orders?id=42` — open it filtered to `id = '42'`, shown as the same removable chip a followed link produces
- `tusk://open/public.orders?id=42&conn=Production` — target a named connection
- Test one from a terminal with `open "tusk://open/public.orders?id=42"`

Details:

- The table can be written `schema.table`, `schema/table`, or as a bare table name when only one schema has it (ambiguity is reported rather than guessed)
- Schema and table are matched case-insensitively against the loaded schema
- One filter per link, always an exact match. The value is bound as a parameter and cast to the column's own type, so uuid, enum, integer, and text columns all work from the same plain string
- `conn` (or `connection`) names a connection, case-insensitively. Omit it to use the connection currently selected — or the only one, if a single connection exists. A column literally named `conn` or `connection` can't be filtered from a link
- If the target connection isn't open yet, Tusk connects first — Keychain password, SSH tunnel, or Cloud SQL proxy as configured — then opens the tab
- Percent-encode values containing spaces or `&` (`?name=Acme%20%26%20Sons`)
- One tab per table, as everywhere else: a link into an already-open table re-filters that tab rather than opening a second one
- A link that can't be opened — unknown connection, unknown table, failed connection — says so in an alert instead of failing silently

## Activity Monitor

- Live view of active backend sessions for the selected connection
- Displays PID, application name, state, wait event type/name, duration, and current query per session
- Auto-refreshes every 5 seconds; manual refresh button
- Sessions running longer than 30 seconds highlighted in orange
- Right-click a session: cancel its query or terminate the backend, both with confirmation dialogs
- Passwords redacted in query display

## Settings

Standard macOS settings window (⌘, or the sidebar gear), grouped into General, Appearance, and Notifications.

- Font family picker (sans-serif / serif / monospace) — separate settings for sidebar and content
- Font size slider (11–17 pt in 1 pt steps) — separate settings for sidebar and content
- Reconnect on launch toggle — restores the previous session's connections
- Table size display toggle for schema sidebar
- File explorer visibility toggle — hide the bottom sidebar pane to give the schema tree the full height
- Users & Roles visibility toggle
- Always show the tab bar — when it is visible the table's own title row is hidden, since the tab already names the table
- Data browser page size setting (50 / 100 / 500 / 1 000 / 5 000)

## Keyboard Shortcuts

| Action | Shortcut |
|---|---|
| New Connection | ⇧⌘N |
| Quick Open Table | ⇧⌘O |
| New Query Tab | ⌘T |
| Close Tab | ⌘W |
| Next Tab | ⌘] |
| Previous Tab | ⌘[ |
| Refresh Schema | ⌘R |
| Run All | ⌘↵ |
| Run Current Statement | ⇧⌘↵ |
| EXPLAIN ANALYZE | ⌥⌘↵ |
| Toggle Line Comment | ⌘/ |
| Settings | ⌘, |
| Help | ⌘? |
