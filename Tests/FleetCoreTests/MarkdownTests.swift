import Foundation
import Testing
@testable import FleetCore

@Test func parsesStandaloneMarkdownImages() {
    let markdown = """
    Before
      ![Diagram](chart.png)
    ![](plain.jpg)
    ![With spaces](</art/path with spaces/chart.png>)
    ![With title](chart.png "caption")
    ![Both](<path with spaces/chart.png> 'caption')
    After
    """
    #expect(MarkdownParser.parse(markdown) == [
        .paragraph("Before"),
        .image(alt: "Diagram", source: "chart.png"),
        .image(alt: "", source: "plain.jpg"),
        .image(alt: "With spaces", source: "/art/path with spaces/chart.png"),
        .image(alt: "With title", source: "chart.png"),
        .image(alt: "Both", source: "path with spaces/chart.png"),
        .paragraph("After"),
    ])
}

@Test func preservesInlineImageProseAndParsesQuotedImages() {
    let markdown = "See ![diagram](chart.png).\n![diagram](chart.png) is ready.\n> ![](quoted.svg)"
    #expect(MarkdownParser.parse(markdown) == [
        .paragraph("See ![diagram](chart.png).\n![diagram](chart.png) is ready."),
        .blockquote([.image(alt: "", source: "quoted.svg")]),
    ])
}

// Block-level Markdown parsing and inline AttributedString rendering (requirements/ui/conversation/markdown-and-media.md).

@Test func emptyAndWhitespaceInputProducesNoBlocks() {
    #expect(MarkdownParser.parse("").isEmpty)
    #expect(MarkdownParser.parse("   \n\t\n  ").isEmpty)
}

@Test func parsesParagraphsAndNormalizesLineEndings() {
    let md = "First line\r\nsecond line\r\n\r\nSecond paragraph."
    let blocks = MarkdownParser.parse(md)
    #expect(
        blocks == [
            .paragraph("First line\nsecond line"),
            .paragraph("Second paragraph."),
        ]
    )
}

@Test func parsesHeadingsLevelsOneThroughSixAndIgnoresHashtags() {
    let md = """
    # Heading 1
    ## Heading 2 ##
    ### Heading 3
    #### Heading 4
    ##### Heading 5
    ###### Heading 6
    ####### Too many hashes
    #not-a-heading
    """
    let blocks = MarkdownParser.parse(md)
    #expect(
        blocks == [
            .heading(level: 1, text: "Heading 1"),
            .heading(level: 2, text: "Heading 2"),
            .heading(level: 3, text: "Heading 3"),
            .heading(level: 4, text: "Heading 4"),
            .heading(level: 5, text: "Heading 5"),
            .heading(level: 6, text: "Heading 6"),
            .paragraph("####### Too many hashes\n#not-a-heading"),
        ]
    )
}

@Test func parsesBulletListsWithMarkersAndContinuations() {
    let md = """
    - first item
      continued line
    * second item
    + third item
    """
    let blocks = MarkdownParser.parse(md)
    #expect(
        blocks == [
            .bulletList([
                MarkdownBulletItem(text: "first item\ncontinued line"),
                MarkdownBulletItem(text: "second item"),
                MarkdownBulletItem(text: "third item"),
            ])
        ]
    )
}

@Test func parsesNumberedListsPreservingNumbers() {
    let md = """
    3. third step
       extra detail
    4) fourth step
    """
    let blocks = MarkdownParser.parse(md)
    #expect(
        blocks == [
            .numberedList([
                MarkdownListItem(number: 3, text: "third step\nextra detail"),
                MarkdownListItem(number: 4, text: "fourth step"),
            ])
        ]
    )
}

@Test func parsesFencedCodeBlocksWithBackticksAndTildes() {
    let md = """
    ```swift
    let x = 1

    // # not a heading
    print(x)
    ```

    ~~~
    plain block
    ~~~
    """
    let blocks = MarkdownParser.parse(md)
    #expect(
        blocks == [
            .codeBlock(language: "swift", code: "let x = 1\n\n// # not a heading\nprint(x)"),
            .codeBlock(language: nil, code: "plain block"),
        ]
    )
}

@Test func handlesUnclosedFenceAndInlineTripleBackticks() {
    let inline = "```inline``` stays a paragraph."
    #expect(MarkdownParser.parse(inline) == [.paragraph("```inline``` stays a paragraph.")])

    let unclosed = """
    ```python
    print("hello")
    """
    #expect(MarkdownParser.parse(unclosed) == [.codeBlock(language: "python", code: "print(\"hello\")")])
}

@Test func parsesTablesWithAlignmentsEscapedPipesAndColumnNormalization() {
    let md = """
    | Name | Score | Status | Notes |
    | :--- | :---: | ---: | --- |
    | bot-alpha | 10 | ok | a \\| b |
    | bot-beta | 20 |
    | bot-gamma | 30 | ok | extra | ignored |
    """
    let blocks = MarkdownParser.parse(md)
    #expect(
        blocks == [
            .table(
                MarkdownTable(
                    headers: ["Name", "Score", "Status", "Notes"],
                    alignments: [.left, .center, .right, .none],
                    rows: [
                        ["bot-alpha", "10", "ok", "a | b"],
                        ["bot-beta", "20", "", ""],
                        ["bot-gamma", "30", "ok", "extra"],
                    ]
                )
            )
        ]
    )
}

@Test func parsesOuterPipelessTableDirectlyAfterParagraph() {
    let md = """
    Summary below:
    Key | Value
    --- | ---
    mode | followUp
    """
    let blocks = MarkdownParser.parse(md)
    #expect(
        blocks == [
            .paragraph("Summary below:"),
            .table(
                MarkdownTable(
                    headers: ["Key", "Value"],
                    alignments: [.none, .none],
                    rows: [["mode", "followUp"]]
                )
            ),
        ]
    )
}

@Test func parsesMixedDocumentContainingEveryBlockKind() {
    let md = """
    # Report

    Intro paragraph with **bold** and `code`.

    - alpha
    - beta

    1. step one
    2. step two

    ```bash
    echo ok
    ```

    | Col | Val |
    | --- | --- |
    | a | 1 |
    """
    let blocks = MarkdownParser.parse(md)
    #expect(blocks.count == 6)
    #expect(blocks[0] == .heading(level: 1, text: "Report"))
    #expect(blocks[1] == .paragraph("Intro paragraph with **bold** and `code`."))
    #expect(blocks[2] == .bulletList([MarkdownBulletItem(text: "alpha"), MarkdownBulletItem(text: "beta")]))
    #expect(blocks[3] == .numberedList([
        MarkdownListItem(number: 1, text: "step one"),
        MarkdownListItem(number: 2, text: "step two"),
    ]))
    #expect(blocks[4] == .codeBlock(language: "bash", code: "echo ok"))
    #expect(blocks[5] == .table(MarkdownTable(headers: ["Col", "Val"], alignments: [.none, .none], rows: [["a", "1"]])))
}

@Test func parsesNestedBulletAndNumberedListsByIndent() {
    let md = """
    - top item
      - nested item
        - deeper item
      - second nested
    - back to top
      continued line
    """
    let blocks = MarkdownParser.parse(md)
    #expect(
        blocks == [
            .bulletList([
                MarkdownBulletItem(depth: 0, text: "top item"),
                MarkdownBulletItem(depth: 1, text: "nested item"),
                MarkdownBulletItem(depth: 2, text: "deeper item"),
                MarkdownBulletItem(depth: 1, text: "second nested"),
                MarkdownBulletItem(depth: 0, text: "back to top\ncontinued line"),
            ])
        ]
    )

    let numbered = """
    1. first
       1. nested first
    2. second
    """
    #expect(
        MarkdownParser.parse(numbered) == [
            .numberedList([
                MarkdownListItem(number: 1, text: "first"),
                MarkdownListItem(number: 1, depth: 1, text: "nested first"),
                MarkdownListItem(number: 2, text: "second"),
            ])
        ]
    )
}

@Test func parsesBlockquotesRecursively() {
    let md = """
    > A quoted paragraph with **bold**.
    >
    > - quoted item one
    > - quoted item two

    Plain paragraph after.
    """
    let blocks = MarkdownParser.parse(md)
    #expect(
        blocks == [
            .blockquote([
                .paragraph("A quoted paragraph with **bold**."),
                .bulletList([
                    MarkdownBulletItem(text: "quoted item one"),
                    MarkdownBulletItem(text: "quoted item two"),
                ]),
            ]),
            .paragraph("Plain paragraph after."),
        ]
    )
}

@Test func parsesSetextHeadings() {
    let md = """
    Title one
    =========

    Title two
    ---------

    - list item
    ---
    """
    let blocks = MarkdownParser.parse(md)
    #expect(blocks[0] == .heading(level: 1, text: "Title one"))
    #expect(blocks[1] == .heading(level: 2, text: "Title two"))
    // A dash line with no preceding paragraph is not a setext underline:
    // standalone it is a thematic break (issue #73).
    #expect(blocks[2] == .bulletList([MarkdownBulletItem(text: "list item")]))
    #expect(blocks[3] == .thematicBreak)
}

@Test func parsesStandaloneThematicBreaks() {
    // Issue #73: `---` alone used to render as a paragraph.
    #expect(MarkdownParser.parse("---") == [.thematicBreak])
    #expect(MarkdownParser.parse("***") == [.thematicBreak])
    #expect(MarkdownParser.parse("___") == [.thematicBreak])
    // Three or more markers, optional spaces, up to three leading spaces.
    #expect(MarkdownParser.parse("  - - -") == [.thematicBreak])
    #expect(MarkdownParser.parse("* * * * *") == [.thematicBreak])

    // Fewer than three markers, other characters, or deeper indentation are
    // not breaks.
    #expect(MarkdownParser.parse("--") == [.paragraph("--")])
    #expect(MarkdownParser.parse("- x") == [.bulletList([MarkdownBulletItem(text: "x")])])
    #expect(MarkdownParser.parse("    ---") == [.codeBlock(language: nil, code: "---")])

    // Between paragraphs it separates them; directly under text it stays a
    // setext underline (level 2), and `***` under text stays paragraph text.
    // (In CommonMark a thematic break can interrupt a paragraph; our parser
    // simplifies and keeps `***` on a text line as plain paragraph text.)
    #expect(
        MarkdownParser.parse("Above\n\n---\n\nBelow") == [
            .paragraph("Above"), .thematicBreak, .paragraph("Below"),
        ]
    )
    #expect(MarkdownParser.parse("Title\n---") == [.heading(level: 2, text: "Title")])
    #expect(MarkdownParser.parse("Text ***") == [.paragraph("Text ***")])
}

@Test func dedentedBulletStartsANewListInsteadOfJoiningAtDepthZero() {
    // Issue #73: a bullet dedented below the list's base indent used to join
    // the list at depth 0.
    let md = """
      - nested list first
      - second item
    - back at the left margin
    """
    #expect(
        MarkdownParser.parse(md) == [
            .bulletList([
                MarkdownBulletItem(depth: 0, text: "nested list first"),
                MarkdownBulletItem(depth: 0, text: "second item"),
            ]),
            .bulletList([MarkdownBulletItem(depth: 0, text: "back at the left margin")]),
        ]
    )

    // Same rule for numbered lists.
    let numbered = """
      1. nested first
      2. second
    1. back at the left margin
    """
    #expect(
        MarkdownParser.parse(numbered) == [
            .numberedList([
                MarkdownListItem(number: 1, depth: 0, text: "nested first"),
                MarkdownListItem(number: 2, depth: 0, text: "second"),
            ]),
            .numberedList([MarkdownListItem(number: 1, depth: 0, text: "back at the left margin")]),
        ]
    )

    // An indented sub-item still nests, and a bullet at the base indent
    // still joins the same list.
    let mixed = """
    - top
      - child
    - sibling
    """
    #expect(
        MarkdownParser.parse(mixed) == [
            .bulletList([
                MarkdownBulletItem(depth: 0, text: "top"),
                MarkdownBulletItem(depth: 1, text: "child"),
                MarkdownBulletItem(depth: 0, text: "sibling"),
            ])
        ]
    )
}

@Test func parsesIndentedCodeBlocks() {
    let md = """
    Intro paragraph.

        let x = 1
        print(x)

        // still the same block

    Outro paragraph.
    """
    let blocks = MarkdownParser.parse(md)
    #expect(
        blocks == [
            .paragraph("Intro paragraph."),
            .codeBlock(language: nil, code: "let x = 1\nprint(x)\n\n// still the same block"),
            .paragraph("Outro paragraph."),
        ]
    )

    // Indented code cannot interrupt a paragraph (CommonMark): it stays text.
    let lazy = "Paragraph\n    looks like code"
    #expect(MarkdownParser.parse(lazy) == [.paragraph("Paragraph\nlooks like code")])
}

@Test func tabIndentedCodeBlockKeepsContentByteExact() {
    // Issue #471: the code indent is 4 columns, but the line was stripped
    // with dropFirst(4) — 4 characters — so a tab-indented line lost up to
    // 3 leading content characters.
    #expect(
        MarkdownParser.parse("\tserver.port=8080")
            == [.codeBlock(language: nil, code: "server.port=8080")]
    )
    // A line of at most four characters used to vanish entirely.
    #expect(
        MarkdownParser.parse("\tab") == [.codeBlock(language: nil, code: "ab")]
    )
    // Only the first tab forms the indent; the rest stays as content
    // (matches the 8-space case keeping 4 spaces of content).
    #expect(
        MarkdownParser.parse("\t\tfoo") == [.codeBlock(language: nil, code: "\tfoo")]
    )
    // A tab crossing the 4-column boundary is consumed whole.
    #expect(
        MarkdownParser.parse("  \tmixed") == [.codeBlock(language: nil, code: "mixed")]
    )
    // Space-indented lines keep their current behavior.
    #expect(
        MarkdownParser.parse("    four spaces")
            == [.codeBlock(language: nil, code: "four spaces")]
    )
    #expect(
        MarkdownParser.parse("        eight") == [.codeBlock(language: nil, code: "    eight")]
    )
    // A blank line inside the block keeps joining lines as before.
    #expect(
        MarkdownParser.parse("\tline1\n\n\tline2")
            == [.codeBlock(language: nil, code: "line1\n\nline2")]
    )
    // Fenced blocks take their own branch and keep tab lines untouched.
    #expect(
        MarkdownParser.parse("```\n\tx = 1\n  y = 2\n```")
            == [.codeBlock(language: nil, code: "\tx = 1\n  y = 2")]
    )
    // Indented code still cannot interrupt a paragraph: detection stays
    // column-based and unchanged.
    let lazyTab = "Paragraph\n\tlooks like code"
    #expect(MarkdownParser.parse(lazyTab) == [.paragraph("Paragraph\nlooks like code")])
}

@Test func inlineAttributedStringRendersBoldItalicCodeAndLinks() {
    let rendered = MarkdownParser.inlineAttributedString(
        "Use **bold**, *italic*, `code`, and [docs](https://example.com)."
    )
    #expect(String(rendered.characters) == "Use bold, italic, code, and docs.")

    var sawBold = false
    var sawItalic = false
    var sawCode = false
    var sawLink = false

    for run in rendered.runs {
        let slice = String(rendered[run.range].characters)
        if let intent = run.inlinePresentationIntent {
            if intent.contains(.stronglyEmphasized), slice == "bold" { sawBold = true }
            if intent.contains(.emphasized), slice == "italic" { sawItalic = true }
            if intent.contains(.code), slice == "code" { sawCode = true }
        }
        if run.link == URL(string: "https://example.com"), slice == "docs" {
            sawLink = true
        }
    }

    #expect(sawBold)
    #expect(sawItalic)
    #expect(sawCode)
    #expect(sawLink)
}

@Test func inlineAttributedStringHandlesUnclosedSyntaxGracefully() {
    let raw = "Unclosed **bold and [link without close"
    let rendered = MarkdownParser.inlineAttributedString(raw)
    #expect(!String(rendered.characters).isEmpty)
}

@Test func tableRowsEndingInAnEscapedPipe() throws {
    // In the Swift literals below, \\| is the two characters backslash+pipe
    // and \\\\| is backslash+backslash+pipe (which escapes the backslash, so
    // the trailing pipe is a real cell delimiter).
    let md = """
    | A | B \\\\|
    | --- | --- |
    | plain | end |
    | a | b\\\\|
    """
    let blocks = MarkdownParser.parse(md)
    guard case let .table(table) = blocks.first else {
        Issue.record("expected a table: a row ending in an escaped backslash + real delimiter must not keep the delimiter as an extra cell (issue #61)")
        return
    }
    // Like inline Markdown, an escaped backslash pair stays as-is in this
    // parser (\\ stays \\); only \\| collapses to a literal pipe.
    #expect(table.headers == ["A", "B \\\\"])
    #expect(table.rows == [
        ["plain", "end"],
        ["a", "b\\\\"],
    ])
}

@Test func tableRowEndingInAnEscapedPipeKeepsItAsContent() throws {
    // \\| below is backslash+pipe: an escaped pipe, literal cell content.
    let md = """
    | A | B |
    | --- | --- |
    | a | b\\|
    """
    let blocks = MarkdownParser.parse(md)
    guard case let .table(table) = blocks.first else {
        Issue.record("expected a table")
        return
    }
    // An odd backslash count escapes the pipe itself: the trailing pipe is
    // literal content in the last cell (GFM), never a spurious extra cell.
    #expect(table.rows == [["a", "b|"]])
}
