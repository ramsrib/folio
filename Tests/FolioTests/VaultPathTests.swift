import Foundation
import Testing
@testable import Folio

@MainActor
struct VaultPathTests {
    @Test("The deepest recent vault wins even when its alias is shorter")
    func deepestVault() throws {
        let parent = try scratchDirectory()
        defer { try? FileManager.default.removeItem(at: parent) }
        let outer = parent.appendingPathComponent("long ancestor vault", isDirectory: true)
        let inner = outer.appendingPathComponent("nested", isDirectory: true)
        let alias = parent.appendingPathComponent("a", isDirectory: true)
        try FileManager.default.createDirectory(at: inner, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: inner)
        let note = inner.appendingPathComponent("Note.md")
        try "text".write(to: note, atomically: true, encoding: .utf8)

        let recentKey = FolioDefaults.recentVaults.key
        let previous = UserDefaults.standard.object(forKey: recentKey)
        defer { UserDefaults.standard.set(previous, forKey: recentKey) }
        UserDefaults.standard.set([outer.path, alias.path], forKey: recentKey)
        #expect(VaultResolver.vault(for: note).path == alias.path)

        let store = VaultStore()
        store.handleExternal(urls: [note])
        #expect(store.vaultURL?.path == alias.path)
        #expect(store.selection?.lastPathComponent == "Note.md")
    }

    @Test("A vault reopened by its real path restores and migrates its aliased tab session")
    func aliasedSession() throws {
        let parent = try scratchDirectory()
        defer { try? FileManager.default.removeItem(at: parent) }
        let real = parent.appendingPathComponent("vault", isDirectory: true)
        let alias = parent.appendingPathComponent("alias", isDirectory: true)
        try FileManager.default.createDirectory(at: real, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: real)
        for name in ["a.md", "b.md"] {
            try name.write(to: real.appendingPathComponent(name), atomically: true, encoding: .utf8)
        }

        let defaults = UserDefaults.standard
        let tabsKey = FolioDefaults.tabsByVault.key
        let activeKey = FolioDefaults.activeByVault.key
        let recentsKey = FolioDefaults.recentsByVault.key
        let keys = [tabsKey, activeKey, recentsKey]
        let saved = keys.map { defaults.object(forKey: $0) }
        defer { for (key, value) in zip(keys, saved) { defaults.set(value, forKey: key) } }

        let a = alias.appendingPathComponent("a.md").path
        let b = alias.appendingPathComponent("b.md").path
        defaults.set([alias.path: [a, b]], forKey: tabsKey)
        defaults.set([alias.path: b], forKey: activeKey)
        defaults.set([alias.path: [b, a]], forKey: recentsKey)

        let store = VaultStore(vault: real)
        store.start()

        #expect(store.openTabs.map(\.lastPathComponent) == ["a.md", "b.md"])
        #expect(store.selection?.lastPathComponent == "b.md")
        #expect(store.recentFiles.map(\.lastPathComponent) == ["b.md", "a.md"])
        for key in keys {
            let entries = try #require(defaults.dictionary(forKey: key))
            #expect(entries[VaultRef(real).path] != nil)
            #expect(entries[alias.path] == nil)
        }
    }

    private func scratchDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        return directory
    }
}
