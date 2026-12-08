import Foundation

/// Formats selected transcript text for one or more replies in the same draft.
public enum QuoteFormatter {
    /// Drops outer whitespace, but preserves indentation and paragraph breaks
    /// inside the quote. Blank lines keep the Markdown blockquote open.
    public static func formatBlockquote(_ rawText: String) -> String? {
        let text = rawText
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        return text.components(separatedBy: "\n").map { line in
            line.trimmingCharacters(in: .whitespaces).isEmpty ? ">" : "> \(line)"
        }.joined(separator: "\n")
    }

    /// Separates the quote from the existing draft and leaves a blank line
    /// after it for the reply. A whitespace-only selection is a no-op.
    public static func appendingQuote(_ rawText: String, to draft: String) -> String? {
        guard let quote = formatBlockquote(rawText) else { return nil }
        guard !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return "\(quote)\n\n"
        }
        // Only drop *trailing* newlines; the draft's leading whitespace and
        // Markdown hard breaks (two spaces at the end of a line) are meaningful.
        let end = draft.lastIndex { !$0.isNewline }.map { draft.index(after: $0) } ?? draft.startIndex
        return "\(draft[..<end])\n\n\(quote)\n\n"
    }
}
