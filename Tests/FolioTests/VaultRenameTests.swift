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
