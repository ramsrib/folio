import AppKit
import SwiftUI
import Testing
@testable import Folio

@MainActor
@Suite("Live Preview")
struct ReaderEditorTests {
    private let theme = Theme(bodySize: 19, family: .system)

    @Test("Writing and reading use the same heading font, tracking and leading")
    func headingMetrics() throws {
        let source = "### Measurements"
        let reader = NoteTextRenderer(bodySize: theme.bodySize, family: theme.family, contentWidth: 660)
        let rendered = reader.render(MarkdownParser.parse(source))
        let editor = NSTextStorage(string: source)
        EditorSyntaxStyler().apply(to: editor, theme: theme, caret: 0) { _ in false }
        let read = rendered.attributes(at: 0, effectiveRange: nil)
        let write = editor.attributes(at: 4, effectiveRange: nil)
        #expect(read[.font] as? NSFont == write[.font] as? NSFont)
        #expect(read[.kern] as? CGFloat == write[.kern] as? CGFloat)
        #expect((read[.paragraphStyle] as? NSParagraphStyle)?.lineSpacing
                == (write[.paragraphStyle] as? NSParagraphStyle)?.lineSpacing)
    }

    @Test("Moving the caret reveals the new line and leaves unrelated styling alone")
    func movesCaretBetweenParagraphs() {
        let storage = NSTextStorage(string: "**one**\n**two**\n**three**\n")
        let styler = EditorSyntaxStyler()
        styler.apply(to: storage, theme: theme, caret: 0) { _ in false }
        #expect(storage.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor == theme.text)
        #expect(storage.attribute(.foregroundColor, at: 8, effectiveRange: nil) as? NSColor == Theme.marker)
        storage.addAttribute(.foregroundColor, value: NSColor.systemMint, range: NSRange(location: 17, length: 1))
        styler.apply(to: storage, theme: theme, caret: 9) { _ in false }
        #expect(storage.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor == Theme.marker)
        #expect(storage.attribute(.foregroundColor, at: 8, effectiveRange: nil) as? NSColor == theme.text)
        #expect(storage.attribute(.foregroundColor, at: 17, effectiveRange: nil) as? NSColor == NSColor.systemMint)
    }

    @Test("TextKit 2 editing restyles the typed link without touching a distant paragraph")
    func editsThroughTextView() throws {
        let tv = MarkdownTextView(usingTextLayoutManager: true)
        tv.isRichText = true
        tv.isAutomaticTextCompletionEnabled = false
        var text = "Heading\nplain\n\n**keep**\n"
        let editor = LivePreviewEditor(text: Binding(get: { text }, set: { text = $0 }), scrollTo: .constant(nil),
                                       onChange: {}, resolveWikilink: { _ in false }, noteNames: { [] },
                                       onOpenLink: { _ in false }, theme: theme, find: FindModel())
        let coordinator = editor.makeCoordinator()
        tv.delegate = coordinator
        coordinator.textView = tv
        tv.string = text
        let storage = try #require(tv.textStorage)
        storage.delegate = coordinator
        coordinator.highlight(full: true)

        let distant = (text as NSString).range(of: "keep")
        storage.addAttribute(.foregroundColor, value: NSColor.systemMint, range: distant)
        let replace = (text as NSString).range(of: "plain")
        tv.setSelectedRange(replace)
        tv.insertText("[now](#heading)", replacementRange: replace)
        #expect(tv.textLayoutManager != nil)
        #expect(text == "Heading\n[now](#heading)\n\n**keep**\n")
        #expect(storage.attribute(.link, at: replace.location + 1, effectiveRange: nil) as? URL
                == URL(string: "#heading"))
        let shifted = (text as NSString).range(of: "keep")
        #expect(storage.attribute(.foregroundColor, at: shifted.location, effectiveRange: nil) as? NSColor
                == NSColor.systemMint)
    }

    @Test("Edits inside YAML and fences and edits to delimiters give the same style as opening the note")
    func incrementalMatchesFullPass() throws {
        let fence = String(repeating: "\u{60}", count: 3)
        let storage = NSTextStorage(string: "---\n# Metadata\nkey: value\n---\n\n\(fence)swift\n# Code\n\(fence)\n\n### Out\n")
        let styler = EditorSyntaxStyler()
        styler.apply(to: storage, theme: theme, caret: 0) { _ in false }
        let edits = [
            ("value", "new"),
            ("# Code", "# Still code\n**bold in code**"),
            ("\(fence)swift", "\(fence)text"),
            ("\(fence)text", "paragraph"),
            ("paragraph", "\(fence)swift"),
            ("---", "--"),
            ("--", "---"),
            ("### Out", "## First\n\n### Second"),
            ("\n\n### Second", " and second"),
        ]
        for (old, new) in edits {
            let range = (storage.string as NSString).range(of: old)
            try #require(range.location != NSNotFound)
            storage.replaceCharacters(in: range, with: new)
            let replacement = NSRange(location: range.location, length: (new as NSString).length)
            styler.recordEdit(in: storage.string as NSString, range: replacement, delta: replacement.length - range.length)
            let caret = replacement.upperBound
            styler.apply(to: storage, theme: theme, caret: caret) { _ in false }
            let fresh = NSTextStorage(string: storage.string)
            EditorSyntaxStyler().apply(to: fresh, theme: theme, caret: caret) { _ in false }
            #expect(storage.isEqual(to: fresh), "Styling after replacing \(old) with \(new)")
        }
    }

    @Test("Range highlighting matches a full pass and preserves attributes outside its range")
    func rangeMatchesFullPass() {
        let source = [
            "---", "title: [[YAML]]", "# yaml comment", "---",
            "# 🦉 **heading**",
            "> ~~~~lang", "> # code", "> ~~~~ with-info", "> ~~~", "> [[still code]]", "> ~~~~~",
            "- item", "    ````", "    [code](code.md)", "    ````",
            "Prose ``multi", "[[span body]] ` tail`` and [[note]] #tag",
            "<!-- comment", "[[hidden]]", "--> **after**", "Split **bold\racross CR**",
            "~~~", "unclosed #code",
        ].joined(separator: "\r\n")
        let ns = source as NSString
        let context = CodeRanges(source)
        let full = NSTextStorage(string: source)
        let cursor = ns.lineRange(for: ns.range(of: "[[span body]]"))
        MarkdownHighlighter.apply(to: full, theme: theme, cursorLine: cursor) { $0 == "note" }

        let stitched = NSTextStorage(string: source)
        let all = NSRange(location: 0, length: ns.length)
        ns.enumerateSubstrings(in: all, options: .byParagraphs) { _, _, paragraph, _ in
            MarkdownHighlighter.apply(to: stitched, in: paragraph, context: context, theme: theme, cursorLine: cursor) {
                $0 == "note"
            }
        }
        #expect(stitched.isEqual(to: full))

        let ranges = ["yaml comment", "heading", "still code", "code.md", "span body", "hidden", "across CR", "#code"]
            .map { ns.paragraphRange(for: ns.range(of: $0)) }
        let acrossRegions = NSUnionRange(ranges[0], ranges[2])
        let outside: [NSAttributedString.Key: Any] = [
            NSAttributedString.Key("range-test"): 1, .font: theme.bold, .paragraphStyle: NSParagraphStyle.default,
        ]
        for range in ranges + [acrossRegions] {
            let partial = NSTextStorage(string: source, attributes: outside)
            let before = NSAttributedString(attributedString: partial)
            MarkdownHighlighter.apply(to: partial, in: range, context: context, theme: theme, cursorLine: cursor) {
                $0 == "note"
            }
            #expect(partial.attributedSubstring(from: range) == full.attributedSubstring(from: range))
            let prefix = NSRange(location: 0, length: range.location)
            let suffix = NSRange(location: range.upperBound, length: all.upperBound - range.upperBound)
            #expect(partial.attributedSubstring(from: prefix) == before.attributedSubstring(from: prefix))
            #expect(partial.attributedSubstring(from: suffix) == before.attributedSubstring(from: suffix))
        }
    }

    @Test("Container and multiline span edits restyle every affected paragraph")
    func editChangesCodeBoundaries() {
        let cases = [
            ("> ~~~~lang\n> [[code]]\n> ~~~~ with-info\n> [[still code]]\n> ~~~~~\n\n[[prose]]",
             "~~~~ with-info", "~~~~"),
            ("- item\n    ~~~\n    [[code]]\n    ~~~\n\n## Outside", "- item", "plain"),
            ("Open ``span\n[[link]] **bold**\ntail\n\n**distant**", "tail", "tail``"),
            ("Open ``span\n[[link]] **bold**\ntail``\n\n**distant**", "tail``", "tail"),
            ("---\ntitle: value\n# Comment\n---\n\n[[prose]]", "title: value", "plain text"),
        ]
        for (source, old, new) in cases {
            let storage = NSTextStorage(string: source)
            let styler = EditorSyntaxStyler()
            styler.apply(to: storage, theme: theme, caret: 0) { _ in true }
            let target = (source as NSString).range(of: old)
            let replacement = NSRange(location: target.location, length: (new as NSString).length)
            let sentinel = NSAttributedString.Key("unchanged-paragraph")
            let distant = (source as NSString).range(of: "distant")
            if distant.location != NSNotFound { storage.addAttribute(sentinel, value: 1, range: distant) }

            storage.replaceCharacters(in: target, with: new)
            styler.recordEdit(in: storage.string as NSString, range: replacement, delta: replacement.length - target.length)
            styler.apply(to: storage, theme: theme, caret: replacement.upperBound) { _ in true }
            let fresh = NSTextStorage(string: storage.string)
            EditorSyntaxStyler().apply(to: fresh, theme: theme, caret: replacement.upperBound) { _ in true }
            if distant.location != NSNotFound {
                let moved = (storage.string as NSString).range(of: "distant")
                #expect(storage.attribute(sentinel, at: moved.location, effectiveRange: nil) as? Int == 1)
                storage.removeAttribute(sentinel, range: moved)
            }
            #expect(storage.isEqual(to: fresh), "Styling after replacing \(old) with \(new)")
        }
    }

    @Test("Single-character edits around code and CRLF frontmatter match a fresh full pass")
    func singleCharacterDelimiterEdits() throws {
        let tick = "`"
        let fences = [String(repeating: tick, count: 3), String(repeating: tick, count: 4), "~~~", "~~~~"]
        var cases = [
            ("~~~bash\n# install\n~~~\n# After", "# install", "# installs"),
            ("\(fences[1])md\n\(fences[0])\n# code\n\(fences[1])\n# After", "# code", "# codes"),
            ("---\r\ntitle: value\r\n# note\r\n---\r\n# After", "# note", "# notes"),
            ("--\r\ntitle: value\r\n# note\r\n---\r\n# After", "--\r\n", "---\r\n"),
            ("---\r\ntitle: value\r\n# note\r\n--\r\n# After", "value\r\n# note\r\n--",
             "value\r\n# note\r\n---"),
        ]
        for fence in fences {
            let short = String(fence.dropLast())
            cases.append(("\(short)lang\n# Body\n\n[[in body]]\n\(fence)\n# After", "\(short)lang", "\(fence)lang"))
            cases.append(("\(fence)lang\n# Body\n\(short)\n\n# After\n[[after]]", "\n\(short)\n", "\n\(fence)\n"))
        }
        for (source, old, new) in cases {
            let original = source as NSString
            let edited = original.replacingCharacters(in: original.range(of: old), with: new)
            for (before, from, to) in [(source, old, new), (edited, new, old)] {
                let storage = NSTextStorage(string: before)
                let styler = EditorSyntaxStyler()
                styler.apply(to: storage, theme: theme, caret: 0) { _ in true }
                let changed = (before as NSString).range(of: from)
                try #require(changed.location != NSNotFound)
                let shorter = from.count < to.count ? from : to
                let longer = from.count < to.count ? to : from
                let common = zip(shorter.utf16, longer.utf16).prefix { $0 == $1 }.count
                let inserting = from.utf16.count < to.utf16.count
                let target = NSRange(location: changed.location + common, length: inserting ? 0 : 1)
                let character = inserting ? (to as NSString).substring(with: NSRange(location: common, length: 1)) : ""
                storage.replaceCharacters(in: target, with: character)
                let replacement = NSRange(location: target.location, length: inserting ? 1 : 0)
                styler.recordEdit(in: storage.string as NSString, range: replacement, delta: inserting ? 1 : -1)
                styler.apply(to: storage, theme: theme, caret: replacement.upperBound) { _ in true }

                let fresh = NSTextStorage(string: storage.string)
                EditorSyntaxStyler().apply(to: fresh, theme: theme, caret: replacement.upperBound) { _ in true }
                #expect(storage.isEqual(to: fresh), "Single-character edit in \(before.debugDescription)")
            }
        }
    }

    @Test("Find matches are literal and report UTF-16 offsets in display order")
    func findRanges() {
        let page = "🗒️ Link link. LINK"
        let ranges = FindModel.ranges(of: "link", in: page, options: [.caseInsensitive])
        #expect(ranges.map { (page as NSString).substring(with: $0) } == ["Link", "link", "LINK"])
        #expect(FindModel.ranges(of: "link.", in: page, options: []) == [(page as NSString).range(of: "link.")])
    }
}
