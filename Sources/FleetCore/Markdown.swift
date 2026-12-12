/// Block-level Markdown parser and inline AttributedString rendering (requirements/ui/conversation/markdown-and-media.md).
import Foundation

/// One item in a bullet Markdown list, with its nesting depth (issue #11:
/// 0 for top-level items, 1+ for indented sub-items).
public struct MarkdownBulletItem: Equatable, Sendable {
    public let depth: Int
    public let text: String

    public init(depth: Int = 0, text: String) {
        self.depth = depth
        self.text = text
    }
}

/// One item in a numbered Markdown list, preserving its source number and
/// nesting depth (issue #11).
public struct MarkdownListItem: Equatable, Sendable {
    public let number: Int
    public let depth: Int
    public let text: String

    public init(number: Int, depth: Int = 0, text: String) {
        self.number = number
        self.depth = depth
        self.text = text
    }
}

/// A pipe-delimited Markdown table with normalized column counts.
public struct MarkdownTable: Equatable, Sendable {
    public enum Alignment: Equatable, Sendable {
        case none
        case left
        case center
        case right
    }

    public let headers: [String]
    public let alignments: [Alignment]
    public let rows: [[String]]

    public init(headers: [String], alignments: [Alignment] = [], rows: [[String]]) {
        self.headers = headers
        self.alignments = alignments
        self.rows = rows
    }
}

/// Block-level Markdown elements rendered in assistant messages (requirements/ui/conversation/markdown-and-media.md).
public enum MarkdownBlock: Equatable, Sendable {
    case paragraph(String)
    case bulletList([MarkdownBulletItem])
    case numberedList([MarkdownListItem])
    case heading(level: Int, text: String)
    case codeBlock(language: String?, code: String)
    case image(alt: String, source: String)
    case table(MarkdownTable)
    /// A `> quoted` block; the inner content is parsed recursively (issue #11).
    case blockquote([MarkdownBlock])
    /// A standalone `---` / `***` / `___` thematic break, rendered as a
    /// horizontal rule (issue #73).
    case thematicBreak
}

/// Boxed memoized inline render (issue #71): `AttributedString` is not a
/// class, so `NSCache` stores it boxed.
private final class InlineRenderBox: @unchecked Sendable {
    let value: AttributedString
    init(value: AttributedString) {
        self.value = value
    }
}

/// Thread-safe holder of the memoized inline renders (issue #71): `NSCache`
/// is documented thread-safe but not `Sendable`, so the holder vouches for it.
private final class InlineRenderCache: @unchecked Sendable {
    private let cache = NSCache<NSString, InlineRenderBox>()

    func value(for text: String) -> AttributedString? {
        cache.object(forKey: text as NSString)?.value
    }

    func store(_ value: AttributedString, for text: String) {
        cache.setObject(InlineRenderBox(value: value), forKey: text as NSString)
    }
}

/// Lightweight block-level Markdown parser with Foundation inline rendering.
public enum MarkdownParser {
    /// Memoized inline renders (issue #71), shared process-wide.
    private static let inlineRenderCache = InlineRenderCache()
    /// Parse Markdown text into ordered blocks: headings, paragraphs, bullet
    /// and numbered lists (with nesting, issue #11), fenced and indented code
    /// blocks, pipe tables, blockquotes, standalone images, and setext headings.
    public static func parse(_ markdown: String) -> [MarkdownBlock] {
        let normalized = markdown
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let lines = normalized.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)

        var blocks: [MarkdownBlock] = []
        var i = 0

        while i < lines.count {
            let line = lines[i]
            if line.trimmingCharacters(in: .whitespaces).isEmpty {
                i += 1
                continue
            }

            if let fence = parseFenceOpen(line) {
                i += 1
                var codeLines: [String] = []
                while i < lines.count {
                    if isFenceClose(lines[i], char: fence.char, minLength: fence.length) {
                        i += 1
                        break
                    }
                    codeLines.append(lines[i])
                    i += 1
                }
                blocks.append(.codeBlock(language: fence.language, code: codeLines.joined(separator: "\n")))
                continue
            }

            if let heading = parseHeading(line) {
                blocks.append(.heading(level: heading.level, text: heading.text))
                i += 1
                continue
            }

            // A standalone thematic break (issue #73). Checked after the
            // heading branch and outside the paragraph branch: a `---` line
            // attached to a paragraph above is a setext underline and is
            // consumed there, never here.
            if isThematicBreakLine(line) {
                blocks.append(.thematicBreak)
                i += 1
                continue
            }

            if let table = parseTable(lines: lines, start: i) {
                blocks.append(.table(table.table))
                i = table.nextIndex
                continue
            }

            if let quoted = parseBlockquote(lines: lines, start: i) {
                blocks.append(.blockquote(parse(quoted.content)))
                i = quoted.nextIndex
                continue
            }

            if let firstBullet = parseBulletItem(line) {
                var items = [firstBullet.item]
                let baseIndent = firstBullet.indent
                i += 1
                while i < lines.count {
                    let next = lines[i]
                    if next.trimmingCharacters(in: .whitespaces).isEmpty {
                        break
                    }
                    if let item = parseBulletItem(next) {
                        // A bullet dedented below the list's base indent
                        // starts a new list instead of joining this one at
                        // depth 0 (issue #73).
                        if item.indent < baseIndent { break }
                        items.append(MarkdownBulletItem(
                            depth: nestingDepth(indent: item.indent, baseIndent: baseIndent),
                            text: item.item.text
                        ))
                        i += 1
                    } else if isListContinuation(next),
                        parseFenceOpen(next) == nil,
                        parseHeading(next) == nil,
                        parseNumberedItem(next) == nil
                    {
                        let last = items[items.count - 1]
                        items[items.count - 1] = MarkdownBulletItem(
                            depth: last.depth,
                            text: last.text + "\n" + next.trimmingCharacters(in: .whitespaces)
                        )
                        i += 1
                    } else {
                        break
                    }
                }
                blocks.append(.bulletList(items))
                continue
            }

            if let firstNumbered = parseNumberedItem(line) {
                var items = [firstNumbered.item]
                let baseIndent = firstNumbered.indent
                i += 1
                while i < lines.count {
                    let next = lines[i]
                    if next.trimmingCharacters(in: .whitespaces).isEmpty {
                        break
                    }
                    if let item = parseNumberedItem(next) {
                        // Same rule as bullets (issue #73): a dedented item
                        // starts a new list, it does not join at depth 0.
                        if item.indent < baseIndent { break }
                        items.append(MarkdownListItem(
                            number: item.item.number,
                            depth: nestingDepth(indent: item.indent, baseIndent: baseIndent),
                            text: item.item.text
                        ))
                        i += 1
                    } else if isListContinuation(next),
                        parseFenceOpen(next) == nil,
                        parseHeading(next) == nil,
                        parseBulletItem(next) == nil
                    {
                        let last = items[items.count - 1]
                        items[items.count - 1] = MarkdownListItem(
                            number: last.number,
                            depth: last.depth,
                            text: last.text + "\n" + next.trimmingCharacters(in: .whitespaces)
                        )
                        i += 1
                    } else {
                        break
                    }
                }
                blocks.append(.numberedList(items))
                continue
            }

            // An indented code block (4+ spaces) only starts outside lists and
            // paragraphs (CommonMark: it cannot interrupt a paragraph), which
            // the branches above have already consumed.
            if leadingIndent(line) >= 4 {
                var codeLines: [String] = []
                var j = i
                while j < lines.count {
                    let next = lines[j]
                    if next.trimmingCharacters(in: .whitespaces).isEmpty {
                        // A blank line inside: only continues the block when
                        // another indented line follows.
                        if j + 1 < lines.count, leadingIndent(lines[j + 1]) >= 4 {
                            codeLines.append("")
                            j += 1
                            continue
                        }
                        break
                    }
                    guard leadingIndent(next) >= 4 else { break }
                    codeLines.append(String(next.dropFirst(4)))
                    j += 1
                }
                if !codeLines.isEmpty {
                    blocks.append(.codeBlock(language: nil, code: codeLines.joined(separator: "\n")))
                    i = j
                    continue
                }
            }

            if let image = parseImage(line) {
                blocks.append(image)
                i += 1
                continue
            }

            var paragraphLines = [line]
            i += 1
            while i < lines.count {
                let next = lines[i]
                if next.trimmingCharacters(in: .whitespaces).isEmpty {
                    break
                }
                if startsNonParagraphBlock(lines: lines, at: i) {
                    break
                }
                paragraphLines.append(next)
                i += 1
            }
            let text = paragraphLines
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .joined(separator: "\n")
            // A setext underline directly after the paragraph turns it into a
            // heading (issue #11): `=` → level 1, `-` → level 2. A `-` line
            // after a `|`-bearing paragraph never reaches here — the table
            // branch above already claimed it as a separator.
            if i < lines.count,
                let level = setextUnderlineLevel(lines[i]),
                !text.isEmpty
            {
                blocks.append(.heading(level: level, text: text))
                i += 1
                continue
            }
            blocks.append(.paragraph(text))
        }

        return blocks
    }

    /// Render inline Markdown (bold, italic, inline code, links) via Foundation's
    /// `AttributedString`, falling back to plain text on malformed input.
    ///
    /// Issue #71: memoized per source text. Streaming re-renders re-created
    /// the `AttributedString` of every unchanged block per frame (and
    /// re-typeset it); a cached render hands back the same value, so SwiftUI
    /// sees equal `Text` content and skips unchanged blocks entirely. The
    /// cache is an `NSCache`: it evicts under memory pressure on its own, so
    /// hours of streaming do not grow it unboundedly.
    public static func inlineAttributedString(_ text: String) -> AttributedString {
        if let cached = inlineRenderCache.value(for: text) {
            return cached
        }
        let options = AttributedString.MarkdownParsingOptions(
            interpretedSyntax: .inlineOnlyPreservingWhitespace
        )
        let value = (try? AttributedString(markdown: text, options: options)) ?? AttributedString(text)
        inlineRenderCache.store(value, for: text)
        return value
    }

    // MARK: - Line classifiers

    private static func startsNonParagraphBlock(lines: [String], at index: Int) -> Bool {
        let line = lines[index]
        if parseFenceOpen(line) != nil { return true }
        if parseHeading(line) != nil { return true }
        if parseBulletItem(line) != nil { return true }
        if parseNumberedItem(line) != nil { return true }
        if parseTable(lines: lines, start: index) != nil { return true }
        if isBlockquoteLine(line) { return true }
        if leadingIndent(line) < 4, parseImage(line) != nil { return true }
        if setextUnderlineLevel(line) != nil { return true }
        return false
    }

    private static let imageLine = try! NSRegularExpression(
        pattern: #"^!\[([^\]]*)\]\(\s*(?:<([^<>]+)>|([^\s<>()]+))(?:\s+(?:"[^"]*"|'[^']*'))?\s*\)$"#
    )

    private static func parseImage(_ line: String) -> MarkdownBlock? {
        let text = line.trimmingCharacters(in: .whitespaces)
        guard text.hasPrefix("!["),
            let match = imageLine.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
            let alt = Range(match.range(at: 1), in: text),
            let source = Range(match.range(at: 2), in: text) ?? Range(match.range(at: 3), in: text)
        else { return nil }
        return .image(alt: String(text[alt]), source: String(text[source]))
    }

    private struct FenceOpen {
        let char: Character
        let length: Int
        let language: String?
    }

    private static func parseFenceOpen(_ line: String) -> FenceOpen? {
        let (indent, rest) = stripLeadingSpaces(line, maxCount: 3)
        guard indent <= 3, let first = rest.first, first == "`" || first == "~" else {
            return nil
        }
        var count = 0
        var idx = rest.startIndex
        while idx < rest.endIndex, rest[idx] == first {
            count += 1
            idx = rest.index(after: idx)
        }
        guard count >= 3 else { return nil }
        let info = String(rest[idx...]).trimmingCharacters(in: .whitespaces)
        // CommonMark: backtick info strings cannot contain backticks (prevents matching inline ```code```).
        if first == "`" && info.contains("`") {
            return nil
        }
        let language = info.split(whereSeparator: { $0.isWhitespace }).first.map(String.init)
        return FenceOpen(char: first, length: count, language: language)
    }

    private static func isFenceClose(_ line: String, char: Character, minLength: Int) -> Bool {
        let (indent, rest) = stripLeadingSpaces(line, maxCount: 3)
        guard indent <= 3 else { return false }
        var count = 0
        var idx = rest.startIndex
        while idx < rest.endIndex, rest[idx] == char {
            count += 1
            idx = rest.index(after: idx)
        }
        guard count >= minLength else { return false }
        return rest[idx...].allSatisfy { $0 == " " || $0 == "\t" }
    }

    private static func parseHeading(_ line: String) -> (level: Int, text: String)? {
        let (indent, rest) = stripLeadingSpaces(line, maxCount: 3)
        guard indent <= 3, rest.first == "#" else { return nil }
        var level = 0
        var idx = rest.startIndex
        while idx < rest.endIndex, rest[idx] == "#" {
            level += 1
            idx = rest.index(after: idx)
        }
        guard (1...6).contains(level) else { return nil }
        if idx < rest.endIndex, rest[idx] != " " && rest[idx] != "\t" {
            return nil
        }
        var text = String(rest[idx...]).trimmingCharacters(in: .whitespaces)
        // Strip optional closing ATX hashes preceded by whitespace.
        if text.hasSuffix("#") {
            var end = text.endIndex
            while end > text.startIndex, text[text.index(before: end)] == "#" {
                end = text.index(before: end)
            }
            if end == text.startIndex {
                text = ""
            } else if text[text.index(before: end)].isWhitespace {
                text = String(text[..<end]).trimmingCharacters(in: .whitespaces)
            }
        }
        return (level: level, text: text)
    }

    /// A standalone thematic break (issue #73): three or more `-`, `_` or
    /// `*` characters, optionally separated by spaces, indented at most
    /// three spaces (CommonMark). A `---` line directly under a paragraph is
    /// a setext underline, not a break; the paragraph branch claims it
    /// before this classifier runs.
    private static func isThematicBreakLine(_ line: String) -> Bool {
        let (indent, rest) = stripLeadingSpaces(line, maxCount: 3)
        guard indent <= 3, let first = rest.first,
            first == "-" || first == "_" || first == "*"
        else { return false }
        var count = 0
        for ch in rest {
            if ch == first {
                count += 1
            } else if ch == " " || ch == "\t" {
                continue
            } else {
                return false
            }
        }
        return count >= 3
    }

    /// A setext heading underline: a line of only `=` (level 1) or `-`
    /// (level 2) characters (issue #11).
    private static func setextUnderlineLevel(_ line: String) -> Int? {
        let (indent, rest) = stripLeadingSpaces(line, maxCount: 3)
        guard indent <= 3, let first = rest.first, first == "=" || first == "-" else {
            return nil
        }
        let trimmed = rest.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty, trimmed.allSatisfy({ $0 == first }) else { return nil }
        return first == "=" ? 1 : 2
    }

    /// Whether the line opens a `>` blockquote (issue #11).
    private static func isBlockquoteLine(_ line: String) -> Bool {
        let (indent, rest) = stripLeadingSpaces(line, maxCount: 3)
        return indent <= 3 && rest.first == ">"
    }

    /// Collect one blockquote: consecutive `>`-prefixed lines with the marker
    /// stripped. Returns the inner content for recursive parsing.
    private static func parseBlockquote(
        lines: [String],
        start: Int
    ) -> (content: String, nextIndex: Int)? {
        guard isBlockquoteLine(lines[start]) else { return nil }
        var inner: [String] = []
        var i = start
        while i < lines.count, isBlockquoteLine(lines[i]) {
            let (_, rest) = stripLeadingSpaces(lines[i], maxCount: 3)
            var content = rest.dropFirst()
            if content.first == " " || content.first == "\t" {
                content = content.dropFirst()
            }
            inner.append(String(content))
            i += 1
        }
        return (inner.joined(separator: "\n"), i)
    }

    private static func parseBulletItem(_ line: String) -> (indent: Int, item: MarkdownBulletItem)? {
        let indent = leadingIndent(line)
        let rest = line.drop(while: { $0 == " " || $0 == "\t" })
        guard let marker = rest.first, marker == "-" || marker == "*" || marker == "+" else {
            return nil
        }
        let afterMarker = rest.dropFirst()
        guard let space = afterMarker.first, space == " " || space == "\t" else {
            return nil
        }
        let content = String(afterMarker.dropFirst()).trimmingCharacters(in: .whitespaces)
        return (indent, MarkdownBulletItem(depth: 0, text: content))
    }

    private static func parseNumberedItem(_ line: String) -> (indent: Int, item: MarkdownListItem)? {
        let indent = leadingIndent(line)
        let rest = line.drop(while: { $0 == " " || $0 == "\t" })
        var idx = rest.startIndex
        while idx < rest.endIndex, rest[idx].isASCII && rest[idx].isNumber {
            idx = rest.index(after: idx)
        }
        guard idx > rest.startIndex, idx < rest.endIndex else { return nil }
        let delimiter = rest[idx]
        guard delimiter == "." || delimiter == ")" else { return nil }
        let afterDelim = rest.index(after: idx)
        guard afterDelim < rest.endIndex,
            rest[afterDelim] == " " || rest[afterDelim] == "\t"
        else { return nil }
        guard let number = Int(rest[..<idx]) else { return nil }
        let text = String(rest[rest.index(after: afterDelim)...]).trimmingCharacters(in: .whitespaces)
        return (indent, MarkdownListItem(number: number, text: text))
    }

    /// Nesting depth of a list item indented `indent` spaces inside a list
    /// whose first item sits at `baseIndent` (issue #11): one level per two
    /// spaces of extra indent (a tab counts as four), clamped at the bottom.
    private static func nestingDepth(indent: Int, baseIndent: Int) -> Int {
        max(0, (indent - baseIndent) / 2)
    }

    /// Leading indentation of a line: spaces count one, a tab four.
    private static func leadingIndent(_ line: String) -> Int {
        var count = 0
        for ch in line {
            if ch == " " { count += 1 } else if ch == "\t" { count += 4 } else { break }
        }
        return count
    }

    private static func isListContinuation(_ line: String) -> Bool {
        line.hasPrefix("  ") || line.hasPrefix("\t")
    }

    // MARK: - Tables

    private static func parseTable(
        lines: [String],
        start: Int
    ) -> (table: MarkdownTable, nextIndex: Int)? {
        guard start + 1 < lines.count else { return nil }
        let headerLine = lines[start]
        let separatorLine = lines[start + 1]
        guard headerLine.contains("|"), separatorLine.contains("|") else { return nil }

        let headers = splitTableCells(headerLine)
        guard !headers.isEmpty,
            let alignments = parseTableSeparator(separatorLine),
            alignments.count == headers.count
        else { return nil }

        var rows: [[String]] = []
        var i = start + 2
        while i < lines.count {
            let line = lines[i]
            if line.trimmingCharacters(in: .whitespaces).isEmpty {
                break
            }
            if !line.contains("|")
                || parseFenceOpen(line) != nil
                || parseHeading(line) != nil
                || parseBulletItem(line) != nil
                || parseNumberedItem(line) != nil
            {
                break
            }
            var cells = splitTableCells(line)
            if cells.count < headers.count {
                cells.append(contentsOf: repeatElement("", count: headers.count - cells.count))
            } else if cells.count > headers.count {
                cells = Array(cells.prefix(headers.count))
            }
            rows.append(cells)
            i += 1
        }
        return (MarkdownTable(headers: headers, alignments: alignments, rows: rows), i)
    }

    /// Whether the line's final `|` is a cell delimiter: it is one unless the
    /// backslashes right before it escape it (an odd count — `b\\|` keeps a
    /// literal pipe as content; an even count, like `b \\|`, escapes the
    /// backslash itself, so the pipe still delimits; issue #61).
    private static func hasTrailingCellDelimiter(_ text: String) -> Bool {
        guard text.hasSuffix("|") else { return false }
        var backslashes = 0
        var idx = text.index(before: text.endIndex)
        while idx > text.startIndex, text[text.index(before: idx)] == "\\" {
            backslashes += 1
            idx = text.index(before: idx)
        }
        return backslashes % 2 == 0
    }

    private static func splitTableCells(_ line: String) -> [String] {
        var trimmed = line.trimmingCharacters(in: .whitespaces)
        if trimmed.hasPrefix("|") {
            trimmed.removeFirst()
        }
        if hasTrailingCellDelimiter(trimmed) {
            trimmed.removeLast()
        }

        var cells: [String] = []
        var current = ""
        var escaping = false
        for ch in trimmed {
            if escaping {
                if ch == "|" {
                    current.append("|")
                } else {
                    current.append("\\")
                    current.append(ch)
                }
                escaping = false
            } else if ch == "\\" {
                escaping = true
            } else if ch == "|" {
                cells.append(current.trimmingCharacters(in: .whitespaces))
                current = ""
            } else {
                current.append(ch)
            }
        }
        if escaping {
            current.append("\\")
        }
        cells.append(current.trimmingCharacters(in: .whitespaces))
        return cells
    }

    private static func parseTableSeparator(_ line: String) -> [MarkdownTable.Alignment]? {
        let cells = splitTableCells(line)
        guard !cells.isEmpty else { return nil }
        var alignments: [MarkdownTable.Alignment] = []
        for raw in cells {
            let cell = raw.trimmingCharacters(in: .whitespaces)
            guard !cell.isEmpty else { return nil }
            let leftColon = cell.hasPrefix(":")
            let rightColon = cell.hasSuffix(":")
            var inner = Substring(cell)
            if leftColon { inner = inner.dropFirst() }
            if rightColon && !inner.isEmpty { inner = inner.dropLast() }
            guard !inner.isEmpty, inner.allSatisfy({ $0 == "-" }) else { return nil }
            switch (leftColon, rightColon) {
            case (true, true): alignments.append(.center)
            case (true, false): alignments.append(.left)
            case (false, true): alignments.append(.right)
            case (false, false): alignments.append(.none)
            }
        }
        return alignments
    }

    private static func stripLeadingSpaces(_ line: String, maxCount: Int) -> (Int, Substring) {
        var count = 0
        var idx = line.startIndex
        while idx < line.endIndex, line[idx] == " ", count < maxCount {
            count += 1
            idx = line.index(after: idx)
        }
        return (count, line[idx...])
    }
}
