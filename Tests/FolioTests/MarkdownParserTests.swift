import AppKit
import Foundation
import Testing
@testable import Folio

@Suite("Markdown parser")
struct MarkdownParserTests {

    /// A fence indented under a list item indents its content too. That indent is
    /// the list's, not the code's — rendered, it showed as two stray spaces on
    /// every source line, and the wrapped tail of a long line then sat *left* of
    /// the line it belonged to.
    @Test("An indented fence loses the list indent but keeps the code's own")
    func indentedFenceStripsListIndent() {
        let md = """
        1. Step

           ```sh
           ./cutover.ts write phone_number
             --apply
           ```
        """
        let code = MarkdownParser.parse(md).compactMap { block -> String? in
            if case let .code(_, text) = block.kind { return text }
            return nil
        }
        #expect(code == ["./cutover.ts write phone_number\n  --apply"])
    }

    @Test("A line indented less than the fence is not cut into")
    func shallowLineSurvives() {
        let md = "   ```\n  x\n   ```"
        let code = MarkdownParser.parse(md).compactMap { block -> String? in
            if case let .code(_, text) = block.kind { return text }
            return nil
        }
        #expect(code == ["x"])
    }
}

extension MarkdownParserTests {
    private func codeBlocks(_ md: String) -> [String] {
        MarkdownParser.parse(md).compactMap { block -> String? in
            if case let .code(_, text) = block.kind { return text }
            return nil
        }
    }

    /// TextKit treats a stray CR as a paragraph break, so a CRLF file's code
    /// block — joined with soft breaks — would fall apart into one card per line.
    @Test("CRLF line endings do not leak into a code block")
    func crlfStripped() {
        #expect(codeBlocks("```\r\na\r\nb\r\n```\r\n") == ["a\nb"])
    }

    @Test("Dedent counts tabs by column")
    func tabDedent() {
        // Two-space fence: a tab-indented line keeps the two columns it had beyond the fence.
        #expect(codeBlocks("  ```\n  a\n\tb\n  ```") == ["a\n  b"])
        // Tab-indented fence under a list item whose content indent is the same
        // four columns (a bare top-level tab would be indented code, not a fence).
        // A four-space line is fully dedented, a tab is consumed whole, and the
        // code's own deeper indent survives.
        #expect(codeBlocks("-   item\n\n\t```\n    a\n\tb\n\t\tc\n\t```") == ["a\nb\n\tc"])
    }
}

extension MarkdownParserTests {
    @Test("Fences match their marker, minimum length, and an empty closing line")
    func matchingFences() {
        let md = """
          ````markdown
          ```
          # example
          ```
          ````text
          ~~~~
          `````
        ~~~sh
        echo hi
        ```\u{20}
        ~~~
        """
        let blocks = MarkdownParser.parse(md)
        #expect(blocks.count == 2)
        #expect(codeBlocks(md) == ["```\n# example\n```\n````text\n~~~~", "echo hi\n``` "])
        if case let .code(language, _) = blocks.first?.kind {
            #expect(language == "markdown")
        } else {
            Issue.record("Expected a Markdown code block")
        }
        #expect(codeBlocks("   ~~~~sh\n    a\n  ~~~~~\n# After") == [" a"])
        #expect(codeBlocks("    ```\n    # literal\n    ```") == ["```\n# literal\n```"])
    }

    @Test("Setext headings and thematic breaks retain their own meaning")
    func setextAndRules() {
        let md = "---\nTitle\n===\n\nSub\n---\n\n* * *\n- - -\n___\n\n# ATX ###  \n### C#"
        let blocks = MarkdownParser.parse(md)
        let headings = MarkdownParser.headings(in: md)
        #expect(headings.map(\.title) == ["Title", "Sub", "ATX", "C#"])
        #expect(headings.map(\.level) == [1, 2, 1, 3])
        #expect(headings.map(\.anchor) == [4, 15, 41, 53])
        #expect(blocks.filter { if case .divider = $0.kind { return true }; return false }.count == 4)
        #expect(MarkdownParser.headings(in: "---\nHeading\n---").map(\.title) == ["Heading"])
        #expect(MarkdownParser.headings(in: "---\n# Heading\nAnother\n---").map(\.title) ==
                ["Heading", "Another"])
    }

    @Test("List depth follows parent content columns and continuations keep the parent")
    func listColumnsAndContinuationParagraphs() {
        let md = """
        - one
            - child
                - grandchild
        - two

          second paragraph
          continues here
          - another child

          back to two
        - three

        10. ten

            still ten
        """
        let blocks = MarkdownParser.parse(md, lineBreaks: .preserve)
        var items: [String] = []
        var continuation: String?
        for block in blocks {
            switch block.kind {
            case let .listItem(_, _, indent, text): items.append("\(indent):\(text)")
            case let .paragraph(text): continuation = text
            default: break
            }
        }
        #expect(items == ["0:one", "1:child", "2:grandchild",
                          "0:two\n\nsecond paragraph\ncontinues here", "1:another child",
                          "0:three", "0:ten\n\nstill ten"])
        #expect(continuation == "back to two")
        #expect(codeBlocks("    first\n      second\n\n\tthird\n  after") == ["first\n  second\n\nthird"])
    }

    @Test("Nested quotes keep depth and omit nested Markdown markers from the text")
    @MainActor func nestedQuotes() {
        let blocks = MarkdownParser.parse("> outer\n> > x\n>> y\n> outer again")
        let output = NoteTextRenderer(bodySize: 16, family: .system, contentWidth: 700).render(blocks)
        #expect(output.string == "outer\nx\u{2028}y\nouter again")
        let text = output.string as NSString
        let outer = output.attribute(.paragraphStyle, at: 0, effectiveRange: nil) as? NSParagraphStyle
        let inner = output.attribute(.paragraphStyle, at: text.range(of: "x").location, effectiveRange: nil)
            as? NSParagraphStyle
        #expect((inner?.headIndent ?? 0) > (outer?.headIndent ?? 0))
    }

    @Test("HTML comments disappear and details display their text")
    @MainActor func htmlBlocks() {
        let md = """
        Before

        <!-- hidden
        # hidden heading
        -->

        <details>
        <summary>More</summary>

        The details are here.

        </details>

        After
        """
        let blocks = MarkdownParser.parse(md)
        let output = NoteTextRenderer(bodySize: 16, family: .system, contentWidth: 700).render(blocks)
        #expect(output.string == "Before\nMore\nThe details are here.\nAfter")
        #expect(MarkdownParser.headings(in: md).isEmpty)
    }

    @Test("Pipe escapes and code spans stay in their table cells")
    @MainActor func tablePipes() throws {
        let md = #"| Left | Right |"# + "\n| --- | --- |\n"
            + #"| escaped \| pipe | `` a `| b `` |"#
        let blocks = MarkdownParser.parse(md)
        let block = try #require(blocks.first)
        guard case let .table(headers, rows) = block.kind else {
            Issue.record("Expected a table"); return
        }
        #expect(headers == ["Left", "Right"])
        let row = try #require(rows.first)
        #expect(row.count == 2)
        #expect(row.map { String(InlineMarkdown.render($0, codeSize: 12).characters) } ==
                ["escaped | pipe", "a `| b"])
    }

    @Test("Markdown image titles never become part of their path")
    func imageTitles() {
        let md = #"""
        ![a](p.png "Title")

        ![](<a b.png> 'Title')

        ![a](p.png)![b](p.png)
        """#
        let images = MarkdownParser.parse(md).compactMap { block -> (String, String)? in
            if case let .image(alt, source) = block.kind { return (alt, source) }
            return nil
        }
        #expect(images.map(\.0) == ["a", ""])
        #expect(images.map(\.1) == ["p.png", "a b.png"])
    }

    @Test("Full, collapsed and shortcut references render with the first matching definition")
    @MainActor func referenceLinks() {
        let md = """
        [text][ ReF ] / [text][] / [ref] / [missing] / `[ref]` / [[ref]] / [ref](here.md)

        [ref]: docs/a.md "A title"
        [TEXT]: <docs/b file.md>
        [REF]: wrong.md
        """
        let output = NoteTextRenderer(bodySize: 16, family: .system, contentWidth: 700)
            .render(MarkdownParser.parse(md))
        #expect(output.string == "text / text / ref / [missing] / [ref] / ref / ref")
        var links: [String] = []
        output.enumerateAttribute(.link, in: output.fullRange) { value, _, _ in
            if let url = value as? URL { links.append(url.absoluteString) }
        }
        #expect(links == ["docs/a.md", "docs/b%20file.md", "docs/a.md", "folio://wikilink?target=ref", "here.md"])
    }

    @Test("Only real headings and tags reach the outline and vault index")
    func outlineAndIndex() {
        let md = """
        ---
        # YAML comment
        tags: [metadata]
        ignored: prose #yaml
        ---
        # Heading ###
        # Heading
        ~~~~md
        # comment
        ```
        #include
        ~~~~~
        Second
        ------
        Prose #report and `#inline`.

            #indented

        > ```
        > #quoted
        > ```
        """
        let crlf = md.replacingOccurrences(of: "\n", with: "\r\n")
        let outline = VaultStore.outlineItems(in: crlf)
        #expect(outline.map(\.title) == ["Heading", "Heading", "Second"])
        #expect(Set(outline.map(\.id)).count == 3)
        #expect(outline.map(\.charIndex) == ["# Heading ###", "# Heading\r", "Second"].map {
            (crlf as NSString).range(of: $0).location
        })
        let edited = VaultStore.outlineItems(in: crlf.replacingOccurrences(of: "---\r\n# Heading",
                                                                          with: "---\r\nSome prose.\r\n\r\n# Heading"))
        #expect(edited.map(\.id) == outline.map(\.id))
        #expect(edited.map(\.charIndex) != outline.map(\.charIndex))
        #expect(VaultStore.indexedTags(in: crlf) == ["metadata", "report"])
    }

    @Test("Property scalars, quoted values, and wikilinks survive frontmatter parsing")
    @MainActor func propertiesValues() throws {
        let md = """
        ---
        related: [[Note]]
        subtitle: "Quoted value"
        author: 'O''Brien'
        description: >-
          First line
          second line.

          Another paragraph.
        example: |
          First line
            indented
        tags: ['first', second]
        list:
          - "[[One]]"
          - '[[Two]]'
        ---
        # Heading
        """
        let block = try #require(MarkdownParser.parse(md).first)
        guard case let .properties(props) = block.kind else { Issue.record("Expected properties"); return }
        let values = Dictionary(uniqueKeysWithValues: props.map { ($0.key, $0.value) })
        #expect(values["related"] == "[[Note]]")
        #expect(values["subtitle"] == "Quoted value")
        #expect(values["author"] == "O'Brien")
        #expect(values["description"] == "First line second line.\nAnother paragraph.")
        #expect(values["example"] == "First line\n  indented\n")
        #expect(values["list"] == "[[One]], [[Two]]")
        let rendered = InlineMarkdown.render(try #require(values["related"]), codeSize: 12)
        #expect(String(rendered.characters) == "Note")
        #expect(rendered.runs.first?.link?.absoluteString == "folio://wikilink?target=Note")
    }
}
