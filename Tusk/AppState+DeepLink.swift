import Foundation

// MARK: - Deep link routing

extension AppState {
    /// Opens a `tusk://` URL: resolves the connection, connects if it isn't up yet,
    /// then opens the table — filtered, when the link carries a constraint.
    ///
    /// Failures surface as `deepLinkError`, which `ContentView` presents as an alert.
    /// A URL that opens nothing and says nothing is worse than one that explains why.
    func openDeepLink(_ url: URL) async {
        // SwiftUI hands the same URL to every open window, and connecting twice for
        // one link would fail the second time with "already connecting".
        let key = url.absoluteString
        guard !inFlightDeepLinks.contains(key) else { return }
        inFlightDeepLinks.insert(key)
        defer { inFlightDeepLinks.remove(key) }

        do {
            try await route(DeepLink(url: url))
        } catch {
            deepLinkError = error.localizedDescription
        }
    }

    private func route(_ link: DeepLink) async throws {
        let connection = try resolveConnection(named: link.connectionName)

        if clients[connection.id] == nil {
            do {
                try await connect(connection)
            } catch {
                throw DeepLinkRoutingError.connectionFailed(
                    name: connection.name,
                    reason: error.localizedDescription
                )
            }
        } else if schemaTables[connection.id] == nil {
            // Connected but the schema never loaded — try once so the table below can
            // be checked. Failure isn't fatal: the tab renders the error itself.
            try? await refreshSchema(for: connection)
        }

        let (schema, table) = try resolveTable(link, on: connection)
        openOrActivateTableTab(
            connectionID: connection.id,
            schema: schema,
            tableName: table,
            lockedFilter: link.filter.map { LockedFilter(column: $0.column, value: .text($0.value)) }
        )
    }

    /// The connection a link targets. Without `?conn=` it is the selected one — which
    /// makes a bare link mean "in what I'm looking at now" — falling back to the only
    /// connection when there is just one to be ambiguous about.
    private func resolveConnection(named name: String?) throws -> Connection {
        if let name, !name.isEmpty {
            guard let match = connections.first(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame }) else {
                throw DeepLinkRoutingError.unknownConnection(name)
            }
            return match
        }
        if let selected = selectedConnection { return selected }
        if connections.count == 1, let only = connections.first { return only }
        throw DeepLinkRoutingError.noConnection
    }

    /// Matches the link's table against the loaded schema, and returns the names as
    /// PostgreSQL spells them — so a link written `Public.Order_Items` still
    /// opens the tab under the real, lower-cased identifiers.
    private func resolveTable(_ link: DeepLink, on connection: Connection) throws -> (schema: String, table: String) {
        // Nothing loaded to check against: open it and let the tab report whatever
        // PostgreSQL says, rather than refusing on the strength of an empty cache.
        guard let tables = schemaTables[connection.id], !tables.isEmpty else {
            return (link.schema ?? "public", link.table)
        }

        if let schema = link.schema {
            if let exact = tables.first(where: { $0.schema == schema && $0.name == link.table }) {
                return (exact.schema, exact.name)
            }
            if let insensitive = tables.first(where: {
                $0.schema.caseInsensitiveCompare(schema) == .orderedSame
                    && $0.name.caseInsensitiveCompare(link.table) == .orderedSame
            }) {
                return (insensitive.schema, insensitive.name)
            }
            throw DeepLinkRoutingError.unknownTable(link.qualifiedName, connection: connection.name)
        }

        // Bare table name — only usable when exactly one schema has it. Picking a
        // winner silently would open the wrong table without ever saying so.
        let candidates = tables.filter { $0.name.caseInsensitiveCompare(link.table) == .orderedSame }
        switch candidates.count {
        case 1:
            return (candidates[0].schema, candidates[0].name)
        case 0:
            throw DeepLinkRoutingError.unknownTable(link.table, connection: connection.name)
        default:
            throw DeepLinkRoutingError.ambiguousTable(
                link.table,
                candidates: candidates.map(\.id).sorted()
            )
        }
    }
}

// MARK: - Errors

/// Why a well-formed `tusk://` URL could not be carried out. Parse failures are
/// `DeepLinkError`.
enum DeepLinkRoutingError: LocalizedError, Equatable {
    case unknownConnection(String)
    case noConnection
    case connectionFailed(name: String, reason: String)
    case unknownTable(String, connection: String)
    case ambiguousTable(String, candidates: [String])

    var errorDescription: String? {
        switch self {
        case .unknownConnection(let name):
            return "No connection named “\(name)”."
        case .noConnection:
            return "The link doesn't say which connection to use, and none is selected. Add ?conn=<connection name>."
        case .connectionFailed(let name, let reason):
            return "Couldn't connect to “\(name)”: \(reason)"
        case .unknownTable(let table, let connection):
            return "No table “\(table)” on “\(connection)”. Refresh the schema (⌘R) if it was just created."
        case .ambiguousTable(let table, let candidates):
            let shown = candidates.prefix(6).joined(separator: ", ")
            let suffix = candidates.count > 6 ? ", …" : ""
            return "“\(table)” exists in more than one schema — name it as schema.table: \(shown)\(suffix)"
        }
    }
}
