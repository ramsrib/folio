import CoreServices
import Foundation
import Testing
@testable import Folio

@MainActor
struct VaultWatcherTests {
    @Test("The tree and watcher skip the same ignored paths")
    func ignoredPaths() throws {
        let fixture = try VaultFixture([
            "Visible.md": "note", ".git/objects/file.md": "hidden", "nested/node_modules/dependency.md": "ignored",
            ".Hidden.md": "hidden", "vendor/dependency.md": "ignored",
        ])
        defer { fixture.remove() }
        let store = fixture.store
        #expect(store.files.map(\.relativePath) == ["Visible.md"])
        let root = VaultRef(fixture.root).url
        let revision = store.revision
        func event(_ relative: String, _ flags: Int) -> VaultEvent {
            VaultEvent(path: root.appendingPathComponent(relative).path, flags: UInt32(flags))
        }

        store.drainWatcherEvents([
            event(".git/objects", kFSEventStreamEventFlagItemIsDir),
            event(".git/objects/file.md", kFSEventStreamEventFlagItemIsFile),
            event("nested/node_modules", kFSEventStreamEventFlagItemIsDir),
            event("nested/node_modules/dependency.md", kFSEventStreamEventFlagItemIsFile),
            event("vendor", kFSEventStreamEventFlagItemIsDir),
            event(".Hidden.md", kFSEventStreamEventFlagItemIsFile),
        ])
        #expect(store.revision == revision)

        try "new note".write(to: root.appendingPathComponent("New.md"), atomically: true, encoding: .utf8)
        store.drainWatcherEvents([event("New.md", kFSEventStreamEventFlagItemIsFile)])
        #expect(store.files.map(\.relativePath) == ["New.md", "Visible.md"])
        #expect(store.revision == revision + 1)

        store.drainWatcherEvents([event(".git", kFSEventStreamEventFlagMustScanSubDirs)])
        #expect(store.revision == revision + 2)
    }
}
