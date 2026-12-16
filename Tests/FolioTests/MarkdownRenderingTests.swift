import AppKit
import Foundation
import Testing
@testable import Folio

@MainActor
@Suite("Markdown rendering")
struct MarkdownRenderingTests {
    @Test("Highlight and wiki extensions leave matching backtick spans alone")
    func literalCodeSpans() {
        let raw = #"`if a == b && c == d` and `[[ -n "$X" ]]` and ``a ` == b == [[Note]]`` then ==highlight== [[Real]]"#
        let result = InlineMarkdown.render(raw, codeSize: 12)
        #expect(String(result.characters) ==
                #"if a == b && c == d and [[ -n "$X" ]] and a ` == b == [[Note]] then highlight Real"#)
        #expect(result.runs.compactMap(\.link).map(\.absoluteString) == ["folio://wikilink?target=Real"])
        #expect(result.runs.filter { $0.inlinePresentationIntent?.contains(.code) == true }.count == 3)
        #expect(String(InlineMarkdown.render(#"\`==keep== [[Link]]"#, codeSize: 12).characters) == "`keep Link")
    }

    @Test("Both readers emit separate wikilink target and heading query items")
    func wikiFragments() {
        let raw = "[[#Heading]] [[note#Heading]] [[folder/😀#A & B (2)|go_here]] [[bare]]"
        let output = rendered(raw)
        #expect(output.string == "#Heading note#Heading go_here bare")
        var queries: [[URLQueryItem]] = []
        output.enumerateAttribute(.link, in: output.fullRange) { value, _, _ in
            if let url = value as? URL, let components = URLComponents(url: url, resolvingAgainstBaseURL: false) {
                #expect(components.scheme == "folio" && components.host == "wikilink")
                queries.append(components.queryItems ?? [])
            }
        }
        #expect(queries == [
            [.init(name: "target", value: ""), .init(name: "heading", value: "Heading")],
            [.init(name: "target", value: "note"), .init(name: "heading", value: "Heading")],
            [.init(name: "target", value: "folder/😀"), .init(name: "heading", value: "A & B (2)")],
            [.init(name: "target", value: "bare")],
        ])
        #expect(InlineMarkdown.render(raw, codeSize: 12).runs.compactMap(\.link).count == 4)
    }

    @Test("Inline HTML keeps its text, hides markup, and leaves escaped tags and code visible")
    func inlineHTML() {
        let md = #"A <kbd>⌘K</kbd><!-- hidden --><br />then `<b>` and \<em>."#
        #expect(rendered(md).string == "A ⌘K\u{2028}then <b> and <em>.")
        #expect(String(InlineMarkdown.render(md, codeSize: 12).characters) == "A ⌘K\nthen <b> and <em>.")
    }

    @Test("Warm inline parses still use the current renderer's font and text color")
    func renderingCachedInline() throws {
        let md = "**word** and `code`"
        let blocks = MarkdownParser.parse(md)
        let first = NoteTextRenderer(bodySize: 14, family: .system, contentWidth: 700, textColor: .black)
            .render(blocks)
        let second = NoteTextRenderer(bodySize: 22, family: .serif, contentWidth: 700, textColor: .brown)
            .render(blocks)
        let font = try #require(second.attribute(.font, at: 0, effectiveRange: nil) as? NSFont)
        let inlineCode = (second.string as NSString).range(of: "code").location
        let codeFont = try #require(second.attribute(.font, at: inlineCode, effectiveRange: nil) as? NSFont)
        #expect(first.string == second.string)
        #expect(font.pointSize == 22)
        #expect(NSFontManager.shared.traits(of: font).contains(.boldFontMask))
        #expect(codeFont.pointSize == 22 * Typography.inlineCode)
        #expect(second.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor == .brown)
    }

    @Test("Reading tags get an accent only in visible prose")
    func readerTags() {
        let md = "Prose #café #tag `#internal` [[#Heading]]\n\n~~~sh\n#shell\n~~~"
        let output = rendered(md)
        let text = output.string as NSString
        func color(_ token: String) -> NSColor? {
            output.attribute(.foregroundColor, at: text.range(of: token).location, effectiveRange: nil) as? NSColor
        }
        let accent = NSColor.controlAccentColor.withAlphaComponent(0.85)
        #expect(color("#café") == accent)
        #expect(color("#tag") == accent)
        #expect(color("#internal") == NSColor.labelColor)
        #expect(color("#Heading") == NSColor.controlAccentColor)
        #expect(color("#shell") != accent)

        let swiftUI = InlineMarkdown.render("Prose #café and `#internal`", codeSize: 12)
        let tinted = swiftUI.runs.filter { $0.foregroundColor != nil }.map { String(swiftUI[$0.range].characters) }
        #expect(tinted == ["#café"])
    }

    @Test("The editor masks fenced and inline code, accepts CRLF YAML, and styles underscores")
    func editorStyling() throws {
        let source = [
            "---", "title: [[Metadata]]", "# YAML comment", "---",
            "~~~~bash", #"[[ -f x ]] and [link](https://example.com) #include"#,
            "~~~", "# still code", "~~~~with-info", "~~~~~",
            #"`` [[Inline]] [fake](fake.md) #hidden ` inner `` and [[#Heading]] [[note#Heading|Alias]]"#,
            "_italic_ __bold__", "Prose #visible and [real](real.md)",
            "# Unmatched `", "Next block has [[Visible]] and another unmatched `",
        ].joined(separator: "\r\n")
        let storage = NSTextStorage(string: source)
        let theme = Theme(bodySize: 16, family: .system)
        MarkdownHighlighter.apply(to: storage, theme: theme, cursorLine: NSRange(location: 0, length: 0)) {
            $0 == "note"
        }
        let ns = source as NSString
        func attributes(_ token: String) -> [NSAttributedString.Key: Any] {
            storage.attributes(at: ns.range(of: token).location, effectiveRange: nil)
        }
        #expect(storage.string == source)
        for token in ["[[Metadata]]", "[[ -f x ]]", "link", "#include", "# still code",
                      "[[Inline]]", "fake", "#hidden"] {
            #expect(attributes(token)[.link] == nil)
        }
        #expect(attributes("title")[.font] as? NSFont == theme.mono)
        #expect(attributes("# YAML comment")[.foregroundColor] as? NSColor == Theme.yamlComment)
        #expect(attributes("# still code")[.font] as? NSFont == theme.mono)
        #expect(attributes("#hidden")[.foregroundColor] as? NSColor == theme.text)
        #expect(attributes("#visible")[.foregroundColor] as? NSColor == Theme.accent)
        #expect(attributes("bold")[.font] as? NSFont == theme.bold)
        #expect(attributes("italic")[.font] as? NSFont == theme.italic)
        #expect((attributes("[[#Heading]]")[.link] as? URL)?.absoluteString == "folio://wikilink?target=&heading=Heading")
        #expect((attributes("[[note#Heading|Alias]]")[.link] as? URL)?.absoluteString ==
                "folio://wikilink?target=note&heading=Heading")
        #expect((attributes("real")[.link] as? URL)?.absoluteString == "real.md")
        #expect((attributes("[[Visible]]")[.link] as? URL)?.absoluteString == "folio://wikilink?target=Visible")
    }

    private func rendered(_ md: String) -> NSAttributedString {
        NoteTextRenderer(bodySize: 16, family: .system, contentWidth: 700).render(MarkdownParser.parse(md))
    }

    @Test("An image whose URL never closes fails fast instead of hanging the reader")
    func unclosedImageIsLinear() {
        let url = "https://example.com/images/screenshots/2026/final-shot-" + String(repeating: "x", count: 200)
        let lines = ["![shot](\(url)", "![x](\(url).png =250x)", "![x](\(url).png (Title))"]
        let regex = NoteTextRenderer.imageMarkup
        let start = ContinuousClock.now
        for line in lines {
            _ = regex.matches(in: line, range: NSRange(location: 0, length: (line as NSString).length))
        }
        #expect(ContinuousClock.now - start < .seconds(1))

        let good = "![a](img/a.png) and ![b](https://x.io/b(1).png \"t\") [![c](c.svg)](https://x.io)"
        let found = regex.matches(in: good, range: NSRange(location: 0, length: (good as NSString).length))
        #expect(found.map { (good as NSString).substring(with: $0.range(at: 3)) } == ["img/a.png", "https://x.io/b(1).png", "c.svg"])
    }
}
