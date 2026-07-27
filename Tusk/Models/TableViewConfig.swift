import Foundation

// MARK: - Column link

/// Where a column's value points. A column with a link renders as a clickable cell
/// that opens the target table, filtered to the matching row(s), in a new tab.
struct ColumnLink: Codable, Hashable, Sendable {
    var toSchema: String
    var toTable: String
    var toColumn: String

    /// The target rendered for a WHERE clause.
    var targetSQL: String { quoteIdentifier(toColumn) }

    var qualifiedTarget: String { "\(toSchema).\(toTable).\(toColumn)" }
}

extension ColumnLink {
    /// Forward link: this row's parent, from a declared foreign key on this column.
    /// Opening it yields at most one row.
    init(_ foreignKey: ForeignKeyInfo) {
        self.init(
            toSchema: foreignKey.toSchema,
            toTable:  foreignKey.toTable,
            toColumn: foreignKey.toColumn
        )
    }

    /// Reverse link: the rows in another table whose foreign key points back at this
    /// one — e.g. from `orders.id` to
    /// `order_items.order_id`. Opening it usually yields many.
    init(_ reference: IncomingReference) {
        self.init(
            toSchema: reference.fromSchema,
            toTable:  reference.fromTable,
            toColumn: reference.fromColumn
        )
    }
}

/// A link offered by the schema itself, with the direction it points.
struct InferredLink: Hashable, Identifiable {
    let link: ColumnLink
    /// True for "rows that reference this one", false for "the row this points at".
    let isReverse: Bool

    var id: String { "\(isReverse)\u{0}\(link.qualifiedTarget)" }
}

// MARK: - Link comparison SQL

/// SQL for comparing a link's target column against a bound parameter: the WHERE
/// left-hand side, and the cast to apply to the parameter.
///
/// PostgresNIO binds a Swift `String` as the `text` OID, so a bare `"id" = $1`
/// fails against a uuid / enum / citext column with
/// *operator does not exist: uuid = text*. Casting the **parameter** to the column's
/// type fixes that while leaving the column bare, so an index on it stays usable.
///
/// `information_schema` reports enums and composites as `USER-DEFINED` and arrays as
/// `ARRAY` — neither is a usable cast target — so those fall back to comparing both
/// sides as text. Correct, but it gives up the index.
func linkComparisonSQL(targetColumn: String, dataType: String?) -> (lhs: String, parameterCast: String) {
    let quoted = quoteIdentifier(targetColumn)
    guard let dataType, isDirectlyCastableType(dataType) else {
        return ("\(quoted)::text", "::text")
    }
    return (quoted, "::\(dataType)")
}

/// True for type names that can be used verbatim as a cast target. Real ones are
/// lowercase words, possibly spaced (`uuid`, `character varying`,
/// `timestamp without time zone`); the placeholders we must reject are `USER-DEFINED`
/// and `ARRAY`.
private func isDirectlyCastableType(_ dataType: String) -> Bool {
    !dataType.isEmpty && dataType.allSatisfy { $0.isLowercase || $0 == " " }
}

// MARK: - Filter value

/// Scalar mirror of `QueryCell` for link values. `QueryCell` is neither `Hashable`
/// nor `Codable` and carries a `.bytes` case; links only ever target scalar columns.
///
/// `Codable` so that a link-filtered tab can be restored on the next launch still
/// narrowed to the row it was following — see `PersistedTab`.
enum FilterValue: Hashable, Sendable, Codable {
    case text(String)
    case integer(Int64)
    case double(Double)
    case bool(Bool)

    /// Returns nil for NULL and binary cells — neither ever renders as a link.
    init?(_ cell: QueryCell) {
        switch cell {
        case .text(let s):    self = .text(s)
        case .integer(let i): self = .integer(i)
        case .double(let d):  self = .double(d)
        case .bool(let b):    self = .bool(b)
        case .null, .bytes:   return nil
        }
    }

    var display: String {
        switch self {
        case .text(let s):    return s
        case .integer(let i): return String(i)
        case .double(let d):  return String(d)
        case .bool(let b):    return b ? "true" : "false"
        }
    }

    /// Abbreviated for tab titles — a full UUID makes the tab bar unreadable.
    var shortDisplay: String {
        let full = display
        return full.count > 14 ? "\(full.prefix(12))…" : full
    }
}

// MARK: - Derived column

/// A SQL expression surfaced as an extra grid column — the way to lift a value out
/// of a JSONB blob (`data->>'vehicleId'`) and make it first-class and linkable.
///
/// Once it is in the SELECT list it comes back as an ordinary `QueryColumn`, so
/// ordering, hiding, pinning, widths and links all apply to it with no special case.
struct DerivedColumn: Codable, Hashable, Sendable, Identifiable {
    var id: UUID = UUID()
    /// Output alias, and the name shown in the grid header.
    var label: String
    /// Raw SQL evaluated against the table, e.g. `"data"->>'vehicleId'`.
    var expression: String
}

extension DerivedColumn {
    /// Why this label/expression pair cannot be used, or nil when it is fine.
    ///
    /// A label that collides with a real column would produce two identically-named
    /// grid columns sharing one set of settings, since every setting is keyed by
    /// name. A semicolon is rejected because a derived column is a single
    /// expression, never a statement batch.
    static func validationError(
        label: String,
        expression: String,
        realColumnNames: [String],
        otherDerivedLabels: [String]
    ) -> String? {
        let label = label.trimmingCharacters(in: .whitespaces)
        let expression = expression.trimmingCharacters(in: .whitespaces)

        if label.isEmpty { return "Name is required." }
        if expression.isEmpty { return "Expression is required." }
        if realColumnNames.contains(label) {
            return "“\(label)” is already a column on this table."
        }
        if otherDerivedLabels.contains(label) {
            return "“\(label)” is already used by another derived column."
        }
        if expression.contains(";") {
            return "Expression cannot contain “;”."
        }
        return nil
    }
}

// MARK: - Locked filter

/// An exact-match constraint pinned onto a data browser — the state a tab is in
/// when it was opened by following a column link.
struct LockedFilter: Hashable, Sendable {
    let column: String
    let value: FilterValue
}

// MARK: - Table view config

/// Per-table grid configuration. Every field is keyed by column *name* so it
/// survives a schema change that reorders or inserts columns.
struct TableViewConfig: Codable, Sendable, Equatable {
    /// Explicit column order. Names not listed keep their natural order, appended
    /// after the ordered ones — so a config written before a column was added still
    /// shows that column.
    var order: [String] = []
    var hidden: Set<String> = []
    var pinned: Set<String> = []
    var widths: [String: Double] = [:]
    var links: [String: ColumnLink] = [:]
    /// Expression columns appended to the SELECT list. Unlike every other field here
    /// these change the query, not just its presentation.
    var derived: [DerivedColumn] = []

    var isEmpty: Bool {
        order.isEmpty && hidden.isEmpty && pinned.isEmpty
            && widths.isEmpty && links.isEmpty && derived.isEmpty
    }

    init() {}

    /// Decoded field-by-field with `decodeIfPresent` so a document written by an
    /// older build — or a newer one with fields this build doesn't know — still
    /// loads. Matches the tolerant decoding in `Connection`.
    init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        order  = try c.decodeIfPresent([String].self,             forKey: .order)  ?? []
        hidden = try c.decodeIfPresent(Set<String>.self,          forKey: .hidden) ?? []
        pinned = try c.decodeIfPresent(Set<String>.self,          forKey: .pinned) ?? []
        widths = try c.decodeIfPresent([String: Double].self,     forKey: .widths) ?? [:]
        links  = try c.decodeIfPresent([String: ColumnLink].self, forKey: .links)  ?? [:]
        derived = try c.decodeIfPresent([DerivedColumn].self,     forKey: .derived) ?? []
    }

    /// Column names in display order, hidden ones included — the config sheet lists
    /// everything so a hidden column can be brought back.
    func orderedNames(for columns: [QueryColumn]) -> [String] {
        var remaining = columns.map(\.name)
        var ordered: [String] = []
        for name in order {
            if let position = remaining.firstIndex(of: name) {
                ordered.append(remaining.remove(at: position))
            }
        }
        return ordered + remaining
    }

    /// Orders `columns` for display: explicitly ordered names first, then anything
    /// unlisted in its natural order, then drops the hidden ones. Returns indices
    /// into the original array, which is what `ResultsGrid` renders from.
    func visibleIndices(for columns: [QueryColumn]) -> [Int] {
        var remaining = Array(columns.indices)
        var ordered: [Int] = []

        for name in order {
            if let position = remaining.firstIndex(where: { columns[$0].name == name }) {
                ordered.append(remaining.remove(at: position))
            }
        }
        ordered.append(contentsOf: remaining)

        return ordered.filter { !hidden.contains(columns[$0].name) }
    }
}
