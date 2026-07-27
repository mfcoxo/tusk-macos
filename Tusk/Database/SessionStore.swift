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
}
