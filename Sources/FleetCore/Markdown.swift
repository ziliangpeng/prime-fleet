/// Block-level Markdown parser and inline AttributedString rendering (requirements/product.md P5).
import Foundation

/// One item in a numbered Markdown list, preserving its source number.
public struct MarkdownListItem: Equatable, Sendable {
    public let number: Int
    public let text: String

    public init(number: Int, text: String) {
        self.number = number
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

/// Block-level Markdown elements rendered in assistant messages (product.md P5).
public enum MarkdownBlock: Equatable, Sendable {
    case paragraph(String)
    case bulletList([String])
    case numberedList([MarkdownListItem])
    case heading(level: Int, text: String)
    case codeBlock(language: String?, code: String)
    case table(MarkdownTable)
}

/// Lightweight block-level Markdown parser with Foundation inline rendering.
public enum MarkdownParser {
    /// Parse Markdown text into ordered blocks: headings, paragraphs, bullet lists,
    /// numbered lists, fenced code blocks, and pipe tables.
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

            if let table = parseTable(lines: lines, start: i) {
                blocks.append(.table(table.table))
                i = table.nextIndex
                continue
            }

            if let firstBullet = parseBulletItem(line) {
                var items = [firstBullet]
                i += 1
                while i < lines.count {
                    let next = lines[i]
                    if next.trimmingCharacters(in: .whitespaces).isEmpty {
                        break
                    }
                    if let item = parseBulletItem(next) {
                        items.append(item)
                        i += 1
                    } else if isListContinuation(next),
                        parseFenceOpen(next) == nil,
                        parseHeading(next) == nil,
                        parseNumberedItem(next) == nil
                    {
                        items[items.count - 1] += "\n" + next.trimmingCharacters(in: .whitespaces)
                        i += 1
                    } else {
                        break
                    }
                }
                blocks.append(.bulletList(items))
                continue
            }

            if let firstNumbered = parseNumberedItem(line) {
                var items = [firstNumbered]
                i += 1
                while i < lines.count {
                    let next = lines[i]
                    if next.trimmingCharacters(in: .whitespaces).isEmpty {
                        break
                    }
                    if let item = parseNumberedItem(next) {
                        items.append(item)
                        i += 1
                    } else if isListContinuation(next),
                        parseFenceOpen(next) == nil,
                        parseHeading(next) == nil,
                        parseBulletItem(next) == nil
                    {
                        let last = items[items.count - 1]
                        items[items.count - 1] = MarkdownListItem(
                            number: last.number,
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
            blocks.append(.paragraph(text))
        }

        return blocks
    }

    /// Render inline Markdown (bold, italic, inline code, links) via Foundation's
    /// `AttributedString`, falling back to plain text on malformed input.
    public static func inlineAttributedString(_ text: String) -> AttributedString {
        let options = AttributedString.MarkdownParsingOptions(
            interpretedSyntax: .inlineOnlyPreservingWhitespace
        )
        return (try? AttributedString(markdown: text, options: options)) ?? AttributedString(text)
    }

    // MARK: - Line classifiers

    private static func startsNonParagraphBlock(lines: [String], at index: Int) -> Bool {
        let line = lines[index]
        if parseFenceOpen(line) != nil { return true }
        if parseHeading(line) != nil { return true }
        if parseBulletItem(line) != nil { return true }
        if parseNumberedItem(line) != nil { return true }
        if parseTable(lines: lines, start: index) != nil { return true }
        return false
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

    private static func parseBulletItem(_ line: String) -> String? {
        let rest = line.drop(while: { $0 == " " || $0 == "\t" })
        guard let marker = rest.first, marker == "-" || marker == "*" || marker == "+" else {
            return nil
        }
        let afterMarker = rest.dropFirst()
        guard let space = afterMarker.first, space == " " || space == "\t" else {
            return nil
        }
        let content = String(afterMarker.dropFirst()).trimmingCharacters(in: .whitespaces)
        return content
    }

    private static func parseNumberedItem(_ line: String) -> MarkdownListItem? {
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
        return MarkdownListItem(number: number, text: text)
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
