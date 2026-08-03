import SwiftUI

/// The paging control that sits under a results grid.
///
/// Modelled on DataGrip's: both ends of the result set are one click away rather than
/// a run of Next presses, the visible range doubles as the rows-per-page menu, and the
/// whole thing reads as one control instead of two stray text buttons on a bar that
/// gives them almost no contrast.
struct PaginationBar<Overflow: View>: View {
    /// Row index the current page starts at.
    let offset: Int
    let pageSize: Int
    /// Rows actually returned for this page — the last page is usually short.
    let loadedCount: Int
    /// Exact number of rows matching the current query, once something has counted
    /// them. `nil` means only the estimate is available.
    let exactTotal: Int64?
    /// `reltuples`, which is only as fresh as the last ANALYZE — shown with a `~`.
    let estimatedTotal: Int64?
    /// True while an on-demand `COUNT(*)` resolves the total, which a jump to the last
    /// page needs before it knows where to land.
    let isResolvingTotal: Bool
    let pageSizes: [Int]
    let onFirst: () -> Void
    let onPrevious: () -> Void
    let onNext: () -> Void
    let onLast: () -> Void
    let onPageSizeChange: (Int) -> Void
    @ViewBuilder var overflow: () -> Overflow

    var body: some View {
        HStack(spacing: 2) {
            StepButton(symbol: "chevron.left.to.line",
                       help: "First page",
                       isEnabled: canGoBack,
                       action: onFirst)
            StepButton(symbol: "chevron.left",
                       help: "Previous page",
                       isEnabled: canGoBack,
                       action: onPrevious)

            rangeMenu

            Text(totalLabel)
                .font(.system(size: 12))
                .monospacedDigit()
                .foregroundStyle(.secondary)
                .padding(.trailing, 5)
                .help(totalHelp)

            StepButton(symbol: "chevron.right",
                       help: "Next page",
                       isEnabled: canGoForward,
                       action: onNext)

            // The spinner takes the Last button's slot rather than sitting beside it,
            // so resolving the total does not shuffle every control along.
            if isResolvingTotal {
                ProgressView()
                    .controlSize(.small)
                    .frame(width: 28, height: 22)
            } else {
                StepButton(symbol: "chevron.right.to.line",
                           help: exactTotal == nil
                               ? "Last page — counts the rows first"
                               : "Last page",
                           isEnabled: canGoForward,
                           action: onLast)
            }

            // A hairline rule with no container around it reads as a stray mark, so
            // the overflow menu is set apart by space instead.
            Spacer().frame(width: 4)

            overflowMenu
        }
        // The range menu is fixed-size, so any pressure from the footer's other
        // content falls entirely on the one flexible child — the total — which
        // truncates to nothing long before the bar looks crowded.
        .fixedSize(horizontal: true, vertical: false)
        // No container. Every other control in these bars is a bare icon, and after
        // living with a filled group it reads as heavier than the paging it does.
        //
        // Without a fill there is no edge to sit on the view's 8pt gutter — the
        // leftmost ink is the first chevron, centred in its own hit slot. This
        // cancels that centring so the glyph itself lands on the gutter, in line
        // with the first column's text. Measured, not guessed: see the comment on
        // `firstGlyphInset`.
        .padding(.leading, -firstGlyphInset)
    }

    // MARK: - Pieces

    private var rangeMenu: some View {
        Menu {
            Picker("Rows per page", selection: Binding(get: { pageSize }, set: onPageSizeChange)) {
                ForEach(pageSizes, id: \.self) { size in
                    Text(size.formatted()).tag(size)
                }
            }
            .pickerStyle(.inline)
        } label: {
            // The disclosure chevron is the style's own, drawn trailing. A hand-rolled
            // one lands on the *leading* edge under `.borderlessButton`, which is why
            // this label is bare.
            Text(rangeLabel)
                .font(.system(size: 12, weight: .semibold))
                .monospacedDigit()
                .padding(.leading, 6)
                .frame(height: 22)
                .contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .help("Rows per page")
    }

    private var overflowMenu: some View {
        Menu {
            overflow()
        } label: {
            Image(systemName: "ellipsis")
                .font(.system(size: 12, weight: .semibold))
                .frame(width: 26, height: 22)
                .contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("More paging options")
    }

    // MARK: - Labels

    private var canGoBack: Bool { offset > 0 }

    /// With an exact total the answer is arithmetic. Without one, a page that came back
    /// full is the only evidence there is — it may be the last page, but only fetching
    /// the next one can prove that.
    private var canGoForward: Bool {
        if let total = exactTotal { return Int64(offset + loadedCount) < total }
        return loadedCount >= pageSize
    }

    private var rangeLabel: String {
        guard loadedCount > 0 else { return "0" }
        return "\((offset + 1).formatted())–\((offset + loadedCount).formatted())"
    }

    private var totalLabel: String {
        if let total = exactTotal { return "of \(total.formatted())" }
        if let estimate = estimatedTotal { return "of ~\(abbreviatedRowCount(estimate))" }
        // Nothing counted and no estimate: everything that is certain is what has
        // already been read, so say that and mark it as a floor.
        return "of \((offset + loadedCount).formatted())\(canGoForward ? "+" : "")"
    }

    private var totalHelp: String {
        if exactTotal != nil { return "Exact row count" }
        if estimatedTotal != nil { return "Estimated from table statistics — use Count Exact Rows for the real total" }
        return "At least this many rows"
    }
}

/// Distance from a step button's leading edge to the ink of the chevron inside it —
/// half the slack in a 28pt slot around a ~9pt glyph. Subtracted from the bar's leading
/// edge so the first arrow aligns with the grid's text rather than sitting a slot-width
/// inside it. Tuned so the chevron's *ink* lands on the same 10pt line as the ink of
/// the first column's digits — a filled shape aligns by its edge, but a bare glyph has
/// to align by what is actually drawn, side bearing included. A file-level constant
/// because `PaginationBar` is generic, and generic types cannot hold static stored
/// properties.
private let firstGlyphInset: CGFloat = 8.0

/// One arrow in the paging control. Hover feedback lives here because each button
/// needs its own state for it.
private struct StepButton: View {
    let symbol: String
    let help: String
    let isEnabled: Bool
    let action: () -> Void

    @State private var isHovering = false

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 12, weight: .semibold))
                .frame(width: 28, height: 22)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(isEnabled ? AnyShapeStyle(.primary) : AnyShapeStyle(.tertiary))
        // Back to `.quaternary` now that there is no group fill for it to vanish
        // into — the same weight as the action buttons' own fill, at their height.
        .background {
            RoundedRectangle(cornerRadius: 5, style: .continuous)
                .fill(.quaternary)
                .opacity(isHovering && isEnabled ? 1 : 0)
        }
        .disabled(!isEnabled)
        .onHover { isHovering = $0 }
        .help(help)
    }
}

/// Compact form for counts that only have to convey magnitude.
func abbreviatedRowCount(_ n: Int64) -> String {
    switch n {
    case ..<1_000:      return n.formatted()
    case ..<1_000_000:  return String(format: "%.1fK", Double(n) / 1_000)
    default:            return String(format: "%.1fM", Double(n) / 1_000_000)
    }
}
