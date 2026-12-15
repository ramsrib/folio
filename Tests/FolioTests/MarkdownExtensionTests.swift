import Foundation
import Testing
@testable import Folio

@MainActor
struct MarkdownExtensionTests {
    @Test("Wikilinks resolve and create any recognized Markdown extension")
    func wikilinks() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let sub = root.appendingPathComponent("sub")
        try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
        try "Sub note".write(to: sub.appendingPathComponent("Plan.markdown"), atomically: true, encoding: .utf8)
        try "Root note".write(to: root.appendingPathComponent("Plan.md"), atomically: true, encoding: .utf8)
        try "Dotted name".write(to: root.appendingPathComponent("Plan.v2.mkd"), atomically: true, encoding: .utf8)
        let store = VaultStore(vault: root)
        store.start()

        #expect(store.resolve("sub/Plan")?.lastPathComponent == "Plan.markdown")
        #expect(store.resolve("sub/Plan.markdown")?.lastPathComponent == "Plan.markdown")
        #expect(store.resolve("Plan.markdown")?.lastPathComponent == "Plan.markdown")
        #expect(store.resolve("Plan.md")?.lastPathComponent == "Plan.md")
        #expect(store.resolve("Plan.v2")?.lastPathComponent == "Plan.v2.mkd")
        store.openWikilink("sub/Plan.markdown")
        #expect(store.content == "Sub note")
        store.openWikilink("Fresh.MARKDOWN")
        #expect(store.selection?.lastPathComponent == "Fresh.MARKDOWN")
        #expect(FileManager.default.fileExists(atPath: sub.appendingPathComponent("Fresh.MARKDOWN").path))
        #expect(!FileManager.default.fileExists(atPath: sub.appendingPathComponent("Fresh.MARKDOWN.md").path))
        #expect(try #require(store.createNote(named: "Named.mdown")).lastPathComponent == "Named.mdown")
        #expect(try #require(store.createNote(named: "Named.mdown")).lastPathComponent == "Named 2.mdown")
        #expect(try #require(store.createNote(named: "Default")).lastPathComponent == "Default.md")
    }
}
