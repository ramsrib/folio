import Foundation
import Testing
@testable import Folio

struct CodeRangesTests {
    private func code(in text: String) -> [String] {
        CodeRanges.inMarkdown(text).map { (text as NSString).substring(with: $0) }
    }

    @Test("Fences close only on the same marker, with at least the opening length")
    func fences() {
        let backticks = "  ````swift\r\n~~~\r\n```\r\n```` text\r\n````` \t\r\n"
        let tildes = "~~~ language\n````\n~~~~\n"
        #expect(code(in: "before\n" + backticks + "between\n" + tildes + "after") == [backticks, tildes])
        #expect(code(in: "before\n~~~\nunclosed `span`") == ["~~~\nunclosed `span`"])
    }

    @Test("Indented and quoted fences protect their code")
    func containerFences() {
        let listCode = "\t````swift\n\t[[Note]]\n\t````\n"
        let quoteCode = "> ~~~\n> [[Note]]\n> > ~~~ literal text\n> ~~~~\n"
        #expect(code(in: "- a list item\n" + listCode + "text\n" + quoteCode + "outside") ==
                [listCode, quoteCode])
        #expect(code(in: "> ~~~\n> unclosed\noutside") == ["> ~~~\n> unclosed\n"])
    }

    @Test("Inline spans match entire backtick runs and report UTF-16 offsets")
    func inlineSpans() {
        let text = "🦉 ``one ` two`` then `three\nfour` and ```unmatched"
        let ranges = CodeRanges.inMarkdown(text)
        #expect(ranges.first?.location == 3)
        #expect(code(in: text) == ["``one ` two``", "`three\nfour`"])
        #expect(code(in: "unclosed `` then `paired`") == ["`paired`"])
        #expect(code(in: "unclosed `\n\nnew paragraph `") == [])
    }

    @Test("Escapes apply to openers and backtick info strings cannot contain backticks")
    func escaping() {
        #expect(code(in: #"\` escaped ``live ` span``"#) == ["``live ` span``"])
        #expect(code(in: #"`literal \`"#) == [#"`literal \`"#])
        #expect(code(in: "```info`\nregular text") == [])
    }
}
