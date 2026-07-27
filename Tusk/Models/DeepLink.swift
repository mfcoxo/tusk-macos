import Foundation

// MARK: - Deep link

/// A `tusk://` URL resolved into what it asks the app to open.
///
///     tusk://open/public.orders
///     tusk://open/public.orders?id=42
///     tusk://open/public.orders?id=42&conn=Production
///
/// The path names the table — `schema.table`, `schema/table`, or a bare table name
/// left for the schema cache to qualify. Every query item is a `column=value`
/// filter except the reserved connection keys, which name the connection to open
/// it on.
struct DeepLink: Equatable {
    /// Connection name from `?conn=`. Nil means "whichever connection is selected".
    var connectionName: String?
    /// Schema from the path. Nil for a bare table name, resolved later against the
    /// loaded schema.
    var schema: String?
    var table: String
    /// The single exact-match constraint to open the table under, or nil for the
    /// whole table.
    var filter: DeepLinkFilter?
}

/// One `column=value` pair from a link's query string. Always carried as text —
/// the data browser casts the bound parameter to the column's own type, so a uuid,
/// an enum and an integer column all work from the same string.
struct DeepLinkFilter: Equatable {
    let column: String
    let value: String
}

extension DeepLink {
    static let scheme = "tusk"
    static let action = "open"

    /// Query keys that address the app rather than the table, and so are never read
    /// as a column filter. The cost of keeping the common case short: a column
    /// actually named `conn` or `connection` cannot be filtered from a link.
    static let connectionKeys: Set<String> = ["conn", "connection"]

    init(url: URL) throws {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            throw DeepLinkError.malformed(url.absoluteString)
        }
        guard components.scheme?.lowercased() == Self.scheme else {
            throw DeepLinkError.unsupportedScheme(components.scheme ?? "")
        }
        // The action is the URL's host, which puts the identifiers in the path —
        // where, unlike a host, they keep their case. PostgreSQL identifiers are
        // case-sensitive once quoted, and the data browser quotes everything.
        guard components.host?.lowercased() == Self.action else {
            throw DeepLinkError.unsupportedAction(components.host ?? "")
        }

        // Split before decoding so a percent-encoded separator inside an identifier
        // stays part of that identifier.
        let segments = components.percentEncodedPath
            .split(separator: "/")
            .map { String($0).removingPercentEncoding ?? String($0) }

        switch segments.count {
        case 1:
            // "schema.table" splits at the first dot, so a dot in the table name —
            // legal, if unusual — lands on the table side.
            let segment = segments[0]
            if let dot = segment.firstIndex(of: ".") {
                let schema = String(segment[segment.startIndex..<dot])
                let table  = String(segment[segment.index(after: dot)...])
                guard !schema.isEmpty, !table.isEmpty else { throw DeepLinkError.missingTable }
                self.schema = schema
                self.table  = table
            } else {
                self.schema = nil
                self.table  = segment
            }
        case 2:
            guard !segments[0].isEmpty, !segments[1].isEmpty else { throw DeepLinkError.missingTable }
            self.schema = segments[0]
            self.table  = segments[1]
        case 0:
            throw DeepLinkError.missingTable
        default:
            throw DeepLinkError.tooManyPathSegments(segments.count)
        }

        var connectionName: String?
        var filters: [DeepLinkFilter] = []
        for item in components.queryItems ?? [] {
            if Self.connectionKeys.contains(item.name.lowercased()) {
                connectionName = item.value
                continue
            }
            guard let value = item.value else {
                throw DeepLinkError.filterMissingValue(item.name)
            }
            filters.append(DeepLinkFilter(column: item.name, value: value))
        }

        guard filters.count <= 1 else {
            throw DeepLinkError.tooManyFilters(filters.map(\.column))
        }
        self.connectionName = connectionName.map { $0.trimmingCharacters(in: .whitespaces) }
        self.filter = filters.first
    }

    /// The table as written, for error messages.
    var qualifiedName: String {
        schema.map { "\($0).\(table)" } ?? table
    }
}

// MARK: - Errors

/// Why a `tusk://` URL could not be read. Resolution failures — an unknown
/// connection, a table that isn't there — are separate; see `DeepLinkRoutingError`.
enum DeepLinkError: LocalizedError, Equatable {
    case malformed(String)
    case unsupportedScheme(String)
    case unsupportedAction(String)
    case missingTable
    case tooManyPathSegments(Int)
    case filterMissingValue(String)
    case tooManyFilters([String])

    var errorDescription: String? {
        switch self {
        case .malformed(let url):
            return "“\(url)” is not a valid URL."
        case .unsupportedScheme(let scheme):
            return "“\(scheme)” is not a Tusk link. Links start with tusk://."
        case .unsupportedAction(let action):
            return "“tusk://\(action)” is not something Tusk can open. Use tusk://open/schema.table."
        case .missingTable:
            return "The link doesn't name a table. Use tusk://open/schema.table."
        case .tooManyPathSegments(let count):
            return "The link has \(count) path segments; expected schema.table or schema/table."
        case .filterMissingValue(let column):
            return "The filter on “\(column)” has no value. Use ?\(column)=value."
        case .tooManyFilters(let columns):
            return "A link can carry one filter, but this one has \(columns.count): \(columns.joined(separator: ", "))."
        }
    }
}
