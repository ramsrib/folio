import AppKit
import Foundation
import Testing
@testable import Folio

@MainActor
@Suite("Code highlighting")
struct CodeHighlighterTests {
    @Test("Each fence language uses its own comment syntax")
    func commentSyntax() {
        let samples: [(String, String, NSColor)] = [
            ("sh", "https://example.com/#part", .labelColor),
            ("bash", "# comment", .secondaryLabelColor),
            ("zsh", "# comment", .secondaryLabelColor),
            ("py", "# comment", .secondaryLabelColor),
            ("rb", "# comment", .secondaryLabelColor),
            ("yaml", "# comment", .secondaryLabelColor),
            ("toml", "# comment", .secondaryLabelColor),
            ("make", "# comment", .secondaryLabelColor),
            ("swift", "// comment", .secondaryLabelColor),
            ("js", "/* comment\ncontinued */", .secondaryLabelColor),
            ("ts", "// comment", .secondaryLabelColor),
            ("go", "// comment", .secondaryLabelColor),
            ("rust", "// comment", .secondaryLabelColor),
            ("java", "// comment", .secondaryLabelColor),
            ("kotlin", "// comment", .secondaryLabelColor),
            ("c++", "// comment", .secondaryLabelColor),
            ("css", "#fff", .labelColor),
            ("css", "/* comment */", .secondaryLabelColor),
            ("sql", "-- comment", .secondaryLabelColor),
            ("lua", "-- comment", .secondaryLabelColor),
            ("haskell", "-- comment", .secondaryLabelColor),
            ("html", "<!-- comment\ncontinued -->", .secondaryLabelColor),
            ("xml", "<!-- comment -->", .secondaryLabelColor),
            ("md", "<!-- comment -->", .secondaryLabelColor),
            ("", "# comment", .labelColor),
            ("unknown", "// comment", .labelColor),
            ("bash", "\"# this is a string\"", .systemGreen),
            ("swift", #""https://example.com""#, .systemGreen),
            ("", "return", .systemPink),
        ]
        for (language, sample, expected) in samples {
            let styled = CodeHighlighter.highlightNS(sample, language: language, size: 14)
            styled.enumerateAttribute(.foregroundColor, in: NSRange(location: 0, length: styled.length)) { value, _, _ in
                #expect(value as? NSColor == expected, "\(language): \(sample)")
            }
        }
    }
}
