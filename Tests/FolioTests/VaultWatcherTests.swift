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

    @Test("A write by another process reaches the store through real FSEvents")
    func externalWriteArrives() async throws {
        let fixture = try VaultFixture(["Visible.md": "note"])
        defer { fixture.remove() }
        let store = fixture.store
        #expect(store.files.map(\.relativePath) == ["Visible.md"])

        // A child process, because the watcher ignores this process's own writes:
        // that is the path an agent, git or a sync client takes.
        let writer = Process()
        writer.executableURL = URL(fileURLWithPath: "/bin/sh")
        writer.arguments = ["-c", "printf 'from outside' > \"$1\"", "sh",
                            fixture.root.appendingPathComponent("New.md").path]
        try writer.run()
        writer.waitUntilExit()
        #expect(writer.terminationStatus == 0)

        // FSEvents latency, the utility-queue hop and the 400 ms debounce come to
        // about a second; allow a generous margin before calling it lost.
        let deadline = ContinuousClock.now + .seconds(10)
        while !store.files.contains(where: { $0.relativePath == "New.md" }), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(100))
        }
        #expect(store.files.map(\.relativePath) == ["New.md", "Visible.md"])
    }

    @Test("Editing a local image asset bumps assetRevision without rescanning the repo")
    func imageAssetChangeBumpsAssetRevision() throws {
        let fixture = try VaultFixture(["Visible.md": "![Chart](chart.png)"])
        defer { fixture.remove() }
        let store = fixture.store
        let root = VaultRef(fixture.root).url
        let img = root.appendingPathComponent("chart.png")
        try Data([0x89, 0x50, 0x4E, 0x47]).write(to: img)

        let beforeRev = store.revision
        let beforeAssetRev = store.assetRevision
        store.drainWatcherEvents([
            VaultEvent(path: img.path, flags: UInt32(kFSEventStreamEventFlagItemIsFile))
        ])
        #expect(store.assetRevision == beforeAssetRev + 1)
        #expect(store.revision == beforeRev, "Image-only edits should not trigger a full note rescan")
    }
}
