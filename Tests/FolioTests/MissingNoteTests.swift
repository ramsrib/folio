#if os(macOS)
import AppKit
import Foundation
import Testing
@testable import Folio

/// What happens to an open tab when its file disappears on disk (branch switch,
/// agent cleanup, Finder trash) and optionally reappears later.
@MainActor
@Suite("Missing notes", .serialized)
struct MissingNoteTests {

    static func vault() -> URL {
        _ = NSApplication.shared
        for key in [FolioDefaults.recentVaults.key, FolioDefaults.openVaults.key, FolioDefaults.vaultPath.key,
                    FolioDefaults.tabsByVault.key, FolioDefaults.activeByVault.key, FolioDefaults.recentsByVault.key] {
            UserDefaults.standard.removeObject(forKey: key)
        }
        let root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("folio-missing-\(UUID().uuidString)")
        try! FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        for note in ["a.md", "b.md"] {
            try! "# \(note)".write(to: root.appendingPathComponent(note),
                                   atomically: true, encoding: .utf8)
        }
        return root.resolvingSymlinksInPath()
    }

    static func storeWithBothTabs() -> (VaultStore, a: URL, b: URL) {
        let root = vault()
        let store = VaultStore(vault: root)
        store.start()
        let a = store.files.first { $0.id.lastPathComponent == "a.md" }!.id
        let b = store.files.first { $0.id.lastPathComponent == "b.md" }!.id
        store.select(a)
        store.select(b, inNewTab: true)
        return (store, a, b)
    }

    static func deleteOutsideFolio(_ url: URL, _ store: VaultStore) {
        try! FileManager.default.removeItem(at: url)
        store.refresh()
    }

    @Test("Clicking the tab of a deleted note still opens its cached text")
    func clickingAMissingTabSelectsIt() {
        let (store, a, b) = Self.storeWithBothTabs()
        Self.deleteOutsideFolio(a, store)

        #expect(store.openTabs == [a, b])
        #expect(store.isMissing(a))
        #expect(!store.isMissing(b))

        store.select(a)

        #expect(store.selection == a)
        #expect(store.isSelectionMissing)
        #expect(store.content == "# a.md")
    }

    @Test("A note deleted while it is open stays readable")
    func deletedWhileActiveStaysReadable() {
        let (store, a, _) = Self.storeWithBothTabs()
        store.select(a)
        Self.deleteOutsideFolio(a, store)

        #expect(store.selection == a)
        #expect(store.content == "# a.md")
        #expect(store.isSelectionMissing)
    }

    @Test("A note that reappears reloads in place")
    func reappearingNoteHealsItself() {
        let (store, a, _) = Self.storeWithBothTabs()
        Self.deleteOutsideFolio(a, store)
        store.select(a)
        #expect(store.isSelectionMissing)

        try! "# a.md, restored".write(to: a, atomically: true, encoding: .utf8)
        store.refresh()

        #expect(!store.isMissing(a))
        #expect(store.openTabs.first == a)
        #expect(store.content == "# a.md, restored")
    }

    @Test("Clicking a note deleted before the refresh lands still shows cached text")
    func deletionNotYetSeenByTheIndexIsStillMissing() {
        let (store, a, _) = Self.storeWithBothTabs()
        try! FileManager.default.removeItem(at: a)
        #expect(!store.isMissing(a))

        store.select(a)

        #expect(store.selection == a)
        #expect(store.isSelectionMissing)
        #expect(store.content == "# a.md")
    }

    @Test("A note that comes back in another encoding keeps the cached snapshot and reports an issue")
    func unreadableReappearanceReportsIssue() {
        let (store, a, _) = Self.storeWithBothTabs()
        store.select(a)
        Self.deleteOutsideFolio(a, store)

        try! Data([0xFF, 0xFE, 0xFF]).write(to: a)
        store.refresh()

        #expect(!store.isSelectionMissing)
        #expect(store.noteReadIssue == .invalidUTF8)
        #expect(store.content == "# a.md")
    }
}
#endif
