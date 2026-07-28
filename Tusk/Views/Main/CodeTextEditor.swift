import SwiftUI
import AppKit

/// An NSTextView-backed editor with live syntax highlighting, driven by `syntax`.
struct CodeTextEditor: NSViewRepresentable {
    @Binding var text: String
    @Binding var selectedRange: NSRange
    var syntax: CodeSyntax = .sql
    var fontSize: Double = Double(NSFont.systemFontSize)
    var isEditable: Bool = true
    var focusRequestID: UUID?
    var onFocusRequestHandled: (@MainActor (UUID) -> Void)?

    /// Convenience init so existing call sites that don't need selectedRange compile unchanged.
    init(
        text: Binding<String>,
        selectedRange: Binding<NSRange> = .constant(NSRange()),
        syntax: CodeSyntax = .sql,
        fontSize: Double = Double(NSFont.systemFontSize),
        isEditable: Bool = true,
        focusRequestID: UUID? = nil,
        onFocusRequestHandled: (@MainActor (UUID) -> Void)? = nil
    ) {
        _text = text
        _selectedRange = selectedRange
        self.syntax = syntax
        self.fontSize = fontSize
        self.isEditable = isEditable
        self.focusRequestID = focusRequestID
        self.onFocusRequestHandled = onFocusRequestHandled
    }

    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = NSTextView.scrollableTextView()
        guard let textView = scrollView.documentView as? NSTextView else { return scrollView }

        textView.delegate = context.coordinator
        textView.font = editorFont
        textView.backgroundColor = .textBackgroundColor
        textView.textColor = .labelColor
        textView.textContainerInset = NSSize(width: 4, height: 8)
        textView.isEditable = isEditable
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticSpellingCorrectionEnabled = false
        textView.isAutomaticTextCompletionEnabled = false
        textView.isGrammarCheckingEnabled = false
        textView.allowsUndo = true

        NotificationCenter.default.addObserver(
            context.coordinator,
            selector: #selector(Coordinator.selectionDidChange(_:)),
            name: NSTextView.didChangeSelectionNotification,
            object: textView
        )

        scrollView.backgroundColor = .textBackgroundColor
        scrollView.drawsBackground = true

        if !text.isEmpty, let storage = textView.textStorage {
            storage.delegate = context.coordinator
            textView.string = text
            syntax.highlight(storage, font: editorFont)
        } else {
            textView.textStorage?.delegate = context.coordinator
        }
        textView.typingAttributes = baseTypingAttributes
        context.coordinator.focusIfNeeded(textView)

        return scrollView
    }

    func updateNSView(_ nsView: NSScrollView, context: Context) {
        context.coordinator.parent = self
        guard let textView = nsView.documentView as? NSTextView else { return }
        context.coordinator.focusIfNeeded(textView)
        // Re-apply font if it changed (e.g. user adjusted content font size setting)
        if textView.font != editorFont, let storage = textView.textStorage {
            textView.font = editorFont
            syntax.highlight(storage, font: editorFont)
            textView.typingAttributes = baseTypingAttributes
        }
        // Only update text when it changed externally (e.g. tab switch)
        guard textView.string != text, let storage = textView.textStorage else { return }
        let sel = textView.selectedRange()
        textView.string = text
        syntax.highlight(storage, font: editorFont)
        textView.typingAttributes = baseTypingAttributes
        let safeLocation = min(sel.location, (text as NSString).length)
        textView.setSelectedRange(NSRange(location: safeLocation, length: 0))
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    // MARK: - Coordinator

    @MainActor
    final class Coordinator: NSObject, NSTextViewDelegate, @preconcurrency NSTextStorageDelegate {
        var parent: CodeTextEditor
        private var handledFocusRequestID: UUID?
        /// Character range touched by the edit currently in flight, recorded by the
        /// text storage delegate and consumed by `textDidChange`.
        private var pendingEditedRange: NSRange?

        init(_ parent: CodeTextEditor) { self.parent = parent }

        func focusIfNeeded(_ textView: NSTextView) {
            guard let requestID = parent.focusRequestID,
                  handledFocusRequestID != requestID else { return }
            Task { @MainActor [weak textView, weak self] in
                guard let self,
                      let textView,
                      let window = textView.window,
                      self.handledFocusRequestID != requestID else { return }
                self.handledFocusRequestID = requestID
                window.makeFirstResponder(textView)
                self.parent.onFocusRequestHandled?(requestID)
            }
        }

        // MARK: - NSTextStorageDelegate

        /// Records what changed so `textDidChange` knows which paragraph to re-highlight.
        /// Deliberately does no highlighting of its own: applying attributes here widens
        /// the storage's edited range to cover the whole paragraph, and AppKit's post-edit
        /// selection fixup then moves the insertion point to the end of that widened range
        /// — the cursor jumped to the start of the next line on every keystroke.
        /// AppKit always calls this on the main thread; @MainActor isolation is safe.
        func textStorage(
            _ textStorage: NSTextStorage,
            willProcessEditing editedMask: NSTextStorageEditActions,
            range editedRange: NSRange,
            changeInLength delta: Int
        ) {
            // Only track character changes; attribute-only passes come from the highlighter itself.
            guard editedMask.contains(.editedCharacters) else { return }
            pendingEditedRange = editedRange
        }

        // MARK: - NSTextViewDelegate

        func textDidChange(_ notification: Notification) {
            guard let textView = notification.object as? NSTextView else { return }
            // Push text change to binding
            parent.text = textView.string

            // Highlight only once the character edit has been fully processed, so the
            // attribute pass forms its own edit with no length change and AppKit leaves
            // the insertion point where the user put it.
            if let storage = textView.textStorage {
                let editedRange = pendingEditedRange.map { clamp($0, to: storage.length) }
                    ?? clamp(textView.selectedRange(), to: storage.length)
                storage.beginEditing()
                parent.syntax.highlightEdited(storage, editedRange: editedRange, font: parent.editorFont)
                storage.endEditing()
            }
            pendingEditedRange = nil

            // Restore base typing attributes so the next inserted character never
            // inherits stale colour from a deleted token.
            textView.typingAttributes = parent.baseTypingAttributes
        }

        /// Keeps a recorded range valid against the post-edit storage length, so the
        /// highlighter's `paragraphRange(for:)` call can never go out of bounds.
        private func clamp(_ range: NSRange, to length: Int) -> NSRange {
            let location = min(max(range.location, 0), length)
            return NSRange(location: location, length: min(range.length, length - location))
        }

        @objc func selectionDidChange(_ notification: Notification) {
            guard let textView = notification.object as? NSTextView else { return }
            parent.selectedRange = textView.selectedRange()
        }
    }

    // MARK: - Helpers

    var editorFont: NSFont {
        NSFont.monospacedSystemFont(ofSize: fontSize, weight: .regular)
    }

    var baseTypingAttributes: [NSAttributedString.Key: Any] {
        [.font: editorFont, .foregroundColor: NSColor.labelColor]
    }
}
