import Foundation

/// Persists per-table grid configuration as one JSON document in Application Support.
///
/// Mirrors `ConnectionStore` with two differences: the document is cached in memory
/// after the first read so opening a table never touches the disk on the main actor,
/// and writes are dispatched to a detached task.
final class TableConfigStore: @unchecked Sendable {
    static let shared = TableConfigStore()

    /// Guards `cache`. Reads happen on the main actor (view body / onAppear); writes
    /// are encoded on a detached task, so both sides need the lock.
    private let lock = NSLock()
    private var cache: [String: TableViewConfig]?

    private let fileURL: URL = {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let dir = appSupport.appendingPathComponent("Tusk", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("table-views.json")
    }()

    private init() {}

    // MARK: - Keys

    /// Identifies one table's config. Same shape as the legacy `UserDefaults` keys,
    /// which is what makes the migration below a simple prefix.
    static func key(connectionID: UUID, schema: String, table: String) -> String {
        "\(connectionID.uuidString)\u{0}\(schema)\u{0}\(table)"
    }

    /// Identifies a name-only config that applies to all schemas with this table name within a connection.
    static func nameOnlyKey(connectionID: UUID, table: String) -> String {
        "\(connectionID.uuidString)\u{0}__all__\u{0}\(table)"
    }

    /// Identifies a name-only config that applies to all connections with this table name.
    /// Uses a sentinel UUID (all zeros) to represent "global".
    static func globalNameOnlyKey(table: String) -> String {
        "00000000-0000-0000-0000-000000000000\u{0}__all__\u{0}\(table)"
    }

    // MARK: - Read / write

    func config(for key: String) -> TableViewConfig {
        lock.lock()
        defer { lock.unlock() }
        let loaded = loadedCacheLocked()

        // Full-path config takes highest priority
        if let existing = loaded[key] {
            return existing
        }

        // If no full-path config, check per-connection name-only config
        if let parts = parseKey(key) {
            let nameOnlyKey = Self.nameOnlyKey(connectionID: parts.connectionID, table: parts.table)
            if let nameOnlyConfig = loaded[nameOnlyKey] {
                return nameOnlyConfig
            }

            // If no per-connection config, check global name-only config (across all connections)
            let globalKey = Self.globalNameOnlyKey(table: parts.table)
            if let globalConfig = loaded[globalKey] {
                return globalConfig
            }
        }

        // First time this table has been opened since the feature shipped — inherit
        // whatever widths and pins the user had under the old per-setting keys.
        let migrated = Self.migratedLegacyConfig(for: key)
        if !migrated.isEmpty {
            cache?[key] = migrated
            persistLocked()
        }
        return migrated
    }

    func save(_ config: TableViewConfig, for key: String) {
        lock.lock()
        defer { lock.unlock() }
        _ = loadedCacheLocked()
        if config.isEmpty {
            cache?.removeValue(forKey: key)
        } else {
            cache?[key] = config
        }
        persistLocked()
    }

    func saveNameOnly(_ config: TableViewConfig, connectionID: UUID, table: String) {
        lock.lock()
        defer { lock.unlock() }
        _ = loadedCacheLocked()
        let nameOnlyKey = Self.nameOnlyKey(connectionID: connectionID, table: table)
        if config.isEmpty {
            cache?.removeValue(forKey: nameOnlyKey)
        } else {
            cache?[nameOnlyKey] = config
        }
        persistLocked()
    }

    func saveGlobalNameOnly(_ config: TableViewConfig, table: String) {
        lock.lock()
        defer { lock.unlock() }
        _ = loadedCacheLocked()
        let globalKey = Self.globalNameOnlyKey(table: table)
        if config.isEmpty {
            cache?.removeValue(forKey: globalKey)
        } else {
            cache?[globalKey] = config
        }
        persistLocked()
    }

    // MARK: - Private

    /// Parses a key into its components: connectionID, schema, table.
    private struct KeyParts: Sendable {
        let connectionID: UUID
        let table: String
    }

    private func parseKey(_ key: String) -> KeyParts? {
        let parts = key.split(separator: "\u{0}", omittingEmptySubsequences: false).map(String.init)
        guard parts.count == 3,
              let connectionID = UUID(uuidString: parts[0])
        else { return nil }
        return KeyParts(connectionID: connectionID, table: parts[2])
    }

    /// Reads the document from disk on first use. Must be called with `lock` held.
    private func loadedCacheLocked() -> [String: TableViewConfig] {
        if let cache { return cache }
        let loaded: [String: TableViewConfig]
        if let data = try? Data(contentsOf: fileURL),
           let decoded = try? JSONDecoder().decode([String: TableViewConfig].self, from: data) {
            loaded = decoded
        } else {
            loaded = [:]
        }
        cache = loaded
        return loaded
    }

    /// Snapshots the cache and encodes/writes off the main actor. Must be called
    /// with `lock` held.
    private func persistLocked() {
        guard let snapshot = cache else { return }
        let url = fileURL
        Task.detached(priority: .utility) {
            guard let data = try? JSONEncoder().encode(snapshot) else { return }
            try? data.write(to: url, options: .atomic)
        }
    }

    // MARK: - Migration from the pre-config UserDefaults keys

    /// Before this store existed, column widths and pinned columns were written to
    /// `tusk.colwidths.<key>` and `tusk.pinned.<key>`. Seed them so upgrading users
    /// keep the layout they had.
    private static func migratedLegacyConfig(for key: String) -> TableViewConfig {
        var config = TableViewConfig()

        if let data = UserDefaults.standard.data(forKey: "tusk.colwidths.\(key)"),
           let widths = try? JSONDecoder().decode([String: Double].self, from: data) {
            config.widths = widths
        }
        if let pinned = UserDefaults.standard.stringArray(forKey: "tusk.pinned.\(key)") {
            config.pinned = Set(pinned)
        }
        return config
    }
}
