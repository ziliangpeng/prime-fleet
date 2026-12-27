import Foundation
import Testing
@testable import FleetCore

@Suite struct BotLinkTests {
    private let roster = BotLinkRoster(names: ["bot-alpha", "bot-beta", "a", "a-b"])

    private func slot(_ source: String, linkable: Bool = true) -> SlotLinks {
        InlineMarkdownCache.shared.slot(source, roster: roster, linkable: linkable)
    }

    @Test func fleetNamesRequireAnEntireASCIIName() throws {
        let rejected = ["", "bot-alpha\n", "bot-alpha\r\n", "bot-alpha\u{2028}", "Bot-alpha", "bot_alpha", "bøt"]
        let input = rejected + ["bot-alpha", "bot-alpha", "a-2"]
        #expect(BotLinkRoster(names: input).names == ["a-2", "bot-alpha"])
        for name in rejected {
            #expect(!BotLinkRoster.isFleetName(name))
            let url = try #require(URLComponents(string: "primefleet-bot:")?.withPath(name).url)
            #expect(BotLinkRoute.route(url) == .discard)
        }
    }

    @Test func onlyCanonicalReservedURLsCanOpenBots() throws {
        let parsed = try #require(MarkdownParser.inlineAttributedString("[Bot](https://example.com)").runs.first?.link)
        #expect(BotLinkRoute.route(parsed) == .system)
        let options = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        let unsanitized = try AttributedString(markdown: "[Bot](primefleet-bot:bot-alpha)", options: options)
        let bridged = try #require(unsanitized.runs.first?.link)
        #expect(BotLinkRoute.route(bridged) == .openBot("bot-alpha"))
        for (raw, route): (String, BotLinkRoute) in [
            ("primefleet-bot:bot-alpha", .openBot("bot-alpha")), ("mailto:fake@example.com", .system),
            ("PRIMEFLEET-BOT:bot-alpha", .discard), ("primefleet-bot:", .discard),
            ("primefleet-bot://x", .discard), ("primefleet-bot://fake:pass@x:42/a", .discard),
            ("primefleet-bot:bot-alpha?q", .discard), ("primefleet-bot:bot-alpha#f", .discard),
            ("primefleet-bot:%62ot-alpha", .discard), ("primefleet-bot:Bot-alpha", .discard),
            ("primefleet-bot:a/b", .discard), ("primefleet-bot:bot-alpha%0A", .discard),
        ] {
            #expect(BotLinkRoute.route(try #require(URL(string: raw))) == route, "\(raw)")
        }
    }

    @Test(arguments: [
        "primefleet-bot:bot-beta", "PRIMEFLEET-BOT:bot-beta", "primefleet&#45;bot&#58;bot-beta",
        "primefleet-bot:", "primefleet-bot://x", "primefleet-bot:bot-beta?q", "primefleet-bot:bot-beta#f",
        "primefleet-bot:%62ot-beta", "primefleet-bot:Bot-beta", "primefleet-bot:a/b", "primefleet-bot:bot-beta%0A",
    ]) func authoredReservedLinksAreAlwaysStripped(_ target: String) {
        let source = "[@bot-alpha](\(target)) and @bot-beta"
        for names in [roster, BotLinkRoster()] {
            for linkable in [true, false] {
                let result = InlineMarkdownCache.shared.slot(source, roster: names, linkable: linkable)
                let expected = linkable && !names.names.isEmpty ? ["bot-beta"] : []
                #expect(result.mentions.map(\.name) == expected)
                #expect(result.value.runs.compactMap { $0.link.map(BotLinkRoute.route) } == expected.map(BotLinkRoute.openBot))
                #expect(String(result.value.characters) == "@bot-alpha and @bot-beta")
            }
        }
    }

    @Test func strippingUsesExactRangesAndPreservesOtherLinks() {
        let source = "[x](primefleet-bot:bot-beta)\u{0301} [y](https://example.com) <primefleet-bot:bot-alpha>"
        let base = MarkdownParser.inlineAttributedString(source)
        #expect(base.runs.compactMap { $0.link?.absoluteString } == ["https://example.com"])
        #expect(String(base.characters) == "x\u{0301} y primefleet-bot:bot-alpha")
    }

    @Test(arguments: [
        ("@a", ["a"]), ("@a-b", ["a-b"]), ("@a-c", []), ("@a-", []), ("@bot_alpha", []),
        ("@Bot-alpha", []), ("🙂@bot-alpha🙂", ["bot-alpha"]), ("⚙️@bot-alpha", ["bot-alpha"]),
        ("Ｑ@bot-alpha", []), ("１@bot-alpha", []), ("（@bot-alpha）", ["bot-alpha"]),
        ("看@bot-alpha的", ["bot-alpha"]), ("ひ@bot-alphaカ", ["bot-alpha"]), ("ｶ@bot-alpha한", ["bot-alpha"]),
        ("ᄀ@bot-alphaᅡ", ["bot-alpha"]), ("\u{A960}@bot-alpha\u{D7B0}", ["bot-alpha"]),
        ("user@bot-alpha", []), ("café@bot-alpha", []), ("user!@bot-alpha", []),
        (".@bot-alpha", []), ("@bot-alpha@example.com", []), ("@bot-alpha.example", []), ("@bot-alpha.4", []),
        ("@bot-alpha.", ["bot-alpha"]), ("@bot-alpha\u{212A}", []), ("@bot-alphaé", []), ("@bot-alphaｆ", []),
        ("@bot-alpha１", []), ("'@bot-alpha'", ["bot-alpha"]), ("say ‘@bot-alpha’", ["bot-alpha"]),
        ("say （’@bot-alpha’）", ["bot-alpha"]), ("看’@bot-alpha’", ["bot-alpha"]),
        ("foo'@bot-alpha", []), ("it’s’@bot-alpha", []), ("[x](https://example.com)@bot-alpha", []),
        ("[!](https://example.com) @bot-alpha", ["bot-alpha"]),
        // Adjacent-but-not-overlapping code spans and links keep the mention
        // (issue #451: only an overlap suppresses); the last two rows flip
        // from the old touch-suppression.
        ("@bot-alpha`。`", ["bot-alpha"]), ("`@bot-alpha`", []),
        ("[@bot-alpha](https://example.com)", []), ("[x ](primefleet-bot:a)@bot-alpha", ["bot-alpha"]),
    ] as [(String, [String])]) func mentionBoundaries(_ source: String, _ expected: [String]) {
        #expect(slot(source).mentions.map(\.name) == expected, "\(source)")
    }

    // Captured from the pre-link parser. Ambiguous code stays unlinked without
    // reclassifying the exact blocks that were already displayed.
    @Test(arguments: [
        ("- ```text\n  @bot-alpha\n  ```", [
            .bulletList([.init(text: "```text\n@bot-alpha")]),
            .codeBlock(language: nil, code: ""),
        ], []),
        ("1. ~~~text\n   @bot-alpha\n   ~~~", [
            .numberedList([.init(number: 1, text: "~~~text\n@bot-alpha")]),
            .codeBlock(language: nil, code: ""),
        ], []),
        ("100. ~~~text\n     @bot-alpha\n     ~~~", [
            .numberedList([.init(number: 100, text: "~~~text\n@bot-alpha\n~~~")]),
        ], []),
        ("    - @bot-alpha", [.bulletList([.init(text: "@bot-alpha")])], []),
        ("    1. @bot-alpha", [.numberedList([.init(number: 1, text: "@bot-alpha")])], []),
        ("-     @bot-alpha\n      @bot-beta", [
            .bulletList([.init(text: "@bot-alpha\n@bot-beta")]),
        ], []),
        ("- Ask @bot-beta\n  ~~~text\n  @bot-alpha\n  ~~~\n- Next @a", [
            .bulletList([.init(text: "Ask @bot-beta")]),
            .codeBlock(language: "text", code: "  @bot-alpha"),
            .bulletList([.init(text: "Next @a")]),
        ], ["bot-beta"]),
        ("- Ask @bot-beta\n\n      - @bot-alpha", [
            .bulletList([.init(text: "Ask @bot-beta")]),
            .bulletList([.init(text: "@bot-alpha")]),
        ], ["bot-beta"]),
        ("- Ask @bot-beta\n  - ```text\n    @bot-alpha\n    ```\n  - Then ask @bot-beta", [
            .bulletList([
                .init(text: "Ask @bot-beta"), .init(depth: 1, text: "```text\n@bot-alpha\n```"),
                .init(depth: 1, text: "Then ask @bot-beta"),
            ]),
        ], []),
        ("- Ask @bot-alpha\n  - Then ask @bot-beta", [
            .bulletList([.init(text: "Ask @bot-alpha"), .init(depth: 1, text: "Then ask @bot-beta")]),
        ], ["bot-alpha", "bot-beta"]),
        ("1. Ask @bot-alpha\n2. Then ask @bot-beta", [
            .numberedList([.init(number: 1, text: "Ask @bot-alpha"), .init(number: 2, text: "Then ask @bot-beta")]),
        ], ["bot-alpha", "bot-beta"]),
        ("- > Quote @bot-beta\n  > ~~~text\n  > @bot-alpha\n  > ~~~", [
            .bulletList([.init(text: "> Quote @bot-beta\n> ~~~text\n> @bot-alpha\n> ~~~")]),
        ], []),
        ("| Head |\n| --- |\n    | @bot-alpha |", [
            .table(.init(headers: ["Head"], alignments: [.none], rows: [["@bot-alpha"]])),
        ], []),
        ("| Head @a |\n| --- |\n| @bot-beta |\n    @bot-alpha", [
            .table(.init(headers: ["Head @a"], alignments: [.none], rows: [["@bot-beta"]])),
            .codeBlock(language: nil, code: "@bot-alpha"),
        ], []),
        ("> Safe @bot-beta\n>\n>     - @bot-alpha\n\nOutside @a", [
            .blockquote([.paragraph("Safe @bot-beta"), .bulletList([.init(text: "@bot-alpha")])]),
            .paragraph("Outside @a"),
        ], ["a"]),
        ("> ~~~text\n> @bot-alpha\n> ~~~\n\nOutside @a", [
            .blockquote([.codeBlock(language: "text", code: "@bot-alpha")]),
            .paragraph("Outside @a"),
        ], []),
        ("- Item @bot-beta\n  ```text\n  inside @bot-alpha\n```\nalso inside @bot-alpha\n```\nOutside @bot-beta", [
            .bulletList([.init(text: "Item @bot-beta")]),
            .codeBlock(language: "text", code: "  inside @bot-alpha"),
            .paragraph("also inside @bot-alpha"),
            .codeBlock(language: nil, code: "Outside @bot-beta"),
        ], ["bot-beta"]),
        ("- Item @bot-beta\n  ~~~text\n  inside @bot-alpha\n~~~\nalso inside @bot-alpha\n~~~\nOutside @bot-beta", [
            .bulletList([.init(text: "Item @bot-beta")]),
            .codeBlock(language: "text", code: "  inside @bot-alpha"),
            .paragraph("also inside @bot-alpha"),
            .codeBlock(language: nil, code: "Outside @bot-beta"),
        ], ["bot-beta"]),
        ("1. Item @bot-beta\n   ```text\n   inside @bot-alpha\n```\nalso inside @bot-alpha\n```\nOutside @bot-beta", [
            .numberedList([.init(number: 1, text: "Item @bot-beta")]),
            .codeBlock(language: "text", code: "   inside @bot-alpha"),
            .paragraph("also inside @bot-alpha"),
            .codeBlock(language: nil, code: "Outside @bot-beta"),
        ], ["bot-beta"]),
        ("> Quote @bot-beta\n> ~~~text\n> inside @bot-alpha\n~~~\nalso inside @bot-alpha\n~~~\nOutside @bot-beta", [
            .blockquote([.paragraph("Quote @bot-beta"), .codeBlock(language: "text", code: "inside @bot-alpha")]),
            .codeBlock(language: nil, code: "also inside @bot-alpha"),
            .paragraph("Outside @bot-beta"),
        ], []),
        ("```text\ninside @bot-alpha\n```\nOutside @bot-beta", [
            .codeBlock(language: "text", code: "inside @bot-alpha"), .paragraph("Outside @bot-beta"),
        ], ["bot-beta"]),
        ("   ```text\n   inside @bot-alpha\n   ```\nOutside @bot-beta", [
            .codeBlock(language: "text", code: "   inside @bot-alpha"), .paragraph("Outside @bot-beta"),
        ], []),
        ("``` printf @bot-alpha ``` and @bot-beta\n\nOutside @bot-beta", [
            .paragraph("``` printf @bot-alpha ``` and @bot-beta"), .paragraph("Outside @bot-beta"),
        ], ["bot-beta", "bot-beta"]),
        ("- ``` printf @bot-alpha ``` and @bot-beta\n\nOutside @bot-beta", [
            .bulletList([.init(text: "``` printf @bot-alpha ``` and @bot-beta")]), .paragraph("Outside @bot-beta"),
        ], ["bot-beta", "bot-beta"]),
        ("> ``` printf @bot-alpha ``` and @bot-beta\n\nOutside @bot-beta", [
            .blockquote([.paragraph("``` printf @bot-alpha ``` and @bot-beta")]), .paragraph("Outside @bot-beta"),
        ], ["bot-beta", "bot-beta"]),
        ("<pre><code>See @bot-alpha</code></pre> <code>See @bot-beta</code> <!-- Ask @a -->", [
            .paragraph("<pre><code>See @bot-alpha</code></pre> <code>See @bot-beta</code> <!-- Ask @a -->"),
        ], ["bot-alpha", "bot-beta", "a"]),
        ("- Parent\n\n    - @bot-beta", [
            .bulletList([.init(text: "Parent")]),
            .bulletList([.init(text: "@bot-beta")]),
        ], []),
        ("- Parent @a\n\n    - First @bot-beta\n    - Second @bot-alpha\n- Tail @a", [
            .bulletList([.init(text: "Parent @a")]),
            .bulletList([.init(text: "First @bot-beta"), .init(text: "Second @bot-alpha")]),
            .bulletList([.init(text: "Tail @a")]),
        ], ["a", "a"]),
    ] as [(String, [MarkdownBlock], [String])]) func unchangedBlockLayoutWithGuardedMentions(
        _ markdown: String, _ blocks: [MarkdownBlock], _ expected: [String]
    ) {
        let parsed = MarkdownParser.parseForBotLinks(markdown)
        #expect(MarkdownParser.parse(markdown) == blocks)
        #expect(parsed.blocks == blocks)
        let index = MarkdownMentionIndex.build(blocks: parsed.blocks, roster: roster, linkable: true,
                                               sourceGuards: parsed.botLinkGuards)
        #expect(index.mentions.map(\.name) == expected)
    }

    @Test(arguments: ["@a-\u{0301}", "@a_\u{0301}", "@a\u{0301}", "@a\u{20DD}", "@a@\u{0301}", "@\u{0301}@a"])
    func decoratedTokensDoNotLinkAnUndecoratedPrefix(_ mention: String) {
        #expect(slot(mention).mentions.isEmpty)
    }

    // MARK: - Adjacent exclusion ranges (issue #451)

    // A code span or authored link that merely touches the mention token —
    // ending exactly at its start, or starting exactly at its end — never
    // suppresses it; only a range overlapping the token does.
    @Test(arguments: [
        ("`(`@bot-alpha", ["bot-alpha"]),
        ("@bot-alpha`(`", ["bot-alpha"]),
        ("[(](https://example.com)@bot-alpha", ["bot-alpha"]),
        ("@bot-alpha[(](https://example.com)", ["bot-alpha"]),
    ] as [(String, [String])]) func mentionAdjacentToCodeOrLinkIsDetected(_ source: String, _ expected: [String]) {
        #expect(slot(source).mentions.map(\.name) == expected, "\(source)")
    }

    @Test func mentionOverlappingCodeOrLinkStaysSuppressed() {
        // Fully inside a code span, and overlapping its start or end from
        // either side: still suppressed in every direction.
        #expect(slot("`@bot-alpha`").mentions.isEmpty)
        #expect(slot("x`@a-b`").mentions.isEmpty)
        #expect(slot("@a`-b`").mentions.isEmpty)
        #expect(slot("[@bot-alpha](https://example.com)").mentions.isEmpty)
        #expect(slot("[x@bot-alpha!](https://example.com)").mentions.isEmpty)
    }

    @Test func styledMentionGetsOneDescriptorAndKeepsItsFormatting() {
        let result = slot("🙂 @**bot-alpha** and @bot-beta")
        #expect(result.mentions.map(\.name) == ["bot-alpha", "bot-beta"])
        #expect(result.mentions.map(\.scalarRange) == [2..<12, 17..<26])
        let runs = result.value.runs.filter { $0.link.map(BotLinkRoute.route) == .openBot("bot-alpha") }
        #expect(runs.count == 2)
        #expect(runs.last?.inlinePresentationIntent?.contains(.stronglyEmphasized) == true)
    }

    @Test func indexWalksSlotsInRenderOrderAndBindsLocationsPerUse() {
        let cache = InlineMarkdownCache()
        let parsed = MarkdownParser.parseForBotLinks("""
        Hello @bot-alpha.

        Hello @bot-alpha.

        # @a

        - @a-b
        - @bot-beta

        1. @a

        | @bot-alpha | @bot-beta |
        | --- | --- |
        | @a | @a-b |

        > > @bot-beta

        ```text
        @a
        ```

            @a-b
        """)
        let result = MarkdownMentionIndex.build(blocks: parsed.blocks, roster: roster, linkable: true,
                                                sourceGuards: parsed.botLinkGuards, cache: cache)
        let expected: [InlineLocation] = [
            .init([0], .text), .init([1], .text), .init([2], .heading), .init([3], .item(0)), .init([3], .item(1)),
            .init([4], .item(0)), .init([5], .header(0)), .init([5], .header(1)), .init([5], .cell(0, 0)),
            .init([5], .cell(0, 1)), .init([6, 0, 0], .text),
        ]
        #expect(result.mentions.map(\.location) == expected)
        #expect(result.mentions.map(\.name) == ["bot-alpha", "bot-alpha", "a", "a-b", "bot-beta", "a", "bot-alpha", "bot-beta", "a", "a-b", "bot-beta"])
        #expect(result.distinctNames == ["bot-alpha", "a", "a-b", "bot-beta"])
        for mention in result.mentions {
            #expect(result.inline(at: mention.location).runs.contains { $0.link.map(BotLinkRoute.route) == .openBot(mention.name) })
        }
        #if DEBUG
        #expect(cache.debugCounts == .init(baseParses: 5, linkerRuns: 5, linkedHits: 6))
        #endif
    }

    @Test func cacheUsesLiteralSourceAndFullRoster() throws {
        let pairs = [("@bot-alpha\u{212A}", "@bot-alphaK"), ("[@bot-alpha](https://example.com/a\u{037E}b)", "[@bot-alpha](https://example.com/a;b)")]
        for (a, b) in pairs {
            #expect(a == b)
            for order in [[a, b], [b, a]] {
                let cache = InlineMarkdownCache()
                for source in order {
                    let actual = cache.slot(source, roster: roster, linkable: true)
                    let options = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
                    let expected = try AttributedString(markdown: source, options: options)
                    #expect(actual.mentions.isEmpty)
                    #expect(actual.value.runs.compactMap { $0.link?.absoluteString } == expected.runs.compactMap { $0.link?.absoluteString })
                    #expect(String(actual.value.characters).utf16.elementsEqual(String(expected.characters).utf16))
                }
                #if DEBUG
                #expect(cache.debugCounts == .init(baseParses: 2, linkerRuns: 2, linkedHits: 0))
                #endif
            }
        }
        let cache = InlineMarkdownCache()
        let source = "Ping @bot-alpha or @bot-beta"
        let parsed = MarkdownParser.parseForBotLinks(source)
        let initial = MarkdownMentionIndex.build(blocks: parsed.blocks, roster: roster, linkable: true,
                                                 sourceGuards: parsed.botLinkGuards, cache: cache)
        let warm = MarkdownMentionIndex.build(blocks: parsed.blocks, roster: BotLinkRoster(names: roster.names.reversed()),
                                              linkable: true, sourceGuards: parsed.botLinkGuards, cache: cache)
        #expect(warm.mentions == initial.mentions)
        #expect(cache.slot(source, roster: .init(), linkable: true).mentions.isEmpty)
        #expect(cache.slot(source, roster: roster, linkable: false).mentions.isEmpty)
        #expect(cache.slot(source, roster: .init(names: ["bot-beta"]), linkable: true).mentions.map(\.name) == ["bot-beta"])
        #expect(cache.slot("Plain **text**", roster: roster, linkable: true).mentions.isEmpty)
        #if DEBUG
        #expect(cache.debugCounts == .init(baseParses: 2, linkerRuns: 2, linkedHits: 1))
        #endif
    }
}

private extension URLComponents {
    func withPath(_ path: String) -> Self {
        var copy = self
        copy.path = path
        return copy
    }
}
