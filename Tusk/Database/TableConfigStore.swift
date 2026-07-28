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

    // MARK: - Read / write

    func config(for key: String) -> TableViewConfig {
        lock.lock()
        defer { lock.unlock() }
        let loaded = loadedCacheLocked()
        if let existing = loaded[key] {
            return existing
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

    // MARK: - Private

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
