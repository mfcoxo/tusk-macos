import Foundation

/// Remembers which connections were live, so the next launch can bring them back.
///
/// Written on every connect and disconnect rather than once at quit: a crash, a
/// force quit or a logout should not cost the session, and there is no moment where
/// the truth lives only in memory.
final class SessionStore: Sendable {
    static let shared = SessionStore()

    private static let activeKey   = "tusk.session.activeConnections"
    private static let selectedKey = "tusk.session.selectedConnection"

    /// Tabs live in a document rather than in `UserDefaults` alongside the keys above:
    /// a query tab carries its whole editor contents, which is unbounded, and
    /// `UserDefaults` is read into memory wholesale at launch.
    private let tabsFileURL: URL = {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let dir = appSupport.appendingPathComponent("Tusk", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("session-tabs.json")
    }()

    private init() {}

    /// Connection id → the database that was open on it. Not always the connection's
    /// configured database: `switchDatabase` can move a live connection elsewhere,
    /// and coming back to the wrong one would be its own kind of surprise.
    var activeConnections: [UUID: String] {
        stored.reduce(into: [:]) { result, pair in
            guard let id = UUID(uuidString: pair.key) else { return }
            result[id] = pair.value
        }
    }

    func markConnected(_ id: UUID, database: String) {
        var updated = stored
        updated[id.uuidString] = database
        UserDefaults.standard.set(updated, forKey: Self.activeKey)
    }

    func markDisconnected(_ id: UUID) {
        var updated = stored
        guard updated.removeValue(forKey: id.uuidString) != nil else { return }
        UserDefaults.standard.set(updated, forKey: Self.activeKey)
    }

    /// The connection selected at quit. Best-effort — it is recorded on termination,
    /// so a crash falls back to whichever connection restores first.
    var selectedConnection: UUID? {
        get { UserDefaults.standard.string(forKey: Self.selectedKey).flatMap(UUID.init(uuidString:)) }
        set { UserDefaults.standard.set(newValue?.uuidString, forKey: Self.selectedKey) }
    }

    private var stored: [String: String] {
        UserDefaults.standard.dictionary(forKey: Self.activeKey) as? [String: String] ?? [:]
    }

    // MARK: - Open tabs

    /// The detail tabs that were open last time, in bar order.
    func loadOpenTabs() -> [PersistedTab] {
        guard let data = try? Data(contentsOf: tabsFileURL),
              let decoded = try? JSONDecoder().decode([PersistedTab].self, from: data)
        else { return [] }
        return decoded
    }

    /// Encodes and writes off the main actor. Callers debounce — a query tab is
    /// rewritten on every keystroke otherwise.
    func saveOpenTabs(_ tabs: [PersistedTab]) {
        let url = tabsFileURL
        Task.detached(priority: .utility) { Self.writeOpenTabs(tabs, to: url) }
    }

    /// The same write, inline. Used on termination, where a detached task is not
    /// guaranteed to get a turn before the process goes away.
    func saveOpenTabsSynchronously(_ tabs: [PersistedTab]) {
        Self.writeOpenTabs(tabs, to: tabsFileURL)
    }

    private static func writeOpenTabs(_ tabs: [PersistedTab], to url: URL) {
        guard !tabs.isEmpty else {
            // Closing the last tab is a decision about the next launch too — leaving
            // the old document behind would reopen tabs that were deliberately shut.
            try? FileManager.default.removeItem(at: url)
            return
        }
        guard let data = try? JSONEncoder().encode(tabs) else { return }
        try? data.write(to: url, options: .atomic)
    }
}

// MARK: - Persisted detail tab

/// One entry in the saved tab bar.
///
/// Deliberately a flat record of optionals rather than a mirror of `DetailTab.Kind`:
/// a document written by a newer build carries kinds and fields this one has never
/// heard of, and decoding every field independently is what keeps the rest of the bar
/// from going down with them.
struct PersistedTab: Codable, Sendable {
    enum Kind: String, Codable, Sendable {
        case table, activityMonitor, role, queryEditor, enumType, sequence, function
    }

    /// Nil for a kind this build does not know, in which case the entry is skipped
    /// rather than guessed at.
    var kind: Kind?
    var connectionID: UUID?
    var schema: String?
    /// Table, role, enum, sequence or function name — which one depends on `kind`.
    var name: String?
    var functionOID: UInt32?

    // Query editor payload. Unlike every other kind, a query tab is not recoverable
    // from the schema — the text in the editor exists nowhere else.
    var title: String?
    var sql: String?
    var sourceURL: URL?

    /// The link filter narrowing a table tab, when one was applied.
    var filterColumn: String?
    var filterValue: FilterValue?

    /// The tab that was showing. At most one entry has it set.
    var isActive = false

    init(kind: Kind) { self.kind = kind }

    /// Field-by-field with `decodeIfPresent`, matching `TableViewConfig` and
    /// `Connection`: a document from either side of an upgrade still loads.
    init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        kind         = try? c.decodeIfPresent(Kind.self,        forKey: .kind)
        connectionID = try? c.decodeIfPresent(UUID.self,        forKey: .connectionID)
        schema       = try? c.decodeIfPresent(String.self,      forKey: .schema)
        name         = try? c.decodeIfPresent(String.self,      forKey: .name)
        functionOID  = try? c.decodeIfPresent(UInt32.self,      forKey: .functionOID)
        title        = try? c.decodeIfPresent(String.self,      forKey: .title)
        sql          = try? c.decodeIfPresent(String.self,      forKey: .sql)
        sourceURL    = try? c.decodeIfPresent(URL.self,         forKey: .sourceURL)
        filterColumn = try? c.decodeIfPresent(String.self,      forKey: .filterColumn)
        filterValue  = try? c.decodeIfPresent(FilterValue.self, forKey: .filterValue)
        isActive     = (try? c.decodeIfPresent(Bool.self,       forKey: .isActive)) ?? false
    }

    /// The link filter this entry describes, or nil when it had none.
    var lockedFilter: LockedFilter? {
        guard let filterColumn, let filterValue else { return nil }
        return LockedFilter(column: filterColumn, value: filterValue)
    }
}
