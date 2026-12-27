import Foundation

public enum BotLinkRoute: Equatable, Sendable {
    case openBot(String)
    case discard
    case system

    static let scheme = "primefleet-bot"

    public static func route(_ url: URL) -> Self {
        guard url.scheme?.lowercased() == scheme else { return .system }
        guard let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              parts.scheme == scheme, parts.host == nil, parts.user == nil,
              parts.password == nil, parts.port == nil, parts.query == nil, parts.fragment == nil,
              parts.percentEncodedPath == parts.path, BotLinkRoster.isFleetName(parts.path),
              url.absoluteString == "\(scheme):\(parts.path)"
        else { return .discard }
        return .openBot(parts.path)
    }
}

public struct BotLinkRoster: Hashable, Sendable {
    public let names: [String]
    fileprivate let lookup: Set<String>
    fileprivate let namesHash: Int

    public init(names: [String] = []) {
        lookup = Set(names.filter(Self.isFleetName))
        self.names = lookup.sorted()
        namesHash = self.names.hashValue
    }

    public static func isFleetName(_ name: String) -> Bool {
        !name.isEmpty && name.utf8.allSatisfy { (0x61...0x7A).contains($0) || (0x30...0x39).contains($0) || $0 == 0x2D }
    }

    public static func == (lhs: Self, rhs: Self) -> Bool { lhs.names == rhs.names }
    public func hash(into hasher: inout Hasher) { hasher.combine(namesHash) }
}

struct InlineBase {
    let value: AttributedString
    let excluded: [Range<Int>]
    let hasAt: Bool
}

struct SlotLinks {
    let value: AttributedString
    let mentions: [(scalarRange: Range<Int>, name: String)]
}

private final class CacheBox<Value>: NSObject {
    let value: Value
    init(_ value: Value) { self.value = value }
}

private final class SlotLinkKey: NSObject {
    let source: NSString
    let roster: BotLinkRoster

    init(_ source: String, _ roster: BotLinkRoster) {
        self.source = source as NSString
        self.roster = roster
    }

    override var hash: Int {
        var hasher = Hasher()
        hasher.combine(source.hash)
        hasher.combine(roster.namesHash)
        return hasher.finalize()
    }

    override func isEqual(_ object: Any?) -> Bool {
        guard let other = object as? SlotLinkKey else { return false }
        return source.isEqual(to: other.source as String) && roster == other.roster
    }
}

// NSCache is thread-safe; debug counters are protected by their own lock.
final class InlineMarkdownCache: @unchecked Sendable {
    static let shared = InlineMarkdownCache()
    private let bases = NSCache<NSString, CacheBox<InlineBase>>()
    private let linked = NSCache<SlotLinkKey, CacheBox<SlotLinks>>()

    #if DEBUG
    struct Counts: Equatable {
        var baseParses = 0
        var linkerRuns = 0
        var linkedHits = 0
    }
    private let lock = NSLock()
    private var counts = Counts()
    var debugCounts: Counts { lock.withLock { counts } }
    #endif

    func base(for source: String) -> InlineBase {
        let key = source as NSString
        if let hit = bases.object(forKey: key) { return hit.value }
        #if DEBUG
        lock.withLock { counts.baseParses += 1 }
        #endif
        let options = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        var value = (try? AttributedString(markdown: source, options: options)) ?? AttributedString(source)
        var strip: [Range<AttributedString.Index>] = []
        var excluded: [Range<Int>] = []
        var offset = 0
        for run in value.runs {
            let end = offset + value.unicodeScalars[run.range].count
            if run.link?.scheme?.lowercased() == BotLinkRoute.scheme { strip.append(run.range) }
            if run.link != nil || run.inlinePresentationIntent?.contains(.code) == true {
                excluded.append(offset..<end)
            }
            offset = end
        }
        // Run boundaries can split a grapheme. Character-offset ranges would miss some links.
        for range in strip { value[range].link = nil }
        let base = InlineBase(value: value, excluded: excluded, hasAt: value.characters.contains("@"))
        bases.setObject(CacheBox(base), forKey: key)
        return base
    }

    func slot(_ source: String, roster: BotLinkRoster, linkable: Bool) -> SlotLinks {
        let base = base(for: source)
        guard linkable, !roster.names.isEmpty, base.hasAt else {
            return SlotLinks(value: base.value, mentions: [])
        }
        let key = SlotLinkKey(source, roster)
        if let hit = linked.object(forKey: key) {
            #if DEBUG
            lock.withLock { counts.linkedHits += 1 }
            #endif
            return hit.value
        }
        #if DEBUG
        lock.withLock { counts.linkerRuns += 1 }
        #endif
        let slot = BotMentionScanner.link(base, roster: roster)
        linked.setObject(CacheBox(slot), forKey: key)
        return slot
    }
}

private enum BotMentionScanner {
    private static let blocked: Set<Character> = Set("!#$%&*+-/=?^_`{|}~.@")
    private static let apostrophes: Set<Character> = ["'", "‘", "’"]

    private static func isCJKLetter(_ char: Character) -> Bool {
        guard let scalar = char.unicodeScalars.first else { return false }
        if scalar.properties.isIdeographic { return true }
        switch scalar.value {
        case 0x3040...0x309F, 0x30A0...0x30FF, 0x31F0...0x31FF, 0xFF66...0xFF9D,
             0x1100...0x11FF, 0x3130...0x318F, 0xA960...0xA97F, 0xAC00...0xD7A3,
             0xD7B0...0xD7FF, 0xFFA0...0xFFDC:
            return true
        default: return false
        }
    }

    private static func asciiAlphanumeric(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x30...0x39, 0x41...0x5A, 0x61...0x7A: return true
        default: return false
        }
    }

    private static func isMark(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.properties.generalCategory {
        case .nonspacingMark, .spacingMark, .enclosingMark: return true
        default: return false
        }
    }

    private static func allowsMention(after previous: Character?, precededBy earlier: Character?) -> Bool {
        guard let previous else { return true }
        if apostrophes.contains(previous) {
            guard let earlier else { return true }
            return earlier.isWhitespace || isCJKLetter(earlier) || "<\"“".contains(earlier)
                || earlier.unicodeScalars.first?.properties.generalCategory == .openPunctuation
        }
        return isCJKLetter(previous)
            || (!blocked.contains(previous) && !previous.unicodeScalars.contains("@")
                && !previous.isLetter && !previous.isNumber)
    }

    private static func allowsSuffix(in chars: AttributedString.CharacterView, at end: AttributedString.Index) -> Bool {
        guard end != chars.endIndex else { return true }
        let next = chars[end]
        if next.unicodeScalars.contains("@") || next.unicodeScalars.first.map(isMark) == true
            || (!isCJKLetter(next) && (next.isLetter || next.isNumber)) { return false }
        if next == "." {
            let afterDot = chars.index(after: end)
            if afterDot != chars.endIndex, let first = chars[afterDot].unicodeScalars.first, asciiAlphanumeric(first) {
                return false
            }
        }
        return true
    }

    static func link(_ base: InlineBase, roster: BotLinkRoster) -> SlotLinks {
        var value = base.value
        let chars = base.value.characters
        var index = chars.startIndex
        var scalarOffset = 0
        var previous: Character?
        var earlier: Character?
        var excludedIndex = 0
        var mentions: [(Range<Int>, String)] = []

        while index != chars.endIndex {
            let char = chars[index]
            let start = index
            let lo = scalarOffset
            let candidate = char == "@" && allowsMention(after: previous, precededBy: earlier)
            earlier = previous
            previous = char
            scalarOffset += char.unicodeScalars.count
            chars.formIndex(after: &index)
            guard candidate else { continue }

            let tokenStart = index
            var decorated = false
            while index != chars.endIndex {
                let next = chars[index]
                let scalars = next.unicodeScalars
                // Inspect the leading scalar so a mark joined to "-" or "_"
                // cannot end the token early and expose a roster-name prefix.
                guard let first = scalars.first,
                      asciiAlphanumeric(first) || first == "_" || first == "-" else { break }
                let count = scalars.count
                decorated = decorated || count > 1
                earlier = previous
                previous = next
                scalarOffset += count
                chars.formIndex(after: &index)
            }
            guard !decorated, allowsSuffix(in: chars, at: index) else { continue }
            let name = String(chars[tokenStart..<index])
            guard roster.lookup.contains(name) else { continue }
            // Half-open comparisons (issue #451): ranges ending at the token's
            // start are skipped, and a remaining range suppresses only when it
            // overlaps the half-open token range [lo, scalarOffset) — a range
            // that merely touches the token's start or end never suppresses
            // the neighbouring mention.
            while excludedIndex < base.excluded.count, base.excluded[excludedIndex].upperBound <= lo {
                excludedIndex += 1
            }
            if excludedIndex < base.excluded.count, base.excluded[excludedIndex].lowerBound < scalarOffset { continue }
            mentions.append((lo..<scalarOffset, name))
            value[start..<index].link = URL(string: "\(BotLinkRoute.scheme):\(name)")
        }
        return SlotLinks(value: value, mentions: mentions)
    }
}

public struct InlineLocation: Hashable, Sendable {
    public enum Slot: Hashable, Sendable {
        case text, heading, item(Int), header(Int), cell(Int, Int)
    }

    public let path: [Int]
    public let slot: Slot

    public init(_ path: [Int], _ slot: Slot) {
        self.path = path
        self.slot = slot
    }
}

/// Link eligibility for the original source ranges, without changing displayed blocks.
public struct MarkdownLinkGuards: Equatable, Sendable {
    fileprivate let blocked: Set<Int>

    init() { blocked = [] }

    init(blocks: [MarkdownBlock], lines: [String], ranges: [Range<Int>]) {
        var blocked: Set<Int> = []
        var uncertainFence = false
        for (i, range) in ranges.enumerated() {
            if uncertainFence {
                blocked.insert(i)
                continue
            }
            if case .codeBlock = blocks[i] {
                // The renderer can consume an indented fence as root code even
                // when it belongs to a list. Only trust a proven root fence.
                if let start = range.first, Self.classify(lines[start]) == .fence,
                   !Self.isClosedRootFence(lines[range]) {
                    uncertainFence = true
                }
                continue
            }

            var codeLike = false
            var hasFence = false
            for line in lines[range] {
                switch Self.classify(line) {
                case .clean: break
                case .indent: codeLike = true
                case .fence: codeLike = true; hasFence = true
                }
            }
            if case .table = blocks[i], range.upperBound < lines.count,
               Self.classify(lines[range.upperBound]) == .indent {
                codeLike = true
            }
            if codeLike { blocked.insert(i) }
            // Outside a recognized top-level code block we do not infer the
            // end of a possible fence. Suppress links in the rest of the reply.
            if hasFence { uncertainFence = true }
        }
        self.blocked = blocked
    }

    private static func isClosedRootFence(_ lines: ArraySlice<String>) -> Bool {
        guard lines.count > 1,
              let first = lines.first, first.first == "`" || first.first == "~",
              let opener = MarkdownParser.parseFenceOpen(first), let last = lines.last else { return false }
        return MarkdownParser.isFenceClose(last, char: opener.char, minLength: opener.length)
    }

    private enum LineKind { case clean, indent, fence }

    private static func classify(_ line: String) -> LineKind {
        // Strip possible list and quote prefixes without classifying them as
        // rendered blocks. Not every stripped prefix must be valid Markdown.
        var rest = line[...]
        var indented = false
        while !rest.isEmpty {
            let first = rest.drop(while: { $0 == " " || $0 == "\t" })
            let whitespace = rest[..<first.startIndex]
            if whitespace.count >= 4 || whitespace.contains("\t") { indented = true }
            if (first.hasPrefix("```") || first.hasPrefix("~~~")),
               MarkdownParser.parseFenceOpen(String(first)) != nil { return .fence }
            guard let marker = first.first else { break }
            if marker == ">" {
                rest = first.dropFirst()
                if rest.first == " " { rest = rest.dropFirst() }
                continue
            }
            let markerEnd: Substring
            if "-*+".contains(marker) {
                markerEnd = first.dropFirst()
            } else {
                let delimiter = first.drop(while: { $0.isASCII && $0.isNumber })
                guard delimiter.startIndex != first.startIndex,
                      delimiter.first == "." || delimiter.first == ")" else { break }
                markerEnd = delimiter.dropFirst()
            }
            guard markerEnd.first == " " || markerEnd.first == "\t" else { break }
            if markerEnd.first == "\t" { indented = true }
            rest = markerEnd.dropFirst()
        }
        return indented ? .indent : .clean
    }
}

public struct MarkdownMentionIndex: Sendable {
    public struct Mention: Equatable, Sendable {
        public let location: InlineLocation
        public let scalarRange: Range<Int>
        public let name: String
    }

    private var inline: [InlineLocation: AttributedString] = [:]
    public private(set) var mentions: [Mention] = []
    public private(set) var distinctNames: [String] = []

    public func inline(at location: InlineLocation) -> AttributedString { inline[location, default: AttributedString()] }

    public static func build(blocks: [MarkdownBlock], roster: BotLinkRoster, linkable: Bool, sourceGuards: MarkdownLinkGuards?) -> Self {
        build(blocks: blocks, roster: roster, linkable: linkable, sourceGuards: sourceGuards, cache: .shared)
    }

    static func build(blocks: [MarkdownBlock], roster: BotLinkRoster, linkable: Bool,
                      sourceGuards: MarkdownLinkGuards?, cache: InlineMarkdownCache) -> Self {
        var index = Self()
        var seen: Set<String> = []
        func add(_ text: String, _ location: InlineLocation) {
            let blocked = location.path.first.flatMap { sourceGuards?.blocked.contains($0) } ?? true
            let slot = cache.slot(text, roster: roster, linkable: linkable && !blocked)
            index.inline[location] = slot.value
            for mention in slot.mentions {
                index.mentions.append(Mention(location: location, scalarRange: mention.scalarRange, name: mention.name))
                if seen.insert(mention.name).inserted { index.distinctNames.append(mention.name) }
            }
        }
        func walk(_ blocks: [MarkdownBlock], under prefix: [Int]) {
            for (i, block) in blocks.enumerated() {
                let path = prefix + [i]
                switch block {
                case let .paragraph(text): add(text, InlineLocation(path, .text))
                case let .heading(_, text): add(text, InlineLocation(path, .heading))
                case let .bulletList(items):
                    for (i, item) in items.enumerated() { add(item.text, InlineLocation(path, .item(i))) }
                case let .numberedList(items):
                    for (i, item) in items.enumerated() { add(item.text, InlineLocation(path, .item(i))) }
                case let .table(table):
                    for (c, text) in table.headers.enumerated() { add(text, InlineLocation(path, .header(c))) }
                    for (r, row) in table.rows.enumerated() {
                        for (c, text) in row.enumerated() { add(text, InlineLocation(path, .cell(r, c))) }
                    }
                case let .blockquote(children): walk(children, under: path)
                case .codeBlock, .image, .thematicBreak: break
                }
            }
        }
        walk(blocks, under: [])
        return index
    }
}
