import SwiftUI

/// Claims a cursor for a view's bounds, in place of `NSCursor.push()` / `pop()`.
///
/// Push and pop share one process-global stack, and SwiftUI's `.onHover` promises no
/// matching exit for every enter: a hovered view torn down mid-scroll — which a
/// `LazyVStack` does constantly — leaks a push, and two overlapping handlers pop each
/// other's entries. Once that stack stops describing what is under the pointer,
/// nothing puts it right until the window is deactivated and comes back.
///
/// The cursor is set from `mouseEntered` / `mouseExited`, which AppKit delivers to a
/// tracking area's *owner* without consulting `hitTest`. That is the property
/// everything here depends on: the view hit-tests to nil so clicks, drags and
/// context menus all pass through to the SwiftUI view underneath, and enter/exit
/// arrive anyway. `.cursorUpdate` looks like the purpose-built option but cannot be
/// used with a click-transparent view — cursor-update events are routed to the view
/// under the pointer *through* hit testing, so they land on the hosting view instead,
/// whose default handling resets the cursor to the arrow.
struct CursorRect: NSViewRepresentable {
    let cursor: NSCursor

    func makeNSView(context: Context) -> NSView { CursorView(cursor: cursor) }

    func updateNSView(_ nsView: NSView, context: Context) {
        (nsView as? CursorView)?.cursor = cursor
    }

    private final class CursorView: NSView {
        /// The instance the pointer is currently inside — one pointer, so one value.
        ///
        /// AppKit does not order the events of adjacent areas: moving from a header
        /// cell into its resize handle can deliver the handle's enter before the
        /// header's exit, and an unconditional reset on exit would wipe the cursor
        /// that enter just set — the same interleaving that used to corrupt the
        /// global stack. An exit therefore only resets the cursor while its own view
        /// still holds the claim. Weak, so a deallocated view cannot go on holding it.
        private static weak var claimant: CursorView?

        var cursor: NSCursor {
            didSet {
                guard cursor !== oldValue, Self.claimant === self else { return }
                cursor.set()
            }
        }

        init(cursor: NSCursor) {
            self.cursor = cursor
            super.init(frame: .zero)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            for area in trackingAreas { removeTrackingArea(area) }
            // `rect` is ignored under `.inVisibleRect`, which keeps the area pinned
            // to the on-screen part of the view as the grid scrolls.
            addTrackingArea(NSTrackingArea(
                rect: .zero,
                options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
                owner: self
            ))
        }

        override func mouseEntered(with event: NSEvent) {
            Self.claimant = self
            cursor.set()
        }

        override func mouseExited(with event: NSEvent) {
            releaseClaim()
        }

        /// A view removed while hovered never gets its exit event — the leak that
        /// used to strand the old stack. Unlike `.onHover`, this hook is guaranteed:
        /// AppKit calls it on every removal from a window.
        override func viewWillMove(toWindow newWindow: NSWindow?) {
            super.viewWillMove(toWindow: newWindow)
            releaseClaim()
        }

        private func releaseClaim() {
            guard Self.claimant === self else { return }
            Self.claimant = nil
            NSCursor.arrow.set()
        }

        // Every click, drag and context menu belongs to the SwiftUI view underneath —
        // same reason `MiddleClickCatcher` does this.
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }
}

extension View {
    /// Shows `cursor` while the pointer is over this view.
    ///
    /// `trailingInset` narrows the region from the right. That is how a header cell
    /// leaves its last few points to the resize handle sitting on top of it: two
    /// regions overlapping would otherwise both claim the pointer, and which one won
    /// would come down to view ordering.
    func cursor(_ cursor: NSCursor, active: Bool = true, trailingInset: CGFloat = 0) -> some View {
        overlay(alignment: .leading) {
            if active {
                CursorRect(cursor: cursor)
                    .padding(.trailing, trailingInset)
            }
        }
    }
}
