import AppKit

/// Applies JSON syntax highlighting to an NSTextStorage.
///
/// Deliberately mirrors `SQLHighlighter`'s shape — same two entry points, same
/// begin/endEditing contract — so `CodeTextEditor` can drive either. The two small
/// regex helpers at the bottom are duplicated from there rather than extracted, to
/// keep this additive and leave the working SQL path untouched.
@MainActor
enum JSONHighlighter {

    // MARK: - Token colours

    private static let keyColour     = NSColor.systemBlue
    private static let stringColour  = NSColor.systemOrange
    private static let numberColour  = NSColor.systemPurple
    private static let literalColour = NSColor.systemTeal
    private static let punctColour   = NSColor.secondaryLabelColor

    // MARK: - Cached regexes

    /// A string immediately followed by a colon — an object key, not a value.
    private static let keyRE     = try! NSRegularExpression(pattern: "\"(?:[^\"\\\\]|\\\\.)*\"(?=\\s*:)")
    private static let stringRE  = try! NSRegularExpression(pattern: "\"(?:[^\"\\\\]|\\\\.)*\"")
    private static let numberRE  = try! NSRegularExpression(pattern: "-?\\b\\d+(?:\\.\\d+)?(?:[eE][+-]?\\d+)?\\b")
    private static let literalRE = try! NSRegularExpression(pattern: "\\b(?:true|false|null)\\b")
    private static let punctRE   = try! NSRegularExpression(pattern: "[\\{\\}\\[\\],:]")

    // MARK: - Public API

    /// Full-document highlight. Wraps in beginEditing/endEditing.
    static func highlight(_ textStorage: NSTextStorage, font: NSFont) {
        let text = textStorage.string
        let fullRange = NSRange(location: 0, length: text.utf16.count)

        textStorage.beginEditing()
        if !text.isEmpty {
            applyHighlighting(to: textStorage, text: text, in: fullRange, font: font)
        }
        textStorage.endEditing()
    }

    /// Incremental highlight of the edited paragraph. Must NOT call beginEditing/endEditing
    /// itself — the caller brackets the whole pass so it lands as one attribute-only edit.
    static func highlightEdited(_ textStorage: NSTextStorage, editedRange: NSRange, font: NSFont) {
        let text = textStorage.string
        guard !text.isEmpty else { return }
        let fullRange = NSRange(location: 0, length: text.utf16.count)

        // An odd quote count means a string opened in this paragraph and closes in
        // another, so the paragraph alone is not enough context to colour correctly.
        let paragraphRange = (text as NSString).paragraphRange(for: editedRange)
        let paragraphText  = (text as NSString).substring(with: paragraphRange)
        let quoteCount     = paragraphText.filter { $0 == "\"" }.count
        let highlightRange = quoteCount % 2 == 0 ? paragraphRange : fullRange

        applyHighlighting(to: textStorage, text: text, in: highlightRange, font: font)
    }

    // MARK: - Internal

    private static func applyHighlighting(to textStorage: NSTextStorage, text: String, in range: NSRange, font: NSFont) {
        // 1. Reset to base style
        textStorage.setAttributes([.font: font, .foregroundColor: NSColor.labelColor], range: range)

        // 2. Structural punctuation — lowest priority
        colorMatches(of: punctRE, in: text, range: range, color: punctColour, to: textStorage)

        // 3. Strings, then keys over the top: a key is just a string that precedes a colon
        let stringRanges = collectRanges(of: stringRE, in: text, range: range)
        for r in stringRanges {
            textStorage.addAttribute(.foregroundColor, value: stringColour, range: r)
        }
        colorMatches(of: keyRE, in: text, range: range, color: keyColour, to: textStorage)

        // 4. Numbers and literals, shielded so they never repaint inside a string
        //    (e.g. the "true" in "not true at all")
        colorMatches(of: numberRE, in: text, range: range, color: numberColour, to: textStorage, excluding: stringRanges)
        colorMatches(of: literalRE, in: text, range: range, color: literalColour, to: textStorage, excluding: stringRanges)
    }

    // MARK: - Helpers

    private static func collectRanges(
        of regex: NSRegularExpression,
        in text: String,
        range: NSRange
    ) -> [NSRange] {
        var ranges: [NSRange] = []
        regex.enumerateMatches(in: text, range: range) { match, _, _ in
            if let r = match?.range { ranges.append(r) }
        }
        return ranges
    }

    private static func colorMatches(
        of regex: NSRegularExpression,
        in text: String,
        range: NSRange,
        color: NSColor,
        to textStorage: NSTextStorage,
        excluding: [NSRange] = []
    ) {
        regex.enumerateMatches(in: text, range: range) { match, _, _ in
            guard let r = match?.range else { return }
            if excluding.contains(where: { NSIntersectionRange($0, r).length > 0 }) { return }
            textStorage.addAttribute(.foregroundColor, value: color, range: r)
        }
    }
}

// MARK: - Syntax selection

/// Which highlighter `CodeTextEditor` drives.
enum CodeSyntax {
    case sql
    case json

    @MainActor
    func highlight(_ textStorage: NSTextStorage, font: NSFont) {
        switch self {
        case .sql:  SQLHighlighter.highlight(textStorage, font: font)
        case .json: JSONHighlighter.highlight(textStorage, font: font)
        }
    }

    @MainActor
    func highlightEdited(_ textStorage: NSTextStorage, editedRange: NSRange, font: NSFont) {
        switch self {
        case .sql:  SQLHighlighter.highlightEdited(textStorage, editedRange: editedRange, font: font)
        case .json: JSONHighlighter.highlightEdited(textStorage, editedRange: editedRange, font: font)
        }
    }
}

// MARK: - JSON formatting

enum JSONFormatter {
    /// Re-serializes `text` indented, or returns nil when it isn't valid JSON.
    /// Key order is left alone — `json` columns preserve it, and reordering would
    /// look like an edit the user didn't make.
    static func pretty(_ text: String) -> String? {
        guard let data = text.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]),
              let formatted = try? JSONSerialization.data(
                  withJSONObject: object,
                  options: [.prettyPrinted, .fragmentsAllowed, .withoutEscapingSlashes]
              )
        else { return nil }
        return String(data: formatted, encoding: .utf8)
    }

    /// Why `text` isn't valid JSON, or nil when it is. Empty input is treated as
    /// valid so the message doesn't fire while the field is still being filled in.
    static func validationError(_ text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        guard let data = trimmed.data(using: .utf8) else { return "Not valid UTF-8." }
        do {
            _ = try JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])
            return nil
        } catch {
            return error.localizedDescription
        }
    }
}
