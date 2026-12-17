import Foundation
import Testing
@testable import Folio

@MainActor
struct MarkdownExtensionTests {
    @Test("Wikilinks resolve any recognized Markdown extension without creating files")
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

        // Folio is read-only: unresolved wikilinks never create files on disk.
        store.openWikilink("Fresh.MARKDOWN")
        #expect(store.selection?.lastPathComponent == "Plan.markdown")
        #expect(!FileManager.default.fileExists(atPath: sub.appendingPathComponent("Fresh.MARKDOWN").path))
    }
}
