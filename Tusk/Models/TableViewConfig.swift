import Foundation

// MARK: - Derived column

/// A SQL expression surfaced as an extra grid column — the way to lift a value out
/// of a JSONB blob (`data->>'vehicleId'`) and make it first-class.
///
/// Once it is in the SELECT list it comes back as an ordinary `QueryColumn`, so
/// ordering, hiding, pinning and widths all apply to it with no special case.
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
    /// Expression columns appended to the SELECT list. Unlike every other field here
    /// these change the query, not just its presentation.
    var derived: [DerivedColumn] = []

    var isEmpty: Bool {
        order.isEmpty && hidden.isEmpty && pinned.isEmpty
            && widths.isEmpty && derived.isEmpty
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
