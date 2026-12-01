import Foundation
import Testing
@testable import FleetCore

// Block-level Markdown parsing and inline AttributedString rendering (product.md P5).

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
                "first item\ncontinued line",
                "second item",
                "third item",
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
    #expect(blocks[2] == .bulletList(["alpha", "beta"]))
    #expect(blocks[3] == .numberedList([
        MarkdownListItem(number: 1, text: "step one"),
        MarkdownListItem(number: 2, text: "step two"),
    ]))
    #expect(blocks[4] == .codeBlock(language: "bash", code: "echo ok"))
    #expect(blocks[5] == .table(MarkdownTable(headers: ["Col", "Val"], alignments: [.none, .none], rows: [["a", "1"]])))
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
