/// Block-level Markdown parser and inline AttributedString rendering (requirements/ui/conversation/markdown-and-media.md).
import Foundation

public struct MarkdownListCode: Equatable, Sendable {
    public let language: String?
    public let code: String
}

/// One item in a bullet Markdown list, with its nesting depth (issue #11:
/// 0 for top-level items, 1+ for indented sub-items).
public struct MarkdownBulletItem: Equatable, Sendable {
    public let depth: Int
    public let text: String
    public let codeBlock: MarkdownListCode?

    public init(depth: Int = 0, text: String, codeBlock: MarkdownListCode? = nil) {
        self.depth = depth
        self.text = text
        self.codeBlock = codeBlock
    }
}

/// One item in a numbered Markdown list, preserving its source number and
/// nesting depth (issue #11).
public struct MarkdownListItem: Equatable, Sendable {
    public let number: Int
    public let depth: Int
    public let text: String
    public let codeBlock: MarkdownListCode?

    public init(number: Int, depth: Int = 0, text: String, codeBlock: MarkdownListCode? = nil) {
        self.number = number
        self.depth = depth
        self.text = text
        self.codeBlock = codeBlock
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

/// Lightweight block-level Markdown parser with Foundation inline rendering.
public enum MarkdownParser {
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

            // At a block boundary, indentation wins over list-looking code.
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
                    codeLines.append(dropIndent(next, columns: 4))
                    j += 1
                }
                if !codeLines.isEmpty {
                    blocks.append(.codeBlock(language: nil, code: codeLines.joined(separator: "\n")))
                    i = j
                    continue
                }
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
                let baseIndent = firstBullet.indent
                var items: [MarkdownBulletItem] = []
                while i < lines.count, let marker = parseBulletItem(lines[i]), marker.indent >= baseIndent {
                    i += 1
                    let content = parseListContent(marker, lines: lines, next: &i)
                    items.append(MarkdownBulletItem(
                        depth: nestingDepth(indent: marker.indent, baseIndent: baseIndent),
                        text: content.text, codeBlock: content.codeBlock
                    ))
                }
                blocks.append(.bulletList(items))
                continue
            }

            if let firstNumbered = parseNumberedItem(line) {
                let baseIndent = firstNumbered.indent
                var items: [MarkdownListItem] = []
                while i < lines.count, let marker = parseNumberedItem(lines[i]), marker.indent >= baseIndent {
                    i += 1
                    let content = parseListContent(marker, lines: lines, next: &i)
                    items.append(MarkdownListItem(
                        number: marker.number, depth: nestingDepth(indent: marker.indent, baseIndent: baseIndent),
                        text: content.text, codeBlock: content.codeBlock
                    ))
                }
                blocks.append(.numberedList(items))
                continue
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

    /// Render inline Markdown without app-generated bot links.
    public static func inlineAttributedString(_ text: String) -> AttributedString {
        InlineMarkdownCache.shared.base(for: text).value
    }

    // MARK: - Line classifiers

    private static func startsNonParagraphBlock(lines: [String], at index: Int) -> Bool {
        let line = lines[index]
        if parseFenceOpen(line) != nil { return true }
        if parseHeading(line) != nil { return true }
        if leadingIndent(line) < 4, parseBulletItem(line) != nil || parseNumberedItem(line) != nil { return true }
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

    private struct ListMarker {
        let indent: Int
        let number: Int
        let contentIndent: Int
        let rawContent: Substring
    }

    private static func parseBulletItem(_ line: String) -> ListMarker? {
        let indent = leadingIndent(line)
        let rest = line.drop(while: { $0 == " " || $0 == "\t" })
        guard let marker = rest.first, marker == "-" || marker == "*" || marker == "+" else {
            return nil
        }
        let afterMarker = rest.dropFirst()
        guard let space = afterMarker.first, space == " " || space == "\t" else {
            return nil
        }
        return ListMarker(indent: indent, number: 0, contentIndent: indent + 2, rawContent: afterMarker.dropFirst())
    }

    private static func parseNumberedItem(_ line: String) -> ListMarker? {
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
        let markerWidth = rest.distance(from: rest.startIndex, to: afterDelim)
        return ListMarker(indent: indent, number: number, contentIndent: indent + markerWidth + 1,
                          rawContent: rest[rest.index(after: afterDelim)...])
    }

    private static func parseListContent(_ marker: ListMarker, lines: [String], next i: inout Int)
        -> (text: String, codeBlock: MarkdownListCode?)
    {
        func readFence(_ fence: FenceOpen) -> MarkdownListCode {
            var code: [String] = []
            while i < lines.count {
                let line = lines[i]
                let blank = line.trimmingCharacters(in: .whitespaces).isEmpty
                guard blank || leadingIndent(line) >= marker.contentIndent else { break }
                let body = dropIndent(line, columns: marker.contentIndent)
                i += 1
                if isFenceClose(body, char: fence.char, minLength: fence.length) { break }
                code.append(body)
            }
            return MarkdownListCode(language: fence.language, code: code.joined(separator: "\n"))
        }

        let raw = String(marker.rawContent)
        if leadingIndent(raw) >= 4, !raw.trimmingCharacters(in: .whitespaces).isEmpty {
            var code = [dropIndent(raw, columns: 4)]
            let codeIndent = marker.contentIndent + 4
            while i < lines.count, leadingIndent(lines[i]) >= codeIndent {
                code.append(dropIndent(lines[i], columns: codeIndent))
                i += 1
            }
            return ("", MarkdownListCode(language: nil, code: code.joined(separator: "\n")))
        }
        if let fence = parseFenceOpen(raw) { return ("", readFence(fence)) }

        var text = [raw.trimmingCharacters(in: .whitespaces)]
        while i < lines.count {
            let line = lines[i]
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty, parseBulletItem(line) == nil, parseNumberedItem(line) == nil,
                  parseHeading(line) == nil, isListContinuation(line) else { break }
            if leadingIndent(line) >= marker.contentIndent,
               let fence = parseFenceOpen(dropIndent(line, columns: marker.contentIndent)) {
                i += 1
                return (text.joined(separator: "\n"), readFence(fence))
            }
            guard parseFenceOpen(line) == nil else { break }
            text.append(trimmed)
            i += 1
        }
        return (text.joined(separator: "\n"), nil)
    }

    private static func dropIndent(_ line: String, columns: Int) -> String {
        var remaining = columns
        let body = line.drop(while: { char in
            guard remaining > 0, char == " " || char == "\t" else { return false }
            remaining -= char == " " ? 1 : 4
            return true
        })
        return String(repeating: " ", count: max(0, -remaining)) + body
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
