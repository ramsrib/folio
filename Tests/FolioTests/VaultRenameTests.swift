import AppKit
import Foundation
import Testing
@testable import Folio

@MainActor
struct VaultRenameTests {
    @Test("A bare wikilink follows its pre-rename destination among duplicate names")
    func duplicateNames() async throws {
        let fixture = try VaultFixture([
            "a/Note.md": "first", "b/Note.md": "[[b/Note]]",
            "Links.md": "[[Note]] [[a/Note]] [[b/Note|second]] [[b/Note.md]]",
        ])
        defer { fixture.remove() }
        let store = fixture.store
        let links = try fixture.note("Links.md")
        let first = try fixture.note("a/Note.md")
        let second = try fixture.note("b/Note.md")
        #expect(store.resolve("Note") == first)

        await store.rename(second, to: "Second").value
        #expect(try fixture.read("Links.md") == "[[Note]] [[a/Note]] [[b/Second|second]] [[b/Second.md]]")
        #expect(try fixture.read("b/Second.md") == "[[b/Second]]")

        store.select(links)
        await store.rename(first, to: "First").value
        #expect(try fixture.read("Links.md") == "[[First]] [[a/First]] [[b/Second|second]] [[b/Second.md]]")
        #expect(store.content == "[[First]] [[a/First]] [[b/Second|second]] [[b/Second.md]]")
    }

    @Test("Rename skips fenced code and inline spans for both link forms")
    func codeIsPreserved() async throws {
        let code = """
            ````md
            [[Old]] [fenced](Old.md)
            ```
            [[Old]] [still fenced](Old.md)
            `````
            ~~~
            [[Old]] [tilde fence](Old.md)
            ~~~~
            A ``[[Old]] ` [inline](Old.md)`` span
            """
        let fixture = try VaultFixture([
            "Old.md": "target", "Links.md": code + "\n\n[[Old]] [real](Old.md)",
        ])
        defer { fixture.remove() }

        await fixture.store.rename(try fixture.note("Old.md"), to: "New").value

        #expect(try fixture.read("Links.md") == code + "\n\n[[New]] [real](New.md)")
    }

    @Test("The reader, editor, index and rename agree where code ends")
    func sharedCodeBoundaries() async throws {
        let list = "    ~~~~lang\n    # List code\n    ~~~~ with-info\n    [[Old]] #list_code\n"
        let quote = "> ````lang\n> > ````\n> # Quote code\n> [[Old]] #quote_code\n> `````\n"
        let inline = "``[[Old]] `\n#inline_code``"
        let visible = "Prose #visible [[Old]]"
        let source = "- item\n" + list + visible + "\n\n" + quote
            + "A " + inline + " span.\n\n# Heading\n\n"
            + "Before\n    ```info [[Old]] #still_prose\n"

        let ns = source as NSString
        #expect(CodeRanges.inMarkdown(source).map { ns.substring(with: $0) } == [list, quote, inline])
        let blocks = MarkdownParser.parse(source)
        #expect(blocks.compactMap { block -> String? in
            if case let .code(_, text) = block.kind { return text }
            return nil
        } == ["# List code\n~~~~ with-info\n[[Old]] #list_code", "> ````\n# Quote code\n[[Old]] #quote_code"])
        #expect(VaultStore.outlineItems(in: source).map(\.title) == ["Heading"])
        #expect(VaultStore.indexedTags(in: source) == ["visible", "still_prose"])

        let theme = Theme(bodySize: 16, family: .system)
        let storage = NSTextStorage(string: source)
        MarkdownHighlighter.apply(to: storage, theme: theme, cursorLine: NSRange(location: 0, length: 0)) {
            $0 == "Old"
        }
        for token in ["#list_code", "#quote_code", "#inline_code"] {
            #expect(storage.attribute(.font, at: ns.range(of: token).location, effectiveRange: nil) as? NSFont
                    == theme.mono)
        }
        func linkCount(_ styled: NSAttributedString) -> Int {
            var count = 0
            styled.enumerateAttribute(.link, in: NSRange(location: 0, length: styled.length)) { link, _, _ in
                if link != nil { count += 1 }
            }
            return count
        }
        #expect(linkCount(storage) == 2)
        let rendered = NoteTextRenderer(bodySize: 16, family: .system, contentWidth: 660).render(blocks)
        #expect(linkCount(rendered) == 2)

        let fixture = try VaultFixture(["Old.md": "target", "Links.md": source])
        defer { fixture.remove() }
        await fixture.store.rename(try fixture.note("Old.md"), to: "New").value
        let expected = source.replacingOccurrences(of: visible, with: "Prose #visible [[New]]")
            .replacingOccurrences(of: "info [[Old]]", with: "info [[New]]")
        #expect(try fixture.read("Links.md") == expected)
    }

    @Test("Rename preserves percent escapes, angle brackets, titles, and fragments")
    func markdownDestinations() async throws {
        let fixture = try VaultFixture([
            "Old Note.md": "target",
            "Encoded.md": #"[encoded](%4Fld%20Note.md#one "title")"#,
            "Angle.md": "[angle](<Old Note.md#two>)",
            "Unrelated.md": "[external](https://example.test/Old%20Note.md)",
            "Mixed.md": "50% off [encoded](%4Fld%20Note.md)",
        ])
        defer { fixture.remove() }

        await fixture.store.rename(try fixture.note("Old Note.md"), to: "New (Note)").value

        #expect(try fixture.read("Encoded.md") == #"[encoded](New%20%28Note%29.md#one "title")"#)
        #expect(try fixture.read("Angle.md") == "[angle](<New (Note).md#two>)")
        #expect(try fixture.read("Unrelated.md") == "[external](https://example.test/Old%20Note.md)")
        #expect(try fixture.read("Mixed.md") == "50% off [encoded](New%20%28Note%29.md)")
    }

    @Test("Note-relative files and directories win over root-relative files")
    func markdownPrecedence() async throws {
        let fixture = try VaultFixture([
            "Note.md": "vault root", "a/Note.md": "note folder",
            "a/Links.md": "[link](Note.md)", "b/Links.md": "[link](Note.md)",
            "c/Links.md": "[folder](Note.md)", "c/Note.md/Child.md": "directory destination",
        ])
        defer { fixture.remove() }
        let store = fixture.store
        store.select(try fixture.note("a/Links.md"))
        store.openLocalLink("Note.md")
        #expect(store.content == "note folder")

        await store.rename(try fixture.note("Note.md"), to: "Root Note").value

        #expect(try fixture.read("a/Links.md") == "[link](Note.md)")
        #expect(try fixture.read("b/Links.md") == "[link](Root%20Note.md)")
        #expect(try fixture.read("c/Links.md") == "[folder](Note.md)")
    }

    @Test("A save during the link scan moves the latest draft and keeps concurrent source edits")
    func renameAfterSaveDuringScan() async throws {
        let fixture = try VaultFixture(["Old.md": "[[Old]]", "Links.md": "[[Old]]", "Concurrent.md": "[[Old]] old"])
        defer { fixture.remove() }
        let old = try fixture.note("Old.md")
        let concurrent = try fixture.note("Concurrent.md")
        fixture.store.select(old)

        await fixture.store.rename(old, to: "New", afterPlanning: {
            fixture.store.content = "[[Old]] new draft"
            fixture.store.contentEdited()
            #expect(fixture.store.flushSave())
            #expect(throws: Never.self) {
                try Data("[[Old]] new external text".utf8).write(to: concurrent, options: .atomic)
            }
        }).value

        #expect(!FileManager.default.fileExists(atPath: old.path))
        #expect(try fixture.read("New.md") == "[[New]] new draft")
        #expect(try fixture.read("Links.md") == "[[New]]")
        #expect(try fixture.read("Concurrent.md") == "[[Old]] new external text")
        #expect(fixture.store.content == "[[New]] new draft")
        #expect(fixture.store.flushSave())
    }

    @Test("Flushing an open note after a link rewrite leaves the file untouched")
    func rewrittenBufferIsClean() async throws {
        let fixture = try VaultFixture(["Target.md": "target", "Links.md": "[[Target]]"])
        defer { fixture.remove() }
        let open = try fixture.note("Links.md")
        fixture.store.select(open)

        await fixture.store.rename(try fixture.note("Target.md"), to: "Renamed").value

        #expect(fixture.store.content == "[[Renamed]]")
        #expect(try fixture.read("Links.md") == "[[Renamed]]")
        let marker = Date(timeIntervalSince1970: 1_234_567_890)
        try FileManager.default.setAttributes([.modificationDate: marker], ofItemAtPath: open.path)
        fixture.store.flushSave()
        let attributes = try FileManager.default.attributesOfItem(atPath: open.path)
        #expect(attributes[.modificationDate] as? Date == marker)
    }
}

@MainActor
struct VaultFixture {
    let root: URL
    let store: VaultStore

    init(_ notes: [String: String]) throws {
        _ = NSApplication.shared
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        for (path, text) in notes {
            let url = root.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try text.write(to: url, atomically: true, encoding: .utf8)
        }
        store = VaultStore(vault: root)
        store.start()
    }

    func note(_ path: String) throws -> URL {
        try #require(store.files.first { $0.relativePath == path }?.id)
    }

    func read(_ path: String) throws -> String {
        try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)
    }

    func remove() { try? FileManager.default.removeItem(at: root) }
}
