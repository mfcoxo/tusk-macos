import SwiftUI

/// A copy or export action in a results footer.
struct ResultAction: Identifiable {
    let id: String
    let title: String
    let systemImage: String
    let help: String
    /// Briefly replaces the title once the action has run — the copies leave no
    /// other trace, so without it nothing on screen says the rows were taken.
    /// Actions that open a panel of their own announce themselves and leave it nil.
    var confirmation: String? = nil
    /// Runs the action, calling `done` once the work has actually finished. The
    /// copies build their text off the main actor, so confirming when `run`
    /// returns would claim the clipboard was written before it was.
    let run: (_ done: @escaping @MainActor () -> Void) -> Void
}

/// The footer's result actions as one split button: the last one used stays on
/// the face, the rest wait behind the arrow.
///
/// Bordered rather than borderless: the footer sits on `.bar`, where a borderless
/// caption-sized label has so little contrast against the material that the actions
/// read as disabled text. The border gives it an edge to find.
struct ResultActionMenu: View {
    let actions: [ResultAction]

    /// Which action is on the face. Held for the session only — it follows how
    /// you have been working, and starts again from the caller's order on relaunch.
    @State private var chosenID: String?
    @State private var confirmedID: String?
    @State private var confirmationTask: Task<Void, Never>?

    private var facing: ResultAction? {
        actions.first { $0.id == chosenID } ?? actions.first
    }

    var body: some View {
        if let facing {
            Menu {
                // Every action stays listed, in the caller's order. Hiding the one
                // already on the face would reshuffle the menu under the pointer,
                // and running the same copy twice is a fair thing to want.
                ForEach(actions) { action in
                    Button { perform(action) } label: {
                        Label(action.title, systemImage: action.systemImage)
                    }
                }
            } label: {
                Label(title(of: facing), systemImage: symbol(of: facing))
                    .font(.system(size: 11, weight: .medium))
                    // The bordered style's own inset is tight enough that the symbol
                    // all but touches the border. The title needs no matching pad —
                    // it has the menu's divider to sit off.
                    .padding(.leading, 3)
            } primaryAction: {
                perform(facing)
            }
            .menuStyle(.button)
            .buttonStyle(.bordered)
            .controlSize(.small)
            .tint(confirmedID == facing.id ? Color.green : nil)
            .help(facing.help)
            .fixedSize()
        }
    }

    private func title(of action: ResultAction) -> String {
        confirmedID == action.id ? (action.confirmation ?? action.title) : action.title
    }

    private func symbol(of action: ResultAction) -> String {
        confirmedID == action.id ? "checkmark" : action.systemImage
    }

    private func perform(_ action: ResultAction) {
        chosenID = action.id
        action.run {
            guard action.confirmation != nil else { return }
            confirmationTask?.cancel()
            confirmedID = action.id
            confirmationTask = Task {
                try? await Task.sleep(for: .milliseconds(1500))
                if !Task.isCancelled { confirmedID = nil }
            }
        }
    }
}
