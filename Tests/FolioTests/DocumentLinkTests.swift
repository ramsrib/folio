import Foundation
import Testing
@testable import Folio

@MainActor
@Suite("Links in notes")
struct DocumentLinkTests {
    static func inVault(_ run: (VaultStore, URL, URL) throws -> Void) throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        let defaults = UserDefaults.standard
        let keys = ["folio.recentVaults", "folio.openVaults", "folio.vaultPath",
                    "folio.tabsByVault", "folio.activeByVault", "folio.recentsByVault"]
        let saved = defaults.dictionaryRepresentation()
        defer {
            for key in keys {
                if let value = saved[key] { defaults.set(value, forKey: key) }
                else { defaults.removeObject(forKey: key) }
            }
            try? fm.removeItem(at: root)
        }
        let first = root.appendingPathComponent("First.md")
        let other = root.appendingPathComponent("Other #1.md")
        try "intro\n\n## Install & **Run!**\n\n## Install & **Run!**\n\n## Café\n".write(
            to: first, atomically: true, encoding: .utf8)
        let fence = String(repeating: "\u{60}", count: 3)
        try "before\n\n\(fence)\n## Setup\n\(fence)\n\n## Setup\n".write(to: other, atomically: true, encoding: .utf8)
        let store = VaultStore(vault: root)
        store.start()
        let indexedFirst = try #require(store.files.first { $0.id.lastPathComponent == first.lastPathComponent }?.id)
        let indexedOther = try #require(store.files.first { $0.id.lastPathComponent == other.lastPathComponent }?.id)
        store.select(indexedFirst)
        try run(store, indexedFirst, indexedOther)
    }

    @Test("Local fragments accept slug, text, duplicate suffix, and encoded Unicode")
    func localFragments() throws {
        try Self.inVault { store, first, other in
            // GitHub strips the ampersand and leaves both surrounding spaces as hyphens.
            store.openLocalLink("#install--run")
            #expect(store.selection == first)
            #expect(store.scrollRequest == 7)
            store.openLocalLink("#Install%20%26%20Run!")
            #expect(store.scrollRequest == 7)
            store.openLocalLink("#install--run-1")
            #expect(store.scrollRequest == (store.content as NSString).range(of: "## Install", options: .backwards).location)
            store.openLocalLink("#caf%C3%A9")
            #expect(store.scrollRequest == (store.content as NSString).range(of: "## Café").location)

            store.openLocalLink("Other%20%231.md#setup")
            #expect(store.selection == other)
            #expect(store.scrollRequest == (store.content as NSString).range(of: "## Setup", options: .backwards).location)
        }
    }

    @Test("A file URL retains its fragment and an encoded hash in the filename")
    func fileURL() throws {
        try Self.inVault { store, _, other in
            var components = try #require(URLComponents(url: other, resolvingAgainstBaseURL: false))
            components.fragment = "Setup"
            #expect(DocumentLinkRouter.route(try #require(components.url), to: store))
            #expect(store.selection == other)
            #expect(store.scrollRequest == (store.content as NSString).range(of: "## Setup", options: .backwards).location)
        }
    }

    @Test("Wikilinks scroll with the new heading item and preserve legacy routing")
    func wikilinks() throws {
        try Self.inVault { store, first, other in
            let count = store.files.count
            #expect(DocumentLinkRouter.route(URL(string: "folio://wikilink?target=&heading=Install%20%26%20Run!")!,
                                             to: store, inNewTab: true))
            #expect(store.selection == first)
            #expect(store.scrollRequest == 7)
            #expect(store.openTabs == [first])
            #expect(store.files.count == count)

            store.select(other)
            #expect(DocumentLinkRouter.route(URL(string: "folio://wikilink?target=First&heading=Caf%C3%A9")!, to: store))
            #expect(store.selection == first)
            #expect(store.scrollRequest == (store.content as NSString).range(of: "## Café").location)

            #expect(DocumentLinkRouter.route(URL(string: "folio://wikilink?target=First")!, to: store))
            #expect(store.selection == first)
            #expect(store.scrollRequest == nil)

            #expect(DocumentLinkRouter.route(URL(string: "folio://wikilink?target=%23caf%C3%A9%7Calias")!, to: store))
            #expect(store.scrollRequest == (store.content as NSString).range(of: "## Café").location)
            #expect(store.files.count == count)
        }
    }

}
